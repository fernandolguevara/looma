// a

import Foundation
import Combine
import SwiftData

struct DirectMessageCursor: Hashable, Sendable {
  let before: Date
  let beforeID: String
}

struct DirectMessagePage<Item: Sendable>: Sendable {
  let items: [Item]
  let cursor: DirectMessageCursor?
  let exhausted: Bool
}

struct DirectMessageItem: Identifiable, Hashable, Sendable {
  let id: String
  let rumorId: String
  let conversationID: String
  let peerPublicKey: String
  let senderPublicKey: String
  let recipientPublicKey: String
  let content: String
  let createdAt: Date
  let isFromCurrentUser: Bool
  let deliveryState: String
  let errorMessage: String?
  let wrapEventIds: [String]
  let relayURLs: [String]
  let protocolKind: String
  let eventKind: Int
  let attachment: MessagingFileAttachment?
  let localAttachment: MessagingLocalAttachment?

  init(
    id: String,
    rumorId: String,
    conversationID: String,
    peerPublicKey: String,
    senderPublicKey: String,
    recipientPublicKey: String,
    content: String,
    createdAt: Date,
    isFromCurrentUser: Bool,
    deliveryState: String,
    errorMessage: String?,
    wrapEventIds: [String],
    protocolKind: String,
    eventKind: Int = 14,
    attachment: MessagingFileAttachment? = nil,
    localAttachment: MessagingLocalAttachment? = nil,
    relayURLs: [String] = []
  ) {
    self.id = id
    self.rumorId = rumorId
    self.conversationID = conversationID
    self.peerPublicKey = peerPublicKey
    self.senderPublicKey = senderPublicKey
    self.recipientPublicKey = recipientPublicKey
    self.content = content
    self.createdAt = createdAt
    self.isFromCurrentUser = isFromCurrentUser
    self.deliveryState = deliveryState
    self.errorMessage = errorMessage
    self.wrapEventIds = wrapEventIds
    self.relayURLs = relayURLs
    self.protocolKind = protocolKind
    self.eventKind = eventKind
    self.attachment = attachment
    self.localAttachment = localAttachment
  }

  init?(directMessage: RDirectMessage, activePublicKey: String) {
    guard let peerPublicKey = directMessage.peerPublicKey(for: activePublicKey) else {
      return nil
    }

    self.init(
      id: directMessage.id,
      rumorId: directMessage.rumorId,
      conversationID: directMessage.conversationID,
      peerPublicKey: peerPublicKey,
      senderPublicKey: directMessage.senderPublicKey,
      recipientPublicKey: directMessage.recipientPublicKey,
      content: directMessage.content,
      createdAt: directMessage.createdAt,
      isFromCurrentUser: directMessage.senderPublicKey == activePublicKey,
      deliveryState: directMessage.deliveryState,
      errorMessage: directMessage.errorMessage,
      wrapEventIds: directMessage.wrapEventIds,
      protocolKind: directMessage.protocolKind,
      eventKind: directMessage.eventKind,
      attachment: directMessage.attachment,
      localAttachment: directMessage.localAttachment,
      relayURLs: directMessage.relayURLs
    )
  }

  var dedupeKey: String {
    let normalizedRumorID = rumorId
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    return normalizedRumorID.isEmpty ? id : normalizedRumorID
  }
}

enum DirectMessageDeduplicator {
  static func orderedUnique(_ items: [DirectMessageItem]) -> [DirectMessageItem] {
    var itemByKey: [String: DirectMessageItem] = [:]

    for item in items {
      if let existing = itemByKey[item.dedupeKey] {
        itemByKey[item.dedupeKey] = merged(existing, item)
      } else {
        itemByKey[item.dedupeKey] = item
      }
    }

    return itemByKey.values.sorted(by: chronologicalOrder)
  }

  private static func merged(
    _ first: DirectMessageItem,
    _ second: DirectMessageItem
  ) -> DirectMessageItem {
    let preferred = prefers(first, over: second) ? first : second
    var seenWrapEventIDs = Set<String>()
    let wrapEventIDs = (first.wrapEventIds + second.wrapEventIds).filter { eventID in
      let normalized = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
      return !normalized.isEmpty && seenWrapEventIDs.insert(normalized).inserted
    }
    var seenRelayURLs = Set<String>()
    let relayURLs = (first.relayURLs + second.relayURLs).filter { relayURL in
      let normalized = relayURL
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      return !normalized.isEmpty && seenRelayURLs.insert(normalized).inserted
    }
    let alternate = preferred.id == first.id ? second : first

    return DirectMessageItem(
      id: preferred.id,
      rumorId: preferred.rumorId,
      conversationID: preferred.conversationID,
      peerPublicKey: preferred.peerPublicKey,
      senderPublicKey: preferred.senderPublicKey,
      recipientPublicKey: preferred.recipientPublicKey,
      content: preferred.content,
      createdAt: preferred.createdAt,
      isFromCurrentUser: preferred.isFromCurrentUser,
      deliveryState: preferred.deliveryState,
      errorMessage: preferred.errorMessage,
      wrapEventIds: wrapEventIDs,
      protocolKind: preferred.protocolKind,
      eventKind: preferred.eventKind,
      attachment: preferred.attachment,
      localAttachment: preferred.localAttachment ?? alternate.localAttachment,
      relayURLs: relayURLs
    )
  }

  private static func prefers(
    _ first: DirectMessageItem,
    over second: DirectMessageItem
  ) -> Bool {
    let firstRank = deliveryRank(first.deliveryState)
    let secondRank = deliveryRank(second.deliveryState)
    if firstRank != secondRank {
      return firstRank > secondRank
    }

    if first.wrapEventIds.count != second.wrapEventIds.count {
      return first.wrapEventIds.count > second.wrapEventIds.count
    }

    return first.id < second.id
  }

  private static func deliveryRank(_ state: String) -> Int {
    switch state {
    case "sent": return 3
    case "pending", "sending": return 2
    case "failed": return 1
    default: return 0
    }
  }

  private static func chronologicalOrder(
    _ first: DirectMessageItem,
    _ second: DirectMessageItem
  ) -> Bool {
    if first.createdAt == second.createdAt {
      return first.dedupeKey < second.dedupeKey
    }

    return first.createdAt < second.createdAt
  }
}

enum DirectMessageWindowMerger {
  static func shouldReplaceVisibleWindow(
    visible: [DirectMessageItem],
    latest: [DirectMessageItem]
  ) -> Bool {
    guard !visible.isEmpty, !latest.isEmpty else { return false }

    let visibleKeys = Set(visible.map(\.dedupeKey))
    let latestKeys = Set(latest.map(\.dedupeKey))
    return visibleKeys.isDisjoint(with: latestKeys)
  }

  /// The latest page is authoritative for every row inside its range: rows that
  /// changed identity (an attachment gaining its real rumor ID) or were deleted
  /// must not survive from the previous window. Only history older than the page
  /// is carried over, and rows older than the window never enter through a
  /// refresh: growing the conversation above the viewport is paging's job, and
  /// doing it while the list settles at the bottom shifts every estimated row.
  static func refreshing(
    visible: [DirectMessageItem],
    latest: [DirectMessageItem]
  ) -> [DirectMessageItem] {
    let windowStart = visible.map(\.createdAt).min()
    let latestInWindow = windowStart.map { start in
      latest.filter { $0.createdAt >= start }
    } ?? latest
    guard let oldestLatest = latestInWindow.min(by: precedesInStore) else {
      return DirectMessageDeduplicator.orderedUnique(latest)
    }

    let olderHistory = visible.filter { precedesInStore($0, oldestLatest) }
    return DirectMessageDeduplicator.orderedUnique(olderHistory + latestInWindow)
  }

  /// Matches the (createdAt, id) ordering used by conversation page cursors.
  private static func precedesInStore(
    _ first: DirectMessageItem,
    _ second: DirectMessageItem
  ) -> Bool {
    if first.createdAt != second.createdAt {
      return first.createdAt < second.createdAt
    }
    return first.id < second.id
  }
}

struct DirectConversationItem: Identifiable, Hashable, Sendable {
  var id: String { peerPublicKey }
  let peerPublicKey: String
  let lastMessage: String
  let lastDate: Date
  let deliveryState: String
  let errorMessage: String?
}

enum DirectMessageRepository {
  static func fetchConversationPageAsync(
    activePublicKey: String,
    peerPublicKey: String,
    cursor: DirectMessageCursor?,
    limit: Int,
    modelContainer: ModelContainer
  ) async -> DirectMessagePage<DirectMessageItem> {
    await Task.detached(priority: .userInitiated) {
      fetchConversationPage(
        activePublicKey: activePublicKey,
        peerPublicKey: peerPublicKey,
        cursor: cursor,
        limit: limit,
        modelContainer: modelContainer
      )
    }.value
  }

  static func fetchConversationPage(
    activePublicKey: String,
    peerPublicKey: String,
    cursor: DirectMessageCursor?,
    limit: Int,
    modelContainer: ModelContainer
  ) -> DirectMessagePage<DirectMessageItem> {
    let context = ModelContext(modelContainer)
    let conversationID = RDirectMessage.conversationID(activePublicKey, peerPublicKey)
    let fetchLimit = max(1, limit)

    let messages: [RDirectMessage]
    if let cursor {
      let cutoff = cursor.before
      let cutoffID = cursor.beforeID
      var descriptor = FetchDescriptor<RDirectMessage>(
        predicate: #Predicate {
          $0.conversationID == conversationID
            && ($0.createdAt < cutoff || ($0.createdAt == cutoff && $0.id < cutoffID))
        },
        sortBy: [
          SortDescriptor(\.createdAt, order: .reverse),
          SortDescriptor(\.id, order: .reverse),
        ]
      )
      descriptor.fetchLimit = fetchLimit
      messages = (try? context.fetch(descriptor)) ?? []
    } else {
      var descriptor = FetchDescriptor<RDirectMessage>(
        predicate: #Predicate { $0.conversationID == conversationID },
        sortBy: [
          SortDescriptor(\.createdAt, order: .reverse),
          SortDescriptor(\.id, order: .reverse),
        ]
      )
      descriptor.fetchLimit = fetchLimit
      messages = (try? context.fetch(descriptor)) ?? []
    }

    let items = DirectMessageDeduplicator.orderedUnique(
      messages.compactMap {
        DirectMessageItem(directMessage: $0, activePublicKey: activePublicKey)
      }
    )
    let nextCursor = messages.last.map {
      DirectMessageCursor(before: $0.createdAt, beforeID: $0.id)
    }

    return DirectMessagePage(
      items: items,
      cursor: nextCursor,
      exhausted: messages.count < fetchLimit
    )
  }

  static func fetchConversationSummaries(
    activePublicKey: String,
    limit: Int,
    modelContainer: ModelContainer
  ) -> [DirectConversationItem] {
    let context = ModelContext(modelContainer)
    var descriptor = FetchDescriptor<RDirectMessage>(
      predicate: #Predicate {
        $0.senderPublicKey == activePublicKey || $0.recipientPublicKey == activePublicKey
      },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = max(1, limit)

    let messages = (try? context.fetch(descriptor)) ?? []
    var latestByPeer: [String: DirectMessageItem] = [:]

    let uniqueItems = DirectMessageDeduplicator.orderedUnique(
      messages.compactMap {
        DirectMessageItem(directMessage: $0, activePublicKey: activePublicKey)
      }
    )

    for item in uniqueItems {

      if let existing = latestByPeer[item.peerPublicKey] {
        if item.createdAt > existing.createdAt {
          latestByPeer[item.peerPublicKey] = item
        }
      } else {
        latestByPeer[item.peerPublicKey] = item
      }
    }

    return latestByPeer.values
      .map {
        DirectConversationItem(
          peerPublicKey: $0.peerPublicKey,
          lastMessage: $0.attachment?.displayLabel
            ?? $0.localAttachment?.displayLabel
            ?? $0.content,
          lastDate: $0.createdAt,
          deliveryState: $0.deliveryState,
          errorMessage: $0.errorMessage
        )
      }
      .sorted { $0.lastDate > $1.lastDate }
  }

  static func fetchConversationSummariesAsync(
    activePublicKey: String,
    limit: Int,
    modelContainer: ModelContainer
  ) async -> [DirectConversationItem] {
    await Task.detached(priority: .userInitiated) {
      fetchConversationSummaries(
        activePublicKey: activePublicKey,
        limit: limit,
        modelContainer: modelContainer
      )
    }.value
  }

}

enum DirectConversationOlderHistoryState: Equatable, Sendable {
  case available
  case loading
  case failed
  case reachedStart
}

@MainActor
final class DirectConversationController: ObservableObject {
  typealias HistoryBackfill = @MainActor () async -> MessagingHistoryBackfillOutcome

  @Published private(set) var visibleItems: [DirectMessageItem] = []
  @Published private(set) var hasLoadedInitialPage = false
  @Published private(set) var isLoadingInitial = false
  @Published private(set) var olderHistoryState = DirectConversationOlderHistoryState.available

  private var modelContainer: ModelContainer?
  private var activePublicKey: String?
  private var peerPublicKey: String?
  private var historyBackfill: HistoryBackfill?
  private var cursor: DirectMessageCursor?
  private var visibleKeys = Set<String>()
  private var latestPageTask: Task<Void, Never>?
  private var olderPageTask: Task<Void, Never>?
  private var historyPrefetch: Task<MessagingHistoryBackfillOutcome, Never>?
  private var relaysReachedHistoryStart = false
  private var loadGeneration = 0
  private var olderGeneration = 0

  private let initialPageSize = 24
  private let pageSize = 24

  var canLoadOlder: Bool {
    olderHistoryState == .available && !visibleItems.isEmpty
  }

  func configure(
    modelContainer: ModelContainer,
    activePublicKey: String,
    peerPublicKey: String,
    historyBackfill: HistoryBackfill? = nil
  ) {
    let scopeChanged = self.activePublicKey != activePublicKey || self.peerPublicKey != peerPublicKey
    self.modelContainer = modelContainer
    self.activePublicKey = activePublicKey
    self.peerPublicKey = peerPublicKey
    self.historyBackfill = historyBackfill

    if scopeChanged {
      resetKeepingScope()
    }

    if visibleItems.isEmpty {
      bootstrap()
    }
  }

  func reset() {
    modelContainer = nil
    activePublicKey = nil
    peerPublicKey = nil
    resetKeepingScope()
  }

  func bootstrap() {
    guard let modelContainer,
      let activePublicKey,
      let peerPublicKey
    else {
      return
    }

    requestLatestPage(
      modelContainer: modelContainer,
      activePublicKey: activePublicKey,
      peerPublicKey: peerPublicKey,
      mode: .bootstrap
    )
  }

  func refreshFromCache() {
    guard let modelContainer,
      let activePublicKey,
      let peerPublicKey
    else {
      return
    }

    requestLatestPage(
      modelContainer: modelContainer,
      activePublicKey: activePublicKey,
      peerPublicKey: peerPublicKey,
      mode: .refresh
    )
  }

  /// Pages older rows from the local store and, once it runs dry, asks the inbox
  /// to page older gift wraps from the relays until this conversation gains rows
  /// or every relay reports the start of its history.
  ///
  /// An empty conversation starts from the newest row (`cursor == nil`), so a
  /// chat whose messages are all older than the incremental window still fills in.
  func loadOlder() {
    guard olderHistoryState == .available || olderHistoryState == .failed,
      olderPageTask == nil,
      let modelContainer,
      let activePublicKey,
      let peerPublicKey,
      visibleItems.isEmpty || cursor != nil
    else {
      return
    }

    olderHistoryState = .loading
    let generation = olderGeneration
    let cursor = cursor
    olderPageTask = Task { [weak self] in
      await self?.fetchOlderHistory(
        before: cursor,
        modelContainer: modelContainer,
        activePublicKey: activePublicKey,
        peerPublicKey: peerPublicKey,
        generation: generation
      )
    }
  }

  private func fetchOlderHistory(
    before cursor: DirectMessageCursor?,
    modelContainer: ModelContainer,
    activePublicKey: String,
    peerPublicKey: String,
    generation: Int
  ) async {
    while true {
      let page = await DirectMessageRepository.fetchConversationPageAsync(
        activePublicKey: activePublicKey,
        peerPublicKey: peerPublicKey,
        cursor: cursor,
        limit: pageSize,
        modelContainer: modelContainer
      )
      guard !Task.isCancelled, generation == olderGeneration else { return }

      if !page.items.isEmpty {
        prepend(page.items)
        self.cursor = page.cursor ?? cursor
        if page.exhausted {
          prefetchOlderHistory()
        }
        finishOlderLoad(.available, generation: generation)
        return
      }

      guard !relaysReachedHistoryStart,
        let backfill = historyPrefetch ?? prefetchOlderHistory()
      else {
        finishOlderLoad(.reachedStart, generation: generation)
        return
      }

      let outcome = await backfill.value
      guard !Task.isCancelled, generation == olderGeneration else { return }

      if outcome == .failed {
        finishOlderLoad(.failed, generation: generation)
        return
      }
    }
  }

  /// Relay round trips take seconds, so the next relay page is requested as soon
  /// as the local store is known to be dry rather than when the user reaches it.
  @discardableResult
  private func prefetchOlderHistory() -> Task<MessagingHistoryBackfillOutcome, Never>? {
    if let historyPrefetch { return historyPrefetch }
    guard !relaysReachedHistoryStart, let historyBackfill else { return nil }

    let generation = olderGeneration
    let task = Task { [weak self] () -> MessagingHistoryBackfillOutcome in
      let outcome = await historyBackfill()
      guard let self, generation == olderGeneration else { return outcome }
      historyPrefetch = nil
      if outcome == .reachedHistoryStart {
        relaysReachedHistoryStart = true
      }
      return outcome
    }
    historyPrefetch = task
    return task
  }

  private func finishOlderLoad(_ state: DirectConversationOlderHistoryState, generation: Int) {
    guard generation == olderGeneration else { return }
    olderPageTask = nil
    if olderHistoryState != state { olderHistoryState = state }
  }

  private func replace(with page: DirectMessagePage<DirectMessageItem>) {
    let items = DirectMessageDeduplicator.orderedUnique(page.items)
    if items != visibleItems { visibleItems = items }
    visibleKeys = Set(visibleItems.map(\.dedupeKey))
    cursor = page.cursor
    cancelOlderLoad()
    if page.exhausted {
      prefetchOlderHistory()
    }
  }

  /// Inbox revisions refresh an empty chat repeatedly while other peers' pages
  /// arrive; keep the running search instead of restarting it each time.
  private func searchHistoryForEmptyConversation() {
    guard olderPageTask == nil else { return }
    guard !relaysReachedHistoryStart, historyBackfill != nil else {
      if olderHistoryState != .reachedStart { olderHistoryState = .reachedStart }
      return
    }
    guard olderHistoryState != .failed else { return }
    loadOlder()
  }

  private func cancelOlderLoad() {
    olderGeneration += 1
    olderPageTask?.cancel()
    olderPageTask = nil
    historyPrefetch = nil
    if olderHistoryState != .available { olderHistoryState = .available }
  }

  private func prepend(_ items: [DirectMessageItem]) {
    visibleItems = DirectMessageDeduplicator.orderedUnique(items + visibleItems)
    visibleKeys = Set(visibleItems.map(\.dedupeKey))
  }

  private func resetKeepingScope() {
    loadGeneration += 1
    latestPageTask?.cancel()
    latestPageTask = nil
    visibleItems.removeAll()
    visibleKeys.removeAll()
    cursor = nil
    hasLoadedInitialPage = false
    isLoadingInitial = false
    relaysReachedHistoryStart = false
    cancelOlderLoad()
  }

  private enum LatestPageMode: Equatable {
    case bootstrap
    case refresh
  }

  private func requestLatestPage(
    modelContainer: ModelContainer,
    activePublicKey: String,
    peerPublicKey: String,
    mode: LatestPageMode
  ) {
    loadGeneration += 1
    let generation = loadGeneration
    let limit = initialPageSize
    latestPageTask?.cancel()
    if visibleItems.isEmpty {
      isLoadingInitial = true
    }

    latestPageTask = Task { [weak self] in
      let page = await DirectMessageRepository.fetchConversationPageAsync(
        activePublicKey: activePublicKey,
        peerPublicKey: peerPublicKey,
        cursor: nil,
        limit: limit,
        modelContainer: modelContainer
      )

      guard let self,
        !Task.isCancelled,
        generation == loadGeneration,
        self.activePublicKey == activePublicKey,
        self.peerPublicKey == peerPublicKey
      else {
        return
      }

      latestPageTask = nil
      // `@Published` notifies on every assignment, equal values included, and each
      // notification re-renders the whole conversation.
      defer {
        if !hasLoadedInitialPage { hasLoadedInitialPage = true }
        if isLoadingInitial { isLoadingInitial = false }
      }

      if mode == .bootstrap, !visibleItems.isEmpty {
        return
      }

      guard !visibleItems.isEmpty else {
        if page.items.isEmpty {
          searchHistoryForEmptyConversation()
        } else {
          replace(with: page)
        }
        return
      }

      if DirectMessageWindowMerger.shouldReplaceVisibleWindow(
        visible: visibleItems,
        latest: page.items
      ) {
        replace(with: page)
        return
      }

      let refreshed = DirectMessageWindowMerger.refreshing(
        visible: visibleItems,
        latest: page.items
      )
      guard refreshed != visibleItems else { return }
      visibleItems = refreshed
      visibleKeys = Set(visibleItems.map(\.dedupeKey))
    }
  }
}

@MainActor
final class MessagingInboxController: ObservableObject {
  @Published private(set) var visibleConversations: [DirectConversationItem] = []
  @Published private(set) var profilesByPublicKey: [String: UserProfileSnapshot] = [:]
  @Published private(set) var isLoadingInitial = false

  private var modelContainer: ModelContainer?
  private weak var nostrData: NostrData?
  private var profileObserverID: UUID?
  private var activePublicKey: String?
  private var refreshTask: Task<Void, Never>?
  private var profileRefreshTask: Task<Void, Never>?
  private var profileHydrationTask: Task<Void, Never>?
  private var refreshGeneration = 0
  private var profileRefreshGeneration = 0
  private let fetchLimit = 800

  func configure(
    modelContainer: ModelContainer,
    nostrData: NostrData,
    activePublicKey: String
  ) {
    let scopeChanged = self.activePublicKey != activePublicKey
    self.modelContainer = modelContainer
    self.activePublicKey = activePublicKey
    observeProfilesIfNeeded(nostrData: nostrData)

    if scopeChanged {
      refreshGeneration += 1
      profileRefreshGeneration += 1
      refreshTask?.cancel()
      profileRefreshTask?.cancel()
      profileHydrationTask?.cancel()
      visibleConversations.removeAll()
      profilesByPublicKey.removeAll()
    }

    refreshFromCache()
  }

  func reset() {
    refreshGeneration += 1
    profileRefreshGeneration += 1
    refreshTask?.cancel()
    profileRefreshTask?.cancel()
    profileHydrationTask?.cancel()
    refreshTask = nil
    profileRefreshTask = nil
    profileHydrationTask = nil
    modelContainer = nil
    activePublicKey = nil
    isLoadingInitial = false
    visibleConversations.removeAll()
    profilesByPublicKey.removeAll()
  }

  func refreshFromCache() {
    guard let modelContainer,
      let activePublicKey
    else {
      return
    }

    refreshGeneration += 1
    let generation = refreshGeneration
    let limit = fetchLimit
    refreshTask?.cancel()
    if visibleConversations.isEmpty {
      isLoadingInitial = true
    }

    refreshTask = Task { [weak self] in
      let conversations = await DirectMessageRepository.fetchConversationSummariesAsync(
        activePublicKey: activePublicKey,
        limit: limit,
        modelContainer: modelContainer
      )

      guard let self,
        !Task.isCancelled,
        generation == refreshGeneration,
        self.activePublicKey == activePublicKey
      else {
        return
      }

      refreshTask = nil
      isLoadingInitial = false
      visibleConversations = conversations
      refreshProfiles()
      hydrateConversationProfiles()
    }
  }

  func profile(for publicKey: String) -> UserProfileSnapshot? {
    profilesByPublicKey[publicKey]
  }

  private func observeProfilesIfNeeded(nostrData: NostrData) {
    guard profileObserverID == nil else { return }

    self.nostrData = nostrData
    profileObserverID = nostrData.observePersistedProfiles { [weak self] in
      Task { @MainActor in
        self?.refreshProfiles()
      }
    }
  }

  private func refreshProfiles() {
    guard let modelContainer, let activePublicKey else {
      profilesByPublicKey.removeAll()
      return
    }
    let publicKeys = Set(visibleConversations.map(\.peerPublicKey))
    profileRefreshGeneration += 1
    let generation = profileRefreshGeneration
    profileRefreshTask?.cancel()

    profileRefreshTask = Task { [weak self] in
      let profiles = await UserProfileSnapshotRepository.fetchAsync(
        publicKeys: publicKeys,
        modelContainer: modelContainer
      )

      guard let self,
        !Task.isCancelled,
        generation == profileRefreshGeneration,
        self.activePublicKey == activePublicKey
      else {
        return
      }

      profileRefreshTask = nil
      profilesByPublicKey = profiles
    }
  }

  private func hydrateConversationProfiles() {
    guard let nostrData, let activePublicKey else { return }

    let publicKeys = Array(
      visibleConversations
        .prefix(ProfileMetadataBatchFetcher.maximumPublicKeys)
        .map(\.peerPublicKey)
    )
    guard !publicKeys.isEmpty else { return }

    profileHydrationTask?.cancel()
    profileHydrationTask = Task { [weak self, weak nostrData] in
      guard let nostrData else { return }
      await ProfileMetadataHydrator.shared.hydrate(
        publicKeys: publicKeys,
        nostrData: nostrData
      )

      guard let self,
        !Task.isCancelled,
        self.activePublicKey == activePublicKey
      else {
        return
      }
      profileHydrationTask = nil
      refreshProfiles()
    }
  }

  deinit {
    guard let profileObserverID else { return }
    let nostrData = nostrData
    Task { @MainActor in
      nostrData?.removePersistedProfileObserver(profileObserverID)
    }
  }
}

@Model
final class RMessagingOfficialInboxCursor {
  @Attribute(.unique) var id: String
  var recipientPublicKey: String
  var endpoint: String
  var sequence: Int64

  init(recipientPublicKey: String, endpoint: String, sequence: Int64) {
    self.id = "\(recipientPublicKey)|\(endpoint)"
    self.recipientPublicKey = recipientPublicKey
    self.endpoint = endpoint
    self.sequence = sequence
  }
}

@Model
final class RMessagingRelayCheckpoint {
  @Attribute(.unique) var id: String
  var recipientPublicKey: String
  var relayURL: String
  var lastSuccessfulSyncAt: Date

  init(
    recipientPublicKey: String,
    relayURL: String,
    lastSuccessfulSyncAt: Date
  ) {
    self.id = Self.checkpointID(
      recipientPublicKey: recipientPublicKey,
      relayURL: relayURL
    )
    self.recipientPublicKey = recipientPublicKey
    self.relayURL = relayURL
    self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
  }

  static func checkpointID(recipientPublicKey: String, relayURL: String) -> String {
    // Earlier cursors could record a refusal as successful coverage.
    "eose|\(recipientPublicKey.lowercased())|\(relayURL)"
  }
}

@Model
final class RMessagingHistoryCursor {
  @Attribute(.unique) var id: String
  var recipientPublicKey: String
  var relayURL: String
  var until: Date
  var reachedHistoryStart: Bool

  init(
    recipientPublicKey: String,
    relayURL: String,
    until: Date,
    reachedHistoryStart: Bool = false
  ) {
    self.id = Self.cursorID(recipientPublicKey: recipientPublicKey, relayURL: relayURL)
    self.recipientPublicKey = recipientPublicKey
    self.relayURL = relayURL
    self.until = until
    self.reachedHistoryStart = reachedHistoryStart
  }

  static func cursorID(recipientPublicKey: String, relayURL: String) -> String {
    "eose|\(recipientPublicKey.lowercased())|\(relayURL)"
  }
}

@Model
final class RMessagingGiftWrapReceipt {
  @Attribute(.unique) var id: String
  var giftWrapEventID: String
  var recipientPublicKey: String
  var createdAt: Date
  var rumorID: String?
  var lastOpenAttemptVersion: Int?
  var relayURLsText: String

  init(
    giftWrapEventID: String,
    recipientPublicKey: String,
    createdAt: Date,
    rumorID: String?,
    relayURLs: [String],
    lastOpenAttemptVersion: Int? = nil
  ) {
    self.id = Self.receiptID(
      recipientPublicKey: recipientPublicKey,
      giftWrapEventID: giftWrapEventID
    )
    self.giftWrapEventID = giftWrapEventID
    self.recipientPublicKey = recipientPublicKey
    self.createdAt = createdAt
    self.rumorID = rumorID
    self.lastOpenAttemptVersion = lastOpenAttemptVersion
    self.relayURLsText = Self.encodedRelayURLs(relayURLs)
  }

  static func receiptID(recipientPublicKey: String, giftWrapEventID: String) -> String {
    "\(recipientPublicKey.lowercased())|\(giftWrapEventID.lowercased())"
  }

  var relayURLs: [String] {
    get {
      relayURLsText
        .components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    }
    set {
      relayURLsText = Self.encodedRelayURLs(newValue)
    }
  }

  private static func encodedRelayURLs(_ values: [String]) -> String {
    var seen = Set<String>()
    return values
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
      .joined(separator: "\n")
  }
}

@Model
class RDirectMessage {
  @Attribute(.unique) var id: String
  var rumorId: String = ""
  var conversationID: String
  var peerPubkey: String = ""
  var senderPublicKey: String
  var recipientPublicKey: String
  var content: String
  var createdAt: Date
  var isFromCurrentUser: Bool = false
  var deliveryState: String
  var errorMessage: String?
  var wrapEventIdsText: String = ""
  var relayURLsText: String = ""
  var protocolKind: String
  var eventKind: Int = 14
  var attachmentJSON: String = ""
  var localAttachmentJSON: String = ""

  init(
    id: String,
    rumorId: String = "",
    conversationID: String,
    peerPubkey: String = "",
    senderPublicKey: String,
    recipientPublicKey: String,
    content: String,
    createdAt: Date,
    isFromCurrentUser: Bool = false,
    deliveryState: String = "sent",
    errorMessage: String? = nil,
    wrapEventIds: [String] = [],
    relayURLs: [String] = [],
    protocolKind: String = MessagingProtocolKind.nip17.rawValue,
    eventKind: Int = 14,
    attachment: MessagingFileAttachment? = nil,
    localAttachment: MessagingLocalAttachment? = nil
  ) {
    self.id = id
    self.rumorId = rumorId.isEmpty ? id : rumorId
    self.conversationID = conversationID
    self.peerPubkey = peerPubkey
    self.senderPublicKey = senderPublicKey
    self.recipientPublicKey = recipientPublicKey
    self.content = content
    self.createdAt = createdAt
    self.isFromCurrentUser = isFromCurrentUser
    self.deliveryState = deliveryState
    self.errorMessage = errorMessage
    self.wrapEventIdsText = Self.encodedWrapEventIds(wrapEventIds)
    self.relayURLsText = Self.encodedRelayURLs(relayURLs)
    self.protocolKind = protocolKind
    self.eventKind = eventKind
    self.attachmentJSON = Self.encodedAttachment(attachment)
    self.localAttachmentJSON = Self.encodedLocalAttachment(localAttachment)
  }

  var wrapEventIds: [String] {
    get {
      wrapEventIdsText
        .components(separatedBy: " ")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    }
    set {
      wrapEventIdsText = Self.encodedWrapEventIds(newValue)
    }
  }

  var attachment: MessagingFileAttachment? {
    get {
      guard !attachmentJSON.isEmpty,
        let data = attachmentJSON.data(using: .utf8)
      else {
        return nil
      }
      return try? JSONDecoder().decode(MessagingFileAttachment.self, from: data)
    }
    set {
      attachmentJSON = Self.encodedAttachment(newValue)
      eventKind = newValue == nil ? 14 : MessagingFileAttachment.eventKind
    }
  }

  var relayURLs: [String] {
    get {
      relayURLsText
        .components(separatedBy: "\n")
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    }
    set {
      relayURLsText = Self.encodedRelayURLs(newValue)
    }
  }

  var localAttachment: MessagingLocalAttachment? {
    get {
      guard !localAttachmentJSON.isEmpty,
        let data = localAttachmentJSON.data(using: .utf8)
      else {
        return nil
      }
      return try? JSONDecoder().decode(MessagingLocalAttachment.self, from: data)
    }
    set {
      localAttachmentJSON = Self.encodedLocalAttachment(newValue)
    }
  }

  private static func encodedWrapEventIds(_ ids: [String]) -> String {
    var seen = Set<String>()
    return ids
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0).inserted }
      .joined(separator: " ")
  }

  private static func encodedRelayURLs(_ relayURLs: [String]) -> String {
    var seen = Set<String>()
    return relayURLs
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { relayURL in
        !relayURL.isEmpty && seen.insert(relayURL.lowercased()).inserted
      }
      .joined(separator: "\n")
  }

  private static func encodedAttachment(_ attachment: MessagingFileAttachment?) -> String {
    guard let attachment,
      let data = try? JSONEncoder().encode(attachment),
      let value = String(data: data, encoding: .utf8)
    else {
      return ""
    }
    return value
  }

  private static func encodedLocalAttachment(
    _ attachment: MessagingLocalAttachment?
  ) -> String {
    guard let attachment,
      let data = try? JSONEncoder().encode(attachment),
      let value = String(data: data, encoding: .utf8)
    else {
      return ""
    }
    return value
  }

  static func conversationID(_ firstPublicKey: String, _ secondPublicKey: String) -> String {
    [firstPublicKey, secondPublicKey].sorted().joined(separator: ":")
  }

  func peerPublicKey(for activePublicKey: String) -> String? {
    if senderPublicKey == activePublicKey {
      return recipientPublicKey
    }

    if recipientPublicKey == activePublicKey {
      return senderPublicKey
    }

    guard conversationParticipants.contains(activePublicKey) else { return nil }

    if !peerPubkey.isEmpty, peerPubkey != activePublicKey {
      return peerPubkey
    }

    return conversationParticipants.first { $0 != activePublicKey }
  }

  private var conversationParticipants: [String] {
    conversationID.split(separator: ":").map(String.init)
  }
}
