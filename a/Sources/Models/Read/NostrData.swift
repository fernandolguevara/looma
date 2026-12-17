/*
 The `NostrData` class is the main data manager for the app, using **SwiftData** for persistence.

 1. **Singleton**: It uses a shared instance (`NostrData.shared`) to manage all data globally.

 2. **SwiftData ModelContainer**: Initializes a `ModelContainer` with all SwiftData models like `RTextNote`, `RUserProfile`, etc., for local storage and queries.

 3. **Stored Relays**: Uses `StoredRelays` (backed by SwiftData) to manage relay information.

 4. **Last Seen Date**: Keeps track of the user's last activity date using `UserDefaults`. The value updates through `updateLastSeenDate()`.

 5. **Relays Management**:
    - `bootstrapRelays()` creates and connects relays.
    - `disconnect()` unsubscribes and disconnects all relays.
    - `reconnect()` reconnects only disconnected relays.
    - `fetchContactList()` subscribes to a contact list for a given public key.

 6. **Previews**: `initPreview()` returns the shared instance for SwiftUI previews.

 In short, `NostrData` centralizes relay connections, persistence, and session state using SwiftData.
 */

import Foundation
import NostrKit
import SwiftData
import SwiftUI

struct MuteListFetchPage: Sendable {
  let events: [MuteListEvent]
  let completedByEOSE: Bool
}

enum HomeLiveCollectionState: Equatable, Sendable {
  case inactive(needsRebase: Bool)
  case collecting
  case saturated(displayCount: Int)
  case refreshing
  case refreshFailed
}

enum HomeLiveAdmissionDecision: Equatable, Sendable {
  case collectBacklog
  case collectRefreshHandoff
  /// Delivered by the Home subscription but not something Home shows (a reply
  /// in a feed without replies). It is still cached for its thread, and it is
  /// never counted as a new post or merged into a refresh.
  case notShownInHome
  case dropDuplicate
  case dropSaturated
  case dropInactive
}

struct HomeLiveAdmissionSnapshot: Equatable, Sendable {
  let state: HomeLiveCollectionState
  let pendingCount: Int
  let latestObservedCursor: Int64?
}

struct HomeLiveAdmissionResult: Sendable {
  let decision: HomeLiveAdmissionDecision
  let snapshot: HomeLiveAdmissionSnapshot
  let shouldNotifyObservers: Bool
}

final class HomeLiveEventAdmission {
  private let lock = NSLock()
  private let capacity: Int
  private let refreshCapacity: Int
  private let staleInterval: TimeInterval
  private var state: HomeLiveCollectionState = .inactive(needsRebase: false)
  private var pendingEventIDs = Set<String>()
  private var refreshItemsByID: [String: FeedItem] = [:]
  private var latestObservedCursor: Int64?
  private var lastDeactivatedAt: Date?
  /// What the active Home scope shows. The relay subscription only selects by
  /// author or term, so without this rule replies would be promised by the
  /// new-posts counter and then dropped by the latest page.
  private var showsItem: (@Sendable (FeedItem) -> Bool)?

  init(
    capacity: Int = 100,
    refreshCapacity: Int = 12,
    staleInterval: TimeInterval = 5 * 60
  ) {
    self.capacity = max(1, capacity)
    self.refreshCapacity = max(1, refreshCapacity)
    self.staleInterval = max(0, staleInterval)
  }

  func activate(now: Date = Date()) -> (snapshot: HomeLiveAdmissionSnapshot, needsRebase: Bool) {
    lock.lock()
    defer { lock.unlock() }

    if case .inactive(let needsRebase) = state {
      let hasGoneStale = lastDeactivatedAt.map {
        now.timeIntervalSince($0) >= staleInterval
      } ?? false
      guard !needsRebase, !hasGoneStale else {
        state = .inactive(needsRebase: true)
        return (makeSnapshot(), true)
      }

      state = pendingEventIDs.count >= capacity
        ? .saturated(displayCount: capacity)
        : .collecting
      lastDeactivatedAt = nil
    }

    return (makeSnapshot(), false)
  }

  func deactivate(now: Date = Date()) -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }

    let needsRebase: Bool
    switch state {
    case .refreshing:
      needsRebase = true
      refreshItemsByID.removeAll(keepingCapacity: true)
    case .inactive(let existingValue):
      needsRebase = existingValue
    case .collecting, .saturated, .refreshFailed:
      needsRebase = false
    }

    if lastDeactivatedAt == nil {
      lastDeactivatedAt = now
    }
    state = .inactive(needsRebase: needsRebase)
    return makeSnapshot()
  }

  func reset(collecting: Bool) -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }

    pendingEventIDs.removeAll(keepingCapacity: true)
    refreshItemsByID.removeAll(keepingCapacity: true)
    latestObservedCursor = nil
    lastDeactivatedAt = nil
    state = collecting ? .collecting : .inactive(needsRebase: false)
    return makeSnapshot()
  }

  func setDisplayRule(_ rule: (@Sendable (FeedItem) -> Bool)?) {
    lock.lock()
    defer { lock.unlock() }
    showsItem = rule
  }

  func beginRefresh() -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }

    refreshItemsByID.removeAll(keepingCapacity: true)
    lastDeactivatedAt = nil
    state = .refreshing
    return makeSnapshot()
  }

  func completeRefresh(
    pageItems: [FeedItem],
    newestCursor: Int64?
  ) -> (items: [FeedItem]?, snapshot: HomeLiveAdmissionSnapshot) {
    lock.lock()
    defer { lock.unlock() }

    // Posts were waiting and no relay returned anything: the page failed, the
    // feed is not current. The backlog and its count stay so Home can say so
    // and the person can try again.
    if pageItems.isEmpty, refreshItemsByID.isEmpty, !pendingEventIDs.isEmpty {
      state = .refreshFailed
      return (nil, makeSnapshot())
    }

    var itemsByID = refreshItemsByID
    for item in pageItems {
      itemsByID[item.id] = item
    }

    let mergedItems = itemsByID.values.sorted(by: Self.sortNewestFirst)
    pendingEventIDs.removeAll(keepingCapacity: true)
    refreshItemsByID.removeAll(keepingCapacity: true)
    lastDeactivatedAt = nil
    if let newestCursor {
      latestObservedCursor = max(latestObservedCursor ?? newestCursor, newestCursor)
    }
    state = .collecting
    return (mergedItems, makeSnapshot())
  }

  func failRefresh() -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }

    refreshItemsByID.removeAll(keepingCapacity: true)
    state = .refreshFailed
    return makeSnapshot()
  }

  func handleMemoryWarning() -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }

    pendingEventIDs.removeAll(keepingCapacity: false)
    refreshItemsByID.removeAll(keepingCapacity: false)
    lastDeactivatedAt = Date()
    state = .inactive(needsRebase: true)
    return makeSnapshot()
  }

  func admit(
    eventID: String,
    createdAt: Int64,
    item: FeedItem?
  ) -> HomeLiveAdmissionResult {
    lock.lock()
    defer { lock.unlock() }

    if let item, let showsItem, !showsItem(item) {
      return HomeLiveAdmissionResult(
        decision: .notShownInHome,
        snapshot: makeSnapshot(),
        shouldNotifyObservers: false
      )
    }

    let previousState = state
    let previousPendingCount = pendingEventIDs.count
    latestObservedCursor = max(latestObservedCursor ?? createdAt, createdAt)

    let decision: HomeLiveAdmissionDecision
    switch state {
    case .collecting:
      if pendingEventIDs.contains(eventID) {
        decision = .dropDuplicate
      } else if pendingEventIDs.count >= capacity {
        state = .saturated(displayCount: capacity)
        decision = .dropSaturated
      } else {
        pendingEventIDs.insert(eventID)
        if pendingEventIDs.count == capacity {
          state = .saturated(displayCount: capacity)
        }
        decision = .collectBacklog
      }

    case .refreshing:
      if refreshItemsByID[eventID] != nil || pendingEventIDs.contains(eventID) {
        decision = .dropDuplicate
      } else if let item, refreshItemsByID.count < refreshCapacity {
        refreshItemsByID[eventID] = item
        decision = .collectRefreshHandoff
      } else {
        decision = .dropSaturated
      }

    case .saturated, .refreshFailed:
      decision = pendingEventIDs.contains(eventID) ? .dropDuplicate : .dropSaturated

    case .inactive:
      state = .inactive(needsRebase: true)
      decision = .dropInactive
    }

    let snapshot = makeSnapshot()
    return HomeLiveAdmissionResult(
      decision: decision,
      snapshot: snapshot,
      shouldNotifyObservers: previousState != snapshot.state
        || previousPendingCount != snapshot.pendingCount
    )
  }

  func snapshot() -> HomeLiveAdmissionSnapshot {
    lock.lock()
    defer { lock.unlock() }
    return makeSnapshot()
  }

  /// Whether the live subscription delivered this event and it is waiting
  /// behind the new-posts counter.
  func isPending(_ eventID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return pendingEventIDs.contains(eventID)
  }

  private func makeSnapshot() -> HomeLiveAdmissionSnapshot {
    HomeLiveAdmissionSnapshot(
      state: state,
      pendingCount: pendingEventIDs.count,
      latestObservedCursor: latestObservedCursor
    )
  }

  private static func sortNewestFirst(_ lhs: FeedItem, _ rhs: FeedItem) -> Bool {
    if lhs.createdAtTimestamp == rhs.createdAtTimestamp {
      return lhs.id < rhs.id
    }
    return lhs.createdAtTimestamp > rhs.createdAtTimestamp
  }
}

/// A quoted event already resolved this session, typed by its role.
enum CachedQuote: Equatable {
  case note(FeedItem)
  case lookupOnly(LookupOnlyEvent)
}

class NostrData: ObservableObject {

  static let lastSeenDefaultsKey = "lastSeenDefaultsKey"
  static let networkEnabledDefaultsKey = "networkEnabledDefaultsKey"
  static let localStoreSchemaVersionDefaultsKey = "localStoreSchemaVersionDefaultsKey"
  static let localStoreSchemaVersion = 6
  static let recommendedRelayURLs = [
    "wss://nos.lol",
    "wss://relay.damus.io",
  ]

  @Published private(set) var isNetworkEnabled =
    UserDefaults.standard.object(forKey: NostrData.networkEnabledDefaultsKey) as? Bool ?? true

  @Published var lastSeenDate = Date(
    timeIntervalSince1970: Double(
      UserDefaults.standard.integer(forKey: NostrData.lastSeenDefaultsKey)))

  @ObservedObject var storedRelays: StoredRelays

  var nostrRelays: [NostrRelay] = []
  private var previewRelayURL: String?
  private var contactListFetchDates: [String: Date] = [:]
  private var followerRefreshes: [String: FollowerRefreshSession] = [:]
  private var followerRefreshTimeouts: [String: DispatchWorkItem] = [:]
  /// Partial follower sets are written at most once per interval, so a scan
  /// that pages quickly does not rewrite and save the list on every page.
  private var followerCandidatePublishDates: [String: Date] = [:]
  private var followerCandidateFlushPending = Set<String>()
  private let followerCandidatePublishInterval: TimeInterval = 1
  /// A relay that sends no followers page for this long is treated as done.
  private let followerRefreshStallTimeout: TimeInterval = 30
  private var profileTextNoteFetchDates: [String: Date] = [:]
  private var activityFetchDates: [String: Date] = [:]
  private var activeNIP05VerificationKeys = Set<String>()
  private let nip05VerificationGate = NIP05VerificationGate(limit: 3)
  private var textNoteObservers: [UUID: ([PersistedTextNoteSummary]) -> Void] = [:]
  private var resolvedRepostObservers: [UUID: @MainActor (String, FeedItem) -> Void] = [:]
  /// Notes and reposts published from this device, oldest first and bounded:
  /// Home counts them as new posts like those from the live subscription.
  private var locallyPublishedFeedEventIDs: [String] = []
  private let maximumLocallyPublishedFeedEvents = 50
  private var activityObservers: [UUID: ([ActivityItem]) -> Void] = [:]
  private var profileObservers: [UUID: () -> Void] = [:]
  private var homeLiveObservers: [UUID: (HomeLiveAdmissionSnapshot) -> Void] = [:]
  private let homeLiveAdmission = HomeLiveEventAdmission()
  private var textNoteFeedScope: TextNoteFeedScope = .global
  private var homeFeedScope: FeedScope?
  private final class LookedUpTextNote {
    let item: FeedItem
    init(_ item: FeedItem) { self.item = item }
  }
  private let lookedUpTextNotes: NSCache<NSString, LookedUpTextNote> = {
    let cache = NSCache<NSString, LookedUpTextNote>()
    cache.countLimit = 200
    return cache
  }()
  /// A visible unresolved repost can resolve from the note cache before its
  /// persistence batch has inserted the kind 6 shell. Hold that result briefly
  /// and link it as soon as the shell notification arrives.
  private var pendingResolvedRepostOriginals: [String: FeedItem] = [:]
  private let maximumPendingResolvedReposts = 100
  private var visibleZapReceiptEventIDs = Set<String>()
  private var retainedZapReceiptEventIDs: [String] = []
  private let contactListFetchCooldown: TimeInterval = 10
  private let profileTextNoteFetchCooldown: TimeInterval = 15
  private let activityFetchCooldown: TimeInterval = 15
  let modelContainer: ModelContainer
  private lazy var relayPersistenceActor = RelayPersistenceActor(modelContainer: modelContainer)
  private lazy var zapReceiptValidator = ZapReceiptValidator(modelContainer: modelContainer)
  private var profileCacheMaintenanceTask: Task<Void, Never>?
  @MainActor lazy var crewGraph = CrewGraphCoordinator(container: modelContainer)
  static let shared = NostrData()

  private init() {
    if UserDefaults.standard.integer(forKey: NostrData.lastSeenDefaultsKey) == 0 {
      UserDefaults.standard.setValue(
        Timestamp(date: Date.now).timestamp, forKey: NostrData.lastSeenDefaultsKey)
      self.lastSeenDate = Date(
        timeIntervalSince1970: Double(
          UserDefaults.standard.integer(forKey: NostrData.lastSeenDefaultsKey)))
    }

    Self.resetLocalStoreIfNeeded()

    let container = Self.makeModelContainer()
    self.modelContainer = container
    self.storedRelays = StoredRelays(modelContainer: container)

    let persistenceActor = relayPersistenceActor
    Task {
      let removedCount = await persistenceActor.pruneTechnicalTransportTextNotes()
      #if DEBUG
        if removedCount > 0 {
          print("[TextNoteFeedPolicy] removed cached technical notes=\(removedCount)")
        }
      #endif
    }
  }

  private static func resetLocalStoreIfNeeded() {
    let currentVersion = UserDefaults.standard.integer(forKey: localStoreSchemaVersionDefaultsKey)
    guard currentVersion < localStoreSchemaVersion else { return }

    resetLocalSwiftDataStore()
    UserDefaults.standard.set(localStoreSchemaVersion, forKey: localStoreSchemaVersionDefaultsKey)
  }

  private static func makeModelContainer() -> ModelContainer {
    do {
      return try configuredModelContainer()
    } catch {
      print("Failed to create ModelContainer. Resetting local SwiftData store: \(error)")
      resetLocalSwiftDataStore()

      do {
        return try configuredModelContainer()
      } catch {
        fatalError("Failed to create ModelContainer after reset: \(error)")
      }
    }
  }

  private static func configuredModelContainer() throws -> ModelContainer {
    try ModelContainer(
      for: RTextNote.self,
      RUserProfile.self,
      RContactList.self,
      RCrewSnapshot.self,
      RReaction.self,
      RZapReceipt.self,
      RRepost.self,
      RFollowNotification.self,
      RDirectMessage.self,
      RMessagingRelayCheckpoint.self,
      RMessagingOfficialInboxCursor.self,
      RMessagingHistoryCursor.self,
      RMessagingGiftWrapReceipt.self,
      RPublishedRelayObservation.self,
      RThreadEvent.self,
      VerseWatcher.self,
      RelayItem.self,
      AppConsole.self,
      SwiftDataEvent.self,
      PendingPost.self
    )
  }

  private static func resetLocalSwiftDataStore() {
    let fileManager = FileManager.default
    let storeExtensions = Set(["store", "sqlite"])
    let storeSuffixes = ["-shm", "-wal"]

    let roots = [
      fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
      fileManager.urls(for: .documentDirectory, in: .userDomainMask).first,
      fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first,
    ].compactMap { $0 }

    for root in roots {
      guard let files = try? fileManager.contentsOfDirectory(
        at: root,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
      ) else {
        continue
      }

      for file in files where shouldDeleteSwiftDataStoreFile(file) {
        try? fileManager.removeItem(at: file)
      }
    }

    func shouldDeleteSwiftDataStoreFile(_ url: URL) -> Bool {
      let extensionMatches = storeExtensions.contains(url.pathExtension.lowercased())
      let suffixMatches = storeSuffixes.contains { url.lastPathComponent.hasSuffix($0) }
      return extensionMatches || suffixMatches
    }
  }

  func initPreview() -> NostrData {
    //        userProfiles = [UserProfile.preview]
    //        textNotes = [TextNote.preview]
    return .shared
  }

  func setNetworkEnabled(_ isEnabled: Bool) {
    guard isNetworkEnabled != isEnabled else { return }

    isNetworkEnabled = isEnabled
    UserDefaults.standard.set(isEnabled, forKey: Self.networkEnabledDefaultsKey)

    if isEnabled {
      bootstrapConfiguredRelays()
    } else {
      disconnect()
    }
  }

  func toggleNetworkEnabled() {
    setNetworkEnabled(!isNetworkEnabled)
  }

  @MainActor
  func scheduleProfileCacheMaintenance(protecting publicKeys: Set<String>) {
    guard profileCacheMaintenanceTask == nil else { return }

    let maintenance = ProfileCacheMaintenance(modelContainer: modelContainer)
    profileCacheMaintenanceTask = Task { @MainActor [weak self] in
      let result = await maintenance.prune(protecting: publicKeys)

      #if DEBUG
        if let errorDescription = result.errorDescription {
          print("[ProfileCache] maintenance failed error=\(errorDescription)")
        } else {
          print(
            "[ProfileCache] before=\(result.profilesBefore) empty=\(result.emptyProfilesBefore) protected=\(result.protectedProfiles) deletedEmpty=\(result.deletedEmptyProfiles) deletedHydrated=\(result.deletedHydratedProfiles) after=\(result.profilesAfter)"
          )
        }
      #endif

      self?.profileCacheMaintenanceTask = nil
    }
  }

  func bootstrapRelays(relay: String) {
    guard isNetworkEnabled else { return }

    guard let normalizedRelay = storedRelays.normalizedRelayAddress(relay) else {
      return
    }

    if let existingRelay = nostrRelays.first(where: { $0.urlString == normalizedRelay }) {
      // A relay waiting out its backoff reconnects on its own schedule; asking
      // again here would cancel the wait and defeat the retry budget.
      if !existingRelay.connected && !existingRelay.isAwaitingReconnect {
        existingRelay.connect()
      }
      return
    }

    let nostrRelay = NostrRelay(
      urlString: normalizedRelay,
      modelContainer: modelContainer,
      persistenceActor: relayPersistenceActor,
      zapReceiptValidator: zapReceiptValidator,
      homeLiveAdmission: { [weak self] eventID, createdAt, item in
        self?.admitHomeLiveEvent(eventID: eventID, createdAt: createdAt, item: item)
          ?? HomeLiveAdmissionResult(
            decision: .dropInactive,
            snapshot: HomeLiveAdmissionSnapshot(
              state: .inactive(needsRebase: true),
              pendingCount: 0,
              latestObservedCursor: createdAt
            ),
            shouldNotifyObservers: false
          )
      }
    )
    nostrRelay.setTextNoteFeedScope(textNoteFeedScope)
    nostrRelay.setZapReceiptEventIDs(currentZapReceiptEventIDs)
    nostrRelay.onTextNotesPersisted = { [weak self] summaries in
      self?.notifyPersistedTextNotes(summaries)
    }
    nostrRelay.onActivityItemsPersisted = { [weak self] items in
      self?.notifyPersistedActivityItems(items)
    }
    nostrRelay.onProfilesPersisted = { [weak self] in
      self?.notifyPersistedProfiles()
    }
    nostrRelay.onFollowersPage = { [weak self] ownerPublicKey, refreshID, publicKeys, isFinished in
      self?.recordFollowersPage(
        publicKeys,
        for: ownerPublicKey,
        refreshID: refreshID,
        from: normalizedRelay,
        isFinished: isFinished
      )
    }
    self.nostrRelays.append(nostrRelay)
    nostrRelay.connect()
  }

  func setPreviewRelayEnabled(_ isEnabled: Bool) {
    if isEnabled {
      guard let relay = Self.recommendedRelayURLs.first else { return }
      guard let normalizedRelay = storedRelays.normalizedRelayAddress(relay) else { return }

      previewRelayURL = normalizedRelay
      guard isNetworkEnabled else { return }
      bootstrapConfiguredRelays()
      return
    }

    guard let previewRelayURL else { return }
    self.previewRelayURL = nil

    guard !storedRelays.activeRelayAddresses.contains(previewRelayURL) else { return }
    disconnectRelay(urlString: previewRelayURL)
  }

  func bootstrapConfiguredRelays() {
    guard isNetworkEnabled else { return }

    storedRelays.loadData()

    let targetRelayURLs = effectiveRelayURLs()

    for relay in targetRelayURLs {
      bootstrapRelays(relay: relay)
    }

    for relay in nostrRelays where !targetRelayURLs.contains(relay.urlString) {
      relay.disconnect()
    }
  }

  func disconnect() {
    for relay in nostrRelays {
      relay.disconnect()
    }
  }

  func reconnect() {
    guard isNetworkEnabled else { return }

    storedRelays.loadData()

    let targetRelayURLs = effectiveRelayURLs()
    guard !targetRelayURLs.isEmpty else {
      disconnect()
      return
    }

    for relayAddress in targetRelayURLs {
      bootstrapRelays(relay: relayAddress)
    }

    for relay in nostrRelays {
      if targetRelayURLs.contains(relay.urlString) {
        if !relay.connected {
          relay.connect()
        }
      } else {
        relay.disconnect()
      }
    }
  }

  func disconnectRelay(urlString: String) {
    guard let relay = nostrRelays.first(where: { $0.urlString == urlString }) else {
      return
    }

    relay.disconnect()
  }

  private func effectiveRelayURLs() -> Set<String> {
    let activeRelayURLs = Set(storedRelays.activeRelayAddresses)
    guard activeRelayURLs.isEmpty else {
      return activeRelayURLs
    }

    guard let previewRelayURL else {
      return []
    }

    return [previewRelayURL]
  }

  /// `rescanFollowers` asks every relay for all followers again, for a person
  /// who explicitly refreshes a profile instead of waiting for the weekly scan.
  func fetchContactList(
    forPublicKey publicKey: String,
    force: Bool = false,
    rescanFollowers: Bool = false
  ) {
    guard isNetworkEnabled else { return }

    bootstrapConfiguredRelays()
    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    guard !relays.isEmpty else { return }

    let now = Date()
    if !force,
      let lastFetchDate = contactListFetchDates[publicKey],
      now.timeIntervalSince(lastFetchDate) < contactListFetchCooldown
    {
      return
    }

    contactListFetchDates[publicKey] = now

    let relayURLs = relays.compactMap { URL(string: $0.urlString) }
    Task { @MainActor [modelContainer] in
      _ = await NIP02FollowListCoordinator.shared.refresh(
        publicKey: publicKey,
        relayURLs: relayURLs,
        modelContainer: modelContainer
      )
      for relay in self.nostrRelays {
        relay.refreshProfileSubscription()
      }
    }

    let followers = startFollowerRefreshIfNeeded(
      for: publicKey,
      relays: relays,
      now: now,
      force: force,
      rescan: rescanFollowers
    )
    for relay in relays {
      relay.subscribeContactList(
        forPublicKey: publicKey,
        followers: followers,
        includeFollowing: false
      )
    }
  }

  private func startFollowerRefreshIfNeeded(
    for publicKey: String,
    relays: [NostrRelay],
    now: Date,
    force: Bool,
    rescan: Bool
  ) -> NostrRelay.FollowersRequest? {
    guard followerRefreshes[publicKey] == nil else { return nil }

    let contactList = storedContactList(for: publicKey, in: ModelContext(modelContainer))
    let plan = rescan
      ? .full
      : FollowerRefreshPlan.plan(
        refreshedAt: contactList?.followedByRefreshedAt,
        fullScanAt: contactList?.followedByFullScanAt,
        now: now,
        force: force
      )
    let since: Date?
    switch plan {
    case .skip:
      return nil
    case .incremental(let date):
      since = date
    case .full:
      since = nil
    }

    let session = FollowerRefreshSession(
      startedAt: now,
      isFullScan: since == nil,
      relayURLs: Set(relays.map(\.urlString))
    )
    followerRefreshes[publicKey] = session
    armFollowerRefreshTimeout(for: publicKey, refreshID: session.id)
    return NostrRelay.FollowersRequest(refreshID: session.id, since: since)
  }

  private func recordFollowersPage(
    _ publicKeys: Set<String>,
    for ownerPublicKey: String,
    refreshID: UUID,
    from relayURL: String,
    isFinished: Bool
  ) {
    guard var session = followerRefreshes[ownerPublicKey], session.id == refreshID else { return }
    session.record(publicKeys, from: relayURL, isFinished: isFinished)
    followerRefreshes[ownerPublicKey] = session

    if session.isComplete {
      finishFollowerRefresh(for: ownerPublicKey, timedOut: false)
      return
    }
    armFollowerRefreshTimeout(for: ownerPublicKey, refreshID: refreshID)

    // Publish each discovered identity set together with its count so the
    // profile becomes useful immediately without exposing a count that opens
    // an empty list. Completion below still reconciles the final snapshot.
    guard !session.publicKeys.isEmpty else { return }
    publishFollowerCandidatesThrottled(for: ownerPublicKey, refreshID: refreshID)
  }

  /// Publishes immediately when the interval has elapsed; otherwise schedules
  /// one trailing write, so the last pages of a burst are never left unwritten.
  private func publishFollowerCandidatesThrottled(for ownerPublicKey: String, refreshID: UUID) {
    if let lastPublish = followerCandidatePublishDates[ownerPublicKey],
      Date().timeIntervalSince(lastPublish) < followerCandidatePublishInterval
    {
      guard followerCandidateFlushPending.insert(ownerPublicKey).inserted else { return }
      let flush = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.followerCandidateFlushPending.remove(ownerPublicKey)
        guard self.followerRefreshes[ownerPublicKey]?.id == refreshID else { return }
        self.publishFollowerCandidates(for: ownerPublicKey)
      }
      DispatchQueue.main.asyncAfter(
        deadline: .now() + followerCandidatePublishInterval,
        execute: flush
      )
      return
    }
    publishFollowerCandidates(for: ownerPublicKey)
  }

  private func publishFollowerCandidates(for ownerPublicKey: String) {
    guard let session = followerRefreshes[ownerPublicKey], !session.publicKeys.isEmpty else {
      return
    }
    followerCandidatePublishDates[ownerPublicKey] = Date()
    let context = ModelContext(modelContainer)
    let contactList = storedOrInsertedContactList(for: ownerPublicKey, in: context)
    contactList.mergeFollowerCandidates(session.publicKeys, in: context)
    try? context.save()
  }

  private func finishFollowerRefresh(for ownerPublicKey: String, timedOut: Bool) {
    followerRefreshTimeouts.removeValue(forKey: ownerPublicKey)?.cancel()
    followerCandidatePublishDates.removeValue(forKey: ownerPublicKey)
    guard let session = followerRefreshes.removeValue(forKey: ownerPublicKey) else { return }

    let context = ModelContext(modelContainer)
    let contactList = storedOrInsertedContactList(for: ownerPublicKey, in: context)
    // Followers missing from a scan that did not hear back from every relay
    // may still follow through that relay, so they are kept.
    contactList.applyFollowers(
      session.publicKeys,
      replacingKnownFollowers: session.isFullScan && !timedOut,
      refreshedAt: session.startedAt,
      isFullScan: session.isFullScan,
      in: context
    )
    do {
      try context.save()
    } catch {
      print("Error saving followers: \(error)")
    }
    for relay in nostrRelays {
      relay.refreshProfileSubscription()
    }
  }

  private func armFollowerRefreshTimeout(for ownerPublicKey: String, refreshID: UUID) {
    followerRefreshTimeouts[ownerPublicKey]?.cancel()
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, self.followerRefreshes[ownerPublicKey]?.id == refreshID else { return }
      self.finishFollowerRefresh(for: ownerPublicKey, timedOut: true)
    }
    followerRefreshTimeouts[ownerPublicKey] = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + followerRefreshStallTimeout, execute: timeout)
  }

  private func storedContactList(for publicKey: String, in context: ModelContext) -> RContactList? {
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == publicKey }
    )
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  private func storedOrInsertedContactList(for publicKey: String, in context: ModelContext) -> RContactList {
    if let contactList = storedContactList(for: publicKey, in: context) {
      return contactList
    }
    let contactList = RContactList.createEmpty(withPublicKey: publicKey)
    context.insert(contactList)
    return contactList
  }

  func fetchTextNotes(forPublicKey publicKey: String, force: Bool = false) {
    guard isNetworkEnabled else { return }

    let now = Date()
    if !force,
      let lastFetchDate = profileTextNoteFetchDates[publicKey],
      now.timeIntervalSince(lastFetchDate) < profileTextNoteFetchCooldown
    {
      return
    }

    profileTextNoteFetchDates[publicKey] = now
    bootstrapConfiguredRelays()

    for relay in nostrRelays {
      relay.subscribeProfileTextNotes(forPublicKey: publicKey)
    }
  }

  func updateVisibleZapReceiptTargets(_ eventIDs: Set<String>) {
    guard visibleZapReceiptEventIDs != eventIDs else { return }
    visibleZapReceiptEventIDs = eventIDs
    synchronizeZapReceiptTargets()
  }

  func requestZapReceipts(forEventID eventID: String) {
    let normalizedID = eventID.lowercased()
    guard normalizedID.count == 64, hex_decode(normalizedID)?.count == 32 else { return }

    retainedZapReceiptEventIDs.removeAll { $0 == normalizedID }
    retainedZapReceiptEventIDs.append(normalizedID)
    if retainedZapReceiptEventIDs.count > 100 {
      retainedZapReceiptEventIDs.removeFirst(retainedZapReceiptEventIDs.count - 100)
    }
    synchronizeZapReceiptTargets()
  }

  private var currentZapReceiptEventIDs: Set<String> {
    visibleZapReceiptEventIDs.union(retainedZapReceiptEventIDs)
  }

  private func synchronizeZapReceiptTargets() {
    guard isNetworkEnabled else { return }
    bootstrapConfiguredRelays()
    let eventIDs = currentZapReceiptEventIDs
    for relay in nostrRelays {
      relay.setZapReceiptEventIDs(eventIDs)
    }
  }

  /// Synchronous and memory-only so a reused feed cell can measure a quote
  /// before its lookup task starts, without fetching SwiftData during layout.
  func rememberedTextNote(eventID: String) -> FeedItem? {
    lookedUpTextNotes.object(forKey: eventID as NSString)?.item
  }

  func rememberTextNote(_ item: FeedItem) {
    lookedUpTextNotes.setObject(LookedUpTextNote(item), forKey: item.eventId as NSString)
  }

  /// Eviction, as under memory pressure. A card that already resolved keeps
  /// its content without the cache; tests use this to prove it.
  func forgetTextNote(eventID: String) {
    lookedUpTextNotes.removeObject(forKey: eventID as NSString)
  }

  /// What a quote of `reference` already resolved to this session, from
  /// memory only, routed like the lookup: a reference that names a
  /// lookup-only kind is that event; otherwise a note, and, when the
  /// reference names no kind and no note is remembered, a lookup-only event.
  @MainActor
  func cachedQuote(for reference: NostrEventReference) -> CachedQuote? {
    if let kind = reference.kind, LookupOnlyEventKind.contains(kind) {
      return EmbeddedEventLookup.cachedLookupOnlyEvent(for: reference).map(CachedQuote.lookupOnly)
    }
    if let item = rememberedTextNote(eventID: reference.id) {
      return .note(item)
    }
    guard reference.kind == nil else { return nil }
    return EmbeddedEventLookup.cachedLookupOnlyEvent(for: reference).map(CachedQuote.lookupOnly)
  }

  /// A note by id: the caches, the device's event store, then this device's
  /// relays, then, like the thread screen, the reference's relay hints and its
  /// author's write relays. A note found on those external relays is written
  /// to the event store.
  ///
  /// The note is not found only when every relay that was asked finished its
  /// answer without it. Relays that are not connected are not asked; when none
  /// can be asked, or one did not answer in time, it could not be loaded.
  @MainActor
  func lookUpTextNote(
    reference: NostrEventReference,
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<FeedItem> {
    if let item = rememberedTextNote(eventID: reference.id) { return .found(item) }
    if let item = cachedTextNoteEvent(eventID: reference.id) {
      rememberTextNote(item)
      return .found(item)
    }
    if let stored = try? await NostrEventStore.shared.event(id: reference.id),
      stored.kind == .textNote,
      let item = NostrRelay.lookedUpItems([stored], eventID: reference.id).first
    {
      rememberTextNote(item)
      return .found(item)
    }

    guard isNetworkEnabled else { return .couldNotLoad }

    let connected = await lookUpTextNoteOnConnectedRelays(eventID: reference.id)
    if let item = connected.items.first {
      rememberTextNote(item)
      return .found(item)
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    let hintRelayURLs = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    guard allowsExternalRelayReads, reference.publicKey != nil || !hintRelayURLs.isEmpty else {
      return LookupResult(nil, sourceOutcomes: connected.sourceOutcomes)
    }

    let activeRelayURLs = storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let external = await AuthorOutboxLookup.lookUpEvent(
      id: reference.id,
      authorPublicKey: reference.publicKey?.lowercased(),
      hintRelayURLs: hintRelayURLs,
      discoveryRelayURLs: activeRelayURLs,
      excludingRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
    let sourceOutcomes = connected.sourceOutcomes + external.sourceOutcomes
    // An event with this id that is not a note means the note does not exist.
    guard let event = external.event else {
      return LookupResult(nil, sourceOutcomes: sourceOutcomes)
    }
    guard event.kind == .textNote,
      let item = NostrRelay.lookedUpItems([event], eventID: reference.id).first
    else {
      return .notFound
    }
    _ = try? await NostrEventStore.shared.insert([event])
    rememberTextNote(item)
    return .found(item)
  }

  /// Asks every connected relay for the note and collects how each one ended.
  private func lookUpTextNoteOnConnectedRelays(
    eventID: String
  ) async -> (items: [FeedItem], sourceOutcomes: [SourceOutcome]) {
    bootstrapConfiguredRelays()

    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    guard !relays.isEmpty else { return ([], []) }

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var sourceOutcomes: [SourceOutcome] = []
      var itemByID: [String: FeedItem] = [:]

      func relayDidComplete(with page: RelayEventLookupPage) {
        lock.lock()
        for item in page.items where item.id == eventID {
          itemByID[item.id] = item
        }
        sourceOutcomes.append(page.outcome)
        let shouldComplete = sourceOutcomes.count == relays.count
        let items = Array(itemByID.values)
        let outcomes = sourceOutcomes
        lock.unlock()

        guard shouldComplete else { return }

        DispatchQueue.main.async {
          continuation.resume(returning: (items, outcomes))
        }
      }

      for relay in relays {
        relay.subscribeTextNoteEvent(eventID: eventID) { page in
          relayDidComplete(with: page)
        }
      }
    }
  }

  func fetchMuteListEvents(ownerPublicKey: String) async -> MuteListFetchPage {
    guard isNetworkEnabled else {
      return MuteListFetchPage(events: [], completedByEOSE: false)
    }

    storedRelays.loadData()
    let activeAddresses = Set(storedRelays.activeRelayAddresses)
    guard !activeAddresses.isEmpty else {
      return MuteListFetchPage(events: [], completedByEOSE: false)
    }

    for relayAddress in activeAddresses {
      bootstrapRelays(relay: relayAddress)
    }

    let relays = nostrRelays.filter {
      activeAddresses.contains($0.urlString) && ($0.connected || $0.isConnecting)
    }
    guard !relays.isEmpty else {
      return MuteListFetchPage(events: [], completedByEOSE: false)
    }

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var completedCount = 0
      var eventsByID: [String: MuteListEvent] = [:]
      var allRelaysReachedEOSE = true

      func relayDidComplete(with page: RelayMuteListPage) {
        lock.lock()
        for event in page.events
        where event.publicKey == ownerPublicKey && event.kind == 10000
        {
          eventsByID[event.id] = event
        }
        allRelaysReachedEOSE = allRelaysReachedEOSE && page.completedByEOSE
        completedCount += 1
        let shouldComplete = completedCount == relays.count
        let mergedEvents = eventsByID.values.sorted {
          if $0.createdAtTimestamp == $1.createdAtTimestamp {
            return $0.id < $1.id
          }
          return $0.createdAtTimestamp > $1.createdAtTimestamp
        }
        let completedByEOSE = allRelaysReachedEOSE
        lock.unlock()

        guard shouldComplete else { return }
        continuation.resume(
          returning: MuteListFetchPage(
            events: mergedEvents,
            completedByEOSE: completedByEOSE
          )
        )
      }

      for relay in relays {
        relay.subscribeMuteList(ownerPublicKey: ownerPublicKey) { page in
          relayDidComplete(with: page)
        }
      }
    }
  }

  func cachedTextNoteEvent(eventID: String) -> FeedItem? {
    let context = ModelContext(modelContainer)
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1

    guard let textNote = try? context.fetch(descriptor).first else {
      return nil
    }

    guard TextNoteFeedPolicy.accepts(content: textNote.content) else { return nil }
    return FeedItem(textNote: textNote)
  }

  /// Links a lazily resolved original note to an already persisted bare kind
  /// 6 repost. The same summary identity replaces the visible placeholder in
  /// place, so resolving the original never inserts a second feed row.
  @MainActor
  @discardableResult
  func resolvePersistedRepost(eventID repostEventID: String, with original: FeedItem) -> Bool {
    guard original.repost == nil,
      TextNoteFeedPolicy.accepts(content: original.content)
    else {
      return false
    }
    for observer in resolvedRepostObservers.values {
      observer(repostEventID, original)
    }

    let context = ModelContext(modelContainer)
    let storedRepostEventID = repostEventID
    var repostDescriptor = FetchDescriptor<RRepost>(
      predicate: #Predicate { $0.eventId == storedRepostEventID }
    )
    repostDescriptor.fetchLimit = 1

    do {
      guard let repost = try context.fetch(repostDescriptor).first else {
        pendingResolvedRepostOriginals[repostEventID] = original
        while pendingResolvedRepostOriginals.count > maximumPendingResolvedReposts,
          let excessKey = pendingResolvedRepostOriginals.keys.first
        {
          pendingResolvedRepostOriginals.removeValue(forKey: excessKey)
        }
        return true
      }
      guard repost.targetEventId == original.eventId else {
        return false
      }

      let originalEventID = original.eventId
      var noteDescriptor = FetchDescriptor<RTextNote>(
        predicate: #Predicate { $0.eventId == originalEventID }
      )
      noteDescriptor.fetchLimit = 1

      let textNote: RTextNote
      if let existing = try context.fetch(noteDescriptor).first {
        textNote = existing
      } else {
        textNote = RTextNote(
          eventId: original.eventId,
          publicKey: original.pubkey,
          content: original.content,
          createdAt: original.eventCreatedAt,
          userProfile: profile(for: original.pubkey, in: context),
          rootEventId: original.rootEventId ?? "",
          replyEventId: original.replyTo ?? "",
          isSensitiveContent: original.isSensitiveContent,
          sensitiveContentReason: original.sensitiveContentReason,
          taggedHashtagsText: original.hashtags.joined(separator: " ")
        )
        context.insert(textNote)
      }

      repost.targetTextNote = textNote
      repost.targetPublicKey = textNote.publicKey
      try context.save()

      notifyPersistedTextNotes([
        PersistedTextNoteSummary(
          id: repost.eventId,
          eventId: textNote.eventId,
          publicKey: textNote.publicKey,
          content: textNote.content,
          createdAt: repost.createdAt,
          eventCreatedAt: textNote.createdAt,
          replyEventId: textNote.replyEventId.isEmpty ? nil : textNote.replyEventId,
          hashtags: textNote.taggedHashtags,
          isSensitiveContent: textNote.isSensitiveContent,
          sensitiveContentReason: textNote.sensitiveContentReason,
          origin: .historicalRelay,
          repost: FeedRepost(repost: repost),
          eventTags: textNote.eventTags
        )
      ])
      return true
    } catch {
      print("Error resolving repost original: \(error)")
      return false
    }
  }

  @MainActor
  @discardableResult
  func persistPublishedRepost(
    _ repostEvent: Event,
    originalEventID: String,
    originalPublicKey: String,
    originalContent: String,
    originalCreatedAt: Date,
    originalIsSensitiveContent: Bool,
    originalSensitiveContentReason: String
  ) -> Bool {
    rememberLocallyPublishedFeedEvent(repostEvent.id)
    RelayEventIngester.shared.submit(repostEvent)
    let context = ModelContext(modelContainer)
    let targetEventID = originalEventID
    var noteDescriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    noteDescriptor.fetchLimit = 1

    do {
      let textNote: RTextNote
      if let existingNote = try context.fetch(noteDescriptor).first {
        textNote = existingNote
      } else {
        textNote = RTextNote(
          eventId: originalEventID,
          publicKey: originalPublicKey,
          content: originalContent,
          createdAt: originalCreatedAt,
          isSensitiveContent: originalIsSensitiveContent,
          sensitiveContentReason: originalSensitiveContentReason
        )
        context.insert(textNote)
      }

      guard !repostExists(eventID: repostEvent.id, in: context),
        let repost = RRepost.create(with: repostEvent, targetTextNote: textNote)
      else {
        return true
      }

      repost.userProfile = profile(for: repost.publicKey, in: context)
      context.insert(repost)
      try context.save()

      notifyPersistedTextNotes([
        PersistedTextNoteSummary(
          id: repost.eventId,
          eventId: textNote.eventId,
          publicKey: textNote.publicKey,
          content: textNote.content,
          createdAt: repost.createdAt,
          eventCreatedAt: textNote.createdAt,
          hashtags: textNote.taggedHashtags,
          isSensitiveContent: textNote.isSensitiveContent,
          sensitiveContentReason: textNote.sensitiveContentReason,
          origin: .localPublish,
          repost: FeedRepost(repost: repost)
        )
      ])
      return true
    } catch {
      print("Error saving published repost: \(error)")
      return false
    }
  }

  @MainActor
  @discardableResult
  func persistPublishedGenericRepost(_ repostEvent: Event) -> Bool {
    rememberLocallyPublishedFeedEvent(repostEvent.id)
    RelayEventIngester.shared.submit(repostEvent)
    let context = ModelContext(modelContainer)

    do {
      guard !repostExists(eventID: repostEvent.id, in: context),
        let repost = RRepost.create(with: repostEvent)
      else {
        return true
      }

      repost.userProfile = profile(for: repost.publicKey, in: context)
      context.insert(repost)
      try context.save()
      notifyPersistedProfiles()
      return true
    } catch {
      print("Error saving published generic repost: \(error)")
      return false
    }
  }

  @MainActor
  @discardableResult
  func persistPublishedReaction(_ event: Event) -> Bool {
    RelayEventIngester.shared.submit(event)
    let context = ModelContext(modelContainer)
    let eventID = event.id
    var descriptor = FetchDescriptor<RReaction>(
      predicate: #Predicate { $0.eventId == eventID }
    )
    descriptor.fetchLimit = 1

    do {
      let reaction: RReaction
      if let existingReaction = try context.fetch(descriptor).first {
        reaction = existingReaction
      } else {
        guard let createdReaction = RReaction.create(with: event) else {
          return false
        }
        reaction = createdReaction
        context.insert(reaction)
        try context.save()
      }

      notifyPersistedActivityItems([ActivityItem(reaction: reaction)])
      return true
    } catch {
      print("Error saving published reaction: \(error)")
      return false
    }
  }

  @MainActor
  func removePublishedReaction(eventID: String) {
    let context = ModelContext(modelContainer)
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RReaction>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1

    do {
      guard let reaction = try context.fetch(descriptor).first else { return }
      let invalidationItem = ActivityItem(reaction: reaction)
      context.delete(reaction)
      try context.save()
      notifyPersistedActivityItems([invalidationItem])
    } catch {
      print("Error removing published reaction: \(error)")
    }
  }

  private func repostExists(eventID: String, in context: ModelContext) -> Bool {
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RRepost>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1

    do {
      return try !context.fetch(descriptor).isEmpty
    } catch {
      return false
    }
  }

  private func profile(for publicKey: String, in context: ModelContext) -> RUserProfile? {
    let targetPublicKey = publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == targetPublicKey }
    )
    descriptor.fetchLimit = 1

    return try? context.fetch(descriptor).first
  }

  @MainActor
  func verifyNIP05IfNeeded(
    forPublicKey publicKey: String,
    identifier rawIdentifier: String,
    force: Bool = false
  ) async {
    let identifier = rawIdentifier
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    guard NIP05.parse(identifier) != nil else { return }

    let verificationKey = "\(publicKey)|\(identifier)"
    guard !activeNIP05VerificationKeys.contains(verificationKey) else { return }

    let context = ModelContext(modelContainer)
    guard let storedProfile = profile(for: publicKey, in: context) else { return }
    guard storedProfile.nip05 == identifier else { return }

    if !force,
      !NIP05VerificationPolicy.shouldRefresh(
        status: storedProfile.nip05VerificationStatus,
        lastCheckedAt: storedProfile.nip05LastCheckedAt
      )
    {
      return
    }

    await nip05VerificationGate.acquire()
    guard !Task.isCancelled else {
      await nip05VerificationGate.release()
      return
    }

    let verificationContext = ModelContext(modelContainer)
    guard let profileToVerify = profile(for: publicKey, in: verificationContext),
      profileToVerify.nip05 == identifier,
      !activeNIP05VerificationKeys.contains(verificationKey)
    else {
      await nip05VerificationGate.release()
      return
    }

    if !force,
      !NIP05VerificationPolicy.shouldRefresh(
        status: profileToVerify.nip05VerificationStatus,
        lastCheckedAt: profileToVerify.nip05LastCheckedAt
      )
    {
      await nip05VerificationGate.release()
      return
    }

    activeNIP05VerificationKeys.insert(verificationKey)
    let previousStatus = profileToVerify.nip05VerificationStatus
    if previousStatus != .verified {
      profileToVerify.nip05VerificationStatus = .checking
      try? verificationContext.save()
    }

    let result = await NIP05Verifier.verify(publicKey: publicKey, nip05: identifier)
    if let latestProfile = profile(for: publicKey, in: verificationContext),
      latestProfile.nip05 == identifier
    {
      if Task.isCancelled {
        if latestProfile.nip05VerificationStatus == .checking {
          latestProfile.nip05VerificationStatus = previousStatus
          try? verificationContext.save()
          notifyPersistedProfiles()
        }
      } else if let result {
        latestProfile.nip05VerificationStatus = result.status
        latestProfile.nip05LastCheckedAt = result.checkedAt
        latestProfile.nip05VerificationURLString = result.verificationURL.absoluteString
        try? verificationContext.save()
        notifyPersistedProfiles()
      } else {
        latestProfile.nip05VerificationStatus = .invalid
        latestProfile.nip05LastCheckedAt = Date()
        latestProfile.nip05VerificationURLString = NIP05.parse(identifier)?.url?.absoluteString ?? ""
        try? verificationContext.save()
        notifyPersistedProfiles()
      }
    }

    activeNIP05VerificationKeys.remove(verificationKey)
    await nip05VerificationGate.release()
  }

  func fetchActivity(forPublicKey publicKey: String, force: Bool = false) {
    guard isNetworkEnabled else { return }

    let now = Date()
    if !force,
      let lastFetchDate = activityFetchDates[publicKey],
      now.timeIntervalSince(lastFetchDate) < activityFetchCooldown
    {
      return
    }

    activityFetchDates[publicKey] = now
    bootstrapConfiguredRelays()

    for relay in nostrRelays {
      relay.subscribeActivity(forPublicKey: publicKey)
    }
  }

  func fetchOlderTextNotes(
    until date: Date,
    limit: Int,
    scope: TextNoteFeedScope = .global,
    completion: @escaping ([PersistedTextNoteSummary]) -> Void
  ) {
    if case .verse(let authors, let hashtags) = scope {
      let hashtagTerms = hashtags.map { "#\($0)" }
      var branchScopes: [TextNoteFeedScope] = []
      if !authors.isEmpty {
        branchScopes.append(.authors(authors))
      }
      if !hashtagTerms.isEmpty {
        branchScopes.append(.terms(hashtagTerms))
      }

      guard !branchScopes.isEmpty else {
        completion([])
        return
      }

      fetchOlderTextNoteBranches(
        branchScopes,
        until: date,
        limit: max(1, limit / branchScopes.count),
        completion: completion
      )
      return
    }

    guard isNetworkEnabled else {
      completion([])
      return
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    guard !relays.isEmpty else {
      completion([])
      return
    }

    let lock = NSLock()
    var completedCount = 0
    var receivedSummariesByID: [String: PersistedTextNoteSummary] = [:]

    func relayDidComplete(with summaries: [PersistedTextNoteSummary]) {
      lock.lock()
      for summary in summaries {
        receivedSummariesByID[summary.eventId] = summary
      }
      completedCount += 1
      let shouldComplete = completedCount == relays.count
      let summaries = receivedSummariesByID.values.sorted {
        if $0.createdAt == $1.createdAt {
          return $0.eventId < $1.eventId
        }

        return $0.createdAt > $1.createdAt
      }
      lock.unlock()

      if shouldComplete {
        DispatchQueue.main.async {
          completion(summaries)
        }
      }
    }

    for relay in relays {
      relay.subscribeOlderTextNotes(until: date, limit: limit, scope: scope) { summaries in
        relayDidComplete(with: summaries)
      }
    }
  }

  /// `allowsExternalRelayReads` decides whether a profile page may also read the
  /// author's NIP-65 write relays outside the configured set; Crew always does.
  func fetchOlderFeedPage(
    scope: FeedScope,
    cursor: FeedCursor?,
    limit: Int,
    allowsExternalRelayReads: Bool
  ) async -> FeedPage<FeedItem> {
    guard isNetworkEnabled else {
      return FeedPage(items: [], cursor: cursor, exhausted: true)
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    let configuredRelayURLs = nostrRelays.compactMap { URL(string: $0.urlString) }
    let queriedRelayURLs = relays.compactMap { URL(string: $0.urlString) }
    let usesAuthorOutbox = !AuthorOutboxFeed.authors(
      for: scope,
      allowsExternalRelayReads: allowsExternalRelayReads
    ).isEmpty
    guard !relays.isEmpty || usesAuthorOutbox else {
      return FeedPage(items: [], cursor: cursor, exhausted: true)
    }

    let requestDate = cursor?.date ?? Date()
    let textNoteScope = scope.textNoteFeedScope

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var completedCount = 0
      var itemsByID: [String: FeedItem] = [:]
      var relayCursors: [FeedCursor] = []
      var allRelaysExhausted = true
      let expectedPageCount = relays.count + (usesAuthorOutbox ? 1 : 0)

      func relayDidComplete(with relayPage: FeedPage<FeedItem>) {
        lock.lock()
        for item in relayPage.items where scope.accepts(item) {
          itemsByID[item.id] = item
        }
        if let cursor = relayPage.cursor {
          relayCursors.append(cursor)
        }
        allRelaysExhausted = allRelaysExhausted && relayPage.exhausted
        completedCount += 1
        let shouldComplete = completedCount == expectedPageCount
        let mergedItems = itemsByID.values.sorted {
          if $0.createdAtTimestamp == $1.createdAtTimestamp {
            return $0.id < $1.id
          }

          return $0.createdAtTimestamp > $1.createdAtTimestamp
        }
        lock.unlock()

        guard shouldComplete else { return }

        let pageItems = Array(mergedItems.prefix(limit))
        let nextCursor: FeedCursor?
        if mergedItems.count > limit {
          nextCursor = pageItems.last.map {
            FeedCursor(until: max(0, $0.createdAtTimestamp - 1))
          }
        } else {
          nextCursor = relayCursors.max { $0.until < $1.until }
        }
        let page = FeedPage(
          items: pageItems,
          cursor: nextCursor,
          exhausted: allRelaysExhausted
        )

        DispatchQueue.main.async {
          continuation.resume(returning: page)
        }
      }

      for relay in relays {
        relay.subscribeOlderFeedItems(
          until: requestDate,
          limit: limit,
          scope: textNoteScope,
          includeReplies: scope.includesReplies
        ) { relayPage in
          relayDidComplete(with: relayPage)
        }
      }

      if usesAuthorOutbox {
        Task { @MainActor in
          let outboxPage = await AuthorOutboxFeed.fetchPage(
            scope: scope,
            until: requestDate,
            limit: limit,
            allowsExternalRelayReads: allowsExternalRelayReads,
            discoveryRelayURLs: configuredRelayURLs,
            excludingRelayURLs: queriedRelayURLs,
            modelContainer: modelContainer
          )
          relayDidComplete(with: outboxPage)
        }
      }
    }
  }

  /// See `fetchOlderFeedPage` for `allowsExternalRelayReads`.
  func fetchLatestFeedPage(
    scope: FeedScope,
    limit: Int,
    allowsExternalRelayReads: Bool
  ) async -> FeedPage<FeedItem> {
    guard isNetworkEnabled else {
      return FeedPage(items: [], cursor: nil, exhausted: false)
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    let configuredRelayURLs = nostrRelays.compactMap { URL(string: $0.urlString) }
    let queriedRelayURLs = relays.compactMap { URL(string: $0.urlString) }
    let usesAuthorOutbox = !AuthorOutboxFeed.authors(
      for: scope,
      allowsExternalRelayReads: allowsExternalRelayReads
    ).isEmpty
    guard !relays.isEmpty || usesAuthorOutbox else {
      return FeedPage(items: [], cursor: nil, exhausted: false)
    }

    let textNoteScope = scope.textNoteFeedScope

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var completedCount = 0
      var itemsByID: [String: FeedItem] = [:]
      var relayCursors: [FeedCursor] = []
      var allRelaysExhausted = true
      let expectedPageCount = relays.count + (usesAuthorOutbox ? 1 : 0)

      func relayDidComplete(with relayPage: FeedPage<FeedItem>) {
        lock.lock()
        for item in relayPage.items where scope.accepts(item) {
          itemsByID[item.id] = item
        }
        if let cursor = relayPage.cursor {
          relayCursors.append(cursor)
        }
        allRelaysExhausted = allRelaysExhausted && relayPage.exhausted
        completedCount += 1
        let shouldComplete = completedCount == expectedPageCount
        let mergedItems = itemsByID.values.sorted {
          if $0.createdAtTimestamp == $1.createdAtTimestamp {
            return $0.id < $1.id
          }
          return $0.createdAtTimestamp > $1.createdAtTimestamp
        }
        lock.unlock()

        guard shouldComplete else { return }

        let pageItems = Array(mergedItems.prefix(limit))
        let nextCursor: FeedCursor?
        if mergedItems.count > limit {
          nextCursor = pageItems.last.map {
            FeedCursor(until: max(0, $0.createdAtTimestamp - 1))
          }
        } else {
          nextCursor = relayCursors.max { $0.until < $1.until }
        }
        let page = FeedPage(
          items: pageItems,
          cursor: nextCursor,
          exhausted: allRelaysExhausted
        )

        DispatchQueue.main.async {
          continuation.resume(returning: page)
        }
      }

      for relay in relays {
        relay.subscribeLatestFeedItems(
          limit: limit,
          scope: textNoteScope,
          includeReplies: scope.includesReplies
        ) { relayPage in
          relayDidComplete(with: relayPage)
        }
      }

      if usesAuthorOutbox {
        Task { @MainActor in
          let outboxPage = await AuthorOutboxFeed.fetchPage(
            scope: scope,
            until: nil,
            limit: limit,
            allowsExternalRelayReads: allowsExternalRelayReads,
            discoveryRelayURLs: configuredRelayURLs,
            excludingRelayURLs: queriedRelayURLs,
            modelContainer: modelContainer
          )
          relayDidComplete(with: outboxPage)
        }
      }
    }
  }

  func fetchOlderActivityPage(
    scope: ActivityScope,
    cursor: ActivityCursor?,
    limit: Int
  ) async -> ActivityPage<ActivityItem> {
    guard isNetworkEnabled else {
      return ActivityPage(items: [], cursor: cursor, exhausted: true)
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays.filter { $0.connected || $0.isConnecting }
    guard !relays.isEmpty else {
      return ActivityPage(items: [], cursor: cursor, exhausted: true)
    }

    let requestDate = cursor?.date ?? Date()

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var completedCount = 0
      var itemsByID: [String: ActivityItem] = [:]

      func relayDidComplete(with items: [ActivityItem]) {
        lock.lock()
        for item in items where scope.matches(item) {
          itemsByID[item.id] = item
        }
        completedCount += 1
        let shouldComplete = completedCount == relays.count
        let mergedItems = itemsByID.values.sorted {
          if $0.createdAtTimestamp == $1.createdAtTimestamp {
            return $0.id < $1.id
          }

          return $0.createdAtTimestamp > $1.createdAtTimestamp
        }
        lock.unlock()

        guard shouldComplete else { return }

        let pageItems = Array(mergedItems.prefix(limit))
        let nextCursor = pageItems.last.map {
          ActivityCursor(until: max(0, $0.createdAtTimestamp - 1))
        }
        let page = ActivityPage(
          items: pageItems,
          cursor: nextCursor,
          exhausted: mergedItems.isEmpty
        )

        DispatchQueue.main.async {
          continuation.resume(returning: page)
        }
      }

      for relay in relays {
        relay.subscribeOlderActivityItems(
          scope: scope,
          until: requestDate,
          limit: limit
        ) { items in
          relayDidComplete(with: items)
        }
      }
    }
  }

  private func fetchOlderTextNoteBranches(
    _ branchScopes: [TextNoteFeedScope],
    until date: Date,
    limit: Int,
    completion: @escaping ([PersistedTextNoteSummary]) -> Void
  ) {
    let lock = NSLock()
    var completedCount = 0
    var receivedSummariesByID: [String: PersistedTextNoteSummary] = [:]

    func branchDidComplete(with summaries: [PersistedTextNoteSummary]) {
      lock.lock()
      for summary in summaries {
        receivedSummariesByID[summary.eventId] = summary
      }
      completedCount += 1
      let shouldComplete = completedCount == branchScopes.count
      let summaries = receivedSummariesByID.values.sorted {
        if $0.createdAt == $1.createdAt {
          return $0.eventId < $1.eventId
        }

        return $0.createdAt > $1.createdAt
      }
      lock.unlock()

      if shouldComplete {
        DispatchQueue.main.async {
          completion(summaries)
        }
      }
    }

    for branchScope in branchScopes {
      fetchOlderTextNotes(until: date, limit: limit, scope: branchScope) { summaries in
        branchDidComplete(with: summaries)
      }
    }
  }

  /// The relays select Home's live events by the scope's authors or terms;
  /// the admission keeps only what the scope shows, so the new-posts counter
  /// counts the same posts the latest page will bring.
  func updateHomeFeedScope(_ scope: FeedScope) {
    guard homeFeedScope != scope else { return }

    homeFeedScope = scope
    homeLiveAdmission.setDisplayRule { scope.accepts($0) }
    let textScope = scope.textNoteFeedScope
    textNoteFeedScope = textScope
    notifyHomeLiveSnapshot(homeLiveAdmission.reset(collecting: true))

    for relay in nostrRelays {
      relay.setTextNoteFeedScope(textScope)
    }
  }

  @discardableResult
  func observePersistedTextNotes(
    _ observer: @escaping ([PersistedTextNoteSummary]) -> Void
  ) -> UUID {
    let id = UUID()
    textNoteObservers[id] = observer
    return id
  }

  func removePersistedTextNoteObserver(_ id: UUID) {
    textNoteObservers.removeValue(forKey: id)
  }

  /// Hears about each repost whose note a visible row looked up, with that
  /// note, so the row can be completed in place wherever it was read from.
  @discardableResult
  func observeResolvedReposts(
    _ observer: @escaping @MainActor (_ repostEventID: String, _ original: FeedItem) -> Void
  ) -> UUID {
    let id = UUID()
    resolvedRepostObservers[id] = observer
    return id
  }

  func removeResolvedRepostObserver(_ id: UUID) {
    resolvedRepostObservers.removeValue(forKey: id)
  }

  /// Whether a feed event the store just added is new to Home: delivered by
  /// the live subscription and waiting behind the counter, or published here.
  func isLiveFeedEvent(_ eventID: String) -> Bool {
    homeLiveAdmission.isPending(eventID) || locallyPublishedFeedEventIDs.contains(eventID)
  }

  private func rememberLocallyPublishedFeedEvent(_ eventID: String) {
    guard !locallyPublishedFeedEventIDs.contains(eventID) else { return }
    locallyPublishedFeedEventIDs.append(eventID)
    if locallyPublishedFeedEventIDs.count > maximumLocallyPublishedFeedEvents {
      locallyPublishedFeedEventIDs.removeFirst()
    }
  }

  @discardableResult
  func observePersistedActivityItems(
    _ observer: @escaping ([ActivityItem]) -> Void
  ) -> UUID {
    let id = UUID()
    activityObservers[id] = observer
    return id
  }

  func removePersistedActivityObserver(_ id: UUID) {
    activityObservers.removeValue(forKey: id)
  }

  @discardableResult
  func observePersistedProfiles(
    _ observer: @escaping () -> Void
  ) -> UUID {
    let id = UUID()
    profileObservers[id] = observer
    return id
  }

  func removePersistedProfileObserver(_ id: UUID) {
    profileObservers.removeValue(forKey: id)
  }

  @discardableResult
  func observeHomeLiveCollection(
    _ observer: @escaping (HomeLiveAdmissionSnapshot) -> Void
  ) -> UUID {
    let id = UUID()
    homeLiveObservers[id] = observer
    observer(homeLiveAdmission.snapshot())
    return id
  }

  func removeHomeLiveCollectionObserver(_ id: UUID) {
    homeLiveObservers.removeValue(forKey: id)
  }

  @discardableResult
  func activateHomeLiveCollection() -> Bool {
    let result = homeLiveAdmission.activate()
    notifyHomeLiveSnapshot(result.snapshot)
    return result.needsRebase
  }

  func deactivateHomeLiveCollection() {
    notifyHomeLiveSnapshot(homeLiveAdmission.deactivate())
  }

  func resetHomeLiveCollection(collecting: Bool) {
    notifyHomeLiveSnapshot(homeLiveAdmission.reset(collecting: collecting))
  }

  func beginHomeLatestRefresh() {
    notifyHomeLiveSnapshot(homeLiveAdmission.beginRefresh())
  }

  /// The committed latest items, or nil when posts were waiting and the page
  /// came back empty: then Home keeps its feed and counter and reports it.
  func completeHomeLatestRefresh(pageItems: [FeedItem]) -> [FeedItem]? {
    let newestCursor = pageItems.first?.createdAtTimestamp
    let result = homeLiveAdmission.completeRefresh(
      pageItems: pageItems,
      newestCursor: newestCursor
    )
    if let committedCursor = result.items?.first?.createdAtTimestamp {
      for relay in nostrRelays {
        relay.advanceHomeLiveCursor(to: committedCursor)
      }
    }
    notifyHomeLiveSnapshot(result.snapshot)
    return result.items
  }

  func failHomeLatestRefresh() {
    notifyHomeLiveSnapshot(homeLiveAdmission.failRefresh())
  }

  func handleMemoryWarning() {
    notifyHomeLiveSnapshot(homeLiveAdmission.handleMemoryWarning())
  }

  private func admitHomeLiveEvent(
    eventID: String,
    createdAt: Int64,
    item: FeedItem?
  ) -> HomeLiveAdmissionResult {
    let result = homeLiveAdmission.admit(
      eventID: eventID,
      createdAt: createdAt,
      item: item
    )
    if result.shouldNotifyObservers {
      notifyHomeLiveSnapshot(result.snapshot)
    }
    return result
  }

  @MainActor
  @discardableResult
  func persistPublishedTextNote(_ event: Event) -> Bool {
    // A relay accepted it: the feed reads it from the event store at once,
    // without waiting for a relay to echo it back.
    rememberLocallyPublishedFeedEvent(event.id)
    RelayEventIngester.shared.submit(event)
    let context = ModelContext(modelContainer)
    let eventID = event.id
    var noteDescriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { $0.eventId == eventID }
    )
    noteDescriptor.fetchLimit = 1

    do {
      let textNote: RTextNote
      if let existingNote = try context.fetch(noteDescriptor).first {
        existingNote.backfillEventTags(from: event)
        textNote = existingNote
      } else {
        textNote = RTextNote.create(with: event)

        let publicKey = event.publicKey
        var profileDescriptor = FetchDescriptor<RUserProfile>(
          predicate: #Predicate { $0.publicKey == publicKey }
        )
        profileDescriptor.fetchLimit = 1

        if let profile = try context.fetch(profileDescriptor).first {
          textNote.userProfile = profile
        }

        context.insert(textNote)
        try context.save()
      }

      notifyPersistedTextNotes([
        PersistedTextNoteSummary(
          eventId: textNote.eventId,
          publicKey: textNote.publicKey,
          content: textNote.content,
          createdAt: textNote.createdAt,
          replyEventId: textNote.replyEventId.isEmpty ? nil : textNote.replyEventId,
          hashtags: textNote.taggedHashtags,
          isSensitiveContent: textNote.isSensitiveContent,
          sensitiveContentReason: textNote.sensitiveContentReason,
          origin: .localPublish,
          eventTags: textNote.eventTags
        )
      ])
      return true
    } catch {
      print("Error saving published text note: \(error)")
      return false
    }
  }

  @MainActor
  @discardableResult
  func persistPublishedProfileMetadata(_ event: Event) -> Bool {
    RelayEventIngester.shared.submit(event)
    guard let publishedProfile = RUserProfile.create(with: event) else {
      return false
    }

    let context = ModelContext(modelContainer)
    let publicKey = publishedProfile.publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == publicKey }
    )
    descriptor.fetchLimit = 1

    do {
      if let existingProfile = try context.fetch(descriptor).first {
        guard publishedProfile.createdAt >= existingProfile.createdAt else {
          return true
        }

        existingProfile.name = publishedProfile.name
        existingProfile.about = publishedProfile.about
        existingProfile.picture = publishedProfile.picture
        existingProfile.banner = publishedProfile.banner
        existingProfile.lud06 = publishedProfile.lud06
        existingProfile.lud16 = publishedProfile.lud16
        if existingProfile.nip05 != publishedProfile.nip05 {
          existingProfile.nip05 = publishedProfile.nip05
          existingProfile.resetNIP05Verification()
        }
        existingProfile.createdAt = publishedProfile.createdAt
      } else {
        context.insert(publishedProfile)
      }

      try context.save()
      notifyPersistedProfiles()
      for relay in nostrRelays {
        relay.refreshProfileSubscription()
      }
      return true
    } catch {
      print("Error saving published profile metadata: \(error)")
      return false
    }
  }

  @discardableResult
  @MainActor
  func wipeLocalDataPreservingKeysAndRelays() -> Bool {
    crewGraph.select(nil)
    disconnect()
    nostrRelays.removeAll()
    contactListFetchDates.removeAll()
    followerRefreshTimeouts.values.forEach { $0.cancel() }
    followerRefreshTimeouts.removeAll()
    followerRefreshes.removeAll()
    followerCandidatePublishDates.removeAll()
    followerCandidateFlushPending.removeAll()
    profileTextNoteFetchDates.removeAll()
    activityFetchDates.removeAll()
    NostrRelay.resetIngestionGate()
    RemoteVideoCache.shared.removeAll()
    notifyHomeLiveSnapshot(homeLiveAdmission.reset(collecting: false))

    let context = ModelContext(modelContainer)

    do {
      try deleteAll(RTextNote.self, in: context)
      try deleteAll(RThreadEvent.self, in: context)
      try deleteAll(RContactList.self, in: context)
      try deleteAll(RCrewSnapshot.self, in: context)
      try deleteAll(RReaction.self, in: context)
      try deleteAll(RZapReceipt.self, in: context)
      try deleteAll(RRepost.self, in: context)
      try deleteAll(RFollowNotification.self, in: context)
      try deleteAll(RUserProfile.self, in: context)
      try deleteAll(AppConsole.self, in: context)
      try deleteAll(SwiftDataEvent.self, in: context)
      try deleteAll(PendingPost.self, in: context)
      try context.save()

      updateLastSeenDate()
      storedRelays.loadData()
      bootstrapConfiguredRelays()
      return true
    } catch {
      print("Error wiping local data: \(error)")
      reconnect()
      return false
    }
  }

  private func deleteAll<Item: PersistentModel>(_: Item.Type, in context: ModelContext)
    throws
  {
    let items = try context.fetch(FetchDescriptor<Item>())
    for item in items {
      context.delete(item)
    }
  }

  func updateLastSeenDate() {
    updateLastSeenDate(to: Date.now)
  }

  func updateLastSeenDate(to date: Date) {
    UserDefaults.standard.setValue(
      Timestamp(date: date).timestamp, forKey: NostrData.lastSeenDefaultsKey)
    self.lastSeenDate = Date(
      timeIntervalSince1970: Double(
        UserDefaults.standard.integer(forKey: NostrData.lastSeenDefaultsKey)))
  }

  private func notifyPersistedTextNotes(_ summaries: [PersistedTextNoteSummary]) {
    guard !summaries.isEmpty else { return }

    DispatchQueue.main.async {
      for observer in self.textNoteObservers.values {
        observer(summaries)
      }
      for summary in summaries where summary.unresolvedRepostReference != nil {
        guard let original = self.pendingResolvedRepostOriginals.removeValue(forKey: summary.id)
        else {
          continue
        }
        _ = self.resolvePersistedRepost(eventID: summary.id, with: original)
      }
    }
  }

  private func notifyPersistedActivityItems(_ items: [ActivityItem]) {
    guard !items.isEmpty else { return }

    DispatchQueue.main.async {
      for observer in self.activityObservers.values {
        observer(items)
      }
    }
  }

  private func notifyPersistedProfiles() {
    DispatchQueue.main.async {
      for observer in self.profileObservers.values {
        observer()
      }
    }
  }

  private func notifyHomeLiveSnapshot(_ snapshot: HomeLiveAdmissionSnapshot) {
    DispatchQueue.main.async {
      for observer in self.homeLiveObservers.values {
        observer(snapshot)
      }
    }
  }
}
