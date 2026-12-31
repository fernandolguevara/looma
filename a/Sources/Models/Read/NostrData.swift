/*
 The `NostrData` class is the main data manager for the app, using **SwiftData** for persistence.

 1. **Singleton**: It uses a shared instance (`NostrData.shared`) to manage all data globally.

 2. **SwiftData ModelContainer**: Initializes a `ModelContainer` with all SwiftData models like `RUserProfile`, `RDirectMessage`, etc., for local storage and queries.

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

struct FeedPageProgress: Equatable, Sendable {
  let completedSources: Int
  let totalSources: Int
}

@MainActor
private final class LatestFeedQuery {
  var outbox: Task<Void, Never>?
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
  let pendingEventIDs: Set<String>
  let latestObservedCursor: Int64?

  var pendingCount: Int { pendingEventIDs.count }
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

  func consumeBacklog(_ eventIDs: Set<String>) -> HomeLiveAdmissionSnapshot? {
    lock.lock()
    defer { lock.unlock() }
    let previousCount = pendingEventIDs.count
    pendingEventIDs.subtract(eventIDs)
    guard pendingEventIDs.count != previousCount else { return nil }
    switch state {
    case .saturated, .refreshFailed:
      state = .collecting
    default:
      break
    }
    return makeSnapshot()
  }

  private func makeSnapshot() -> HomeLiveAdmissionSnapshot {
    HomeLiveAdmissionSnapshot(
      state: state,
      pendingEventIDs: pendingEventIDs,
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
  case zap(ReferencedZap)
}

/// The keys whose followers are being scanned right now. Observed on its
/// own, so a scan starting or ending redraws only the views that read it: a
/// profile header shows a count of "N+" shimmering while its scan runs.
@Observable
final class FollowerScanActivity {
  private(set) var ownerPublicKeys = Set<String>()

  func isScanning(_ publicKey: String) -> Bool {
    ownerPublicKeys.contains(publicKey.lowercased())
  }

  fileprivate func began(_ publicKey: String) {
    ownerPublicKeys.insert(publicKey.lowercased())
  }

  fileprivate func ended(_ publicKey: String) {
    ownerPublicKeys.remove(publicKey.lowercased())
  }

  fileprivate func endedAll() {
    ownerPublicKeys.removeAll()
  }
}

enum FollowListLoadState: Equatable {
  case idle
  case loading
  case failed
}

/// Tracks active and failed NIP-02 follow-list refreshes per account so Crew
/// never misreports an unresolved follow list as following zero people.
@Observable
final class FollowListActivity {
  private(set) var statesByPublicKey: [String: FollowListLoadState] = [:]

  func state(for publicKey: String?) -> FollowListLoadState {
    guard let publicKey else { return .idle }
    return statesByPublicKey[publicKey.lowercased()] ?? .idle
  }

  func began(_ publicKey: String) {
    statesByPublicKey[publicKey.lowercased()] = .loading
  }

  func finished(_ publicKey: String, resolved: Bool) {
    statesByPublicKey[publicKey.lowercased()] = resolved ? .idle : .failed
  }

  func resetAll() {
    statesByPublicKey.removeAll()
  }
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

  @Published private(set) var isNetworkEnabled: Bool

  /// Incremented synchronously when local data is wiped so screens clear stale in-memory rows.
  @Published private(set) var localDataResetToken = 0
  /// Incremented once the wipe has emptied the event store and re-bootstrapped relays.
  @Published private(set) var localDataEpoch = 0

  @Published var lastSeenDate: Date

  @ObservedObject var storedRelays: StoredRelays

  var nostrRelays: [NostrRelay] = []
  private var previewRelayURL: String?
  private var contactListFetchDates: [String: Date] = [:]
  private var followerRefreshes: [String: FollowerRefreshSession] = [:]
  let followerScanActivity = FollowerScanActivity()
  let followListActivity = FollowListActivity()
  private var isWipingLocalData = false
  private var followerRefreshTimeouts: [String: DispatchWorkItem] = [:]
  /// Partial follower sets are written at most once per interval, so a scan
  /// that pages quickly does not rewrite and save the list on every page.
  private var followerCandidatePublishDates: [String: Date] = [:]
  private var followerCandidateFlushes: [String: DispatchWorkItem] = [:]
  private let followerCandidatePublishInterval: TimeInterval = 3
  /// A followers refresh ends with the results collected after this much inactivity.
  private let followerRefreshStallTimeout: TimeInterval = 30
  private var profileTextNoteFetchDates: [String: Date] = [:]
  private var lastActivityFetch: (scope: ActivityScope, date: Date)?
  private var activeNIP05VerificationKeys = Set<String>()
  private let nip05VerificationGate = NIP05VerificationGate(limit: 3)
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
  /// The hashtag feeds on screen, by feed id, with the tags each one follows
  /// live on every relay.
  private var liveHashtagFeeds: [String: [String]] = [:]
  private final class LookedUpTextNote {
    let item: FeedItem
    init(_ item: FeedItem) { self.item = item }
  }
  private let lookedUpTextNotes: NSCache<NSString, LookedUpTextNote> = {
    let cache = NSCache<NSString, LookedUpTextNote>()
    cache.countLimit = 500
    return cache
  }()
  private var rememberedNoteObservers: [String: [UUID: @MainActor () -> Void]] = [:]
  /// A visible unresolved repost can resolve from the note cache before its
  /// persistence batch has inserted the kind 6 shell. Hold that result briefly
  /// and link it as soon as the shell notification arrives.
  private var visibleZapReceiptEventIDs = Set<String>()
  private var retainedZapReceiptEventIDs: [String] = []
  private let contactListFetchCooldown: TimeInterval = 10
  private let profileTextNoteFetchCooldown: TimeInterval = 15
  private let activityFetchCooldown: TimeInterval = 15
  let modelContainer: ModelContainer
  private let defaults: UserDefaults
  private lazy var relayPersistenceActor = RelayPersistenceActor(modelContainer: modelContainer)
  private lazy var zapReceiptValidator = ZapReceiptValidator(modelContainer: modelContainer)
  private var profileCacheMaintenanceTask: Task<Void, Never>?
  @MainActor lazy var crewGraph = CrewGraphCoordinator(container: modelContainer)
  @MainActor private lazy var ownReactionBackfill = OwnReactionBackfill()
  static let shared = NostrData()

  private convenience init() {
    Self.resetLocalStoreIfNeeded()
    self.init(modelContainer: Self.makeModelContainer(), defaults: .standard)
  }

  init(modelContainer: ModelContainer, defaults: UserDefaults) {
    self.modelContainer = modelContainer
    self.defaults = defaults
    self.isNetworkEnabled = defaults.object(forKey: Self.networkEnabledDefaultsKey) as? Bool ?? true
    let savedTimestamp = defaults.integer(forKey: Self.lastSeenDefaultsKey)
    let timestamp = savedTimestamp == 0 ? Timestamp(date: .now).timestamp : savedTimestamp
    if savedTimestamp == 0 {
      defaults.setValue(timestamp, forKey: Self.lastSeenDefaultsKey)
    }
    self.lastSeenDate = Date(timeIntervalSince1970: Double(timestamp))
    self.storedRelays = StoredRelays(modelContainer: modelContainer, defaults: defaults)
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
      for: RUserProfile.self,
      RContactList.self,
      RCrewSnapshot.self,
      RZapReceipt.self,
      RFollowNotification.self,
      RDirectMessage.self,
      RMessagingRelayCheckpoint.self,
      RMessagingOfficialInboxCursor.self,
      RMessagingHistoryCursor.self,
      RMessagingGiftWrapReceipt.self,
      RPublishedRelayObservation.self,
      VerseWatcher.self,
      RelayItem.self,
      AppConsole.self,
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
    defaults.set(isEnabled, forKey: Self.networkEnabledDefaultsKey)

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
              pendingEventIDs: [],
              latestObservedCursor: createdAt
            ),
            shouldNotifyObservers: false
          )
      }
    )
    nostrRelay.setTextNoteFeedScope(textNoteFeedScope)
    for (id, hashtags) in liveHashtagFeeds {
      nostrRelay.openLiveHashtagFeed(id: id, hashtags: hashtags)
    }
    nostrRelay.setZapReceiptEventIDs(currentZapReceiptEventIDs)
    nostrRelay.onActivityItemsPersisted = { [weak self] items in
      self?.notifyPersistedActivityItems(items)
    }
    nostrRelay.onProfilesPersisted = { [weak self] in
      self?.notifyPersistedProfiles()
    }
    nostrRelay.onFollowersPage = { [weak self] ownerPublicKey, refreshID, publicKeys, state in
      self?.recordFollowersPage(
        publicKeys,
        for: ownerPublicKey,
        refreshID: refreshID,
        from: normalizedRelay,
        state: state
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
    guard isNetworkEnabled, !isWipingLocalData else { return }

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
    guard isNetworkEnabled, !isWipingLocalData else { return }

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

  /// The device's network came back. Relays that are not connected, whether
  /// waiting for their next retry or out of retries after a long time
  /// offline, connect now with their retry budget refilled.
  func networkPathDidReturn() {
    CrewRelayCooldown.shared.reset()
    guard isNetworkEnabled else { return }
    for relay in nostrRelays where !relay.connected {
      relay.resetReconnectBackoff()
    }
    reconnect()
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
    guard isNetworkEnabled, !isWipingLocalData else { return }

    bootstrapConfiguredRelays()
    let relays = nostrRelays
      .filter { $0.connected || $0.isConnecting }
      .sorted { $0.connected && !$1.connected }
    guard !relays.isEmpty else {
      if storedContactList(for: publicKey, in: ModelContext(modelContainer))?.hasResolvedFollowing != true {
        followListActivity.finished(publicKey, resolved: false)
      }
      return
    }

    let now = Date()
    if !force,
      let lastFetchDate = contactListFetchDates[publicKey],
      now.timeIntervalSince(lastFetchDate) < contactListFetchCooldown
    {
      return
    }

    contactListFetchDates[publicKey] = now

    let normalizedKey = publicKey.lowercased()
    let requestedDataEpoch = localDataEpoch
    followListActivity.began(normalizedKey)
    let relayURLs = relays.compactMap { URL(string: $0.urlString) }
    Task { @MainActor [weak self, modelContainer] in
      let result = await NIP02FollowListCoordinator.shared.refresh(
        publicKey: publicKey,
        relayURLs: relayURLs,
        modelContainer: modelContainer
      )
      guard let self, !self.isWipingLocalData, self.localDataEpoch == requestedDataEpoch else {
        return
      }
      let resolved = result.snapshot != nil || result.didCompleteAllRelays
      self.followListActivity.finished(normalizedKey, resolved: resolved)
      if !resolved {
        self.contactListFetchDates.removeValue(forKey: publicKey)
      }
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
    followerScanActivity.began(publicKey)
    armFollowerRefreshTimeout(for: publicKey, refreshID: session.id)
    return NostrRelay.FollowersRequest(refreshID: session.id, since: since)
  }

  private func recordFollowersPage(
    _ publicKeys: Set<String>,
    for ownerPublicKey: String,
    refreshID: UUID,
    from relayURL: String,
    state: FollowerRelayPageState
  ) {
    guard var session = followerRefreshes[ownerPublicKey], session.id == refreshID else { return }
    session.record(publicKeys, from: relayURL, state: state)
    followerRefreshes[ownerPublicKey] = session

    if session.isComplete {
      finishFollowerRefresh(for: ownerPublicKey)
      return
    }
    armFollowerRefreshTimeout(for: ownerPublicKey, refreshID: refreshID)

    // Publish each discovered identity set together with its count so the
    // profile becomes useful immediately without exposing a count that opens
    // an empty list. Completion below still reconciles the final snapshot.
    guard !session.unpublishedPublicKeys.isEmpty else { return }
    publishFollowerCandidatesThrottled(for: ownerPublicKey, refreshID: refreshID)
  }

  /// Publishes immediately when the interval has elapsed; otherwise schedules
  /// one trailing write, so the last pages of a burst are never left unwritten.
  private func publishFollowerCandidatesThrottled(for ownerPublicKey: String, refreshID: UUID) {
    let elapsed = followerCandidatePublishDates[ownerPublicKey].map { Date().timeIntervalSince($0) }
    let remaining = followerCandidatePublishInterval - (elapsed ?? followerCandidatePublishInterval)
    if remaining > 0 {
      guard followerCandidateFlushes[ownerPublicKey] == nil else { return }
      let flush = DispatchWorkItem { [weak self] in
        guard let self, self.followerRefreshes[ownerPublicKey]?.id == refreshID else { return }
        self.followerCandidateFlushes.removeValue(forKey: ownerPublicKey)
        self.publishFollowerCandidates(for: ownerPublicKey)
      }
      followerCandidateFlushes[ownerPublicKey] = flush
      DispatchQueue.main.asyncAfter(
        deadline: .now() + remaining,
        execute: flush
      )
      return
    }
    publishFollowerCandidates(for: ownerPublicKey)
  }

  private func publishFollowerCandidates(for ownerPublicKey: String) {
    guard var session = followerRefreshes[ownerPublicKey], !session.unpublishedPublicKeys.isEmpty else {
      return
    }
    followerCandidatePublishDates[ownerPublicKey] = Date()
    let context = ModelContext(modelContainer)
    let contactList = storedOrInsertedContactList(for: ownerPublicKey, in: context)
    contactList.mergeFollowerCandidates(session.unpublishedPublicKeys, in: context)
    do {
      if context.hasChanges { try context.save() }
      session.markCandidatesPublished()
      followerRefreshes[ownerPublicKey] = session
    } catch {
      print("Error saving follower candidates: \(error)")
    }
  }

  private func finishFollowerRefresh(for ownerPublicKey: String) {
    followerRefreshTimeouts.removeValue(forKey: ownerPublicKey)?.cancel()
    followerCandidateFlushes.removeValue(forKey: ownerPublicKey)?.cancel()
    followerCandidatePublishDates.removeValue(forKey: ownerPublicKey)
    guard let session = followerRefreshes.removeValue(forKey: ownerPublicKey) else { return }
    defer { followerScanActivity.ended(ownerPublicKey) }

    let completion = session.completion
    guard completion != .incomplete || !session.publicKeys.isEmpty else { return }
    let context = ModelContext(modelContainer)
    let contactList = storedOrInsertedContactList(for: ownerPublicKey, in: context)
    // Followers missing from a scan that did not hear back from every relay
    // may still follow through that relay, so they are kept.
    contactList.applyFollowers(
      completion == .full ? session.publicKeys : session.unpublishedPublicKeys,
      completion: completion,
      refreshedAt: session.startedAt,
      in: context
    )
    do {
      if context.hasChanges { try context.save() }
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
      self.finishFollowerRefresh(for: ownerPublicKey)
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
    let observers = rememberedNoteObservers[item.eventId]?.values
    observers?.forEach { $0() }
  }

  func rememberFeedNotes(_ items: [FeedItem]) {
    for item in items {
      guard let note = item.standaloneNoteItem else { continue }
      rememberTextNote(note)
    }
  }

  @discardableResult
  func observeRememberedNote(
    eventID: String,
    handler: @escaping @MainActor () -> Void
  ) -> UUID {
    let id = UUID()
    rememberedNoteObservers[eventID, default: [:]][id] = handler
    return id
  }

  func removeRememberedNoteObserver(id: UUID, eventID: String) {
    guard var listeners = rememberedNoteObservers[eventID] else { return }
    listeners.removeValue(forKey: id)
    if listeners.isEmpty {
      rememberedNoteObservers.removeValue(forKey: eventID)
    } else {
      rememberedNoteObservers[eventID] = listeners
    }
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
    if reference.kind == ZapReceiptParser.kind {
      return EmbeddedEventLookup.cachedZap(for: reference).map(CachedQuote.zap)
    }
    if let kind = reference.kind, LookupOnlyEventKind.contains(kind) {
      return EmbeddedEventLookup.cachedLookupOnlyEvent(for: reference).map(CachedQuote.lookupOnly)
    }
    guard reference.kind == nil || reference.kind == 1 || reference.kind == 1111 else { return nil }
    if let item = rememberedTextNote(eventID: reference.id),
      !NIP40.hasExpired(item.expiresAt),
      reference.kind == nil || item.kind == reference.kind,
      reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
    {
      return .note(item)
    }
    guard reference.kind == nil else { return nil }
    if let zap = EmbeddedEventLookup.cachedZap(for: reference) { return .zap(zap) }
    return EmbeddedEventLookup.cachedLookupOnlyEvent(for: reference).map(CachedQuote.lookupOnly)
  }

  /// Checks a shown receipt against its recipient's Lightning provider. Stores
  /// nothing: only the relay pipeline records receipts that count as payments.
  @MainActor
  func verify(_ zap: ReferencedZap, allowsExternalRelayReads: Bool) async -> ReferencedZap {
    guard let recipient = zap.contents?.targetPublicKey else { return zap }
    var checked = zap
    let eventID = zap.eventID
    var stored = FetchDescriptor<RZapReceipt>(predicate: #Predicate { $0.eventId == eventID })
    stored.fetchLimit = 1
    if (try? ModelContext(modelContainer).fetchCount(stored)) == 1 {
      checked.verification = .verified
    } else {
      var outcome = await zapReceiptValidator.validate(encodedReceipt: zap.encodedReceipt)
      // The provider is found through the recipient's profile, which may not
      // be on this device yet.
      if case .deferred = outcome {
        await ProfileMetadataHydrator.shared.hydrate(
          publicKeys: [recipient], nostrData: self,
          fallsBackToAuthorWriteRelays: allowsExternalRelayReads
        )
        outcome = await zapReceiptValidator.validate(encodedReceipt: zap.encodedReceipt)
      }
      checked.verification = ZapVerification(outcome)
    }
    EmbeddedEventLookup.remember(checked)
    return checked
  }

  /// A note by id: the session cache, the device's event store, then this
  /// device's relays, then, like the thread screen, the reference's relay hints and its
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
    if let cached = cachedStoredOrRememberedTextNote(for: reference) {
      return .found(cached)
    }

    guard isNetworkEnabled else { return .couldNotLoad }

    let connected = await lookUpTextNoteOnConnectedRelays(
      eventID: reference.id,
      eventKinds: reference.lookupTextNoteKinds,
      requiredKind: reference.kind
    )
    if let item = connected.items.first {
      rememberTextNote(item)
      return .found(item)
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    guard allowsExternalRelayReads else {
      return LookupResult(nil, sourceOutcomes: connected.sourceOutcomes)
    }
    let external = await lookUpTextNoteOnExternalRelays(reference: reference)
    return mergeLookupResults(
      LookupResult(nil, sourceOutcomes: connected.sourceOutcomes),
      external
    )
  }

  /// Looks up a note only on the device's session cache, store, and healthy
  /// connected relays (without contacting external outbox or hint relays).
  @MainActor
  func lookUpTextNoteOnDeviceAndConnectedRelays(
    reference: NostrEventReference
  ) async -> LookupResult<FeedItem> {
    if let cached = cachedStoredOrRememberedTextNote(for: reference) {
      return .found(cached)
    }

    guard isNetworkEnabled else { return .couldNotLoad }

    let connected = await lookUpTextNoteOnConnectedRelays(
      eventID: reference.id,
      eventKinds: reference.lookupTextNoteKinds,
      requiredKind: reference.kind
    )
    if let item = connected.items.first {
      rememberTextNote(item)
      return .found(item)
    }
    guard !Task.isCancelled else { return .couldNotLoad }
    return LookupResult(nil, sourceOutcomes: connected.sourceOutcomes)
  }

  /// Contacts external relays (hints and the author's NIP-65 write relays).
  /// Callers must respect `allowsExternalRelayReads` before invoking this.
  @MainActor
  func lookUpTextNoteOnExternalRelays(
    reference: NostrEventReference
  ) async -> LookupResult<FeedItem> {
    if let cached = cachedStoredOrRememberedTextNote(for: reference) {
      return .found(cached)
    }
    guard isNetworkEnabled, !Task.isCancelled else { return .couldNotLoad }

    let hintRelayURLs = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    guard reference.publicKey != nil || !hintRelayURLs.isEmpty else {
      return .notFound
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
    guard let event = external.event else {
      return LookupResult(nil, sourceOutcomes: external.sourceOutcomes)
    }
    guard EmbeddedEventLookup.matches(event, reference),
      let item = NostrRelay.lookedUpItems([event], eventID: reference.id).first
    else {
      return .notFound
    }
    _ = try? await NostrEventStore.shared.insert([event])
    rememberTextNote(item)
    return .found(item)
  }

  @MainActor
  private func cachedStoredOrRememberedTextNote(for reference: NostrEventReference) -> FeedItem? {
    if let item = rememberedTextNote(eventID: reference.id),
      !NIP40.hasExpired(item.expiresAt),
      reference.kind == nil || item.kind == reference.kind,
      reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
    {
      return item
    }
    if let stored = NostrEventStore.shared.eventNow(id: reference.id),
      EmbeddedEventLookup.matches(stored, reference),
      let item = NostrRelay.lookedUpItems([stored], eventID: reference.id).first
    {
      rememberTextNote(item)
      return item
    }
    return nil
  }

  private func mergeLookupResults(
    _ first: LookupResult<FeedItem>,
    _ second: LookupResult<FeedItem>
  ) -> LookupResult<FeedItem> {
    if case .found = first { return first }
    if case .found = second { return second }
    if case .couldNotLoad = first { return .couldNotLoad }
    if case .couldNotLoad = second { return .couldNotLoad }
    return .notFound
  }

  /// Asks healthy connected relays for the note (or connecting relays only if
  /// none are connected yet) so dead sockets do not stall lookups for 8 seconds.
  private func lookUpTextNoteOnConnectedRelays(
    eventID: String,
    eventKinds: [EventKind],
    requiredKind: Int?
  ) async -> (items: [FeedItem], sourceOutcomes: [SourceOutcome]) {
    bootstrapConfiguredRelays()

    let connectedRelays = nostrRelays.filter(\.connected)
    let relays = connectedRelays.isEmpty ? nostrRelays.filter(\.isConnecting) : connectedRelays
    guard !relays.isEmpty else { return ([], []) }
    let subscriptionID = UUID().uuidString

    return await withCheckedContinuation { continuation in
      let lock = NSLock()
      var sourceOutcomes: [SourceOutcome] = []
      var itemByID: [String: FeedItem] = [:]
      var hasResumed = false

      func relayDidComplete(with page: RelayEventLookupPage) {
        lock.lock()
        guard !hasResumed else {
          lock.unlock()
          return
        }
        for item in page.items
        where item.id == eventID && (requiredKind == nil || item.kind == requiredKind) {
          itemByID[item.id] = item
        }
        sourceOutcomes.append(page.outcome)
        let shouldComplete = !itemByID.isEmpty || sourceOutcomes.count == relays.count
        let items = Array(itemByID.values)
        let outcomes = sourceOutcomes
        if shouldComplete {
          hasResumed = true
        }
        lock.unlock()

        guard shouldComplete else { return }

        DispatchQueue.main.async {
          if !items.isEmpty {
            for relay in relays {
              relay.cancelTextNoteLookup(subscriptionID: subscriptionID)
            }
          }
          continuation.resume(returning: (items, outcomes))
        }
      }

      for relay in relays {
        relay.subscribeTextNoteEvent(
          eventID: eventID,
          eventKinds: eventKinds,
          subscriptionID: subscriptionID
        ) { page in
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

  /// A repost row's card found its note: every feed showing the row
  /// completes it in place, with the same id, so resolving never adds a
  /// second row. Nothing is written; the note is already in the event store.
  @MainActor
  func announceResolvedRepost(eventID repostEventID: String, with original: FeedItem) {
    guard original.repost == nil,
      TextNoteFeedPolicy.accepts(content: original.content)
    else {
      return
    }
    for observer in resolvedRepostObservers.values {
      observer(repostEventID, original)
    }
  }

  /// Recovers older likes from each account's local relay configuration.
  @MainActor
  func backfillOwnReactionsIfNeeded(publicKeys: [String]) async {
    guard isNetworkEnabled else { return }
    let sources = publicKeys.map { $0.lowercased() }.flatMap { publicKey in
      storedRelays.activeRelayAddresses(for: publicKey)
        .compactMap(URL.init(string:))
        .map { OwnReactionBackfill.Source(publicKey: publicKey, relayURL: $0) }
    }
    await ownReactionBackfill.run(sources: sources)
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

  func fetchActivity(
    forPublicKey publicKey: String,
    force: Bool = false
  ) {
    guard isNetworkEnabled else { return }

    let now = Date()
    let scope = ActivityScope(publicKey: publicKey, kinds: ActivityKind.notificationKinds)
    if !force,
      let lastActivityFetch, lastActivityFetch.scope == scope,
      now.timeIntervalSince(lastActivityFetch.date) < activityFetchCooldown
    {
      return
    }

    lastActivityFetch = (scope, now)
    bootstrapConfiguredRelays()

    for relay in nostrRelays {
      relay.subscribeActivity(scope: scope)
    }
  }

  nonisolated private static func reportFeedProgress(
    completedSources: Int,
    totalSources: Int,
    to onProgress: (@MainActor @Sendable (FeedPageProgress) -> Void)?
  ) {
    guard let onProgress else { return }
    let progress = FeedPageProgress(
      completedSources: completedSources,
      totalSources: totalSources
    )
    DispatchQueue.main.async {
      MainActor.assumeIsolated {
        onProgress(progress)
      }
    }
  }

  /// Video discovery scans every returned row before deciding what to show.
  /// The ordinary feed merges and limits rows first, which hides candidates
  /// when another relay has a busier timeline.
  @MainActor
  func fetchOlderVideoFeedPages(
    scope: FeedScope,
    cursors: [String: FeedCursor],
    limit: Int
  ) async -> [String: FeedPage<FeedItem>] {
    let relays = nostrRelays.filter {
      cursors[$0.urlString] != nil && ($0.connected || $0.isConnecting)
    }
    let textNoteScope = scope.textNoteFeedScope
    return await withTaskGroup(of: (String, FeedPage<FeedItem>).self) { group in
      var pending = relays.makeIterator()
      func enqueueNext() {
        guard !Task.isCancelled, let relay = pending.next(),
          let cursor = cursors[relay.urlString]
        else { return }
        group.addTask { @MainActor in
          let subscriptionID = UUID().uuidString
          let page = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
              guard !Task.isCancelled else {
                continuation.resume(returning: FeedPage<FeedItem>(
                  items: [], cursor: nil, exhausted: false, hasUnansweredSources: true
                ))
                return
              }
              relay.subscribeOlderFeedItems(
                until: cursor.date, limit: limit, scope: textNoteScope,
                subscriptionID: subscriptionID
              ) { continuation.resume(returning: $0) }
            }
          } onCancel: {
            Task { @MainActor in relay.cancelFeedPage(subscriptionID: subscriptionID) }
          }
          return (relay.urlString, page)
        }
      }
      for _ in 0..<min(6, relays.count) { enqueueNext() }

      var pages: [String: FeedPage<FeedItem>] = [:]
      for await (relay, page) in group {
        pages[relay] = page
        enqueueNext()
      }
      return pages
    }
  }

  /// `allowsExternalRelayReads` decides whether a profile page may also read the
  /// author's NIP-65 write relays outside the configured set; Crew always does.
  func fetchOlderFeedPage(
    scope: FeedScope,
    cursor: FeedCursor?,
    limit: Int,
    allowsExternalRelayReads: Bool,
    onProgress: (@MainActor @Sendable (FeedPageProgress) -> Void)? = nil,
    onItems: (@MainActor @Sendable ([FeedItem]) -> Void)? = nil,
    onPresentationSettled: (@MainActor @Sendable () -> Void)? = nil
  ) async -> FeedPage<FeedItem> {
    guard scope.selectsNotes else {
      return FeedPage(items: [], cursor: nil, exhausted: true)
    }
    guard isNetworkEnabled else {
      return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays
      .filter { $0.connected || $0.isConnecting }
      .sorted { $0.connected && !$1.connected }
    let configuredRelayURLs = nostrRelays.compactMap { URL(string: $0.urlString) }
    let queriedRelayURLs = relays.compactMap { URL(string: $0.urlString) }
    let usesAuthorOutbox = !AuthorOutboxFeed.authors(
      for: scope,
      allowsExternalRelayReads: allowsExternalRelayReads
    ).isEmpty
    guard !relays.isEmpty || usesAuthorOutbox else {
      return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
    }

    let requestDate = cursor?.date ?? Date()
    let textNoteScope = scope.textNoteFeedScope
    let connectedConfiguredCount = relays.filter(\.connected).count
    let expectedFastSourcesCount =
      connectedConfiguredCount > 0 ? connectedConfiguredCount : relays.count

    let expectedPageCount = relays.count + (usesAuthorOutbox ? 1 : 0)
    let collector = OlderFeedPageCollector(
      scope: scope,
      limit: limit,
      expectedPageCount: expectedPageCount,
      expectedFastSourcesCount: expectedFastSourcesCount,
      onProgress: onProgress,
      onItems: onItems,
      onPresentationSettled: onPresentationSettled
    )

    return await withCheckedContinuation { continuation in
      collector.start(continuation: continuation, rememberFeedNotes: { [weak self] items in
        self?.rememberFeedNotes(items)
      })

      for relay in relays {
        let isFastRelay = connectedConfiguredCount > 0 ? relay.connected : true
        relay.subscribeOlderFeedItems(
          until: requestDate,
          limit: limit,
          scope: textNoteScope,
          includeReplies: scope.includesReplies,
          eventKinds: scope.requestedEventKinds,
          onItem: { item in
            collector.stream([item])
          }
        ) { relayPage in
          collector.complete(with: relayPage, countsTowardFastSources: isFastRelay)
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
            modelContainer: modelContainer,
            onItems: { items in
              collector.stream(items)
            }
          )
          collector.complete(with: outboxPage, countsTowardFastSources: false)
        }
      }
    }
  }

  private final class OlderFeedPageCollector: @unchecked Sendable {
    private let scope: FeedScope
    private let limit: Int
    private let expectedPageCount: Int
    private let expectedFastSourcesCount: Int
    private let onProgress: (@MainActor @Sendable (FeedPageProgress) -> Void)?
    private let onItems: (@MainActor @Sendable ([FeedItem]) -> Void)?
    private let onPresentationSettled: (@MainActor @Sendable () -> Void)?

    private let lock = NSLock()
    private var completedCount = 0
    private var settledFastCount = 0
    private var hasDiscoveredAnyItem = false
    private var didSettlePresentation = false
    private var presentationGraceWorkItem: DispatchWorkItem?
    private var itemsByID: [String: FeedItem] = [:]
    private var relayCursors: [FeedCursor] = []
    private var allRelaysExhausted = true
    private var hasUnansweredSources = false
    private var answeredCoverage = FeedAnsweredCoverage.none
    private var continuation: CheckedContinuation<FeedPage<FeedItem>, Never>?
    private var rememberFeedNotes: (@MainActor @Sendable ([FeedItem]) -> Void)?

    init(
      scope: FeedScope,
      limit: Int,
      expectedPageCount: Int,
      expectedFastSourcesCount: Int,
      onProgress: (@MainActor @Sendable (FeedPageProgress) -> Void)?,
      onItems: (@MainActor @Sendable ([FeedItem]) -> Void)?,
      onPresentationSettled: (@MainActor @Sendable () -> Void)?
    ) {
      self.scope = scope
      self.limit = limit
      self.expectedPageCount = expectedPageCount
      self.expectedFastSourcesCount = expectedFastSourcesCount
      self.onProgress = onProgress
      self.onItems = onItems
      self.onPresentationSettled = onPresentationSettled
    }

    func start(
      continuation: CheckedContinuation<FeedPage<FeedItem>, Never>,
      rememberFeedNotes: @escaping @MainActor @Sendable ([FeedItem]) -> Void
    ) {
      lock.lock()
      self.continuation = continuation
      self.rememberFeedNotes = rememberFeedNotes
      lock.unlock()
      NostrData.reportFeedProgress(completedSources: 0, totalSources: expectedPageCount, to: onProgress)
    }

    func stream(_ candidateItems: [FeedItem]) {
      let accepted = candidateItems.filter { scope.accepts($0) }
      guard !accepted.isEmpty else { return }

      lock.lock()
      let wasEmpty = !hasDiscoveredAnyItem
      hasDiscoveredAnyItem = true
      if wasEmpty {
        schedulePresentationGraceLocked()
      }
      lock.unlock()

      guard let onItems else { return }
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          onItems(accepted)
        }
      }
    }

    func complete(with relayPage: FeedPage<FeedItem>, countsTowardFastSources: Bool) {
      let accepted = relayPage.items.filter { scope.accepts($0) }
      lock.lock()
      for item in accepted {
        itemsByID[item.id] = item
      }
      if !accepted.isEmpty {
        let wasEmpty = !hasDiscoveredAnyItem
        hasDiscoveredAnyItem = true
        if wasEmpty {
          schedulePresentationGraceLocked()
        }
      }
      if let cursor = relayPage.cursor {
        relayCursors.append(cursor)
      }
      allRelaysExhausted = allRelaysExhausted && relayPage.exhausted
      hasUnansweredSources = hasUnansweredSources || relayPage.hasUnansweredSources
      answeredCoverage.merge(relayPage.completedCoverage)
      completedCount += 1
      if countsTowardFastSources {
        settledFastCount += 1
      }
      let currentCompleted = completedCount
      let shouldComplete = currentCompleted == expectedPageCount
      let fastSettled =
        expectedFastSourcesCount > 0 && settledFastCount == expectedFastSourcesCount
      let shouldNotifyPresentationSettled =
        (fastSettled || shouldComplete) ? emitPresentationSettledLocked() : false
      let mergedItems = shouldComplete ? itemsByID.values.sorted {
        if $0.createdAtTimestamp == $1.createdAtTimestamp {
          return $0.id < $1.id
        }
        return $0.createdAtTimestamp > $1.createdAtTimestamp
      } : []
      let continuation = shouldComplete ? self.continuation : nil
      let rememberFeedNotes = shouldComplete ? self.rememberFeedNotes : nil
      if shouldComplete {
        self.continuation = nil
        self.rememberFeedNotes = nil
      }
      let cursors = shouldComplete ? relayCursors : []
      let exhausted = allRelaysExhausted
      let unanswered = hasUnansweredSources
      let coverage = answeredCoverage
      lock.unlock()

      NostrData.reportFeedProgress(
        completedSources: currentCompleted,
        totalSources: expectedPageCount,
        to: onProgress
      )

      if shouldNotifyPresentationSettled, !shouldComplete, let onPresentationSettled {
        DispatchQueue.main.async {
          MainActor.assumeIsolated {
            onPresentationSettled()
          }
        }
      }

      guard shouldComplete, let continuation else { return }

      let pageItems = Array(mergedItems.prefix(limit))
      let nextCursor: FeedCursor?
      if mergedItems.count > limit {
        nextCursor = pageItems.last.map {
          FeedCursor(until: max(0, $0.createdAtTimestamp - 1))
        }
      } else {
        nextCursor = cursors.max { $0.until < $1.until }
      }
      let page = FeedPage(
        items: pageItems,
        cursor: nextCursor,
        exhausted: exhausted && coverage == .exhausted,
        hasUnansweredSources: unanswered,
        answeredCoverage: coverage
      )

      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          rememberFeedNotes?(page.items)
        }
        continuation.resume(returning: page)
      }
    }

    private func emitPresentationSettledLocked() -> Bool {
      guard !didSettlePresentation else { return false }
      didSettlePresentation = true
      presentationGraceWorkItem?.cancel()
      presentationGraceWorkItem = nil
      return true
    }

    private func schedulePresentationGraceLocked() {
      guard !didSettlePresentation, presentationGraceWorkItem == nil, let onPresentationSettled
      else { return }
      let workItem = DispatchWorkItem { [weak self] in
        guard let self else { return }
        self.lock.lock()
        let shouldNotify = self.emitPresentationSettledLocked()
        self.lock.unlock()
        guard shouldNotify else { return }
        MainActor.assumeIsolated {
          onPresentationSettled()
        }
      }
      presentationGraceWorkItem = workItem
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: workItem)
    }
  }

  /// See `fetchOlderFeedPage` for `allowsExternalRelayReads`.
  @MainActor
  func fetchLatestFeedPage(
    scope: FeedScope,
    limit: Int,
    allowsExternalRelayReads: Bool,
    onProgress: (@MainActor @Sendable (FeedPageProgress) -> Void)? = nil,
    onConfiguredSourcesSettled: (@MainActor @Sendable () -> Void)? = nil
  ) async -> FeedPage<FeedItem> {
    guard isNetworkEnabled else {
      return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
    }

    bootstrapConfiguredRelays()

    let relays = nostrRelays
      .filter { $0.connected || $0.isConnecting }
      .sorted { $0.connected && !$1.connected }
    let configuredRelayURLs = nostrRelays.compactMap { URL(string: $0.urlString) }
    let queriedRelayURLs = relays.compactMap { URL(string: $0.urlString) }
    let usesAuthorOutbox = !AuthorOutboxFeed.authors(
      for: scope,
      allowsExternalRelayReads: allowsExternalRelayReads
    ).isEmpty
    guard !relays.isEmpty || usesAuthorOutbox else {
      return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
    }

    let textNoteScope = scope.textNoteFeedScope
    let subscriptionID = UUID().uuidString
    let query = LatestFeedQuery()

    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(
            returning: FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
          )
          return
        }
        let lock = NSLock()
        var completedCount = 0
        var settledConfiguredCount = 0
        var itemsByID: [String: FeedItem] = [:]
        var relayCursors: [FeedCursor] = []
        var allRelaysExhausted = true
        var hasUnansweredSources = false
        var answeredCoverage = FeedAnsweredCoverage.none
        let expectedPageCount = relays.count + (usesAuthorOutbox ? 1 : 0)

        Self.reportFeedProgress(
          completedSources: 0,
          totalSources: expectedPageCount,
          to: onProgress
        )

        func relayDidComplete(with relayPage: FeedPage<FeedItem>, isConfigured: Bool) {
          lock.lock()
          for item in relayPage.items where scope.accepts(item) {
            itemsByID[item.id] = item
          }
          if let cursor = relayPage.cursor {
            relayCursors.append(cursor)
          }
          allRelaysExhausted = allRelaysExhausted && relayPage.exhausted
          hasUnansweredSources = hasUnansweredSources || relayPage.hasUnansweredSources
          answeredCoverage.merge(relayPage.completedCoverage)
          completedCount += 1
          if isConfigured { settledConfiguredCount += 1 }
          let configuredSettled = isConfigured && settledConfiguredCount == relays.count
          let currentCompleted = completedCount
          let shouldComplete = currentCompleted == expectedPageCount
          let mergedItems = shouldComplete ? itemsByID.values.sorted {
            if $0.createdAtTimestamp == $1.createdAtTimestamp {
              return $0.id < $1.id
            }
            return $0.createdAtTimestamp > $1.createdAtTimestamp
          } : []
          lock.unlock()

          if configuredSettled, let onConfiguredSourcesSettled {
            DispatchQueue.main.async { onConfiguredSourcesSettled() }
          }

          Self.reportFeedProgress(
            completedSources: currentCompleted,
            totalSources: expectedPageCount,
            to: onProgress
          )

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
            exhausted: allRelaysExhausted && answeredCoverage == .exhausted,
            hasUnansweredSources: hasUnansweredSources,
            answeredCoverage: answeredCoverage
          )

          DispatchQueue.main.async {
            self.rememberFeedNotes(page.items)
            continuation.resume(returning: page)
          }
        }

        for relay in relays {
          relay.subscribeLatestFeedItems(
            limit: limit,
            scope: textNoteScope,
            includeReplies: scope.includesReplies,
            eventKinds: scope.requestedEventKinds,
            subscriptionID: subscriptionID
          ) { relayPage in
            relayDidComplete(with: relayPage, isConfigured: true)
          }
        }

        if usesAuthorOutbox {
          query.outbox = Task { @MainActor in
            let outboxPage = await AuthorOutboxFeed.fetchPage(
              scope: scope,
              until: nil,
              limit: limit,
              allowsExternalRelayReads: allowsExternalRelayReads,
              discoveryRelayURLs: configuredRelayURLs,
              excludingRelayURLs: queriedRelayURLs,
              modelContainer: modelContainer
            )
            relayDidComplete(with: outboxPage, isConfigured: false)
          }
        }
      }
    } onCancel: {
      Task { @MainActor in
        query.outbox?.cancel()
        for relay in relays {
          relay.cancelFeedPage(subscriptionID: subscriptionID)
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

    let relays = nostrRelays
      .filter { $0.connected || $0.isConnecting }
      .sorted { $0.connected && !$1.connected }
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

  /// Reads the likes and zaps `publicKey` gave, from this device and the
  /// key's own relays.
  @MainActor
  func givenActivityReader(
    publicKey: String, kinds: Set<ActivityKind> = GivenActivityReader.kinds,
    zapDirection: ActivityDirection = .given
  ) -> GivenActivityReader {
    let validator = zapReceiptValidator
    return GivenActivityReader(
      publicKey: publicKey,
      modelContainer: modelContainer,
      kinds: kinds,
      zapDirection: zapDirection,
      hydrateProfiles: { [weak self] publicKeys in
        guard let self else { return }
        let missing = ProfileMetadataHydrator.publicKeysMissingDisplayMetadata(
          publicKeys, modelContainer: self.modelContainer
        )
        guard !missing.isEmpty else { return }
        await ProfileMetadataHydrator.shared.hydrate(publicKeys: missing, nostrData: self)
      },
      validate: { await validator.validate(encodedReceipt: $0) }
    )
  }

  /// The relays that hold what `publicKey` gave, or none while offline.
  @MainActor
  func givenActivityRelays(publicKey: String) -> [URL] {
    guard isNetworkEnabled else { return [] }
    return storedRelays.activeRelayAddresses(for: publicKey).compactMap(URL.init(string:))
  }

  /// The relays select Home's live events by the scope's authors or terms;
  /// the admission keeps only what the scope shows, so the new-posts counter
  /// counts the same posts the latest page will bring.
  func updateHomeFeedScope(_ scope: FeedScope) {
    guard homeFeedScope != scope else { return }

    homeFeedScope = scope
    homeLiveAdmission.setDisplayRule { scope.shows($0) }
    let textScope = scope.textNoteFeedScope
    textNoteFeedScope = textScope
    notifyHomeLiveSnapshot(homeLiveAdmission.reset(collecting: true))

    for relay in nostrRelays {
      relay.setTextNoteFeedScope(textScope)
    }
  }

  /// Follows `hashtags` live for one hashtag feed, beside Home's subscription.
  /// Its posts reach the feed through the event store.
  func openLiveHashtagFeed(id: String, hashtags: [String]) {
    guard liveHashtagFeeds[id] != hashtags else { return }
    liveHashtagFeeds[id] = hashtags
    for relay in nostrRelays {
      relay.openLiveHashtagFeed(id: id, hashtags: hashtags)
    }
  }

  func closeLiveHashtagFeed(id: String) {
    guard liveHashtagFeeds.removeValue(forKey: id) != nil else { return }
    for relay in nostrRelays {
      relay.closeLiveHashtagFeed(id: id)
    }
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

  func consumeHomeLiveBacklog(_ eventIDs: Set<String>) {
    if let snapshot = homeLiveAdmission.consumeBacklog(eventIDs) {
      notifyHomeLiveSnapshot(snapshot)
    }
  }

  /// An event published from this device that a relay accepted. It reaches
  /// the event store like one a relay delivered. Reposts and reactions are
  /// shown before any relay answers, but only reach the store through this,
  /// so a publish every relay refused leaves nothing behind there.
  @MainActor
  func storeAcceptedEvent(_ event: Event) {
    if TextNoteFeedPolicy.rawEventKinds.contains(event.kind.integerValue) {
      rememberLocallyPublishedFeedEvent(event.id)
    }
    RelayEventIngester.shared.submit(event)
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

  @discardableResult
  func admitHomeLiveEvent(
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
  func persistPublishedProfileMetadata(_ event: Event) -> Bool {
    RelayEventIngester.shared.submit(event)
    return applyProfileMetadata([event]) != nil
  }

  /// Profiles (kind 0) the event store holds for these keys, written to the
  /// profile cache, so every screen shows them without asking a relay. Returns
  /// the events found: one per key at most, the newest the store kept.
  @MainActor
  @discardableResult
  func loadStoredProfiles(publicKeys: [String]) async -> [Event] {
    let keys = Array(Set(publicKeys.map { $0.lowercased() }))
    guard !keys.isEmpty else { return [] }
    let events = (try? await NostrEventStore.shared.events(
      matching: StoreFilter(authors: keys, kinds: [0])
    )) ?? []
    applyProfileMetadata(events)
    return events
  }

  /// Writes kind 0 events into the profile cache: a newer event replaces the
  /// cached metadata, the same event is not written twice, and a changed
  /// NIP-05 identifier is verified again. Returns the number of profiles that
  /// changed, or nil when saving failed.
  @MainActor
  @discardableResult
  func applyProfileMetadata(_ events: [Event]) -> Int? {
    let context = ModelContext(modelContainer)
    let changedCount = RUserProfile.apply(events, in: context)
    guard changedCount > 0 else { return 0 }
    do {
      try context.save()
    } catch {
      print("Error saving profile metadata: \(error)")
      return nil
    }
    notifyPersistedProfiles()
    for relay in nostrRelays {
      relay.refreshProfileSubscription()
    }
    return changedCount
  }

  @discardableResult
  @MainActor
  func wipeLocalDataPreservingKeysAndRelays() -> Bool {
    guard !isWipingLocalData else { return false }
    isWipingLocalData = true
    crewGraph.select(nil)
    disconnect()
    nostrRelays.removeAll()
    contactListFetchDates.removeAll()
    followListActivity.resetAll()
    ProfileMetadataHydrator.shared.resetAttempts()
    lookedUpTextNotes.removeAllObjects()
    followerRefreshTimeouts.values.forEach { $0.cancel() }
    followerRefreshTimeouts.removeAll()
    followerRefreshes.removeAll()
    followerScanActivity.endedAll()
    followerCandidatePublishDates.removeAll()
    followerCandidateFlushes.values.forEach { $0.cancel() }
    followerCandidateFlushes.removeAll()
    profileTextNoteFetchDates.removeAll()
    lastActivityFetch = nil
    NostrRelay.resetIngestionGate()
    RemoteVideoCache.shared.removeAll()
    Task { @MainActor in RelayHealthStore.shared.reset() }
    notifyHomeLiveSnapshot(homeLiveAdmission.reset(collecting: false))

    let context = ModelContext(modelContainer)

    do {
      try deleteAll(RContactList.self, in: context)
      try deleteAll(RCrewSnapshot.self, in: context)
      try deleteAll(RZapReceipt.self, in: context)
      try deleteAll(RFollowNotification.self, in: context)
      try deleteAll(RUserProfile.self, in: context)
      try deleteAll(AppConsole.self, in: context)
      try deleteAll(PendingPost.self, in: context)
      try context.save()
      ownReactionBackfill.suspend()

      updateLastSeenDate()
      storedRelays.loadData()
      localDataResetToken += 1
      // The relays stay disconnected until the event store is empty, so no
      // event they send is lost or kept from before the wipe.
      Task { @MainActor [weak self, ownReactionBackfill] in
        await ownReactionBackfill.waitUntilStopped()
        await RelayEventIngester.shared.removeAll()
        ownReactionBackfill.resume()
        guard let self else { return }
        self.isWipingLocalData = false
        self.bootstrapConfiguredRelays()
        self.localDataEpoch += 1
      }
      return true
    } catch {
      print("Error wiping local data: \(error)")
      isWipingLocalData = false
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
    let timestamp = Timestamp(date: date).timestamp
    defaults.setValue(timestamp, forKey: Self.lastSeenDefaultsKey)
    self.lastSeenDate = Date(timeIntervalSince1970: Double(timestamp))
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
