// a

import Combine
import Foundation
import NostrKit

enum FeedOlderPageState: Equatable {
  case available
  case loading
  case continueManually
  case retry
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

struct HomeFeedRefreshJob: Job {
  enum Step: String {
    case readingCache = "feed.reading-cache"
    case readingSources = "feed.reading-sources"
    case savingPosts = "feed.saving-posts"
    case updatingFeed = "feed.updating"
  }

  let key: JobKey
  let refresh: @MainActor (JobContext) async -> HomeLatestRefreshOutcome

  func run(_ context: JobContext) async -> HomeLatestRefreshOutcome {
    await refresh(context)
  }
}

struct HomeFeedBootstrapJob: Job {
  typealias Step = HomeFeedRefreshJob.Step

  let key: JobKey
  let bootstrap: @MainActor (JobContext) async -> Int

  func run(_ context: JobContext) async -> Int {
    await bootstrap(context)
  }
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

private struct HomeFeedRefreshPresentation {
  let generation: Int
  let originalNewestTimestamp: Int64?
  let onReady: @MainActor (Bool) -> Void
  var displayedIDs = Set<String>()
  var didFinishForeground = false
  var activity: JobState?
}

private struct HomeFeedBootstrapPresentation {
  let generation: Int
  var activity: JobState?
}

private struct HomeNextPostPresentation {
  let minimumTimestamp: Int64
  let isVisible: (FeedItem) -> Bool
  var didPresent = false
  var progress: FeedPageProgress?
}

private struct HomeFeedScopedPresentation {
  let identity: HomeFeedListIdentity
  let leftAt: ContinuousClock.Instant
  let visibleItems: [FeedItem]
  let pendingNewerItems: [FeedItem]
  let olderCursor: FeedCursor?
  let olderBuffer: [FeedItem]
  let olderBufferSource: String
  let olderPageWhenIdle: FeedOlderPageState
  let hasReachedOlderEnd: Bool
  let scrollOffsetPoints: Int
  let readingPosition: FeedReadingPosition?

  func recentPosition(for identity: HomeFeedListIdentity, now: ContinuousClock.Instant) -> FeedReadingPosition? {
    guard self.identity == identity,
      now < leftAt.advanced(by: HomeFeedController.readingPositionLifetime)
    else { return nil }
    return readingPosition
  }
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
  typealias OlderPageLoader = @MainActor (
    NostrData, FeedScope, FeedCursor?, Int, Bool, @escaping @MainActor @Sendable (FeedPageProgress) -> Void
  ) async -> FeedPage<FeedItem>
  typealias StreamingOlderPageLoader = @MainActor (
    NostrData,
    FeedScope,
    FeedCursor?,
    Int,
    Bool,
    @escaping @MainActor @Sendable (FeedPageProgress) -> Void,
    @escaping @MainActor @Sendable ([FeedItem]) -> Void,
    @escaping @MainActor @Sendable () -> Void
  ) async -> FeedPage<FeedItem>
  typealias LatestPageLoader = @MainActor (
    NostrData, FeedScope, Int, Bool,
    @escaping @MainActor @Sendable (FeedPageProgress) -> Void,
    @escaping @MainActor @Sendable () -> Void
  ) async -> FeedPage<FeedItem>

  /// Set once by `configure`; nothing reads the store or the relays before.
  private var isConfigured = false
  private(set) weak var nostrData: NostrData?

  @Published private(set) var visibleItems: [FeedItem] = []
  @Published private(set) var pendingNewerItems: [FeedItem] = []
  @Published private(set) var nextPostInsertionID: String?
  @Published private(set) var isLoadingOlder = false
  @Published private(set) var isBootstrappingLatest = false
  @Published private(set) var isLoadingNewer = false
  @Published private var latestRefreshPresentation: HomeFeedRefreshPresentation?
  @Published private var latestBootstrapPresentation: HomeFeedBootstrapPresentation?
  @Published private var nextPostPresentation: HomeNextPostPresentation?
  @Published private(set) var loadingProgress: FeedPageProgress?
  @Published private(set) var hasReachedOlderEnd = false
  @Published private(set) var didFailInitialLoad = false
  @Published private var olderPageWhenIdle: FeedOlderPageState = .available
  @Published private(set) var liveCollectionState: HomeLiveCollectionState =
    .inactive(needsRebase: false)

  private var visibleIds = Set<String>() {
    didSet { removeVisiblePostsFromQueue() }
  }
  private var olderCursor: FeedCursor?
  private var olderBuffer: [FeedItem] = []
  private var olderBufferSource = "none"
  private var olderLoadPresentation: HomeOlderLoadPresentation?
  private var activeOlderNetworkRequest: (requestID: Int, task: Task<Void, Never>)?
  private var displayedItemFilter: (FeedItem) -> Bool = { _ in true }
  private var storeObserverID: UUID?
  private var resolvedRepostObserverID: UUID?
  private var homeLiveObserverID: UUID?
  private var observedHomeLiveEventIDs = Set<String>()
  /// Where feed rows are read and where new ones are announced.
  private let store: NostrEventStore
  private let ingester: RelayEventIngester
  /// Only Home counts, consumes and resets the shared live queue. Profiles and
  /// the hashtag feed queue every new stored post their scope shows, so an
  /// open one never takes a post away from Home's counter.
  private let ownsHomeLiveCollection: Bool
  /// Names this feed's own live hashtag subscription on the relays.
  private let liveHashtagFeedID = UUID().uuidString
  private let customOlderPageLoader: OlderPageLoader?
  private let streamingOlderPageLoader: StreamingOlderPageLoader
  private let loadLatestPage: LatestPageLoader
  private let latestBootstrapJobs = JobRunner()
  private let latestRefreshJobs = JobRunner()
  /// The committed scope whose rows `visibleItems` holds.
  private(set) var scope: FeedScope = .global
  /// Whether this feed may read relays outside the selected account's
  /// configured set: a profile's NIP-65 write relays for its pages, and the
  /// write relays of authors whose profiles are missing. The owner decides it
  /// from External Relay Reads and passes it to `configure`, so the first
  /// request already uses it; Crew's own routing is exempt and ignores it.
  private(set) var allowsExternalRelayReads = false
  private(set) var listIdentity = HomeFeedListIdentity(scope: .global, owner: nil)
  nonisolated static let readingPositionLifetime: Duration = .seconds(5 * 60)
  private(set) var readingPosition: FeedReadingPosition?
  private var feedGeneration = 0
  private var olderLoadSequence = 0
  private var latestScrollOffsetPoints = 0
  private var isViewportActive = true
  private var scopedPresentations = HomeFeedPresentationCache<HomeFeedScopedPresentation>(capacity: 4)
  private var bootstrapQueue = HomeFeedBootstrapQueue()
  private var latestBootstrapTask: Task<Void, Never>?
  private var latestBootstrapGeneration: Int?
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

  private struct HomeOlderLoadPresentation {
    let requestID: Int
    let generation: Int
    let requestedScope: FeedScope
    let anchorTail: FeedItem?
    var streamedStartIndex: Int
    var hasPresentedFirst = false
    var hasSettledPresentation = false
    var remainderBuffer: [FeedItem] = []
  }

  init(
    ownsHomeLiveCollection: Bool = true,
    store: NostrEventStore = .shared,
    ingester: RelayEventIngester = .shared,
    loadOlderPage: OlderPageLoader? = nil,
    streamingOlderPageLoader: @escaping StreamingOlderPageLoader = {
      data, scope, cursor, limit, allowsExternal, progress, onItems, onSettled in
      await data.fetchOlderFeedPage(
        scope: scope, cursor: cursor, limit: limit, allowsExternalRelayReads: allowsExternal,
        onProgress: progress, onItems: onItems, onPresentationSettled: onSettled
      )
    },
    loadLatestPage: @escaping LatestPageLoader = { data, scope, limit, allowsExternal, progress, ready in
      await data.fetchLatestFeedPage(
        scope: scope, limit: limit, allowsExternalRelayReads: allowsExternal,
        onProgress: progress, onConfiguredSourcesSettled: ready
      )
    }
  ) {
    self.ownsHomeLiveCollection = ownsHomeLiveCollection
    self.store = store
    self.ingester = ingester
    self.customOlderPageLoader = loadOlderPage
    self.streamingOlderPageLoader = streamingOlderPageLoader
    self.loadLatestPage = loadLatestPage
  }

  var isLoadingInitialFeed: Bool {
    isLoadingOlder || isBootstrappingLatest
  }

  var isOlderNetworkRequestInFlight: Bool {
    activeOlderNetworkRequest != nil
  }

  func setDisplayedItemFilter(_ filter: @escaping (FeedItem) -> Bool) {
    displayedItemFilter = filter
  }

  var oldestVisible: Date? {
    visibleItems.last?.createdAt
  }

  var newestVisible: Date? {
    visibleItems.first?.createdAt
  }

  var isLoadingNextPost: Bool {
    nextPostPresentation?.didPresent == false
  }

  var nextPostProgress: FeedPageProgress? {
    nextPostPresentation?.progress
  }

  var latestRefreshActivity: JobState? {
    latestRefreshPresentation?.activity
  }

  var latestBootstrapActivity: JobState? {
    latestBootstrapPresentation?.activity
  }

  var canPresentPendingNewerItems: Bool {
    !isLoadingNewer || nextPostPresentation?.didPresent == true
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

  func recentReadingPosition(
    for scope: FeedScope, owner: String?, now: ContinuousClock.Instant
  ) -> FeedReadingPosition? {
    scopedPresentations.existingValue(for: scope)?.recentPosition(
      for: HomeFeedListIdentity(scope: scope, owner: owner), now: now
    )
  }

  func savedSectionFooter(for scope: FeedScope) -> FeedOlderPageState {
    guard let presentation = scopedPresentations.existingValue(for: scope) else { return .available }
    return presentation.hasReachedOlderEnd && presentation.olderBuffer.isEmpty
      ? .reachedEnd : presentation.olderPageWhenIdle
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
      return isLoadingOlder ? .loading : olderPageWhenIdle
    }
    return hasReachedOlderEnd ? .reachedEnd : .hidden
  }

  /// Resolves the footer pagination state for views displaying `visibleItems`
  /// or a filtered projection of them (such as Profile tabs). While the initial
  /// bootstrap job is active and no matching rows are visible yet, `.loading`
  /// is reported rather than an idle empty prompt.
  func footerPageState(isEmpty: Bool) -> FeedOlderPageState {
    if isEmpty, latestBootstrapActivity?.isRunning == true || isBootstrappingLatest {
      return .loading
    }
    return olderPageState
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
    nostrData: NostrData,
    allowsExternalRelayReads: Bool
  ) {
    self.allowsExternalRelayReads = allowsExternalRelayReads
    guard !isConfigured else { return }

    isConfigured = true
    self.nostrData = nostrData
    storeObserverID = ingester.observeStoredEvents { [weak self] events in
      self?.receiveStoredEvents(events)
    }
    resolvedRepostObserverID = nostrData.observeResolvedReposts { [weak self] repostEventID, original in
      self?.completeRepost(repostEventID, with: original)
    }
    if ownsHomeLiveCollection {
      homeLiveObserverID = nostrData.observeHomeLiveCollection { [weak self] snapshot in
        Task { @MainActor in
          self?.receiveHomeLiveSnapshot(snapshot)
        }
      }
      _ = nostrData.activateHomeLiveCollection()
    }
    updateLiveHashtagSubscription()
  }

  /// While a hashtag feed is on screen its tag has its own live subscription,
  /// so its counter does not depend on what Home's section selects.
  private func updateLiveHashtagSubscription() {
    guard !ownsHomeLiveCollection, let nostrData else { return }
    if isViewportActive, case .verse(_, let hashtags) = scope, !hashtags.isEmpty {
      nostrData.openLiveHashtagFeed(id: liveHashtagFeedID, hashtags: hashtags.sorted())
    } else {
      nostrData.closeLiveHashtagFeed(id: liveHashtagFeedID)
    }
  }

  private func consumeHomeLiveBacklog(_ eventIDs: Set<String>) {
    guard ownsHomeLiveCollection else { return }
    nostrData?.consumeHomeLiveBacklog(eventIDs)
  }

  private func resetHomeLiveCollection() {
    guard ownsHomeLiveCollection else { return }
    nostrData?.resetHomeLiveCollection(collecting: true)
  }

  /// A later change (the setting, the account, an approval) takes effect from
  /// the next request; the owner reloads when it widens.
  func setAllowsExternalRelayReads(_ value: Bool) {
    allowsExternalRelayReads = value
  }

  @discardableResult
  func setScope(
    _ scope: FeedScope, owner: String? = nil, bootstrapImmediately: Bool = true,
    now: ContinuousClock.Instant = ContinuousClock().now
  ) -> Bool {
    let identity = HomeFeedListIdentity(scope: scope, owner: owner)
    guard self.scope != scope || listIdentity != identity else { return false }

    let updatingCrew = identity == listIdentity && !visibleItems.isEmpty
    let previousScope = self.scope
    let previousGap = crewGap
    cancelCrewGapFill()
    if !updatingCrew { saveCurrentPresentation(now: now) }
    listIdentity = identity
    feedGeneration += 1
    nextPostInsertionID = nil
    self.scope = scope
    cancelActiveOlderNetworkRequest()
    isLoadingOlder = false
    isBootstrappingLatest = false
    isLoadingNewer = false
    latestRefreshPresentation = nil
    latestBootstrapGeneration = nil
    latestBootstrapPresentation = nil
    nextPostPresentation = nil
    loadingProgress = nil
    didFailInitialLoad = false
    // Switching a profile between all its posts and its reposts leaves Home's
    // live posts alone.
    if case .profile = previousScope, case .profile = scope {} else {
      resetHomeLiveCollection()
    }
    updateLiveHashtagSubscription()

    if updatingCrew {
      // Preserve the full reading window, even beyond the first cached page.
      // Old buffers and pending counts belong to the previous relay query.
      let filter = scope.textNoteFeedScope
      visibleItems = visibleItems.filter { filter.matches($0) }
      visibleIds = Set(visibleItems.map(\.id))
      clearOlderBuffer()
      clearPendingNewer()
      hasReachedOlderEnd = false
      olderPageWhenIdle = .available
      updateOlderCursor()
      // Posts by new members inside the kept window are older than their first
      // saved page. Fill that range before it can be skipped by the cursor.
      if case .crew(let authors) = scope, let oldest = visibleItems.last?.createdAt {
        let added = Self.addedCrewAuthors(from: previousScope, to: scope)
          .union(previousGap?.authors ?? []).intersection(authors)
        let floor = min(oldest, previousGap?.floor ?? oldest)
        if !added.isEmpty { startCrewGapFill(authors: added, floor: floor) }
      }
    } else {
      if let presentation = scopedPresentations.value(for: scope) {
        restore(presentation, now: now)
      } else {
        clearCurrentPresentation()
      }
      // An earlier empty presentation can coexist with a prepared page. Keep
      // the same rows the incoming collection was already showing.
      if needsInitialContent, let page = sectionPreviews.page(for: scope) {
        _ = appendInitialVisibleItems(page)
      }
    }

    if bootstrapImmediately {
      bootstrap()
    }
    return true
  }

  @discardableResult
  func restoreCachedPage() async -> Int {
    guard visibleItems.isEmpty, isViewportActive else { return visibleItems.count }

    let generation = feedGeneration
    let initialItems = await readCachedItems(for: scope, limit: initialPageSize)
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else {
      return visibleItems.count
    }
    appendInitialVisibleItems(initialItems)
    if !initialItems.isEmpty {
      hasReachedOlderEnd = false
      didFailInitialLoad = false
    }
    return visibleItems.count
  }

  func bootstrap() {
    guard visibleItems.isEmpty, !isLoadingOlder else { return }

    hasReachedOlderEnd = false
    olderPageWhenIdle = .available
    loadOlder(trigger: "bootstrap")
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
    let generation = feedGeneration
    if let presentation = scopedPresentations.existingValue(for: target),
      !presentation.visibleItems.isEmpty
    {
      sectionPreviews.markPrepared(target)
      return
    }

    let savedItems = await readCachedItems(for: target, limit: initialPageSize, priority: .utility)
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled,
      sectionPreviews.targets.contains(target)
    else { return }
    storeSectionPreview(cachedItems: savedItems, relayItems: [], for: target)
    guard HomeFeedSectionPreviews<FeedItem>.needsRelayPage(
      savedRows: sectionPreviews.page(for: target)?.count ?? 0
    ),
      let nostrData
    else {
      sectionPreviews.markPrepared(target)
      return
    }

    // The page is saved like any relay page; the preview merges it exactly as
    // the section's own first page does.
    let page = await nostrData.fetchLatestFeedPage(
      scope: target,
      limit: relayFetchPageSize,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled,
      sectionPreviews.targets.contains(target)
    else { return }
    sectionPreviews.markPrepared(target)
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

  @discardableResult
  func bootstrapLatestPage() async -> Int {
    guard isViewportActive else { return 0 }
    guard !isBootstrappingLatest else { return 0 }
    guard visibleItems.count <= initialPageSize else { return visibleItems.count }
    guard let nostrData else {
      bootstrap()
      return visibleItems.count
    }

    isBootstrappingLatest = true
    loadingProgress = nil
    hasReachedOlderEnd = false
    olderPageWhenIdle = .available
    didFailInitialLoad = false
    let generation = feedGeneration
    let requestedScope = scope
    latestBootstrapGeneration = generation
    latestBootstrapPresentation = HomeFeedBootstrapPresentation(generation: generation)
    defer {
      if latestBootstrapGeneration == generation {
        latestBootstrapGeneration = nil
        latestBootstrapPresentation = nil
        isBootstrappingLatest = false
      }
    }

    let job = HomeFeedBootstrapJob(key: JobKey("home-feed-bootstrap:\(generation)")) { context in
      await self.performLatestBootstrap(
        nostrData: nostrData,
        generation: generation,
        requestedScope: requestedScope,
        context: context
      )
    }
    return await latestBootstrapJobs.run(job) { state in
      if latestBootstrapPresentation?.generation == generation {
        latestBootstrapPresentation?.activity = state
      }
    }
  }

  private func performLatestBootstrap(
    nostrData: NostrData,
    generation: Int,
    requestedScope: FeedScope,
    context: JobContext
  ) async -> Int {
    var jobOutcome: JobOutcome = .cancelled
    defer { context.report(.finished(Task.isCancelled ? .cancelled : jobOutcome)) }

    context.report(.stepStarted(HomeFeedBootstrapJob.Step.readingCache.rawValue))
    await restoreCachedPage()
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else { return 0 }

    let readingSources = HomeFeedBootstrapJob.Step.readingSources.rawValue
    context.report(.stepStarted(readingSources))
    let page = await loadLatestPage(
      nostrData, requestedScope, relayFetchPageSize, allowsExternalRelayReads,
      { [weak self] progress in
        guard let self, generation == self.feedGeneration, requestedScope == self.scope else {
          return
        }
        self.loadingProgress = progress
        if context.state.step == readingSources, progress.completedSources >= context.state.done {
          context.report(.progress(done: progress.completedSources, total: progress.totalSources))
        }
      },
      {}
    )

    guard generation == feedGeneration, requestedScope == scope else { return 0 }
    guard isViewportActive, !Task.isCancelled else {
      loadingProgress = nil
      return 0
    }

    context.report(.stepStarted(HomeFeedBootstrapJob.Step.updatingFeed.rawValue))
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
    isBootstrappingLatest = false
    loadingProgress = nil

    if visibleItems.isEmpty {
      if let cursor = page.cursor {
        olderCursor = cursor
        jobOutcome = page.hasUnansweredSources ? .incomplete : .complete
        loadOlder(trigger: "bootstrap-filtered-page")
      } else if page.exhausted || page.hasCompletedEmptyHistory {
        hasReachedOlderEnd = true
        jobOutcome = page.hasUnansweredSources ? .incomplete : .complete
      } else {
        didFailInitialLoad = true
        jobOutcome = .failed
      }
    } else {
      jobOutcome = page.hasUnansweredSources ? .incomplete : .complete
    }

    logDebug(
      "latest bootstrap scope=\(scope.debugDescription) relay=\(page.items.count) rendered=\(visibleItems.count) buffer=\(olderBuffer.count)"
    )
    return visibleItems.count
  }

  func reset(bootstrapImmediately: Bool = true) {
    cancelCrewGapFill()
    cancelActiveOlderNetworkRequest()
    scopedPresentations.removeAll()
    bootstrapQueue.clearPending()
    feedGeneration += 1
    latestRefreshPresentation = nil
    latestBootstrapGeneration = nil
    latestBootstrapPresentation = nil
    nextPostPresentation = nil
    clearCurrentPresentation()
    isLoadingOlder = false
    isBootstrappingLatest = false
    isLoadingNewer = false
    loadingProgress = nil
    didFailInitialLoad = false
    resetHomeLiveCollection()
    if bootstrapImmediately {
      bootstrap()
    }
  }

  func resetForIdentityChange() {
    // Home applies the new account's scope immediately after this reset.
    sectionPreviews = HomeFeedSectionPreviews()
    reset(bootstrapImmediately: false)
  }

  private func saveCurrentPresentation(now: ContinuousClock.Instant = ContinuousClock().now) {
    scopedPresentations.store(HomeFeedScopedPresentation(
      identity: listIdentity,
      leftAt: now,
      visibleItems: visibleItems,
      pendingNewerItems: pendingNewerItems,
      olderCursor: olderCursor,
      olderBuffer: olderBuffer,
      olderBufferSource: olderBufferSource,
      olderPageWhenIdle: olderPageWhenIdle,
      hasReachedOlderEnd: hasReachedOlderEnd,
      scrollOffsetPoints: latestScrollOffsetPoints,
      readingPosition: readingPosition
    ), for: scope)
  }

  private func restore(_ presentation: HomeFeedScopedPresentation, now: ContinuousClock.Instant) {
    visibleItems = presentation.visibleItems
    pendingNewerItems = presentation.pendingNewerItems
    visibleIds = Set(presentation.visibleItems.map(\.id))
    olderCursor = presentation.olderCursor
    olderBuffer = presentation.olderBuffer
    olderBufferSource = presentation.olderBufferSource
    olderPageWhenIdle = presentation.olderPageWhenIdle
    hasReachedOlderEnd = presentation.hasReachedOlderEnd
    let position = presentation.recentPosition(for: listIdentity, now: now)
    readingPosition = position
    latestScrollOffsetPoints = position == nil ? 0 : presentation.scrollOffsetPoints
  }

  private func clearCurrentPresentation() {
    visibleItems.removeAll(keepingCapacity: false)
    visibleIds.removeAll(keepingCapacity: false)
    nextPostInsertionID = nil
    clearPendingNewer()
    olderCursor = nil
    clearOlderBuffer()
    hasReachedOlderEnd = false
    olderPageWhenIdle = .available
    didFailInitialLoad = false
    latestScrollOffsetPoints = 0
    readingPosition = nil
  }

  func recordReadingPosition(_ position: FeedReadingPosition?, for identity: HomeFeedListIdentity) {
    guard identity == listIdentity else { return }
    readingPosition = position
  }

  func recordScrollOffset(points: Int) {
    latestScrollOffsetPoints = points
  }

  func setViewportActive(_ isActive: Bool) {
    guard isViewportActive != isActive else { return }

    isViewportActive = isActive
    updateLiveHashtagSubscription()
    if isActive {
      startSectionPreviewWork()
    }
    if !isActive {
      feedGeneration += 1
      if isLoadingNewer {
        if latestRefreshPresentation != nil { nostrData?.failHomeLatestRefresh() }
        latestRefreshPresentation = nil
        nextPostPresentation = nil
        isLoadingNewer = false
      }
      cancelActiveOlderNetworkRequest()
      isLoadingOlder = false
      isBootstrappingLatest = false
      latestBootstrapGeneration = nil
      latestBootstrapPresentation = nil
      loadingProgress = nil
    }
    logDebug(
      "viewport active=\(isActive) rendered=\(visibleItems.count) buffer=\(olderBuffer.count) pending=\(pendingNewerItems.count)"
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
  /// a lookup) is already where the next page reads it. Outside Home every new
  /// stored post newer than the top counts, however it arrived. An empty feed can
  /// present the eligible rows from the incoming batch immediately.
  func receiveStoredEvents(_ events: [Event]) {
    let now = Date()
    let feedEvents = events.filter {
      let kind = $0.kind.integerValue
      return TextNoteFeedPolicy.rawEventKinds.contains(kind)
        && TextNoteFeedPolicy.accepts(
          createdAt: Date(timeIntervalSince1970: TimeInterval($0.createdAt.timestamp)),
          now: now
        )
    }
    guard !feedEvents.isEmpty else { return }

    if let nextPost = nextPostPresentation, isViewportActive {
      let candidates = feedEvents.filter {
        !visibleIds.contains($0.id) && Int64($0.createdAt.timestamp) >= nextPost.minimumTimestamp
      }
      presentNextPostCandidates(FeedStoreReader.items(from: candidates, store: store))
      return
    }

    if let refresh = latestRefreshPresentation, refresh.generation == feedGeneration,
      isViewportActive
    {
      let candidates = feedEvents.filter {
        !visibleIds.contains($0.id)
          && Int64($0.createdAt.timestamp) >= (refresh.originalNewestTimestamp ?? .min)
      }
      presentRefreshItems(FeedStoreReader.items(from: candidates, store: store))
      return
    }

    if latestBootstrapGeneration == feedGeneration, isViewportActive,
      visibleItems.isEmpty || latestScrollOffsetPoints == 0
    {
      let candidates = FeedStoreReader.items(from: feedEvents, store: store).filter(shows)
      let presentation = Array(
        Self.uniqued(visibleItems + candidates).sorted(by: Self.sortNewestFirst).prefix(initialPageSize)
      )
      if presentation != visibleItems {
        nostrData?.rememberFeedNotes(candidates)
        visibleItems = presentation
        visibleIds = Set(presentation.map(\.id))
      }
      return
    }

    if visibleItems.isEmpty {
      guard isViewportActive else { return }
      let candidates = FeedStoreReader.items(from: feedEvents, store: store).filter(shows)
      appendInitialVisibleItems(candidates)
      return
    }

    if let older = olderLoadPresentation,
      older.generation == feedGeneration,
      older.requestedScope == scope,
      isViewportActive
    {
      let olderThreshold = older.anchorTail?.createdAtTimestamp ?? .max
      let olderCandidates = feedEvents.filter {
        !visibleIds.contains($0.id) && Int64($0.createdAt.timestamp) <= olderThreshold
      }
      if !olderCandidates.isEmpty {
        presentStreamedOlderCandidates(
          FeedStoreReader.items(from: olderCandidates, store: store),
          requestID: older.requestID
        )
      }
    }

    guard let nostrData else { return }
    let newestTimestamp = visibleItems.first?.createdAtTimestamp ?? 0
    let pendingIDs = Set(pendingNewerItems.map(\.id))
    let liveEvents = feedEvents.filter {
      !pendingIDs.contains($0.id)
        && (!ownsHomeLiveCollection || nostrData.isLiveFeedEvent($0.id))
    }
    guard !liveEvents.isEmpty else { return }
    let newerEvents = liveEvents.filter {
      Int64($0.createdAt.timestamp) >= newestTimestamp && !visibleIds.contains($0.id)
    }
    stagePendingNewerItems(FeedStoreReader.items(from: newerEvents, store: store))
    let retainedIDs = Set(pendingNewerItems.map(\.id))
    consumeHomeLiveBacklog(
      pendingIDs.union(liveEvents.map(\.id)).subtracting(retainedIDs)
    )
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
    if let index = pendingNewerItems.firstIndex(where: { $0.id == repostEventID }),
      let completed = pendingNewerItems[index].resolvingRepost(with: original)
    {
      if shows(completed) {
        pendingNewerItems[index] = completed
      } else {
        pendingNewerItems.remove(at: index)
        consumeHomeLiveBacklog([repostEventID])
      }
      changed = true
    }
    if changed {
      saveCurrentPresentation()
    }
  }

  /// The rows this feed's scope shows.
  private func shows(_ item: FeedItem) -> Bool {
    scope.shows(item)
  }

  func stagePendingNewerItems(_ candidates: [FeedItem], notBefore timestamp: Int64? = nil) {
    let newest = timestamp ?? visibleItems.first?.createdAtTimestamp ?? .min
    let eligible = candidates.filter {
      $0.createdAtTimestamp >= newest && !visibleIds.contains($0.id) && shows($0)
    }
    guard !eligible.isEmpty else { return }
    let next = Array(Self.uniqued(pendingNewerItems + eligible)
      .sorted(by: Self.sortNewestFirst)
      .prefix(maximumPendingNewerNotes))
    if next != pendingNewerItems { pendingNewerItems = next }
  }

  /// Inserts the batch behind the counter and leaves relay catch-up to pull to refresh.
  @discardableResult
  func presentPendingNewerItems(_ displayedItems: [FeedItem], animateSinglePost: Bool = false) -> Int {
    let displayedIDs = Set(displayedItems.map(\.id))
    let ready = pendingNewerItems.filter { displayedIDs.contains($0.id) }
    guard !ready.isEmpty else { return 0 }

    if animateSinglePost, ready.count == 1 { nextPostInsertionID = ready.first?.id }
    visibleItems = (ready + visibleItems).sorted(by: Self.sortNewestFirst)
    visibleIds.formUnion(ready.map(\.id))
    nostrData?.rememberFeedNotes(ready)
    return ready.count
  }

  func nextQueuedPost(isVisible: (FeedItem) -> Bool) -> FeedItem? {
    pendingNewerItems.last(where: isVisible)
  }

  func revealNextQueuedPost(isVisible: (FeedItem) -> Bool) -> Bool {
    guard isViewportActive, canPresentPendingNewerItems,
      let next = nextQueuedPost(isVisible: isVisible)
    else { return false }
    return presentPendingNewerItems([next], animateSinglePost: true) == 1
  }

  /// Refill from the device once for the current feed tip when the live queue
  /// is empty. Remote arrivals keep using the active relay subscription or
  /// an explicit latest request already in flight.
  func prepareNextPostFromCache(isVisible: (FeedItem) -> Bool) async {
    guard isViewportActive, !isLoadingNewer, let newest = visibleItems.first,
      nextQueuedPost(isVisible: isVisible) == nil
    else { return }
    let generation = feedGeneration
    let cached = await readCachedItems(
      for: scope, limit: initialPageSize, excluding: visibleIds, priority: .utility
    )
    guard !Task.isCancelled, generation == feedGeneration, isViewportActive, !isLoadingNewer,
      visibleItems.first?.id == newest.id, nextQueuedPost(isVisible: isVisible) == nil
    else { return }
    stagePendingNewerItems(cached, notBefore: newest.createdAtTimestamp)
  }

  /// Present one post from the queue or cache. A relay page can fill the queue
  /// for later pulls, while the first eligible stored batch ends the shimmer.
  func loadNextPost(isVisible: @escaping (FeedItem) -> Bool) async -> HomeLatestRefreshOutcome {
    if revealNextQueuedPost(isVisible: isVisible) { return .updated(newerCount: 1) }
    guard !isLoadingNewer, isViewportActive, let nostrData else { return .unavailable }

    isLoadingNewer = true
    nextPostPresentation = HomeNextPostPresentation(
      minimumTimestamp: visibleItems.first?.createdAtTimestamp ?? .min,
      isVisible: isVisible
    )
    let generation = feedGeneration
    let requestedScope = scope
    defer {
      if generation == feedGeneration {
        nextPostPresentation = nil
        isLoadingNewer = false
      }
    }

    let cached = await readCachedItems(for: requestedScope, limit: initialPageSize, excluding: visibleIds)
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else { return .unavailable }
    presentNextPostCandidates(cached)
    if nextPostPresentation?.didPresent == true { return .updated(newerCount: 1) }

    let page = await loadLatestPage(
      nostrData, requestedScope, latestRelayFetchPageSize, allowsExternalRelayReads,
      { [weak self] progress in
        guard let self, generation == self.feedGeneration, self.isLoadingNextPost else { return }
        self.nextPostPresentation?.progress = progress
      },
      {}
    )
    await ingester.flushNow()
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else { return .unavailable }
    presentNextPostCandidates(page.items)
    if nextPostPresentation?.didPresent == true { return .updated(newerCount: 1) }
    return page.completedCoverage == .none ? .failed : .upToDate
  }

  private func presentNextPostCandidates(_ candidates: [FeedItem]) {
    guard let presentation = nextPostPresentation else { return }
    stagePendingNewerItems(candidates, notBefore: presentation.minimumTimestamp)
    if !presentation.didPresent, let next = nextQueuedPost(isVisible: presentation.isVisible),
      presentPendingNewerItems([next], animateSinglePost: true) == 1
    {
      nextPostPresentation?.didPresent = true
    }
  }

  @discardableResult
  func refreshToLatest(
    onPresentationReady: @escaping @MainActor (Bool) -> Void = { _ in }
  ) async -> HomeLatestRefreshOutcome {
    guard !isLoadingNewer else { return .unavailable }
    guard let nostrData else { return .unavailable }
    guard isViewportActive else { return .unavailable }

    isLoadingNewer = true
    let generation = feedGeneration
    defer {
      if latestRefreshPresentation?.generation == generation {
        latestRefreshPresentation = nil
        isLoadingNewer = false
      }
    }
    let previouslyVisibleIDs = visibleIds
    let previousNewestTimestamp = visibleItems.first?.createdAtTimestamp
    let hadPendingNewer = !pendingNewerItems.isEmpty
    latestRefreshPresentation = HomeFeedRefreshPresentation(
      generation: generation,
      originalNewestTimestamp: previousNewestTimestamp,
      onReady: onPresentationReady
    )
    nostrData.beginHomeLatestRefresh()

    let job = HomeFeedRefreshJob(key: JobKey("home-feed-refresh:\(generation)")) { context in
      await self.performLatestRefresh(
        nostrData: nostrData,
        generation: generation,
        previouslyVisibleIDs: previouslyVisibleIDs,
        hadPendingNewer: hadPendingNewer,
        context: context
      )
    }
    return await latestRefreshJobs.run(job) { state in
      latestRefreshPresentation?.activity = state
    }
  }

  private func performLatestRefresh(
    nostrData: NostrData,
    generation: Int,
    previouslyVisibleIDs: Set<String>,
    hadPendingNewer: Bool,
    context: JobContext
  ) async -> HomeLatestRefreshOutcome {
    var jobOutcome: JobOutcome = .cancelled
    defer { context.report(.finished(Task.isCancelled ? .cancelled : jobOutcome)) }
    guard generation == feedGeneration, isViewportActive else { return .unavailable }
    if Task.isCancelled {
      nostrData.failHomeLatestRefresh()
      return .unavailable
    }

    let requestedScope = scope
    let previousNewestTimestamp = latestRefreshPresentation?.originalNewestTimestamp
    // A pull can show newer verified rows already on the device before it asks a relay.
    context.report(.stepStarted(HomeFeedRefreshJob.Step.readingCache.rawValue))
    let cached = await readCachedItems(for: requestedScope, limit: initialPageSize, excluding: visibleIds)
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else {
      if generation == feedGeneration { nostrData.failHomeLatestRefresh() }
      return .unavailable
    }
    presentRefreshItems(cached)

    let readingSources = HomeFeedRefreshJob.Step.readingSources.rawValue
    context.report(.stepStarted(readingSources))
    let page = await loadLatestPage(
      nostrData, requestedScope, latestRelayFetchPageSize, allowsExternalRelayReads,
      { [weak self] progress in
        guard let self, generation == self.feedGeneration, context.state.step == readingSources,
          progress.completedSources >= context.state.done
        else {
          return
        }
        context.report(.progress(done: progress.completedSources, total: progress.totalSources))
      },
      { [weak self] in
        guard let self, generation == self.feedGeneration, self.isViewportActive else { return }
        self.finishRefreshPresentation(hasNewItems: false)
      }
    )

    // The posts the counter promised are on the device: once the store holds
    // everything the relays delivered, they join the page, so they show even
    // when the relays answer slowly or not at all.
    context.report(.stepStarted(HomeFeedRefreshJob.Step.savingPosts.rawValue))
    await ingester.flushNow()

    guard generation == feedGeneration, requestedScope == scope else {
      return .unavailable
    }
    guard isViewportActive, !Task.isCancelled else {
      nostrData.failHomeLatestRefresh()
      return .unavailable
    }

    context.report(.stepStarted(HomeFeedRefreshJob.Step.updatingFeed.rawValue))
    let streamedIDs = latestRefreshPresentation?.displayedIDs ?? []
    let streamedItems = visibleItems.filter { streamedIDs.contains($0.id) }
    let pageItems = Self.uniqued(page.items + pendingNewerItems + streamedItems)
      .sorted(by: Self.sortNewestFirst)
    guard let committedItems = nostrData.completeHomeLatestRefresh(pageItems: pageItems) else {
      jobOutcome = .failed
      logDebug("latest refresh failed scope=\(scope.debugDescription) pending=\(pendingNewerItems.count)")
      return .failed
    }
    jobOutcome = page.hasUnansweredSources ? .incomplete : .complete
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
        jobOutcome = .failed
        logDebug("latest refresh empty with pending=\(pendingNewerItems.count) scope=\(scope.debugDescription)")
        return .failed
      }
      clearPendingNewer()
      if page.completedCoverage == .none { return .failed }
      if visibleItems.isEmpty, page.hasCompletedEmptyHistory {
        didFailInitialLoad = false
        hasReachedOlderEnd = true
      }
      logDebug("latest refresh completed scope=\(scope.debugDescription) newer=0 received=0")
      return .upToDate
    }
    clearPendingNewer()
    let retainsReadingWindow = page.hasUnansweredSources
      || (latestRefreshPresentation?.didFinishForeground == true && latestScrollOffsetPoints > 0)
    let mergedItems = Self.uniqued(committedItems + visibleItems).sorted(by: Self.sortNewestFirst)
    let latestItems = retainsReadingWindow ? mergedItems : Array(mergedItems.prefix(initialPageSize))
    nostrData.rememberFeedNotes(latestItems)

    visibleItems = latestItems
    visibleIds = Set(latestItems.map(\.id))
    if !retainsReadingWindow {
      feedGeneration += 1
      updateOlderCursor()
      clearOlderBuffer()
      hasReachedOlderEnd = false
      olderPageWhenIdle = .available
      isLoadingOlder = false
    }

    if let newest = latestItems.first?.createdAt {
      nostrData.updateLastSeenDate(to: newest)
    }
    if newerCount == 0, !hadPendingNewer, page.completedCoverage == .none {
      return .unavailable
    }

    logDebug(
      "latest refresh completed scope=\(scope.debugDescription) newer=\(newerCount) received=\(committedItems.count)"
    )
    // After promising new posts, never answer "nothing new": the feed was
    // rebuilt from the latest page either way.
    return newerCount > 0 || hadPendingNewer ? .updated(newerCount: newerCount) : .upToDate
  }

  private func presentRefreshItems(_ items: [FeedItem]) {
    guard var refresh = latestRefreshPresentation, refresh.generation == feedGeneration,
      isViewportActive
    else { return }

    let capacity = latestRelayFetchPageSize - refresh.displayedIDs.count
    guard capacity > 0 else { return }
    let added = Self.uniqued(items)
      .filter {
        !visibleIds.contains($0.id) && shows($0)
          && $0.createdAtTimestamp >= (refresh.originalNewestTimestamp ?? .min)
      }
      .sorted(by: Self.sortNewestFirst)
      .prefix(capacity)
    guard !added.isEmpty else { return }

    let addedIDs = Set(added.map(\.id))
    refresh.displayedIDs.formUnion(addedIDs)
    latestRefreshPresentation = refresh
    visibleItems = (visibleItems + added).sorted(by: Self.sortNewestFirst)
    visibleIds.formUnion(addedIDs)
    consumeHomeLiveBacklog(addedIDs)
    nostrData?.rememberFeedNotes(Array(added))
    finishRefreshPresentation(hasNewItems: true)
  }

  private func finishRefreshPresentation(hasNewItems: Bool) {
    guard let refresh = latestRefreshPresentation, !refresh.didFinishForeground else { return }
    latestRefreshPresentation?.didFinishForeground = true
    refresh.onReady(hasNewItems)
  }

  /// Refreshes the profile (or a single-tag feed like the hashtag screen)
  /// and fills holes in its visible range without moving the older-page
  /// cursor or taking over the Home feed's live admission.
  @discardableResult
  func refreshProfilePosts() async -> Int {
    let allowsRefresh: Bool
    switch scope {
    case .profile, .verse: allowsRefresh = true
    default: allowsRefresh = false
    }
    guard allowsRefresh, !isLoadingNewer, let nostrData, isViewportActive else { return 0 }

    isLoadingNewer = true
    let generation = feedGeneration
    defer {
      if generation == feedGeneration { isLoadingNewer = false }
    }
    let requestedScope = scope
    let cached = await readCachedItems(for: requestedScope, limit: relayFetchPageSize, excluding: visibleIds)
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else { return 0 }
    let page = await loadLatestPage(
      nostrData, requestedScope, relayFetchPageSize, allowsExternalRelayReads, { _ in }, {}
    )
    guard generation == feedGeneration, isViewportActive, !Task.isCancelled else { return 0 }

    // Keep history below the loaded window on its regular paging path.
    let oldestVisible = visibleItems.last?.createdAtTimestamp ?? .min
    let missingItems = Self.uniqued(page.items + cached).filter {
      $0.createdAtTimestamp >= oldestVisible && !visibleIds.contains($0.id) && shows($0)
    }
    if visibleItems.isEmpty {
      if !missingItems.isEmpty {
        didFailInitialLoad = false
        hasReachedOlderEnd = false
      } else if page.hasCompletedEmptyHistory {
        didFailInitialLoad = false
        hasReachedOlderEnd = true
      }
    }
    guard !missingItems.isEmpty else { return 0 }

    visibleItems = (visibleItems + missingItems).sorted(by: Self.sortNewestFirst)
    visibleIds.formUnion(missingItems.map(\.id))
    nostrData.rememberFeedNotes(missingItems)
    return missingItems.count
  }

  private func cancelActiveOlderNetworkRequest() {
    if let activeOlderNetworkRequest, activeOlderNetworkRequest.requestID == olderLoadPresentation?.requestID {
      olderLoadPresentation = nil
    }
    activeOlderNetworkRequest?.task.cancel()
    activeOlderNetworkRequest = nil
  }

  func loadOlder(
    trigger: String = "manual",
    automatically: Bool = false,
    automaticBoundaryAdvanceCount: Int = 0
  ) {
    startOlderLoad(
      trigger: trigger,
      automatically: automatically,
      automaticBoundaryAdvanceCount: automaticBoundaryAdvanceCount,
      continuingActiveLoad: false
    )
  }

  private func startOlderLoad(
    trigger: String,
    automatically: Bool,
    automaticBoundaryAdvanceCount: Int,
    continuingActiveLoad: Bool
  ) {
    logDebug(
      "older demand trigger=\(trigger) offset~\(latestScrollOffsetPoints)pt rendered=\(visibleItems.count) buffer=\(olderBuffer.count) loading=\(isLoadingOlder) exhausted=\(hasReachedOlderEnd) cursor=\(Self.debugDate(olderCursor?.date ?? oldestVisible))"
    )

    guard isViewportActive else {
      isLoadingOlder = false
      logDebug("older demand ignored reason=viewport-inactive trigger=\(trigger)")
      return
    }
    guard continuingActiveLoad || !isLoadingOlder else {
      logDebug("older demand ignored reason=in-flight trigger=\(trigger)")
      return
    }
    guard canLoadOlder else {
      isLoadingOlder = false
      logDebug("older demand ignored reason=exhausted trigger=\(trigger)")
      return
    }
    guard !automatically || olderPageWhenIdle == .available else {
      isLoadingOlder = false
      return
    }

    if !continuingActiveLoad, consumeBufferedOlderBatch(trigger: trigger) > 0 {
      olderPageWhenIdle = .available
      return
    }

    if let activeOlderNetworkRequest {
      isLoadingOlder = true
      if olderLoadPresentation?.requestID != activeOlderNetworkRequest.requestID {
        olderLoadPresentation = HomeOlderLoadPresentation(
          requestID: activeOlderNetworkRequest.requestID,
          generation: feedGeneration,
          requestedScope: scope,
          anchorTail: visibleItems.last,
          streamedStartIndex: visibleItems.count,
          hasPresentedFirst: true,
          hasSettledPresentation: true
        )
      }
      logDebug("older demand attached request#\(activeOlderNetworkRequest.requestID) trigger=\(trigger)")
      return
    }

    olderLoadSequence += 1
    let requestID = olderLoadSequence

    if !isLoadingOlder {
      isLoadingOlder = true
    }
    loadingProgress = nil
    didFailInitialLoad = false

    let generation = feedGeneration
    let requestedScope = scope
    let requestedCursor = olderCursor ?? oldestVisible.map(FeedCursor.init(date:))
    let readLocalPage = !prefersRelayPagination || visibleItems.isEmpty

    let task = Task { [weak self] in
      guard let self else { return }
      guard generation == self.feedGeneration, self.isViewportActive, !Task.isCancelled else {
        if self.activeOlderNetworkRequest?.requestID == requestID {
          self.activeOlderNetworkRequest = nil
        }
        return
      }
      if readLocalPage {
        let cachedItems = await self.readCachedItems(
          for: requestedScope, through: requestedCursor?.date,
          limit: self.olderPrefetchPageSize, excluding: self.visibleIds
        )
        guard generation == self.feedGeneration, self.isViewportActive, !Task.isCancelled else {
          if self.activeOlderNetworkRequest?.requestID == requestID {
            self.activeOlderNetworkRequest = nil
          }
          return
        }
        if self.consumeCachedOlderItems(cachedItems, trigger: trigger, requestID: requestID) > 0 {
          if self.activeOlderNetworkRequest?.requestID == requestID {
            self.activeOlderNetworkRequest = nil
          }
          self.olderPageWhenIdle = .available
          self.isLoadingOlder = false
          return
        }
      }

      guard let nostrData = self.nostrData else {
        if self.activeOlderNetworkRequest?.requestID == requestID {
          self.activeOlderNetworkRequest = nil
        }
        self.isLoadingOlder = false
        self.hasReachedOlderEnd = true
        return
      }

      self.olderLoadPresentation = HomeOlderLoadPresentation(
        requestID: requestID,
        generation: generation,
        requestedScope: requestedScope,
        anchorTail: self.visibleItems.last,
        streamedStartIndex: self.visibleItems.count
      )

      self.logDebug(
        "older request#\(requestID) trigger=\(trigger) source=relay scope=\(requestedScope.debugDescription) cursor=\(Self.debugDate(requestedCursor?.date)) presentationLimit=\(self.olderPresentationBatchSize) relayLimit=\(self.relayFetchPageSize) visible=\(self.visibleItems.count)"
      )
      let onProgress: @MainActor @Sendable (FeedPageProgress) -> Void = { [weak self] progress in
        guard let self, generation == self.feedGeneration, requestedScope == self.scope else {
          return
        }
        self.loadingProgress = progress
      }
      let page: FeedPage<FeedItem>
      if let customOlderPageLoader = self.customOlderPageLoader {
        page = await customOlderPageLoader(
          nostrData, requestedScope, requestedCursor, self.relayFetchPageSize,
          self.allowsExternalRelayReads, onProgress
        )
      } else {
        page = await self.streamingOlderPageLoader(
          nostrData, requestedScope, requestedCursor, self.relayFetchPageSize,
          self.allowsExternalRelayReads, onProgress,
          { [weak self] items in
            self?.presentStreamedOlderCandidates(items, requestID: requestID)
          },
          { [weak self] in
            self?.settleOlderPresentationIfReady(requestID: requestID)
          }
        )
      }

      await self.finishOlderLoad(
        page: page,
        generation: generation,
        requestID: requestID,
        requestedCursor: requestedCursor,
        trigger: trigger,
        automaticBoundaryAdvanceCount: automaticBoundaryAdvanceCount
      )
    }
    activeOlderNetworkRequest = (requestID: requestID, task: task)
  }

  private func presentStreamedOlderCandidates(_ candidates: [FeedItem], requestID: Int) {
    guard var older = olderLoadPresentation,
      older.requestID == requestID,
      older.generation == feedGeneration,
      older.requestedScope == scope,
      isViewportActive,
      !older.hasSettledPresentation
    else {
      return
    }

    let existingBufferIDs = Set(older.remainderBuffer.map(\.id))
    let eligible = Self.uniqued(candidates)
      .filter { candidate in
        !visibleIds.contains(candidate.id)
          && !existingBufferIDs.contains(candidate.id)
          && shows(candidate)
          && (older.anchorTail.map { Self.belongsAfterVisibleTail(candidate, $0) } ?? true)
      }
      .sorted(by: Self.sortNewestFirst)
    guard !eligible.isEmpty else { return }

    var intermediateInsertions: [FeedItem] = []
    var tailAdditions: [FeedItem] = []

    for candidate in eligible {
      if !older.hasPresentedFirst {
        if displayedItemFilter(candidate) {
          appendStreamedOlderItem(candidate, atSuffixFrom: older.streamedStartIndex)
          older.hasPresentedFirst = true
        } else {
          tailAdditions.append(candidate)
        }
      } else if older.streamedStartIndex < visibleItems.count,
        let streamedTail = visibleItems.last,
        Self.sortNewestFirst(candidate, streamedTail),
        displayedItemFilter(candidate)
      {
        intermediateInsertions.append(candidate)
      } else {
        tailAdditions.append(candidate)
      }
    }

    if !intermediateInsertions.isEmpty {
      insertStreamedOlderItems(intermediateInsertions, suffixStartIndex: older.streamedStartIndex)
    }
    if !tailAdditions.isEmpty {
      older.remainderBuffer = Array(
        Self.uniqued(older.remainderBuffer + tailAdditions)
          .sorted(by: Self.sortNewestFirst)
          .prefix(olderPrefetchPageSize)
      )
    }
    olderLoadPresentation = older
  }

  private func settleOlderPresentationIfReady(requestID: Int) {
    guard var older = olderLoadPresentation,
      older.requestID == requestID,
      older.generation == feedGeneration,
      older.requestedScope == scope,
      isViewportActive,
      isLoadingOlder,
      !older.hasSettledPresentation
    else {
      return
    }

    let streamedCount = older.streamedStartIndex < visibleItems.count
      ? visibleItems.count - older.streamedStartIndex : 0
    let streamedDisplayedCount = older.streamedStartIndex < visibleItems.count
      ? visibleItems[older.streamedStartIndex...].filter(displayedItemFilter).count : 0
    let remainderDisplayedCount = older.remainderBuffer.filter(displayedItemFilter).count
    guard !older.remainderBuffer.isEmpty,
      streamedDisplayedCount + remainderDisplayedCount >= 2
    else {
      return
    }

    prepareOlderBuffer(older.remainderBuffer, source: "relay-fast", updateCursor: false)
    older.remainderBuffer.removeAll(keepingCapacity: false)
    let remainingBatchCapacity = max(0, olderPresentationBatchSize - streamedCount)
    if remainingBatchCapacity > 0 {
      _ = consumePreparedOlderItems(
        trigger: "fast-settle",
        batchLimit: remainingBatchCapacity,
        updatingCursor: false
      )
    }
    older.hasSettledPresentation = true
    olderLoadPresentation = older
    olderPageWhenIdle = .available
    isLoadingOlder = false
    loadingProgress = nil
  }

  private func appendStreamedOlderItem(_ item: FeedItem, atSuffixFrom startIndex: Int) {
    guard !visibleIds.contains(item.id) else { return }
    if startIndex >= visibleItems.count {
      visibleItems.append(item)
    } else {
      insertStreamedOlderItems([item], suffixStartIndex: startIndex)
      return
    }
    visibleIds.insert(item.id)
    nostrData?.rememberFeedNotes([item])
  }

  private func insertStreamedOlderItems(_ items: [FeedItem], suffixStartIndex: Int) {
    let clampedStart = min(suffixStartIndex, visibleItems.count)
    let fresh = items.filter { !visibleIds.contains($0.id) }
    guard !fresh.isEmpty else { return }

    let updatedSuffix = Self.uniqued(Array(visibleItems[clampedStart...]) + fresh)
      .sorted(by: Self.sortNewestFirst)
    visibleItems.replaceSubrange(clampedStart..., with: updatedSuffix)
    visibleIds.formUnion(fresh.map(\.id))
    nostrData?.rememberFeedNotes(fresh)
  }

  private func withdrawStreamedItems(olderThan frontier: Int64, fromSuffixAt startIndex: Int) {
    olderBuffer.removeAll { $0.createdAtTimestamp < frontier }
    guard startIndex < visibleItems.count else { return }
    let withdrawn = visibleItems[startIndex...].filter { $0.createdAtTimestamp < frontier }
    guard !withdrawn.isEmpty else { return }
    let ids = Set(withdrawn.map(\.id))
    visibleItems.removeAll { ids.contains($0.id) }
    visibleIds.subtract(ids)
  }

  private func finishOlderLoad(
    page: FeedPage<FeedItem>,
    generation: Int,
    requestID: Int,
    requestedCursor: FeedCursor?,
    trigger: String,
    automaticBoundaryAdvanceCount: Int
  ) async {
    guard generation == feedGeneration else { return }
    if activeOlderNetworkRequest?.requestID == requestID {
      activeOlderNetworkRequest = nil
    }

    let presentationState = olderLoadPresentation?.requestID == requestID ? olderLoadPresentation : nil
    olderLoadPresentation = nil

    // A relay that holds few of these posts answers with much older ones. Rows
    // streamed from below the page's oldest row wait for the page that covers
    // them: kept here, they would become the tail that the next page starts
    // from, and every post in between would be skipped.
    let pageFrontier = page.items.map(\.createdAtTimestamp).min() ?? .min
    if let presentationState {
      withdrawStreamedItems(
        olderThan: pageFrontier, fromSuffixAt: presentationState.streamedStartIndex)
    }

    let oldestBefore = oldestVisible
    let coveredRemainder = (presentationState?.remainderBuffer ?? [])
      .filter { $0.createdAtTimestamp >= pageFrontier }
    let uniqueItems = Self.uniqued(page.items + coveredRemainder)
    let bufferedIDs = Set(olderBuffer.map(\.id))
    let appendCandidates = uniqueItems.filter {
      !visibleIds.contains($0.id) && !bufferedIDs.contains($0.id) && shows($0)
    }
    let alreadyVisibleCount = uniqueItems.count - appendCandidates.count
    let advancedCursor = page.cursor.flatMap { next -> FeedCursor? in
      if let requestedCursor, next.until >= requestedCursor.until { return nil }
      return next
    }

    if let presentationState, presentationState.hasSettledPresentation {
      if let advancedCursor {
        olderCursor = advancedCursor
      }
      var intermediateItems: [FeedItem] = []
      var tailItems: [FeedItem] = []
      let suffixStart = min(presentationState.streamedStartIndex, visibleItems.count)
      for candidate in appendCandidates {
        guard presentationState.anchorTail.map({ Self.belongsAfterVisibleTail(candidate, $0) }) ?? true
        else { continue }
        if suffixStart < visibleItems.count,
          let currentTail = visibleItems.last,
          Self.sortNewestFirst(candidate, currentTail),
          displayedItemFilter(candidate)
        {
          intermediateItems.append(candidate)
        } else {
          tailItems.append(candidate)
        }
      }
      if isViewportActive, !intermediateItems.isEmpty {
        insertStreamedOlderItems(intermediateItems, suffixStartIndex: suffixStart)
      }
      if !tailItems.isEmpty {
        prepareOlderBuffer(olderBuffer + tailItems, source: "relay-late", updateCursor: false)
      }
      if isLoadingOlder {
        let reattachedAppended = isViewportActive
          ? consumePreparedOlderItems(trigger: "\(trigger)-late") : 0
        isLoadingOlder = false
        loadingProgress = nil
        if reattachedAppended > 0 {
          olderPageWhenIdle = .available
        } else if page.exhausted || (visibleItems.isEmpty && page.hasCompletedEmptyHistory) {
          hasReachedOlderEnd = true
        } else {
          olderPageWhenIdle = page.hasCompletedEmptyHistory ? .continueManually
            : advancedCursor == nil ? .retry : .available
        }
      }
      return
    }

    if let advancedCursor {
      olderCursor = advancedCursor
    }

    var intermediateItems: [FeedItem] = []
    var tailCandidates: [FeedItem] = []
    if let presentationState {
      let suffixStart = min(presentationState.streamedStartIndex, visibleItems.count)
      for candidate in appendCandidates {
        guard presentationState.anchorTail.map({ Self.belongsAfterVisibleTail(candidate, $0) }) ?? true
        else { continue }
        if suffixStart < visibleItems.count,
          let currentTail = visibleItems.last,
          Self.sortNewestFirst(candidate, currentTail),
          displayedItemFilter(candidate)
        {
          intermediateItems.append(candidate)
        } else {
          tailCandidates.append(candidate)
        }
      }
    } else {
      tailCandidates = appendCandidates
    }

    if isViewportActive, !intermediateItems.isEmpty, let presentationState {
      insertStreamedOlderItems(
        intermediateItems,
        suffixStartIndex: min(presentationState.streamedStartIndex, visibleItems.count)
      )
    }

    // The first page can finish during this request and leave its own rows
    // waiting in the buffer. They are not in tailCandidates, so keep them.
    prepareOlderBuffer(olderBuffer + tailCandidates, source: "relay", updateCursor: false)
    guard isViewportActive else {
      isLoadingOlder = false
      loadingProgress = nil
      logDebug(
        "older append deferred reason=viewport-inactive request#\(requestID) buffer=\(olderBuffer.count)"
      )
      return
    }

    let wasEmpty = visibleItems.isEmpty
    let streamedStart = presentationState?.streamedStartIndex ?? visibleItems.count
    let streamedCount = streamedStart < visibleItems.count ? visibleItems.count - streamedStart : 0
    let remainingBatchCapacity = max(0, olderPresentationBatchSize - streamedCount)
    let consumedCount: Int
    if wasEmpty {
      consumedCount = consumePreparedOlderItems(trigger: trigger)
    } else if remainingBatchCapacity > 0 {
      consumedCount = consumePreparedOlderItems(
        trigger: trigger,
        batchLimit: remainingBatchCapacity,
        updatingCursor: true
      )
    } else {
      consumedCount = 0
    }

    let appendedCount = streamedCount + consumedCount
    let displayedAddedCount = streamedStart < visibleItems.count
      ? visibleItems[streamedStart...].filter(displayedItemFilter).count
      : 0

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

    if displayedAddedCount > 0 || (wasEmpty && appendedCount > 0) {
      olderPageWhenIdle = .available
      isLoadingOlder = false
      loadingProgress = nil
      return
    }

    if page.exhausted || (visibleItems.isEmpty && page.hasCompletedEmptyHistory) {
      let cachedItems = await readCachedItems(
        for: scope, through: olderCursor?.date ?? oldestVisible,
        limit: olderPrefetchPageSize, excluding: visibleIds
      )
      guard generation == feedGeneration, isViewportActive else { return }
      let cachedCount = consumeCachedOlderItems(
        cachedItems, trigger: trigger, requestID: requestID, source: "cache-fallback"
      )
      isLoadingOlder = false
      loadingProgress = nil
      if cachedCount > 0 {
        olderPageWhenIdle = .available
        return
      }

      hasReachedOlderEnd = true
      logDebug("older eof request#\(requestID) scope=\(scope.debugDescription)")
      return
    }

    logDebug(
      "older boundary advance request#\(requestID) received=\(page.items.count) unique=\(uniqueItems.count) visible=0 scope=\(scope.debugDescription)"
    )
    loadingProgress = nil
    guard advancedCursor != nil,
      automaticBoundaryAdvanceCount < maximumAutomaticBoundaryAdvances
    else {
      isLoadingOlder = false
      olderPageWhenIdle = advancedCursor == nil && !page.hasCompletedEmptyHistory ? .retry : .continueManually
      logDebug(
        "older boundary advance paused request#\(requestID) state=\(olderPageWhenIdle) scope=\(scope.debugDescription)"
      )
      if visibleItems.isEmpty, olderPageWhenIdle == .retry {
        didFailInitialLoad = true
      }
      return
    }
    startOlderLoad(
      trigger: "boundary-advance",
      automatically: false,
      automaticBoundaryAdvanceCount: automaticBoundaryAdvanceCount + 1,
      continuingActiveLoad: true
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

    nostrData?.rememberFeedNotes(initialItems)

    didFailInitialLoad = false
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
  private func consumePreparedOlderItems(
    trigger: String,
    batchLimit: Int? = nil,
    updatingCursor: Bool = true
  ) -> Int {
    if visibleItems.isEmpty {
      return consumeInitialBufferedItems(trigger: trigger)
    }

    return consumeBufferedOlderBatch(
      trigger: trigger,
      limit: batchLimit ?? olderPresentationBatchSize,
      updatingCursor: updatingCursor
    )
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
  private func consumeBufferedOlderBatch(
    trigger: String,
    limit: Int? = nil,
    updatingCursor: Bool = true
  ) -> Int {
    let source = olderBufferSource
    let renderedBefore = visibleItems.count
    let bufferedBefore = olderBuffer.count
    let batchLimit = limit ?? olderPresentationBatchSize
    let appendedItems = IncrementalTailPresentation.appendBatch(
      from: &olderBuffer,
      limit: batchLimit,
      id: \.id,
      to: &visibleItems,
      visibleIDs: &visibleIds,
      belongsAfterTail: Self.belongsAfterVisibleTail
    )

    if olderBuffer.isEmpty {
      olderBufferSource = "none"
    }
    guard !appendedItems.isEmpty else { return 0 }

    if updatingCursor, activeOlderNetworkRequest == nil {
      updateOlderCursor()
    }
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
  private func consumeCachedOlderItems(
    _ localItems: [FeedItem],
    trigger: String,
    requestID: Int,
    source: String = "cache"
  ) -> Int {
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
    let nostrData = nostrData
    let pageSize = relayFetchPageSize
    let allowsExternalRelayReads = allowsExternalRelayReads
    crewGapTask = Task { [weak self] in
      let stored = await self?.readCachedItems(
        for: gapScope, limit: pageSize * Self.maximumCrewGapPages, priority: .utility
      )
      guard generation == self?.feedGeneration, !Task.isCancelled else { return }
      self?.applyCrewGap(stored ?? [], floor: floor, coveredThrough: nil)
      guard let nostrData, nostrData.isNetworkEnabled else {
        self?.crewGapTask = nil
        self?.crewGap = nil
        return
      }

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
    pendingNewerItems.removeAll(keepingCapacity: true)
  }

  /// Cache restore, bootstrap and pagination can all show a queued event
  /// before the reader asks for it. Retire it from both pending queues.
  private func removeVisiblePostsFromQueue() {
    let displayedIDs = Set(pendingNewerItems.lazy.map(\.id).filter(visibleIds.contains))
    guard !displayedIDs.isEmpty else { return }
    pendingNewerItems.removeAll { displayedIDs.contains($0.id) }
    consumeHomeLiveBacklog(displayedIDs)
  }

  private func receiveHomeLiveSnapshot(_ snapshot: HomeLiveAdmissionSnapshot) {
    let previousState = liveCollectionState
    liveCollectionState = snapshot.state
    let added = snapshot.pendingEventIDs.subtracting(observedHomeLiveEventIDs)
    observedHomeLiveEventIDs = snapshot.pendingEventIDs

    if case .inactive(needsRebase: true) = snapshot.state,
      previousState != snapshot.state
    {
      applyMemoryPressureReset()
    }
    guard !visibleItems.isEmpty, let nostrData else { return }
    let cachedIDs = Set(added.subtracting(visibleIds).subtracting(pendingNewerItems.map(\.id))
      .filter { nostrData.isLiveFeedEvent($0) })
    // An earlier query may already have stored the event. Its later live
    // delivery changes admission, but will not produce a second store insert.
    stagePendingNewerItems(FeedStoreReader.items(ids: cachedIDs, store: store))
  }

  private func applyMemoryPressureReset() {
    cancelCrewGapFill()
    cancelActiveOlderNetworkRequest()
    feedGeneration += 1
    latestRefreshPresentation = nil
    latestBootstrapGeneration = nil
    latestBootstrapPresentation = nil
    nextPostPresentation = nil
    isLoadingOlder = false
    isBootstrappingLatest = false
    isLoadingNewer = false
    loadingProgress = nil
    didFailInitialLoad = false
    hasReachedOlderEnd = false
    pendingNewerItems.removeAll(keepingCapacity: false)
    clearOlderBuffer()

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

  private func readCachedItems(
    for requestedScope: FeedScope,
    through date: Date? = nil,
    limit: Int,
    excluding ids: Set<String> = [],
    priority: TaskPriority = .userInitiated
  ) async -> [FeedItem] {
    guard isConfigured else { return [] }

    let futureCutoff = Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew)
    let cutoff = date.map { min($0, futureCutoff) } ?? futureCutoff
    let fetchLimit = Self.fetchLimit(forPageSize: limit, scope: requestedScope)
    let read = Task.detached(priority: priority) { [store] in
      guard !Task.isCancelled else { return [FeedItem]() }
      return Self.cachedItems(
        scope: requestedScope,
        through: cutoff,
        limit: limit,
        fetchLimit: fetchLimit,
        excluding: ids,
        store: store
      )
    }
    return await withTaskCancellationHandler {
      await read.value
    } onCancel: {
      read.cancel()
    }
  }

  /// A cached page: verified rows from the event store, judged by the same
  /// scope rules as rows from the relays.
  nonisolated static func cachedItems(
    scope: FeedScope,
    through cutoff: Date,
    limit: Int,
    fetchLimit: Int,
    excluding excludedIDs: Set<String> = [],
    store: NostrEventStore = .shared
  ) -> [FeedItem] {
    let stored = FeedStoreReader.items(
      scope: scope,
      through: cutoff,
      limit: scope.includesReplies ? limit + excludedIDs.count : fetchLimit,
      store: store
    )
    return Self.uniqued(stored).sorted(by: Self.sortNewestFirst)
      .filter { !excludedIDs.contains($0.id) && scope.shows($0) }
      .prefix(limit)
      .map { $0 }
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

  private static func fetchLimit(forPageSize limit: Int, scope: FeedScope) -> Int {
    scope == .global ? limit * 8 : max(limit * 24, 240)
  }

  nonisolated private static func sortNewestFirst(_ lhs: FeedItem, _ rhs: FeedItem) -> Bool {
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

  nonisolated private static func uniqued(_ items: [FeedItem]) -> [FeedItem] {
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
    let liveHashtagFeedID = liveHashtagFeedID
    Task { @MainActor in
      nostrData?.closeLiveHashtagFeed(id: liveHashtagFeedID)
      if let resolvedRepostObserverID {
        nostrData?.removeResolvedRepostObserver(resolvedRepostObserverID)
      }
      if let homeLiveObserverID {
        nostrData?.removeHomeLiveCollectionObserver(homeLiveObserverID)
      }
    }
  }
}
