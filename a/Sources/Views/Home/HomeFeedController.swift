// a

import Combine
import Foundation
import NostrKit
import SwiftData

enum FeedOlderPageState: Equatable {
  case available
  case loading
  case reachedEnd
  case hidden
}

enum HomeLatestRefreshOutcome: Equatable {
  case updated(newerCount: Int)
  case upToDate
  /// Posts were waiting and the relays returned none; the feed and the
  /// counter are kept.
  case failed
  case unavailable
}

/// Crew membership can change while the reader stays in the same account
/// and section. The relay scope still includes the complete author set.
enum HomeFeedListIdentity: Hashable {
  case crew(owner: String?)
  case other(FeedScope, owner: String?)

  init(scope: FeedScope, owner: String?) {
    if case .crew = scope {
      self = .crew(owner: owner)
    } else {
      self = .other(scope, owner: owner)
    }
  }
}

private struct HomeFeedScopedPresentation {
  let visibleItems: [FeedItem]
  let pendingNewerIDs: Set<String>
  let pendingNewerCount: Int
  let olderCursor: FeedCursor?
  let olderBuffer: [FeedItem]
  let olderBufferSource: String
  let hasReachedOlderEnd: Bool
  let scrollOffsetPoints: Int
}

struct HomeFeedPresentationCache<Value> {
  private let capacity: Int
  private var storage: [FeedScope: Value] = [:]
  private var order: [FeedScope] = []

  init(capacity: Int) {
    self.capacity = max(1, capacity)
  }

  var count: Int { storage.count }

  var values: [Value] {
    order.compactMap { storage[$0] }
  }

  mutating func store(_ value: Value, for scope: FeedScope) {
    storage[scope] = value
    touch(scope)
    while order.count > capacity {
      storage.removeValue(forKey: order.removeFirst())
    }
  }

  mutating func value(for scope: FeedScope) -> Value? {
    guard let value = storage[scope] else { return nil }
    touch(scope)
    return value
  }

  func existingValue(for scope: FeedScope) -> Value? {
    storage[scope]
  }

  mutating func removeAll() {
    storage.removeAll(keepingCapacity: false)
    order.removeAll(keepingCapacity: false)
  }

  private mutating func touch(_ scope: FeedScope) {
    order.removeAll { $0 == scope }
    order.append(scope)
  }
}

struct HomeFeedBootstrapQueue {
  private(set) var activeScope: FeedScope?
  private(set) var pendingScope: FeedScope?

  /// Returns true only when the caller must start the worker.
  mutating func request(_ scope: FeedScope) -> Bool {
    guard activeScope == nil else {
      pendingScope = scope
      return false
    }
    activeScope = scope
    return true
  }

  /// Finishes the active request and promotes only the most recent request.
  mutating func completeActive() -> FeedScope? {
    activeScope = pendingScope
    pendingScope = nil
    return activeScope
  }

  mutating func clearPending() {
    pendingScope = nil
  }
}

/// The first page of each Home section the person can swipe to, so the swipe
/// shows the rows that section opens with rather than a placeholder. Each
/// section is prepared once while it stays a target: from the rows saved on
/// this device, and with one latest-page request to the relays when fewer than
/// `minimumRows` are saved. An empty page is not kept, so a section with no
/// rows yet keeps its loading placeholder.
struct HomeFeedSectionPreviews<Item> {
  static var minimumRows: Int { 3 }

  private(set) var targets: [FeedScope] = []
  private var pages: [FeedScope: [Item]] = [:]
  private var prepared = Set<FeedScope>()

  static func needsRelayPage(savedRows: Int) -> Bool {
    savedRows < minimumRows
  }

  /// The sections to prepare, in order. Pages of every other section are
  /// dropped. Returns true when a page was dropped.
  mutating func setTargets(_ newTargets: [FeedScope]) -> Bool {
    targets = newTargets
    let kept = Set(newTargets)
    prepared.formIntersection(kept)
    let dropped = pages.keys.filter { !kept.contains($0) }
    for scope in dropped {
      pages.removeValue(forKey: scope)
    }
    return !dropped.isEmpty
  }

  /// The next target not prepared yet.
  var nextTarget: FeedScope? {
    targets.first { !prepared.contains($0) }
  }

  mutating func markPrepared(_ scope: FeedScope) {
    prepared.insert(scope)
  }

  /// Keeps a target's page. Returns true when what the preview shows changed.
  mutating func store(_ items: [Item], for scope: FeedScope) -> Bool {
    guard targets.contains(scope) else { return false }
    guard !items.isEmpty else {
      return pages.removeValue(forKey: scope) != nil
    }
    pages[scope] = items
    return true
  }

  func page(for scope: FeedScope) -> [Item]? {
    pages[scope]
  }

  var items: [Item] {
    targets.compactMap { pages[$0] }.flatMap { $0 }
  }
}

@MainActor
final class HomeFeedController: ObservableObject {
  private(set) var modelContainer: ModelContainer?
  private(set) weak var nostrData: NostrData?

  @Published private(set) var visibleItems: [FeedItem] = []
  @Published private(set) var pendingNewerCount = 0
  @Published private(set) var isLoadingOlder = false
  @Published private(set) var isLoadingNewer = false
  @Published private(set) var hasReachedOlderEnd = false
  @Published private(set) var liveCollectionState: HomeLiveCollectionState =
    .inactive(needsRebase: false)

  private var visibleIds = Set<String>()
  private var pendingNewerIds = Set<String>()
  private var admissionPendingCount = 0
  private var olderCursor: FeedCursor?
  private var olderBuffer: [FeedItem] = []
  private var olderBufferSource = "none"
  private var storeObserverID: UUID?
  private var resolvedRepostObserverID: UUID?
  private var homeLiveObserverID: UUID?
  /// Where feed rows are read and where new ones are announced.
  private let store: NostrEventStore
  private let ingester: RelayEventIngester
  /// The committed scope whose rows `visibleItems` holds.
  private(set) var scope: FeedScope = .global
  /// Whether this feed may read relays outside the selected account's
  /// configured set: a profile's NIP-65 write relays for its pages, and the
  /// write relays of authors whose profiles are missing. The owner decides it
  /// from External Relay Reads and passes it to `configure`, so the first
  /// request already uses it; Crew's own routing is exempt and ignores it.
  private(set) var allowsExternalRelayReads = false
  private(set) var listIdentity = HomeFeedListIdentity(scope: .global, owner: nil)
  private var feedGeneration = 0
  private var olderLoadSequence = 0
  private var latestScrollOffsetPoints = 0
  private var isViewportActive = true
  private var scopedPresentations = HomeFeedPresentationCache<HomeFeedScopedPresentation>(capacity: 4)
  private var bootstrapQueue = HomeFeedBootstrapQueue()
  private var latestBootstrapTask: Task<Void, Never>?
  private var sectionPreviews = HomeFeedSectionPreviews<FeedItem>()
  private var sectionPreviewTask: Task<Void, Never>?
  /// Authors who joined Crew while the reading window was kept, and the oldest
  /// visible time their posts must be filled down to.
  private var crewGap: (authors: Set<String>, floor: Date)?
  private var crewGapTask: Task<Void, Never>?
  /// Changes whenever a section preview page does, for supplement hydration.
  @Published private(set) var sectionPreviewRevision = 0

  let initialPageSize = 12
  private let memoryWarningVisibleItemLimit = 8
  private let olderPresentationBatchSize = 20
  private let olderPrefetchPageSize = 20
  private let relayFetchPageSize = 20
  private let latestRelayFetchPageSize = 24
  private let maximumPendingNewerNotes = 100
  private let maximumAutomaticBoundaryAdvances = 1
  static let maximumCrewGapPages = 8
  private let debugLoggingEnabled = true

  init(store: NostrEventStore = .shared, ingester: RelayEventIngester = .shared) {
    self.store = store
    self.ingester = ingester
  }

  var oldestVisible: Date? {
    visibleItems.last?.createdAt
  }

  var newestVisible: Date? {
    visibleItems.first?.createdAt
  }

  var canLoadOlder: Bool {
    !olderBuffer.isEmpty || !hasReachedOlderEnd
  }

  var needsInitialContent: Bool {
    visibleItems.isEmpty && !hasReachedOlderEnd
  }

  func hasPresentation(for targetScope: FeedScope) -> Bool {
    cachedItems(for: targetScope) != nil
  }

  /// Items already presented for a section, without changing the active scope
  /// or starting relay work. The pager uses these only for its inert incoming
  /// page while a horizontal swipe is in progress.
  func cachedItems(for targetScope: FeedScope) -> [FeedItem]? {
    if targetScope == scope {
      return !visibleItems.isEmpty || hasReachedOlderEnd ? visibleItems : nil
    }
    if let presentation = scopedPresentations.existingValue(for: targetScope),
      !presentation.visibleItems.isEmpty || presentation.hasReachedOlderEnd
    {
      return presentation.visibleItems
    }
    return sectionPreviews.page(for: targetScope)
  }

  /// Every row retained by the bounded scope cache, deduplicated for local
  /// supplement hydration. This does not change relay ownership or scope.
  func retainedPresentationItems() -> [FeedItem] {
    var seen = Set<String>()
    let retained = visibleItems + scopedPresentations.values.flatMap(\.visibleItems)
    return (retained + sectionPreviews.items).filter {
      seen.insert($0.id).inserted
    }
  }

  var olderPageState: FeedOlderPageState {
    if canLoadOlder {
      return isLoadingOlder ? .loading : .available
    }
    return hasReachedOlderEnd ? .reachedEnd : .hidden
  }

  var needsLatestRebase: Bool {
    switch liveCollectionState {
    case .inactive(needsRebase: true), .saturated, .refreshFailed:
      return true
    case .inactive, .collecting, .refreshing:
      return false
    }
  }

  /// Nothing loads before this call, so every request carries the owner's
  /// External Relay Reads permission from the start.
  func configure(
    modelContainer: ModelContainer,
    nostrData: NostrData,
    allowsExternalRelayReads: Bool
  ) {
    self.allowsExternalRelayReads = allowsExternalRelayReads
    guard self.modelContainer == nil else { return }

    self.modelContainer = modelContainer
    self.nostrData = nostrData
    storeObserverID = ingester.observeStoredEvents { [weak self] events in
      self?.receiveStoredEvents(events)
    }
    resolvedRepostObserverID = nostrData.observeResolvedReposts { [weak self] repostEventID, original in
      self?.completeRepost(repostEventID, with: original)
    }
    homeLiveObserverID = nostrData.observeHomeLiveCollection { [weak self] snapshot in
      Task { @MainActor in
        self?.receiveHomeLiveSnapshot(snapshot)
      }
    }
    _ = nostrData.activateHomeLiveCollection()
  }

  /// A later change (the setting, the account, an approval) takes effect from
  /// the next request; the owner reloads when it widens.
  func setAllowsExternalRelayReads(_ value: Bool) {
    allowsExternalRelayReads = value
  }

  @discardableResult
  func setScope(
    _ scope: FeedScope, owner: String? = nil, bootstrapImmediately: Bool = true
  ) -> Bool {
    let identity = HomeFeedListIdentity(scope: scope, owner: owner)
    guard self.scope != scope || listIdentity != identity else { return false }

    let updatingCrew = identity == listIdentity && !visibleItems.isEmpty
    let previousScope = self.scope
    let previousGap = crewGap
    cancelCrewGapFill()
    if !updatingCrew { saveCurrentPresentation() }
    listIdentity = identity
    feedGeneration += 1
    self.scope = scope
    isLoadingOlder = false
    isLoadingNewer = false
    nostrData?.resetHomeLiveCollection(collecting: true)

    if updatingCrew {
      // Preserve the full reading window, even beyond the first cached page.
      // Old buffers and pending counts belong to the previous relay query.
      let filter = scope.textNoteFeedScope
      let retained = visibleItems.filter { filter.matches($0) }
      visibleItems = Self.uniqued(retained + savedFirstPage(for: scope))
        .sorted(by: Self.sortNewestFirst)
      visibleIds = Set(visibleItems.map(\.id))
      clearOlderBuffer()
      clearPendingNewer()
      hasReachedOlderEnd = false
      updateOlderCursor()
      // Posts by new members inside the kept window are older than their first
      // saved page. Fill that range before it can be skipped by the cursor.
      if case .crew(let authors) = scope, let oldest = visibleItems.last?.createdAt {
        let added = Self.addedCrewAuthors(from: previousScope, to: scope)
          .union(previousGap?.authors ?? []).intersection(authors)
        let floor = min(oldest, previousGap?.floor ?? oldest)
        if !added.isEmpty { startCrewGapFill(authors: added, floor: floor) }
      }
    } else if let presentation = scopedPresentations.value(for: scope) {
      restore(presentation)
    } else {
      clearCurrentPresentation()
      // The section opens with the rows its swipe preview showed.
      if let page = sectionPreviews.page(for: scope) {
        _ = appendInitialVisibleItems(page)
      }
    }

    if bootstrapImmediately {
      bootstrap()
    }
    return true
  }

  @discardableResult
  func restoreCachedPage() -> Int {
    guard visibleItems.isEmpty, !isLoadingOlder else { return visibleItems.count }

    let initialItems = fetchCachedItems(through: nil, limit: initialPageSize)
    appendInitialVisibleItems(initialItems)
    if !initialItems.isEmpty {
      hasReachedOlderEnd = false
    }
    return visibleItems.count
  }

  func bootstrap() {
    guard visibleItems.isEmpty, !isLoadingOlder else { return }

    let restoredCount = restoreCachedPage()
    hasReachedOlderEnd = false

    if restoredCount == 0 {
      loadOlder(trigger: "bootstrap")
    }
  }

  /// Coalesces rapid section changes into at most one active latest-page
  /// request and one pending request for the final selected scope.
  func requestLatestBootstrap() {
    guard bootstrapQueue.request(scope) else { return }
    guard latestBootstrapTask == nil else { return }

    latestBootstrapTask = Task { @MainActor [weak self] in
      guard let self else { return }
      while let requestedScope = self.bootstrapQueue.activeScope {
        if requestedScope == self.scope {
          _ = await self.bootstrapLatestPage()
        }
        _ = self.bootstrapQueue.completeActive()
      }
      self.latestBootstrapTask = nil
      self.startSectionPreviewWork()
    }
  }

  /// Prepares the first page of the sections the person can swipe to (see
  /// `HomeFeedSectionPreviews`). The work waits for the committed section's own
  /// first page and asks the relays for one section at a time; it never opens
  /// a live subscription, and the committed scope stays the only live one.
  func prepareSectionPreviews(for targets: [FeedScope]) {
    if sectionPreviews.setTargets(targets.filter { $0 != scope && $0.selectsNotes }) {
      sectionPreviewRevision += 1
    }
    startSectionPreviewWork()
  }

  private func startSectionPreviewWork() {
    guard sectionPreviewTask == nil,
      latestBootstrapTask == nil,
      isViewportActive,
      sectionPreviews.nextTarget != nil
    else {
      return
    }

    sectionPreviewTask = Task { @MainActor [weak self] in
      guard let self else { return }
      while self.isViewportActive,
        self.latestBootstrapTask == nil,
        let target = self.sectionPreviews.nextTarget
      {
        await self.prepareSectionPreview(target)
      }
      self.sectionPreviewTask = nil
    }
  }

  private func prepareSectionPreview(_ target: FeedScope) async {
    sectionPreviews.markPrepared(target)
    if let presentation = scopedPresentations.existingValue(for: target),
      !presentation.visibleItems.isEmpty
    {
      return
    }

    let savedItems = savedFirstPage(for: target)
    storeSectionPreview(cachedItems: savedItems, relayItems: [], for: target)
    guard HomeFeedSectionPreviews<FeedItem>.needsRelayPage(
      savedRows: sectionPreviews.page(for: target)?.count ?? 0
    ),
      let nostrData
    else {
      return
    }

    // The page is saved like any relay page; the preview merges it exactly as
    // the section's own first page does.
    let page = await nostrData.fetchLatestFeedPage(
      scope: target,
      limit: relayFetchPageSize,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    storeSectionPreview(cachedItems: savedItems, relayItems: page.items, for: target)
    logDebug(
      "section preview scope=\(target.debugDescription) saved=\(savedItems.count) relay=\(page.items.count) rows=\(sectionPreviews.page(for: target)?.count ?? 0)"
    )

    if let rows = sectionPreviews.page(for: target) {
      var seen = Set<String>()
      let authors = (rows.map(\.pubkey) + rows.compactMap(\.repost?.publicKey)).filter {
        seen.insert($0).inserted
      }
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: authors,
        nostrData: nostrData,
        allowsExternalRelayReads: allowsExternalRelayReads
      )
    }
  }

  private func storeSectionPreview(
    cachedItems: [FeedItem],
    relayItems: [FeedItem],
    for target: FeedScope
  ) {
    let rows = Self.initialPagePresentation(
      cachedItems: cachedItems,
      relayItems: relayItems,
      visibleLimit: initialPageSize,
      bufferLimit: 0,
      includeReplies: target.includesReplies
    ).visibleItems
    if sectionPreviews.store(rows, for: target) {
      sectionPreviewRevision += 1
    }
  }

  private func savedFirstPage(for target: FeedScope) -> [FeedItem] {
    guard let modelContainer else { return [] }
    return Self.cachedItems(
      in: modelContainer,
      scope: target,
      through: Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew),
      limit: initialPageSize,
      fetchLimit: Self.fetchLimit(forPageSize: initialPageSize, scope: target),
      store: store
    )
  }

  @discardableResult
  func bootstrapLatestPage() async -> Int {
    guard isViewportActive else { return 0 }
    guard !isLoadingOlder else { return 0 }
    guard visibleItems.count <= initialPageSize else { return visibleItems.count }
    guard let nostrData else {
      bootstrap()
      return visibleItems.count
    }

    if visibleItems.isEmpty {
      let cachedItems = fetchCachedItems(through: nil, limit: initialPageSize)
      appendInitialVisibleItems(cachedItems)
    }

    isLoadingOlder = true
    hasReachedOlderEnd = false
    let generation = feedGeneration
    let requestedScope = scope
    let page = await nostrData.fetchLatestFeedPage(
      scope: requestedScope,
      limit: relayFetchPageSize,
      allowsExternalRelayReads: allowsExternalRelayReads
    )

    guard generation == feedGeneration, requestedScope == scope else { return 0 }
    guard isViewportActive else {
      isLoadingOlder = false
      return 0
    }

    let presentation = Self.initialPagePresentation(
      cachedItems: visibleItems + olderBuffer,
      relayItems: page.items,
      visibleLimit: initialPageSize,
      bufferLimit: olderPrefetchPageSize,
      includeReplies: scope.includesReplies
    )
    visibleItems = presentation.visibleItems
    visibleIds = Set(presentation.visibleItems.map(\.id))
    olderBuffer = presentation.bufferedItems
    olderBufferSource = olderBuffer.isEmpty ? "none" : "relay"
    updateOlderCursor()
    isLoadingOlder = false

    if visibleItems.isEmpty {
      if let cursor = page.cursor {
        olderCursor = cursor
        loadOlder(trigger: "bootstrap-filtered-page")
      } else if page.exhausted {
        hasReachedOlderEnd = true
      }
    }

    logDebug(
      "latest bootstrap scope=\(scope.debugDescription) relay=\(page.items.count) rendered=\(visibleItems.count) buffer=\(olderBuffer.count)"
    )
    return visibleItems.count
  }

  func reset(bootstrapImmediately: Bool = true) {
    cancelCrewGapFill()
    scopedPresentations.removeAll()
    bootstrapQueue.clearPending()
    feedGeneration += 1
    clearCurrentPresentation()
    isLoadingOlder = false
    isLoadingNewer = false
    nostrData?.resetHomeLiveCollection(collecting: true)
    if bootstrapImmediately {
      bootstrap()
    }
  }

  func resetForIdentityChange() {
    // Home applies the new account's scope immediately after this reset.
    sectionPreviews = HomeFeedSectionPreviews()
    reset(bootstrapImmediately: false)
  }

  private func saveCurrentPresentation() {
    scopedPresentations.store(HomeFeedScopedPresentation(
      visibleItems: visibleItems,
      pendingNewerIDs: pendingNewerIds,
      pendingNewerCount: pendingNewerCount,
      olderCursor: olderCursor,
      olderBuffer: olderBuffer,
      olderBufferSource: olderBufferSource,
      hasReachedOlderEnd: hasReachedOlderEnd,
      scrollOffsetPoints: latestScrollOffsetPoints
    ), for: scope)
  }

  private func restore(_ presentation: HomeFeedScopedPresentation) {
    visibleItems = presentation.visibleItems
    visibleIds = Set(presentation.visibleItems.map(\.id))
    pendingNewerIds = presentation.pendingNewerIDs
    pendingNewerCount = presentation.pendingNewerCount
    admissionPendingCount = 0
    olderCursor = presentation.olderCursor
    olderBuffer = presentation.olderBuffer
    olderBufferSource = presentation.olderBufferSource
    hasReachedOlderEnd = presentation.hasReachedOlderEnd
    latestScrollOffsetPoints = presentation.scrollOffsetPoints
  }

  private func clearCurrentPresentation() {
    visibleItems.removeAll(keepingCapacity: false)
    visibleIds.removeAll(keepingCapacity: false)
    clearPendingNewer()
    olderCursor = nil
    clearOlderBuffer()
    hasReachedOlderEnd = false
    latestScrollOffsetPoints = 0
  }

  func recordScrollOffset(points: Int) {
    latestScrollOffsetPoints = points
  }

  func setViewportActive(_ isActive: Bool) {
    guard isViewportActive != isActive else { return }

    isViewportActive = isActive
    if isActive {
      startSectionPreviewWork()
    }
    if !isActive {
      feedGeneration += 1
      if isLoadingNewer {
        nostrData?.failHomeLatestRefresh()
      }
      isLoadingOlder = false
    }
    logDebug(
      "viewport active=\(isActive) rendered=\(visibleItems.count) buffer=\(olderBuffer.count) pending=\(pendingNewerCount)"
    )
  }

  @discardableResult
  func setActive(_ isActive: Bool) -> Bool {
    guard let nostrData else { return false }
    if isActive {
      return nostrData.activateHomeLiveCollection()
    }

    nostrData.deactivateHomeLiveCollection()
    return false
  }

  /// Feed events the event store has just added. A post newer than the top
  /// of the feed joins the new-posts counter when it arrived on the live
  /// subscription or was published here; any other new event (an older page,
  /// a lookup) is already where the next page reads it. An empty feed reloads
  /// its cached page once a row it would show is stored.
  func receiveStoredEvents(_ events: [Event]) {
    let now = Date()
    let feedEvents = events.filter {
      let kind = $0.kind.integerValue
      return (kind == 1 || kind == 6)
        && TextNoteFeedPolicy.accepts(
          createdAt: Date(timeIntervalSince1970: TimeInterval($0.createdAt.timestamp)),
          now: now
        )
    }
    guard !feedEvents.isEmpty else { return }

    if visibleItems.isEmpty {
      guard isViewportActive,
        FeedStoreReader.items(from: feedEvents, store: store).contains(where: shows)
      else {
        return
      }
      _ = restoreCachedPage()
      return
    }

    guard case .collecting = liveCollectionState, let nostrData else { return }
    let newestTimestamp = visibleItems.first?.createdAtTimestamp ?? 0
    let newEvents = feedEvents.filter {
      Int64($0.createdAt.timestamp) > newestTimestamp
        && !visibleIds.contains($0.id)
        && !pendingNewerIds.contains($0.id)
        && nostrData.isLiveFeedEvent($0.id)
    }
    guard !newEvents.isEmpty else { return }
    for item in FeedStoreReader.items(from: newEvents, store: store) where shows(item) {
      pendingNewerIds.insert(item.id)
    }

    if pendingNewerIds.count > maximumPendingNewerNotes {
      pendingNewerIds = Set(pendingNewerIds.prefix(maximumPendingNewerNotes))
    }
    updatePendingNewerCount()
  }

  /// A repost shown as a reference whose note was just found: the row is
  /// replaced in place, with the same id at the same position.
  func completeRepost(_ repostEventID: String, with original: FeedItem) {
    var changed = false
    if let index = visibleItems.firstIndex(where: { $0.id == repostEventID }),
      let completed = visibleItems[index].resolvingRepost(with: original),
      shows(completed)
    {
      visibleItems[index] = completed
      changed = true
    }
    if let index = olderBuffer.firstIndex(where: { $0.id == repostEventID }),
      let completed = olderBuffer[index].resolvingRepost(with: original),
      shows(completed)
    {
      olderBuffer[index] = completed
      changed = true
    }
    if changed {
      saveCurrentPresentation()
    }
  }

  /// The rows this feed's scope shows.
  private func shows(_ item: FeedItem) -> Bool {
    scope.accepts(item) && scope.textNoteFeedScope.matches(item)
  }

  @discardableResult
  func refreshToLatest() async -> HomeLatestRefreshOutcome {
    guard !isLoadingNewer else { return .unavailable }
    guard let nostrData else { return .unavailable }
    guard isViewportActive else { return .unavailable }

    isLoadingNewer = true
    defer { isLoadingNewer = false }
    let generation = feedGeneration
    let requestedScope = scope
    let previouslyVisibleIDs = visibleIds
    let previousNewestTimestamp = visibleItems.first?.createdAtTimestamp
    let hadPendingNewer = pendingNewerCount > 0
    nostrData.beginHomeLatestRefresh()

    let page = await nostrData.fetchLatestFeedPage(
      scope: requestedScope,
      limit: latestRelayFetchPageSize,
      allowsExternalRelayReads: allowsExternalRelayReads
    )

    // The posts the counter promised are on the device: once the store holds
    // everything the relays delivered, they join the page, so they show even
    // when the relays answer slowly or not at all.
    await ingester.flushNow()

    guard generation == feedGeneration, requestedScope == scope else {
      return .unavailable
    }
    guard isViewportActive else {
      nostrData.failHomeLatestRefresh()
      return .unavailable
    }

    let pageItems = Self.uniqued(page.items + cachedPendingNewerItems())
      .sorted(by: Self.sortNewestFirst)
    guard let committedItems = nostrData.completeHomeLatestRefresh(pageItems: pageItems) else {
      logDebug("latest refresh failed scope=\(scope.debugDescription) pending=\(pendingNewerCount)")
      return .failed
    }
    let newerCount = committedItems.reduce(into: 0) { count, item in
      guard !previouslyVisibleIDs.contains(item.id) else { return }
      guard let previousNewestTimestamp else {
        count += 1
        return
      }
      if item.createdAtTimestamp >= previousNewestTimestamp {
        count += 1
      }
    }

    guard !committedItems.isEmpty else {
      // Nothing came back although posts were promised: keep the counter.
      if hadPendingNewer {
        logDebug("latest refresh empty with pending=\(pendingNewerCount) scope=\(scope.debugDescription)")
        return .failed
      }
      clearPendingNewer()
      logDebug("latest refresh completed scope=\(scope.debugDescription) newer=0 received=0")
      return .upToDate
    }
    clearPendingNewer()
    let latestItems = Array(
      Self.uniqued(committedItems + visibleItems)
        .sorted(by: Self.sortNewestFirst)
        .prefix(initialPageSize)
    )

    feedGeneration += 1
    visibleItems = latestItems
    visibleIds = Set(latestItems.map(\.id))
    olderCursor = latestItems.last.map {
      FeedCursor(until: max(0, $0.createdAtTimestamp - 1))
    }
    clearOlderBuffer()
    isLoadingOlder = false
    hasReachedOlderEnd = false

    if let newest = latestItems.first?.createdAt {
      nostrData.updateLastSeenDate(to: newest)
    }

    logDebug(
      "latest refresh completed scope=\(scope.debugDescription) newer=\(newerCount) received=\(committedItems.count)"
    )
    // After promising new posts, never answer "nothing new": the feed was
    // rebuilt from the latest page either way.
    return newerCount > 0 || hadPendingNewer ? .updated(newerCount: newerCount) : .upToDate
  }

  /// For scopes other than the home feed, which has no live admission: posts
  /// newer than the first visible one go above it and the rest stay in place.
  @discardableResult
  func refreshScopedLatest() async -> Int {
    guard !isLoadingNewer, let nostrData, isViewportActive else { return 0 }

    isLoadingNewer = true
    defer { isLoadingNewer = false }
    let generation = feedGeneration
    let requestedScope = scope
    let page = await nostrData.fetchLatestFeedPage(
      scope: requestedScope,
      limit: relayFetchPageSize,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard generation == feedGeneration, requestedScope == scope, isViewportActive else { return 0 }

    let newestVisible = visibleItems.first?.createdAtTimestamp ?? .min
    var seenIDs = visibleIds
    let newerItems = page.items
      .filter { $0.createdAtTimestamp > newestVisible && seenIDs.insert($0.id).inserted }
      .sorted { $0.createdAtTimestamp > $1.createdAtTimestamp }
    guard !newerItems.isEmpty else { return 0 }

    visibleItems.insert(contentsOf: newerItems, at: 0)
    visibleIds.formUnion(newerItems.map(\.id))
    return newerItems.count
  }

  func loadOlder(
    trigger: String = "manual",
    automaticBoundaryAdvanceCount: Int = 0
  ) {
    logDebug(
      "older demand trigger=\(trigger) offset~\(latestScrollOffsetPoints)pt rendered=\(visibleItems.count) buffer=\(olderBuffer.count) loading=\(isLoadingOlder) exhausted=\(hasReachedOlderEnd) cursor=\(Self.debugDate(olderCursor?.date ?? oldestVisible))"
    )

    guard isViewportActive else {
      logDebug("older demand ignored reason=viewport-inactive trigger=\(trigger)")
      return
    }
    guard !isLoadingOlder else {
      logDebug("older demand ignored reason=in-flight trigger=\(trigger)")
      return
    }
    guard canLoadOlder else {
      logDebug("older demand ignored reason=exhausted trigger=\(trigger)")
      return
    }

    if consumeBufferedOlderBatch(trigger: trigger) > 0 {
      return
    }

    olderLoadSequence += 1
    let requestID = olderLoadSequence

    if !prefersRelayPagination,
      consumeCachedOlderPage(trigger: trigger, requestID: requestID) > 0
    {
      return
    }

    guard let nostrData else {
      hasReachedOlderEnd = true
      return
    }

    isLoadingOlder = true

    let generation = feedGeneration
    let requestedScope = scope
    let requestedCursor = olderCursor ?? oldestVisible.map(FeedCursor.init(date:))

    logDebug(
      "older request#\(requestID) trigger=\(trigger) source=relay scope=\(requestedScope.debugDescription) cursor=\(Self.debugDate(requestedCursor?.date)) presentationLimit=\(olderPresentationBatchSize) relayLimit=\(relayFetchPageSize) visible=\(visibleItems.count)"
    )

    Task {
      let page = await nostrData.fetchOlderFeedPage(
        scope: requestedScope,
        cursor: requestedCursor,
        limit: relayFetchPageSize,
        allowsExternalRelayReads: allowsExternalRelayReads
      )

      await MainActor.run {
        finishOlderLoad(
          page: page,
          generation: generation,
          requestID: requestID,
          trigger: trigger,
          automaticBoundaryAdvanceCount: automaticBoundaryAdvanceCount
        )
      }
    }
  }

  private func finishOlderLoad(
    page: FeedPage<FeedItem>,
    generation: Int,
    requestID: Int,
    trigger: String,
    automaticBoundaryAdvanceCount: Int
  ) {
    guard generation == feedGeneration else {
      if requestID == olderLoadSequence {
        isLoadingOlder = false
      }
      return
    }

    let oldestBefore = oldestVisible
    let uniqueItems = Self.uniqued(page.items)
    let bufferedIDs = Set(olderBuffer.map(\.id))
    let appendCandidates = uniqueItems.filter {
      !visibleIds.contains($0.id) && !bufferedIDs.contains($0.id)
    }
    let alreadyVisibleCount = uniqueItems.count - appendCandidates.count
    if let cursor = page.cursor {
      olderCursor = cursor
    }
    prepareOlderBuffer(appendCandidates, source: "relay", updateCursor: false)
    guard isViewportActive else {
      isLoadingOlder = false
      logDebug(
        "older append deferred reason=viewport-inactive request#\(requestID) buffer=\(olderBuffer.count)"
      )
      return
    }
    let wasEmpty = visibleItems.isEmpty
    let appendedCount = consumePreparedOlderItems(trigger: trigger)

    logOlderPage(
      requestID: requestID,
      trigger: trigger,
      source: "relay",
      receivedCount: page.items.count,
      uniqueCount: uniqueItems.count,
      alreadyVisibleCount: alreadyVisibleCount,
      appendLimit: wasEmpty ? initialPageSize : olderPresentationBatchSize,
      appendedCount: appendedCount,
      oldestBefore: oldestBefore,
      oldestAfter: oldestVisible
    )

    if appendedCount > 0 {
      isLoadingOlder = false
      return
    }

    if page.exhausted {
      isLoadingOlder = false
      if consumeCachedOlderPage(
        trigger: trigger,
        requestID: requestID,
        source: "cache-fallback"
      ) > 0 {
        return
      }

      hasReachedOlderEnd = true
      logDebug("older eof request#\(requestID) scope=\(scope.debugDescription)")
      return
    }

    logDebug(
      "older boundary advance request#\(requestID) received=\(page.items.count) unique=\(uniqueItems.count) visible=0 scope=\(scope.debugDescription)"
    )
    isLoadingOlder = false
    guard automaticBoundaryAdvanceCount < maximumAutomaticBoundaryAdvances else {
      logDebug(
        "older boundary advance paused request#\(requestID) reason=automatic-limit scope=\(scope.debugDescription)"
      )
      return
    }
    loadOlder(
      trigger: "boundary-advance",
      automaticBoundaryAdvanceCount: automaticBoundaryAdvanceCount + 1
    )
  }

  @discardableResult
  private func appendInitialVisibleItems(_ items: [FeedItem]) -> Int {
    guard visibleItems.isEmpty else { return 0 }

    let initialItems = Array(
      Self.uniqued(items)
        .sorted(by: Self.sortNewestFirst)
        .prefix(initialPageSize)
    )
    guard !initialItems.isEmpty else { return 0 }

    visibleItems = initialItems
    visibleIds = Set(initialItems.map(\.id))
    updateOlderCursor()
    logDebug("initial presentation appended=\(initialItems.count)")
    return initialItems.count
  }

  private func prepareOlderBuffer(
    _ items: [FeedItem],
    source: String,
    updateCursor: Bool = true
  ) {
    let uniqueItems = Self.uniqued(items)
      .filter { !visibleIds.contains($0.id) }
      .sorted(by: Self.sortNewestFirst)
    olderBuffer = Array(uniqueItems.prefix(olderPrefetchPageSize))
    olderBufferSource = source

    if updateCursor, let oldestBufferedItem = olderBuffer.last {
      olderCursor = FeedCursor(until: max(0, oldestBufferedItem.createdAtTimestamp - 1))
    }

    logDebug(
      "older buffer prepared source=\(source) count=\(olderBuffer.count) cursor=\(Self.debugDate(olderCursor?.date)) first=\(Self.shortID(olderBuffer.first?.id)) last=\(Self.shortID(olderBuffer.last?.id))"
    )
  }

  @discardableResult
  private func consumePreparedOlderItems(trigger: String) -> Int {
    if visibleItems.isEmpty {
      return consumeInitialBufferedItems(trigger: trigger)
    }

    return consumeBufferedOlderBatch(trigger: trigger)
  }

  @discardableResult
  private func consumeInitialBufferedItems(trigger: String) -> Int {
    let source = olderBufferSource
    let count = min(initialPageSize, olderBuffer.count)
    let items = Array(olderBuffer.prefix(count))
    olderBuffer.removeFirst(count)

    let renderedBefore = visibleItems.count
    let appendedCount = appendInitialVisibleItems(items)
    if olderBuffer.isEmpty {
      olderBufferSource = "none"
    }

    logDebug(
      "older presentation mode=initial trigger=\(trigger) source=\(source) requested=\(count) appended=\(appendedCount) rendered=\(renderedBefore)->\(visibleItems.count) bufferRemaining=\(olderBuffer.count) offset~\(latestScrollOffsetPoints)pt"
    )
    return appendedCount
  }

  @discardableResult
  private func consumeBufferedOlderBatch(trigger: String) -> Int {
    let source = olderBufferSource
    let renderedBefore = visibleItems.count
    let bufferedBefore = olderBuffer.count
    let appendedItems = IncrementalTailPresentation.appendBatch(
      from: &olderBuffer,
      limit: olderPresentationBatchSize,
      id: \.id,
      to: &visibleItems,
      visibleIDs: &visibleIds,
      belongsAfterTail: Self.belongsAfterVisibleTail
    )

    if olderBuffer.isEmpty {
      olderBufferSource = "none"
    }
    guard !appendedItems.isEmpty else { return 0 }

    updateOlderCursor()
    logDebug(
      "older presentation mode=batch trigger=\(trigger) source=\(source) appended=\(appendedItems.count) first=\(Self.shortID(appendedItems.first?.id)) last=\(Self.shortID(appendedItems.last?.id)) discarded=\(bufferedBefore - olderBuffer.count - appendedItems.count) rendered=\(renderedBefore)->\(visibleItems.count) bufferRemaining=\(olderBuffer.count) offset~\(latestScrollOffsetPoints)pt"
    )
    return appendedItems.count
  }

  private func clearOlderBuffer() {
    olderBuffer.removeAll(keepingCapacity: false)
    olderBufferSource = "none"
  }

  @discardableResult
  private func consumeCachedOlderPage(
    trigger: String,
    requestID: Int,
    source: String = "cache"
  ) -> Int {
    let localItems = fetchCachedItems(
      through: olderCursor?.date ?? oldestVisible,
      limit: olderPrefetchPageSize
    )
    guard !localItems.isEmpty else { return 0 }

    let oldestBefore = oldestVisible
    let wasEmpty = visibleItems.isEmpty
    prepareOlderBuffer(localItems, source: source)
    let appendedCount = consumePreparedOlderItems(trigger: trigger)
    logOlderPage(
      requestID: requestID,
      trigger: trigger,
      source: source,
      receivedCount: localItems.count,
      uniqueCount: localItems.count,
      alreadyVisibleCount: 0,
      appendLimit: wasEmpty ? initialPageSize : olderPresentationBatchSize,
      appendedCount: appendedCount,
      oldestBefore: oldestBefore,
      oldestAfter: oldestVisible
    )
    return appendedCount
  }

  // MARK: Crew gap fill

  static func addedCrewAuthors(from old: FeedScope, to new: FeedScope) -> Set<String> {
    guard case .crew(let before) = old, case .crew(let after) = new else { return [] }
    return after.subtracting(before)
  }

  /// Merges posts by new Crew members into the kept window. Posts older than
  /// the window's floor belong to older pagination. When the fill stopped
  /// before the floor, rows older than the covered range are dropped so the
  /// older cursor restarts where coverage ends instead of skipping the gap.
  static func mergeCrewGap(
    visible: [FeedItem], fetched: [FeedItem], floor: Date, coveredThrough: Date?
  ) -> [FeedItem] {
    let lowest = coveredThrough.map { max($0, floor) } ?? floor
    let inside = fetched.filter { $0.createdAt >= lowest }
    let kept = coveredThrough == nil ? visible : visible.filter { $0.createdAt >= lowest }
    return uniqued(kept + inside).sorted(by: sortNewestFirst)
  }

  private func cancelCrewGapFill() {
    crewGapTask?.cancel()
    crewGapTask = nil
    crewGap = nil
  }

  private func startCrewGapFill(authors: Set<String>, floor: Date) {
    crewGap = (authors, floor)
    let gapScope = FeedScope.crew(pubkeys: authors)
    let generation = feedGeneration
    if let modelContainer {
      let stored = Self.cachedItems(
        in: modelContainer, scope: gapScope,
        through: Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew),
        limit: relayFetchPageSize * Self.maximumCrewGapPages,
        fetchLimit: Self.fetchLimit(forPageSize: relayFetchPageSize * Self.maximumCrewGapPages, scope: gapScope),
        store: store
      )
      applyCrewGap(stored, floor: floor, coveredThrough: nil)
    }
    guard let nostrData, nostrData.isNetworkEnabled else {
      crewGap = nil
      return
    }
    let pageSize = relayFetchPageSize
    let allowsExternalRelayReads = allowsExternalRelayReads
    crewGapTask = Task { [weak self] in
      var fetched: [FeedItem] = []
      var cursor: FeedCursor?
      var complete = false
      pages: for _ in 0..<Self.maximumCrewGapPages {
        let page = cursor == nil
          ? await nostrData.fetchLatestFeedPage(
            scope: gapScope, limit: pageSize, allowsExternalRelayReads: allowsExternalRelayReads
          )
          : await nostrData.fetchOlderFeedPage(
            scope: gapScope, cursor: cursor, limit: pageSize,
            allowsExternalRelayReads: allowsExternalRelayReads
          )
        guard !Task.isCancelled else { return }
        fetched += page.items
        switch Self.crewGapStep(after: page, floor: floor) {
        case .complete:
          complete = true
          break pages
        case .stopped:
          break pages
        case .next(let next):
          cursor = next
        }
      }
      guard let self, generation == self.feedGeneration else { return }
      self.crewGapTask = nil
      guard complete || !fetched.isEmpty else {
        // Nothing came back, so no range is covered and no row may be dropped.
        // The gap stays recorded; the next Crew update fills it again.
        self.logDebug("crew gap fill returned nothing; kept for the next update")
        return
      }
      self.crewGap = nil
      self.applyCrewGap(
        fetched,
        floor: floor,
        coveredThrough: complete ? nil : fetched.map(\.createdAt).min()
      )
    }
  }

  enum CrewGapStep: Equatable {
    /// The page reached the window's floor, or the relays have nothing older.
    case complete
    /// The fill cannot tell what lies below this page: it came back empty
    /// without reaching the end, or without a cursor to continue from.
    case stopped
    case next(FeedCursor)
  }

  /// What one relay page proves about the range a Crew gap fill must cover.
  /// An empty page is not proof of an empty range unless the relays say they
  /// are exhausted: a relay that timed out or the network being off also
  /// return no rows.
  static func crewGapStep(after page: FeedPage<FeedItem>, floor: Date) -> CrewGapStep {
    if page.exhausted || page.items.contains(where: { $0.createdAt < floor }) {
      return .complete
    }
    guard !page.items.isEmpty, let cursor = page.cursor else { return .stopped }
    return .next(cursor)
  }

  private func applyCrewGap(_ items: [FeedItem], floor: Date, coveredThrough: Date?) {
    let eligible = items.filter { scope.accepts($0) && scope.textNoteFeedScope.matches($0) }
    let merged = Self.mergeCrewGap(
      visible: visibleItems, fetched: eligible, floor: floor, coveredThrough: coveredThrough
    )
    guard merged.map(\.id) != visibleItems.map(\.id) else { return }
    visibleItems = merged
    visibleIds = Set(merged.map(\.id))
    if coveredThrough != nil {
      clearOlderBuffer()
      hasReachedOlderEnd = false
    }
    updateOlderCursor()
    logDebug("crew gap merged rows=\(eligible.count) complete=\(coveredThrough == nil)")
  }

  private func updateOlderCursor() {

    if let oldest = visibleItems.last {
      olderCursor = FeedCursor(until: max(0, oldest.createdAtTimestamp - 1))
    } else {
      olderCursor = nil
    }
  }

  private func clearPendingNewer() {
    pendingNewerIds.removeAll(keepingCapacity: true)
    admissionPendingCount = 0
    pendingNewerCount = 0
  }

  private func receiveHomeLiveSnapshot(_ snapshot: HomeLiveAdmissionSnapshot) {
    let previousState = liveCollectionState
    liveCollectionState = snapshot.state
    admissionPendingCount = min(snapshot.pendingCount, maximumPendingNewerNotes)
    updatePendingNewerCount()

    if case .inactive(needsRebase: true) = snapshot.state,
      previousState != snapshot.state
    {
      applyMemoryPressureReset()
    }
  }

  private func applyMemoryPressureReset() {
    cancelCrewGapFill()
    feedGeneration += 1
    isLoadingOlder = false
    isLoadingNewer = false
    hasReachedOlderEnd = false
    pendingNewerIds.removeAll(keepingCapacity: false)
    clearOlderBuffer()
    admissionPendingCount = 0
    pendingNewerCount = 0

    guard visibleItems.count > memoryWarningVisibleItemLimit else {
      visibleIds = Set(visibleItems.map(\.id))
      updateOlderCursor()
      return
    }

    let retainedItems = Array(visibleItems.prefix(memoryWarningVisibleItemLimit))
    visibleItems = retainedItems
    visibleIds = Set(retainedItems.map(\.id))
    updateOlderCursor()
  }

  private func updatePendingNewerCount() {
    pendingNewerCount = min(
      max(pendingNewerIds.count, admissionPendingCount),
      maximumPendingNewerNotes
    )
  }

  /// The waiting posts the counter shows, read back from the cache with the
  /// same scope rules as every other cached row.
  private func cachedPendingNewerItems() -> [FeedItem] {
    guard let modelContainer, !pendingNewerIds.isEmpty else { return [] }
    return Self.cachedItems(in: modelContainer, scope: scope, ids: pendingNewerIds, store: store)
  }

  static func cachedItems(
    in modelContainer: ModelContainer,
    scope: FeedScope,
    ids: Set<String>,
    store: NostrEventStore = .shared
  ) -> [FeedItem] {
    guard !ids.isEmpty else { return [] }
    // The event store first; SwiftData only for ids the store does not hold.
    let stored = FeedStoreReader.items(ids: ids, store: store)
    let missingIDs = ids.subtracting(stored.map(\.id))
    guard !missingIDs.isEmpty else {
      return stored
        .filter { scope.accepts($0) && scope.textNoteFeedScope.matches($0) }
        .sorted(by: Self.sortNewestFirst)
    }
    let context = ModelContext(modelContainer)
    let notes = (try? context.fetch(
      FetchDescriptor<RTextNote>(predicate: #Predicate { ids.contains($0.eventId) })
    )) ?? []
    let reposts = (try? context.fetch(
      FetchDescriptor<RRepost>(predicate: #Predicate { ids.contains($0.eventId) })
    )) ?? []

    return Self.uniqued(
      stored + notes.map(FeedItem.init(textNote:)) + reposts.compactMap(FeedItem.init(repost:))
    )
      .filter { ids.contains($0.id) }
      .filter { scope.accepts($0) && scope.textNoteFeedScope.matches($0) }
      .sorted(by: Self.sortNewestFirst)
  }

  private func fetchCachedItems(
    through date: Date?,
    limit: Int,
    excludingVisible: Bool = true
  ) -> [FeedItem] {
    guard let modelContainer else { return [] }

    let futureCutoff = Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew)
    let cutoff = date.map { min($0, futureCutoff) } ?? futureCutoff
    return Self.cachedItems(
      in: modelContainer,
      scope: scope,
      through: cutoff,
      limit: limit,
      fetchLimit: fetchLimit(forPageSize: limit),
      excluding: excludingVisible ? visibleIds : [],
      store: store
    )
  }

  /// A cached page: verified rows from the event store, merged by id with
  /// SwiftData rows from the same span of time and judged by the same scope
  /// rules. When the store fills the page, SwiftData is read only between the
  /// page's oldest row and the cutoff, so a row only SwiftData holds is never
  /// skipped; when it cannot, SwiftData also supplies the older history from
  /// before the store existed.
  static func cachedItems(
    in modelContainer: ModelContainer,
    scope: FeedScope,
    through cutoff: Date,
    limit: Int,
    fetchLimit: Int,
    excluding excludedIDs: Set<String> = [],
    store: NostrEventStore = .shared
  ) -> [FeedItem] {
    func page(_ items: [FeedItem]) -> [FeedItem] {
      // Merged by id before sorting, so the store's row wins over the
      // SwiftData copy of the same event.
      Self.uniqued(items).sorted(by: Self.sortNewestFirst)
        .filter { scope.accepts($0) }
        .filter { !excludedIDs.contains($0.id) }
        .filter { scope.textNoteFeedScope.matches($0) }
        .prefix(limit)
        .map { $0 }
    }

    let stored = FeedStoreReader.items(
      scope: scope,
      through: cutoff,
      limit: scope.includesReplies ? limit + excludedIDs.count : fetchLimit,
      store: store
    )
    let storedPage = page(stored)
    let floor: Date = storedPage.count >= limit
      ? storedPage.last.map { Date(timeIntervalSince1970: TimeInterval($0.createdAtTimestamp)) }
        ?? .distantPast
      : .distantPast

    let context = ModelContext(modelContainer)
    let notes: [RTextNote]
    let reposts: [RRepost]

    if case .profile(let publicKey) = scope {
      let targetPublicKey = publicKey
      var noteDescriptor = FetchDescriptor<RTextNote>(
        predicate: #Predicate {
          $0.createdAt <= cutoff && $0.createdAt >= floor && $0.publicKey == targetPublicKey
        },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      noteDescriptor.fetchLimit = limit

      var repostDescriptor = FetchDescriptor<RRepost>(
        predicate: #Predicate {
          $0.createdAt <= cutoff && $0.createdAt >= floor && $0.publicKey == targetPublicKey
        },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      repostDescriptor.fetchLimit = limit

      notes = (try? context.fetch(noteDescriptor)) ?? []
      reposts = (try? context.fetch(repostDescriptor)) ?? []
    } else {
      var noteDescriptor = FetchDescriptor<RTextNote>(
        predicate: #Predicate { $0.createdAt <= cutoff && $0.createdAt >= floor },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      noteDescriptor.fetchLimit = fetchLimit

      var repostDescriptor = FetchDescriptor<RRepost>(
        predicate: #Predicate { $0.createdAt <= cutoff && $0.createdAt >= floor },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      repostDescriptor.fetchLimit = fetchLimit

      notes = (try? context.fetch(noteDescriptor)) ?? []
      reposts = (try? context.fetch(repostDescriptor)) ?? []
    }

    return page(
      stored + notes.map(FeedItem.init(textNote:)) + reposts.compactMap(FeedItem.init(repost:))
    )
  }

  static func initialPagePresentation(
    cachedItems: [FeedItem],
    relayItems: [FeedItem],
    visibleLimit: Int,
    bufferLimit: Int,
    includeReplies: Bool = false
  ) -> (visibleItems: [FeedItem], bufferedItems: [FeedItem]) {
    let isEligible: (FeedItem) -> Bool = {
      TextNoteFeedPolicy.accepts(content: $0.content)
        && (includeReplies || $0.repost != nil || !$0.isReply)
    }
    let orderedRelayItems = Self.uniqued(relayItems.filter(isEligible))
      .sorted(by: Self.sortNewestFirst)
    let cachedItems = cachedItems.filter(isEligible)
    let eligibleCachedItems: [FeedItem]
    if let relayFrontier = orderedRelayItems.last {
      eligibleCachedItems = cachedItems.filter {
        $0.createdAtTimestamp >= relayFrontier.createdAtTimestamp
      }
    } else {
      eligibleCachedItems = cachedItems
    }

    let orderedItems = Self.uniqued(eligibleCachedItems + orderedRelayItems)
      .sorted(by: Self.sortNewestFirst)
    let visibleItems = Array(orderedItems.prefix(visibleLimit))
    let bufferedItems = Array(orderedItems.dropFirst(visibleItems.count).prefix(bufferLimit))
    return (visibleItems, bufferedItems)
  }

  private var prefersRelayPagination: Bool {
    if case .profile = scope {
      return true
    }

    return false
  }

  private func fetchLimit(forPageSize limit: Int) -> Int {
    Self.fetchLimit(forPageSize: limit, scope: scope)
  }

  private static func fetchLimit(forPageSize limit: Int, scope: FeedScope) -> Int {
    scope == .global ? limit * 8 : max(limit * 24, 240)
  }

  private static func sortNewestFirst(_ lhs: FeedItem, _ rhs: FeedItem) -> Bool {
    if lhs.createdAtTimestamp == rhs.createdAtTimestamp {
      return lhs.id < rhs.id
    }

    return lhs.createdAtTimestamp > rhs.createdAtTimestamp
  }

  private static func belongsAfterVisibleTail(_ candidate: FeedItem, _ tail: FeedItem) -> Bool {
    candidate.createdAtTimestamp < tail.createdAtTimestamp
      || (
        candidate.createdAtTimestamp == tail.createdAtTimestamp
          && candidate.id > tail.id
      )
  }

  private static func uniqued(_ items: [FeedItem]) -> [FeedItem] {
    var seen = Set<String>()
    return items.filter { seen.insert($0.id).inserted }
  }

  private func logDebug(_ message: String) {
    guard debugLoggingEnabled else { return }
    print("HomeFeedController: \(message)")
  }

  private func logOlderPage(
    requestID: Int,
    trigger: String,
    source: String,
    receivedCount: Int,
    uniqueCount: Int,
    alreadyVisibleCount: Int,
    appendLimit: Int,
    appendedCount: Int,
    oldestBefore: Date?,
    oldestAfter: Date?
  ) {
    logDebug(
      "older page#\(requestID) trigger=\(trigger) source=\(source) scope=\(scope.debugDescription) received=\(receivedCount) unique=\(uniqueCount) alreadyVisible=\(alreadyVisibleCount) appendLimit=\(appendLimit) appended=\(appendedCount) oldestBefore=\(Self.debugDate(oldestBefore)) oldestAfter=\(Self.debugDate(oldestAfter))"
    )
  }

  private static func debugDate(_ date: Date?) -> String {
    guard let date else { return "nil" }
    return "\(Int64(date.timeIntervalSince1970))"
  }

  private static func shortID(_ id: String?) -> String {
    guard let id else { return "nil" }
    return String(id.prefix(8))
  }

  deinit {
    let nostrData = nostrData
    if let storeObserverID {
      ingester.removeObserver(storeObserverID)
    }
    let resolvedRepostObserverID = resolvedRepostObserverID
    let homeLiveObserverID = homeLiveObserverID
    Task { @MainActor in
      if let resolvedRepostObserverID {
        nostrData?.removeResolvedRepostObserver(resolvedRepostObserverID)
      }
      if let homeLiveObserverID {
        nostrData?.removeHomeLiveCollectionObserver(homeLiveObserverID)
      }
    }
  }
}
