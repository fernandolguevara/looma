/*
 The `NostrRelay` class manages WebSocket communication with Nostr relays and uses **SwiftData** for local persistence.

 1. **Connection Lifecycle**
    - `connect()`: Opens a WebSocket connection and begins listening for messages.
    - `disconnect()`: Stops pinging, cancels the connection, and marks it as disconnected.
    - `retryConnect()`: Attempts to reconnect if the connection is lost (with retry limits).
    - `startPing()`: Sends periodic pings every 30 seconds to keep the session alive.

 2. **Subscriptions**
    - `subscribeProfiles()` and `unsubscribeProfiles()`: Manage subscriptions for user metadata (`setMetadata` events).
    - `subscribeTextNotes()` and `unsubscribeTextNotes()`: Handle subscriptions for text note events.
    - `subscribeContactList(forPublicKey:)`: Subscribes to contact lists (following/followedBy).
    - `unsubscribeContactList(withId:)` and `unsubscribeContactListForAll()`: Remove contact list subscriptions.
    - `subscribe()` / `unsubscribe()`: Convenience methods to manage all subscriptions at once.

 3. **Message Handling**
    - `handleSocketEvent(_:from:)`: Receives the socket's frames one at a time and forwards them to `parse()`.
    - `parse(_:)`: Processes messages based on type (event, notice, EOSE).
      Every event goes to the device's event store (`RelayEventIngester`); notes
      and reposts are read from there. Profiles, contact lists, reactions, zaps
      and activity are still saved to SwiftData (`RUserProfile`, `RContactList`, …),
      deduped, buffered, and written in small batches.

 4. **Bootstrap Logic**
    - Flushes buffered records after the first EOSE (“End of Stored Events”) signal.
    - After bootstrap, new events continue through the same bounded write buffer.

 5. **Integration**
    - Opens its socket through `RelayTransport` and handles that socket's lifecycle events.
    - Works together with `NostrData` to manage relay connections and persisted data.

 In short, `NostrRelay` handles the live connection to Nostr relays, syncing network events into SwiftData models for offline and real-time use.
 */

import Foundation
import NostrKit
import SwiftData

private final class NostrEventIngestionGate {
  static let shared = NostrEventIngestionGate()

  private let lock = NSLock()
  private var eventIDs = Set<String>()
  private var eventIDQueue: [String] = []
  private let maxEventIDs = 2_000

  func claim(_ eventID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }

    guard !eventIDs.contains(eventID) else { return false }

    eventIDs.insert(eventID)
    eventIDQueue.append(eventID)

    while eventIDQueue.count > maxEventIDs {
      let removedID = eventIDQueue.removeFirst()
      eventIDs.remove(removedID)
    }

    return true
  }

  /// Whether the event was already ingested this session, without claiming it.
  func hasClaimed(_ eventID: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return eventIDs.contains(eventID)
  }

  func reset() {
    lock.lock()
    defer { lock.unlock() }

    eventIDs.removeAll()
    eventIDQueue.removeAll()
  }
}

struct RelayFollowPersistenceEvent: Sendable {
  let eventID: String
  let followerPublicKey: String
  let targetPublicKey: String
  let createdAt: Date
}

struct RelayActivityPersistenceEvent: Sendable {
  let encodedEvent: Data
  let targetPublicKey: String
}

struct RelayMuteListPage: Sendable {
  let events: [MuteListEvent]
  let completedByEOSE: Bool
}

struct RelayPersistenceBatch: Sendable {
  let profileEvents: [Data]
  let reactionEvents: [Data]
  let zapReceipts: [ValidatedZapReceipt]
  let followEvents: [RelayFollowPersistenceEvent]
  let threadActivityEvents: [RelayActivityPersistenceEvent]

  var isEmpty: Bool {
    profileEvents.isEmpty
      && reactionEvents.isEmpty
      && zapReceipts.isEmpty
      && followEvents.isEmpty
      && threadActivityEvents.isEmpty
  }
}

struct RelayPersistenceResult: Sendable {
  let activityItems: [ActivityItem]
  let didPersistProfiles: Bool
  let errorDescription: String?
}

@ModelActor
actor RelayPersistenceActor {
  private static let maxStoredActivityItems = 1_000
  private static let pruneBatchSize = 150
  private var zapReceiptInsertionsSincePrune = 0
  private var followInsertionsSincePrune = 0

  func ingest(_ batch: RelayPersistenceBatch) -> RelayPersistenceResult {
    guard !batch.isEmpty else {
      return RelayPersistenceResult(
        activityItems: [],
        didPersistProfiles: false,
        errorDescription: nil
      )
    }

    let decoder = JSONDecoder()
    var profileCache: [String: RUserProfile] = [:]
    var activityItems: [ActivityItem] = []
    var didPersistProfiles = false
    var insertedZapReceiptCount = 0
    var insertedFollowCount = 0

    // Every profile write uses the one rule `RUserProfile.apply` follows, as
    // the search and the event store's profiles do.
    let profileEvents = batch.profileEvents.compactMap { try? decoder.decode(Event.self, from: $0) }
    if RUserProfile.apply(profileEvents, in: modelContext) > 0 {
      didPersistProfiles = true
    }

    // Reactions are kept by the event store like every relay event; here
    // they only become activity for the open screens.
    for data in batch.reactionEvents {
      guard let event = try? decoder.decode(Event.self, from: data),
        let reaction = NostrReaction(event: event),
        let activityItem = ActivityItem(
          event: event,
          targetPublicKey: reaction.targetPublicKey,
          actorProfile: existingProfileForPublicKey(
            event.publicKey,
            profileCache: &profileCache
          )
        )
      else {
        continue
      }
      activityItems.append(activityItem)
    }

    for receipt in batch.zapReceipts {
      guard let storedReceipt = insertZapReceipt(receipt) else { continue }
      activityItems.append(
        ActivityItem(
          zapReceipt: storedReceipt,
          actorProfile: receipt.isAnonymous
            ? nil
            : existingProfileForPublicKey(
              receipt.senderPublicKey,
              profileCache: &profileCache
            )
        )
      )
      insertedZapReceiptCount += 1
    }

    var processedFollowEventKeys = Set<String>()
    for pendingEvent in batch.followEvents {
      let relationshipID = ActivityItem.followRelationshipID(
        followerPublicKey: pendingEvent.followerPublicKey,
        targetPublicKey: pendingEvent.targetPublicKey
      )
      let eventKey = "\(relationshipID):\(pendingEvent.eventID)"
      guard processedFollowEventKeys.insert(eventKey).inserted,
        let notification = insertFollowNotificationEvent(
          pendingEvent,
          profileCache: &profileCache
        )
      else {
        continue
      }
      activityItems.append(
        ActivityItem(
          followNotification: notification,
          actorProfile: notification.followerProfile
        )
      )
      insertedFollowCount += 1
    }

    // Replies and mentions are kept by the event store like every relay
    // event; here they only become activity for the open screens.
    for pendingEvent in batch.threadActivityEvents {
      guard let event = try? decoder.decode(Event.self, from: pendingEvent.encodedEvent),
        let item = threadActivityItem(
          event,
          targetPublicKey: pendingEvent.targetPublicKey,
          profileCache: &profileCache
        )
      else {
        continue
      }
      activityItems.append(item)
    }

    do {
      try modelContext.save()
      zapReceiptInsertionsSincePrune += insertedZapReceiptCount
      if zapReceiptInsertionsSincePrune >= Self.pruneBatchSize {
        pruneStoredZapReceipts()
        zapReceiptInsertionsSincePrune = 0
      }
      followInsertionsSincePrune += insertedFollowCount
      if followInsertionsSincePrune >= Self.pruneBatchSize {
        pruneStoredFollowNotifications()
        followInsertionsSincePrune = 0
      }
      return RelayPersistenceResult(
        activityItems: activityItems,
        didPersistProfiles: didPersistProfiles,
        errorDescription: nil
      )
    } catch {
      modelContext.rollback()
      return RelayPersistenceResult(
        activityItems: [],
        didPersistProfiles: false,
        errorDescription: error.localizedDescription
      )
    }
  }

  private func insertZapReceipt(_ receipt: ValidatedZapReceipt) -> RZapReceipt? {
    guard !exists(RZapReceipt.self, eventID: receipt.eventID) else { return nil }
    let storedReceipt = RZapReceipt(receipt)
    modelContext.insert(storedReceipt)
    return storedReceipt
  }

  private func insertFollowNotificationEvent(
    _ event: RelayFollowPersistenceEvent,
    profileCache: inout [String: RUserProfile]
  ) -> RFollowNotification? {
    let followerPublicKey = event.followerPublicKey
    let targetPublicKey = event.targetPublicKey
    let relationshipID = ActivityItem.followRelationshipID(
      followerPublicKey: followerPublicKey,
      targetPublicKey: targetPublicKey
    )
    let descriptor = FetchDescriptor<RFollowNotification>(
      predicate: #Predicate {
        $0.followerPublicKey == followerPublicKey
          && $0.targetPublicKey == targetPublicKey
      }
    )

    let existing = (try? modelContext.fetch(descriptor)) ?? []
    func sourceEventID(for notification: RFollowNotification) -> String {
      notification.sourceEventId.isEmpty ? notification.eventId : notification.sourceEventId
    }

    let newestStored = existing.max { lhs, rhs in
      if lhs.createdAt == rhs.createdAt {
        return sourceEventID(for: lhs) < sourceEventID(for: rhs)
      }
      return lhs.createdAt < rhs.createdAt
    }
    let incomingIsNewer = newestStored.map {
      event.createdAt > $0.createdAt
        || (event.createdAt == $0.createdAt && event.eventID > sourceEventID(for: $0))
    } ?? true

    let notification: RFollowNotification
    if let newestStored {
      notification = newestStored
      let storedSourceEventID = sourceEventID(for: notification)
      for duplicate in existing where duplicate !== newestStored {
        modelContext.delete(duplicate)
      }
      // Migrate event-ID-keyed rows in place. The stable relationship key also
      // lets the same kind 3 confirm follows of multiple stored accounts.
      notification.eventId = relationshipID
      notification.sourceEventId = storedSourceEventID
      guard incomingIsNewer else { return nil }
      notification.sourceEventId = event.eventID
      notification.createdAt = event.createdAt
    } else {
      notification = RFollowNotification(
        eventId: relationshipID,
        sourceEventId: event.eventID,
        followerPublicKey: event.followerPublicKey,
        targetPublicKey: event.targetPublicKey,
        createdAt: event.createdAt
      )
      modelContext.insert(notification)
    }

    notification.followerProfile = existingProfileForPublicKey(
      event.followerPublicKey,
      profileCache: &profileCache
    )
    return notification
  }

  private func threadActivityItem(
    _ event: Event,
    targetPublicKey: String,
    profileCache: inout [String: RUserProfile]
  ) -> ActivityItem? {
    guard let threadItem = ThreadItem(event: event) else { return nil }
    return ActivityItem(
      threadItem: threadItem,
      targetPublicKey: targetPublicKey,
      actorProfile: existingProfileForPublicKey(
        event.publicKey,
        profileCache: &profileCache
      )
    )
  }

  private func exists<Model: PersistentModel>(_ type: Model.Type, eventID: String) -> Bool {
    if type == RZapReceipt.self {
      let targetEventID = eventID
      var descriptor = FetchDescriptor<RZapReceipt>(
        predicate: #Predicate { $0.eventId == targetEventID }
      )
      descriptor.fetchLimit = 1
      return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }
    if type == RFollowNotification.self {
      let targetEventID = eventID
      var descriptor = FetchDescriptor<RFollowNotification>(
        predicate: #Predicate { $0.eventId == targetEventID }
      )
      descriptor.fetchLimit = 1
      return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }
    return false
  }

  private func existingProfileForPublicKey(
    _ publicKey: String,
    profileCache: inout [String: RUserProfile]
  ) -> RUserProfile? {
    if let cached = profileCache[publicKey] {
      return cached
    }

    let targetPublicKey = publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == targetPublicKey }
    )
    descriptor.fetchLimit = 1
    if let existing = try? modelContext.fetch(descriptor).first {
      profileCache[publicKey] = existing
      return existing
    }

    return nil
  }

  private func pruneStoredFollowNotifications() {
    var descriptor = FetchDescriptor<RFollowNotification>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = Self.maxStoredActivityItems + Self.pruneBatchSize
    guard let notifications = try? modelContext.fetch(descriptor),
      notifications.count > Self.maxStoredActivityItems
    else {
      return
    }
    for notification in notifications.dropFirst(Self.maxStoredActivityItems) {
      modelContext.delete(notification)
    }
    try? modelContext.save()
  }

  private func pruneStoredZapReceipts() {
    var descriptor = FetchDescriptor<RZapReceipt>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = Self.maxStoredActivityItems + Self.pruneBatchSize
    guard let receipts = try? modelContext.fetch(descriptor),
      receipts.count > Self.maxStoredActivityItems
    else {
      return
    }
    for receipt in receipts.dropFirst(Self.maxStoredActivityItems) {
      modelContext.delete(receipt)
    }
    try? modelContext.save()
  }
}

/// One relay's answer to a lookup by id, and how the relay ended it.
struct RelayEventLookupPage {
  let items: [FeedItem]
  let outcome: SourceOutcome
}

/// How many times, and how soon, a relay that dropped is asked to reconnect.
///
/// Opening the socket proves nothing: some relays accept the upgrade and then
/// fail on the first frame. The budget therefore refills only once the
/// connection has carried traffic (`recordHealthyConnection`), so a relay that
/// cannot be used runs out of retries instead of cycling forever.
struct RelayReconnectBackoff: Equatable {
  let maximumRetries: Int
  let delayStep: TimeInterval
  let maximumDelay: TimeInterval
  private(set) var retryCount = 0

  init(maximumRetries: Int = 5, delayStep: TimeInterval = 1.5, maximumDelay: TimeInterval = 10) {
    self.maximumRetries = maximumRetries
    self.delayStep = delayStep
    self.maximumDelay = maximumDelay
  }

  /// The wait before the next attempt, or nil once the budget is spent.
  mutating func nextDelay() -> TimeInterval? {
    guard retryCount < maximumRetries else { return nil }
    retryCount += 1
    return min(Double(retryCount) * delayStep, maximumDelay)
  }

  /// The connection delivered a frame or answered a ping.
  mutating func recordHealthyConnection() {
    retryCount = 0
  }

  mutating func reset() {
    retryCount = 0
  }
}

/// Coordinates `followedBy` contact-list scans across relays that share one
/// `refreshID` so scanning a large profile never opens 11 simultaneous
/// multi-page kind-3 firehoses or keeps fetching once enough unique followers
/// have been collected.
private final class FollowedByScanCoordinator: @unchecked Sendable {
  static let shared = FollowedByScanCoordinator()

  static let maxConcurrentRelaysPerRefresh = 3
  static let maxCollectedFollowersPerRefresh = 10_000
  private static let maxTrackedRefreshes = 24

  enum AcquireDecision {
    case sendNow
    case queued
    case globalCapReached
  }

  struct QueuedRelay {
    weak var relay: NostrRelay?
    let relayID: ObjectIdentifier
    let subscriptionID: String
  }

  enum DrainAction {
    case resume(QueuedRelay)
    case complete(QueuedRelay)
  }

  private final class WeakRelayBox {
    weak var relay: NostrRelay?
    init(_ relay: NostrRelay) { self.relay = relay }
  }

  private struct RefreshState {
    var collectedFollowers = Set<String>()
    var reachedGlobalCap = false
    var activeRelays: [ObjectIdentifier: WeakRelayBox] = [:]
    var queuedRelays: [QueuedRelay] = []
  }

  private let lock = NSLock()
  private var states: [UUID: RefreshState] = [:]
  private var refreshOrder: [UUID] = []

  func hasReachedGlobalCap(refreshID: UUID) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return states[refreshID]?.reachedGlobalCap == true
  }

  func recordFollower(_ publicKey: String, refreshID: UUID) {
    lock.lock()
    defer { lock.unlock() }
    var state = ensureStateLocked(for: refreshID)
    guard !state.reachedGlobalCap else { return }
    state.collectedFollowers.insert(publicKey)
    if state.collectedFollowers.count >= Self.maxCollectedFollowersPerRefresh {
      state.reachedGlobalCap = true
      // Keep only the cap flag once reached so thousands of keys don't stay
      // pinned across relays.
      state.collectedFollowers.removeAll(keepingCapacity: false)
    }
    states[refreshID] = state
  }

  func acquireOrQueue(
    relay: NostrRelay,
    subscriptionID: String,
    refreshID: UUID
  ) -> AcquireDecision {
    lock.lock()
    defer { lock.unlock() }
    var state = ensureStateLocked(for: refreshID)
    pruneDeadRelaysLocked(&state)

    if state.reachedGlobalCap {
      states[refreshID] = state
      return .globalCapReached
    }

    let relayID = ObjectIdentifier(relay)
    if state.activeRelays[relayID]?.relay === relay {
      states[refreshID] = state
      return .sendNow
    }

    if state.activeRelays.count < Self.maxConcurrentRelaysPerRefresh {
      state.queuedRelays.removeAll { $0.relayID == relayID }
      state.activeRelays[relayID] = WeakRelayBox(relay)
      states[refreshID] = state
      return .sendNow
    }

    if !state.queuedRelays.contains(where: { $0.relayID == relayID }) {
      state.queuedRelays.append(
        QueuedRelay(relay: relay, relayID: relayID, subscriptionID: subscriptionID)
      )
      states[refreshID] = state
    }
    return .queued
  }

  func releaseAndDrain(relay: NostrRelay, refreshID: UUID) -> [DrainAction] {
    lock.lock()
    guard var state = states[refreshID] else {
      lock.unlock()
      return []
    }

    let relayID = ObjectIdentifier(relay)
    state.activeRelays.removeValue(forKey: relayID)
    state.queuedRelays.removeAll { $0.relayID == relayID }
    pruneDeadRelaysLocked(&state)

    var actions: [DrainAction] = []
    if state.reachedGlobalCap {
      actions = state.queuedRelays.map { .complete($0) }
      state.queuedRelays.removeAll()
    } else {
      while state.activeRelays.count < Self.maxConcurrentRelaysPerRefresh,
        let nextIndex = state.queuedRelays.firstIndex(where: { $0.relay?.connected == true })
      {
        let next = state.queuedRelays.remove(at: nextIndex)
        if let queuedRelay = next.relay {
          state.activeRelays[next.relayID] = WeakRelayBox(queuedRelay)
          actions.append(.resume(next))
        }
      }
    }

    if state.activeRelays.isEmpty && state.queuedRelays.isEmpty {
      state.collectedFollowers.removeAll(keepingCapacity: false)
    }
    states[refreshID] = state
    lock.unlock()
    return actions
  }

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    states.removeAll()
    refreshOrder.removeAll()
  }

  private func ensureStateLocked(for refreshID: UUID) -> RefreshState {
    if let existing = states[refreshID] {
      return existing
    }
    let state = RefreshState()
    states[refreshID] = state
    refreshOrder.append(refreshID)
    while refreshOrder.count > Self.maxTrackedRefreshes {
      let oldest = refreshOrder.removeFirst()
      states.removeValue(forKey: oldest)
    }
    return state
  }

  private func pruneDeadRelaysLocked(_ state: inout RefreshState) {
    state.activeRelays = state.activeRelays.filter { $0.value.relay != nil }
    state.queuedRelays.removeAll { $0.relay == nil }
  }
}

final class NostrRelay: NSObject, @unchecked Sendable {

  private static let textNoteSubscriptionLimit = 80
  private static let feedEventKinds = TextNoteFeedPolicy.homeEventKinds
  private static let rawFeedEventKinds = TextNoteFeedPolicy.homeRawEventKinds
  private static let reactionHistoryWindow: TimeInterval = -6 * 60 * 60
  private static let reactionSubscriptionLimit = 500
  private static let maxBufferedProfiles = 180
  private static let maxBufferedReactions = 200
  private static let maxPendingZapReceipts = 200
  private static let zapReceiptSubscriptionLimit = 400
  private static let writeBatchSize = 24
  private static let writeBatchDelay: TimeInterval = 0.35
  private static let maxProfileSubscriptionAuthors = 160
  private static let profileSubscriptionLimit = 160
  private static let activitySubscriptionLimit = 100
  /// Kind 3 events are entire follow lists, not one-line notifications.
  /// Keep these REQ limits small so a Follows tab cannot decode hundreds of them.
  private static let activityFollowSubscriptionLimit = 20
  private static let activityFollowPageLimit = 20
  private static let maxActivitySubscriptions = 4
  private static let activityPageTimeout: TimeInterval = 10
  private static let profileTextNoteSubscriptionLimit = 80
  private static let maxProfileTextNoteSubscriptions = 8
  private static let profileTextNoteSubscriptionTimeout: TimeInterval = 12
  private static let eventLookupSubscriptionTimeout: TimeInterval = 8
  private static let maxActiveRepostLookups = 4
  private static let maxQueuedRepostLookups = 80
  private static let repostLookupSubscriptionTimeout: TimeInterval = 8
  private static let olderTextNotePageTimeout: TimeInterval = 10
  private static let threadPageTimeout: TimeInterval = 10
  private static let profileSearchTimeout: TimeInterval = 4
  private static let muteListTimeout: TimeInterval = 6
  private static let profileRefreshDelay: TimeInterval = 1.5
  private static let contactListFollowingLimit = 1
  private static let contactListFollowedByPageLimit = 500
  /// Followers are paged back through each relay until a page adds nobody new
  /// or this many have been found.
  private static let maxFollowedByScan = 10_000

  let urlString: String
  let modelContainer: ModelContainer
  private let persistenceActor: RelayPersistenceActor
  private let eventIngester: RelayEventIngester
  private let homeLiveAdmission: (String, Int64, FeedItem?) -> HomeLiveAdmissionResult
  var onActivityItemsPersisted: (([ActivityItem]) -> Void)?
  var onProfilesPersisted: (() -> Void)?
  /// Reports all followers found so far and whether the relay exhausted its pages.
  var onFollowersPage:
    ((_ ownerPublicKey: String, _ refreshID: UUID, _ publicKeys: Set<String>, _ state: FollowerRelayPageState) -> Void)?

  /// The socket this relay owns. Events from any other socket, such as one
  /// retired by a reconnect, are ignored.
  var connection: (any RelayConnection)?
  /// Frames are decoded and their events verified here, off the main thread.
  private lazy var decodingQueue = DispatchQueue(
    label: "nostr.relay.decode.\(urlString)", qos: .userInitiated
  )
  var connected = false
  var isConnecting = false
  var shouldReconnect = false
  var pingTimer: Timer?
  private var reconnectBackoff = RelayReconnectBackoff()
  private var connectionID = UUID().uuidString
  private var reconnectWorkItem: DispatchWorkItem?

  /// A retry is already scheduled. Asking this relay to connect again would
  /// only cancel the backoff it is waiting out.
  var isAwaitingReconnect: Bool { reconnectWorkItem != nil }

  var subs: Int = 0

  var authors: Set<String> = []

  var homeLiveCursor: Timestamp?
  var bootstrapedProfiles = false
  var bootstrapedTextNotes = false
  var bootstrapedReactions = false

  var textNoteSub: Subscription?
  var profileSub: Subscription?
  var reactionSub: Subscription?
  private var zapReceiptSub: Subscription?

  var contactListSubs: [ContactListSub] = []
  var activitySubs: [ActivitySub] = []
  var profileTextNoteSubs: [ProfileTextNoteSub] = []
  private var textNotePageSubs: [TextNotePageSub] = []
  private var activityPageSubs: [ActivityPageSub] = []
  private var eventLookupSubs: [EventLookupSub] = []
  private var threadPageSubs: [ThreadPageSub] = []
  private var threadEventLookupSubs: [ThreadEventLookupSub] = []
  private var profileSearchSubs: [ProfileSearchSub] = []
  private var muteListSubs: [MuteListSub] = []
  private var repostLookupSubs: [RepostLookupSub] = []
  private var repostLookupQueue: [String] = []
  private var pendingRepostLookupsByTargetID: [String: [Event]] = [:]
  private var activeRepostLookupTargetIDs = Set<String>()
  private var textNoteFeedScope: TextNoteFeedScope = .global
  private var pendingProfileEvents: [Event] = []
  private var pendingReactionEvents: [Event] = []
  private var pendingZapReceipts: [ValidatedZapReceipt] = []
  private var pendingZapReceiptValidation: [String: Data] = [:]
  private var activeZapReceiptValidationIDs = Set<String>()
  private var zapReceiptEventIDs = Set<String>()
  private var pendingFollowNotificationEvents: [RelayFollowPersistenceEvent] = []
  private var pendingThreadActivityEvents: [PendingThreadActivityEvent] = []
  private var flushWorkItem: DispatchWorkItem?
  private var profileRefreshWorkItem: DispatchWorkItem?
  private var persistenceTask: Task<Void, Never>?
  private let zapReceiptValidator: ZapReceiptValidator

  init(
    urlString: String,
    modelContainer: ModelContainer,
    persistenceActor: RelayPersistenceActor,
    zapReceiptValidator: ZapReceiptValidator,
    eventIngester: RelayEventIngester = .shared,
    homeLiveAdmission: @escaping (String, Int64, FeedItem?) -> HomeLiveAdmissionResult
  ) {
    self.urlString = urlString
    self.modelContainer = modelContainer
    self.persistenceActor = persistenceActor
    self.eventIngester = eventIngester
    self.zapReceiptValidator = zapReceiptValidator
    self.homeLiveAdmission = homeLiveAdmission
  }

  private var shortConnectionID: String {
    String(connectionID.prefix(8))
  }

  private func logRelay(_ message: String) {
    print("[\(urlString)] connection=\(shortConnectionID) \(message)")
  }

  static func resetIngestionGate() {
    NostrEventIngestionGate.shared.reset()
    FollowedByScanCoordinator.shared.reset()
  }

  func setTextNoteFeedScope(_ scope: TextNoteFeedScope) {
    guard textNoteFeedScope != scope else { return }

    textNoteFeedScope = scope
    homeLiveCursor = nil
    bootstrapedTextNotes = false

    guard connected else { return }
    subscribeTextNotes()
  }

  func advanceHomeLiveCursor(to timestamp: Int64) {
    let nextCursor = Timestamp(timestamp: Int(timestamp))
    if let homeLiveCursor, homeLiveCursor.timestamp >= nextCursor.timestamp {
      return
    }
    homeLiveCursor = nextCursor
  }

  func connect() {
    guard !connected, !isConnecting else { return }
    guard let url = URL(string: urlString), url.scheme == "wss", url.host != nil else {
      print("Skipping invalid relay URL: \(urlString)")
      return
    }

    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    pingTimer?.invalidate()
    pingTimer = nil

    // Retire any previous attempt before installing the new connection. A closed
    // socket reports nothing more, so stale callbacks cannot reopen
    // subscriptions or schedule parallel reconnect loops.
    let previousConnection = connection
    connection = nil
    previousConnection?.close()

    shouldReconnect = true
    isConnecting = true
    connectionID = UUID().uuidString
    logRelay("CONNECT")

    connection = RelayTransport.shared.open(url, on: decodingQueue) { [weak self] socket, event in
      self?.receive(event, from: socket)
    }
  }

  /// Runs on `decodingQueue`. A text frame is decoded and, when it carries an
  /// event, its id and signature are verified here; an event that does not
  /// verify is dropped before any feed, lookup or page sees it. The result is
  /// then handled on the main queue, waiting for it, so frames stay in order
  /// (an event before its EOSE) and a busy main thread still slows the relay
  /// down.
  private func receive(_ event: RelaySocketEvent, from socket: any RelayConnection) {
    guard case .frame(let frame) = event else {
      DispatchQueue.main.sync { self.handleSocketEvent(event, from: socket) }
      return
    }
    let message: RelayMessage? = autoreleasepool {
      var decoded: RelayMessage?
      if case .text(let text) = frame {
        decoded = try? RelayMessage(text: text)
      }
      if case .event(_, let nostrEvent)? = decoded {
        if !NostrEventVerifier.shared.isValid(nostrEvent) {
          decoded = nil
        } else if NIP18.repostKinds.contains(nostrEvent.kind.integerValue) {
          // A repost's embedded note is verified here as well, so the main
          // thread finds its signature already checked.
          _ = NIP18.embeddedRepostEvent(from: nostrEvent)
        }
      }
      return decoded
    }
    DispatchQueue.main.sync { self.handleDecodedFrame(message, from: socket) }
  }

  /// A frame from the socket, already decoded and verified off the main
  /// thread; nil when it was not a message or its event did not verify.
  func handleDecodedFrame(_ message: RelayMessage?, from socket: any RelayConnection) {
    guard owns(socket) else { return }
    reconnectBackoff.recordHealthyConnection()
    if let message {
      parse(message)
    }
  }

  func needsProfileSub(for nextAuthors: Set<String>) -> Bool {
    guard !nextAuthors.isEmpty else { return false }
    let currentAuthors = Set(profileSub?.filters.first?.authors ?? [])
    return currentAuthors != nextAuthors
  }

  func subscribeProfiles() {
    let context = ModelContext(modelContainer)
    var descriptor = FetchDescriptor<RUserProfile>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = Self.maxProfileSubscriptionAuthors

    do {
      let profiles = try context.fetch(descriptor)
      let nextAuthors = Set(profiles.map { $0.publicKey })
      guard needsProfileSub(for: nextAuthors) else { return }

      self.authors = nextAuthors
    } catch {
      print("Error fetching profiles: \(error)")
      self.authors = Set()
    }

    if !authors.isEmpty {
      if profileSub != nil {
        unsubscribeProfiles()
      }
      self.profileSub = Subscription(filters: [
        .init(
          authors: Array(authors.prefix(Self.maxProfileSubscriptionAuthors)),
          eventKinds: [.setMetadata],
          limit: Self.profileSubscriptionLimit
        )
      ])
      if let profileSub {
        if let cm = try? ClientMessage.subscribe(profileSub).string() {
          send(cm)
        }
      }
    }
  }

  func unsubscribeProfiles() {
    if let profileSub = profileSub, connected {
      if let cm = try? ClientMessage.unsubscribe(profileSub.id).string() {
        send(cm)
      }
    }
    self.profileSub = nil
  }

  func subscribeTextNotes() {
    if textNoteSub != nil {
      unsubscribeTextNotes()
    }

    let now = Date()
    let lastSeenDate = homeLiveCursor.map {
      Date(timeIntervalSince1970: Double($0.timestamp))
    }
    let hasValidCursor = lastSeenDate.map {
      TextNoteFeedPolicy.accepts(createdAt: $0, now: now)
    } ?? false
    let since = hasValidCursor ? homeLiveCursor : nil

    if !hasValidCursor {
      homeLiveCursor = nil
    }

    if let filters = standardTextNoteFilters(
      scope: textNoteFeedScope,
      since: since,
      until: nil,
      limit: Self.textNoteSubscriptionLimit
    ) {
      guard !filters.isEmpty else { return }

      self.textNoteSub = Subscription(filters: filters)
      if let textNoteSub {
        sendSubscribe(textNoteSub)
      }
      return
    }

    let rawFilters = rawTextNoteFilters(
      scope: textNoteFeedScope,
      since: since,
      until: nil,
      limit: Self.textNoteSubscriptionLimit
    )
    guard !rawFilters.isEmpty else { return }

    self.textNoteSub = Subscription(filters: [], id: UUID().uuidString)
    if let textNoteSub {
      sendRawSubscribe(id: textNoteSub.id, filters: rawFilters)
    }
  }

  func unsubscribeTextNotes() {
    if let textNoteSub = textNoteSub, connected {
      if let cm = try? ClientMessage.unsubscribe(textNoteSub.id).string() {
        send(cm)
      }
    }
    self.textNoteSub = nil
  }

  func subscribeOlderFeedItems(
    until date: Date,
    limit: Int,
    scope: TextNoteFeedScope = .global,
    includeReplies: Bool = false,
    onItem: (@Sendable (FeedItem) -> Void)? = nil,
    completion: @escaping (FeedPage<FeedItem>) -> Void
  ) {
    let until = Timestamp(date: date)
    let subscriptionID = UUID().uuidString
    let standardFilters = standardTextNoteFilters(
      scope: scope,
      since: nil,
      until: until,
      limit: limit,
      includeReplies: includeReplies
    )
    let rawFilters =
      standardFilters == nil
      ? rawTextNoteFilters(scope: scope, since: nil, until: until, limit: limit)
      : nil

    guard standardFilters?.isEmpty == false || rawFilters?.isEmpty == false else {
      completion(FeedPage(items: [], cursor: nil, exhausted: true))
      return
    }

    let subscription = Subscription(filters: standardFilters ?? [], id: subscriptionID)

    let pageSub = TextNotePageSub(
      subscription: subscription,
      rawFilters: rawFilters,
      scope: scope,
      includeReplies: includeReplies,
      purpose: .older,
      receivedEvents: [],
      onItem: onItem,
      completion: completion
    )
    textNotePageSubs.append(pageSub)
    logRelay(
      "REQ purpose=older-text-notes sub=\(subscriptionID) scope=\(scope.debugDescription) until=\(Int64(date.timeIntervalSince1970)) limit=\(limit)"
    )
    sendTextNotePageSubscribe(pageSub)
    scheduleOlderTextNotePageTimeout(subscriptionID: subscription.id)
  }

  func subscribeLatestFeedItems(
    limit: Int,
    scope: TextNoteFeedScope = .global,
    includeReplies: Bool = false,
    subscriptionID: String = UUID().uuidString,
    completion: @escaping (FeedPage<FeedItem>) -> Void
  ) {
    let standardFilters = standardTextNoteFilters(
      scope: scope,
      since: nil,
      until: nil,
      limit: limit,
      includeReplies: includeReplies
    )
    let rawFilters =
      standardFilters == nil
      ? rawTextNoteFilters(scope: scope, since: nil, until: nil, limit: limit)
      : nil

    guard standardFilters?.isEmpty == false || rawFilters?.isEmpty == false else {
      completion(FeedPage(items: [], cursor: nil, exhausted: true))
      return
    }

    let subscription = Subscription(filters: standardFilters ?? [], id: subscriptionID)
    let pageSub = TextNotePageSub(
      subscription: subscription,
      rawFilters: rawFilters,
      scope: scope,
      includeReplies: includeReplies,
      purpose: .latest,
      receivedEvents: [],
      onItem: nil,
      completion: completion
    )
    textNotePageSubs.append(pageSub)
    logRelay(
      "REQ purpose=latest-text-notes sub=\(subscriptionID) scope=\(scope.debugDescription) limit=\(limit)"
    )
    sendTextNotePageSubscribe(pageSub)
    scheduleOlderTextNotePageTimeout(subscriptionID: subscription.id)
  }

  func cancelLatestFeedPage(subscriptionID: String) {
    completeOlderTextNotePage(withId: subscriptionID, reason: "cancelled")
  }

  private func scheduleOlderTextNotePageTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.olderTextNotePageTimeout) { [weak self] in
      self?.completeOlderTextNotePage(withId: subscriptionID, reason: "timeout")
    }
  }

  private func completeOlderTextNotePage(withId subscriptionID: String, reason: String = "timeout") {
    guard let index = textNotePageSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    let sub = textNotePageSubs.remove(at: index)
    unsubscribe(subscriptionID: sub.subscription.id)
    flushPendingEvents()

    let sortedEvents = sub.receivedEvents
      .sorted {
        if $0.createdAt.timestamp == $1.createdAt.timestamp {
          return $0.id < $1.id
        }

        return $0.createdAt.timestamp > $1.createdAt.timestamp
      }

    let feedItems = sortedEvents.compactMap {
      FeedItem(networkEvent: $0, includeReplies: sub.includeReplies)
    }
    let cursor = reason == "eose" ? sortedEvents.last.map {
      FeedCursor(until: max(0, Int64($0.createdAt.timestamp) - 1))
    } : nil
    logRelay(
      "PAGE-END purpose=\(sub.purpose.logValue) reason=\(reason) sub=\(subscriptionID) scope=\(sub.scope.debugDescription) receivedEvents=\(sortedEvents.count) feedItems=\(feedItems.count)"
    )
    sub.completion(
      FeedPage(
        items: feedItems,
        cursor: cursor,
        exhausted: reason == "eose" && sortedEvents.isEmpty,
        hasUnansweredSources: reason != "eose"
      )
    )
  }

  private func unsubscribeOlderTextNotePagesForAll() {
    let subs = textNotePageSubs
    textNotePageSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion(FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true))
    }
  }

  struct ActivitySub {
    let subscription: Subscription
    let scope: ActivityScope
  }

  private struct ActivityPageSub {
    let subscription: Subscription
    let scope: ActivityScope
    var receivedEvents: [Event]
    var receivedFollowItems: [ActivityItem]
    var validatedZapReceipts: [ValidatedZapReceipt]
    var pendingZapReceiptIDs: Set<String>
    var didReachEOSE: Bool
    let completion: ([ActivityItem]) -> Void
  }

  func subscribeActivity(scope: ActivityScope) {
    unsubscribeActivityForAll()

    let filters = Self.activityFilters(
      scope: scope,
      limit: Self.activitySubscriptionLimit,
      followLimit: Self.activityFollowSubscriptionLimit
    )
    guard !filters.isEmpty else { return }
    let subscription = Subscription(filters: filters)

    let activitySub = ActivitySub(subscription: subscription, scope: scope)
    activitySubs.append(activitySub)

    while activitySubs.count > Self.maxActivitySubscriptions {
      let expiredSub = activitySubs.removeFirst()
      unsubscribe(subscriptionID: expiredSub.subscription.id)
    }

    sendSubscribe(subscription)
  }

  static func activityFilters(
    scope: ActivityScope,
    until: Timestamp? = nil,
    limit: Int,
    followLimit: Int
  ) -> [EventFilter] {
    var filters: [EventFilter] = []

    if scope.includesReactions {
      filters.append(
        .init(
          eventKinds: [.custom(7)],
          pubKeyTags: [scope.publicKey],
          until: until,
          limit: limit
        )
      )
    }

    if scope.includesFollows {
      filters.append(
        .init(
          eventKinds: [.custom(3)],
          pubKeyTags: [scope.publicKey],
          until: until,
          limit: followLimit
        )
      )
    }

    if scope.includesZaps {
      filters.append(
        .init(
          eventKinds: [.custom(9735)],
          pubKeyTags: [scope.publicKey],
          until: until,
          limit: limit
        )
      )
    }

    if scope.includesThreadActivity {
      filters.append(
        .init(
          eventKinds: [.textNote, .custom(1111)],
          pubKeyTags: [scope.publicKey],
          until: until,
          limit: limit
        )
      )
    }

    return filters
  }

  func subscribeOlderActivityItems(
    scope: ActivityScope,
    until date: Date,
    limit: Int,
    completion: @escaping ([ActivityItem]) -> Void
  ) {
    let filters = Self.activityFilters(
      scope: scope,
      until: Timestamp(date: date),
      limit: limit,
      followLimit: min(limit, Self.activityFollowPageLimit)
    )
    guard !filters.isEmpty else {
      completion([])
      return
    }

    let subscription = Subscription(filters: filters, id: UUID().uuidString)
    let pageSub = ActivityPageSub(
      subscription: subscription,
      scope: scope,
      receivedEvents: [],
      receivedFollowItems: [],
      validatedZapReceipts: [],
      pendingZapReceiptIDs: [],
      didReachEOSE: false,
      completion: completion
    )

    activityPageSubs.append(pageSub)
    sendSubscribe(subscription)
    scheduleActivityPageTimeout(subscriptionID: subscription.id)
  }

  private func scheduleActivityPageTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.activityPageTimeout) { [weak self] in
      self?.completeActivityPage(withId: subscriptionID)
    }
  }

  private func completeActivityPage(withId subscriptionID: String, force: Bool = true) {
    guard let index = activityPageSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    if !force, !activityPageSubs[index].pendingZapReceiptIDs.isEmpty {
      activityPageSubs[index].didReachEOSE = true
      return
    }

    let sub = activityPageSubs.remove(at: index)
    unsubscribe(subscriptionID: sub.subscription.id)
    flushPendingEvents()

    let standardItems = sub.receivedEvents
      .compactMap { ActivityItem(event: $0, targetPublicKey: sub.scope.publicKey) }
      .filter { sub.scope.matches($0) }

    let followItems = sub.receivedFollowItems.filter { sub.scope.matches($0) }

    let zapItems = sub.validatedZapReceipts
      .map { ActivityItem(zapReceipt: $0) }
      .filter { sub.scope.matches($0) }

    let items = ActivityItem.coalescingFollowRelationships(
      standardItems + followItems + zapItems
    )
      .sorted {
        if $0.createdAtTimestamp == $1.createdAtTimestamp {
          return $0.id < $1.id
        }

        return $0.createdAtTimestamp > $1.createdAtTimestamp
      }

    sub.completion(items)
  }

  private func activityTargetPublicKey(for subscriptionID: String, event: Event) -> String? {
    guard let activitySub = activitySubs.first(where: { $0.subscription.id == subscriptionID })
    else {
      return nil
    }

    let scope = activitySub.scope
    guard event.kind != .custom(3) || scope.includesFollows else { return nil }
    guard event.tags.contains(where: {
      $0.id == "p" && $0.otherInformation.first == scope.publicKey
    }) else {
      return nil
    }

    return scope.publicKey
  }

  private func activityPageTargetPublicKey(for subscriptionID: String, event: Event) -> String? {
    guard
      let activityPageSub = activityPageSubs.first(where: { $0.subscription.id == subscriptionID })
    else {
      return nil
    }

    guard event.tags.contains(where: {
      $0.id == "p" && $0.otherInformation.first == activityPageSub.scope.publicKey
    }) else {
      return nil
    }

    return activityPageSub.scope.publicKey
  }

  private func unsubscribeActivityForAll() {
    let subs = activitySubs
    activitySubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
    }
  }

  private func unsubscribeActivityPagesForAll() {
    let subs = activityPageSubs
    activityPageSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion([])
    }
  }

  struct ProfileTextNoteSub {
    let subscription: Subscription
    var publicKey: String
  }

  private struct RawTextNoteFilter: Encodable {
    let kinds: [Int]
    let authors: [String]?
    let eventReferences: [String]?
    let hashtags: [String]?
    let search: String?
    let since: Int?
    let until: Int?
    let limit: Int?

    enum CodingKeys: String, CodingKey {
      case kinds
      case authors
      case eventReferences = "#e"
      case hashtags = "#t"
      case search
      case since
      case until
      case limit
    }
  }

  private struct RawThreadFilter: Encodable {
    let kinds: [Int]
    let indexedTag: String
    let indexedValue: String
    let until: Int64?
    let limit: Int

    private struct DynamicCodingKey: CodingKey {
      let stringValue: String
      let intValue: Int? = nil

      init(_ stringValue: String) {
        self.stringValue = stringValue
      }

      init?(stringValue: String) {
        self.init(stringValue)
      }

      init?(intValue: Int) {
        return nil
      }
    }

    func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: DynamicCodingKey.self)
      try container.encode(kinds, forKey: DynamicCodingKey("kinds"))
      try container.encode(
        [indexedValue],
        forKey: DynamicCodingKey("#\(indexedTag)")
      )
      try container.encodeIfPresent(until, forKey: DynamicCodingKey("until"))
      try container.encode(limit, forKey: DynamicCodingKey("limit"))
    }
  }

  private struct RawProfileSearchFilter: Encodable {
    let kinds: [Int]
    let authors: [String]?
    let search: String?
    let limit: Int
  }

  private enum TextNotePagePurpose {
    case latest
    case older

    var logValue: String {
      switch self {
      case .latest: return "latest-text-notes"
      case .older: return "older-text-notes"
      }
    }
  }

  private struct TextNotePageSub {
    let subscription: Subscription
    let rawFilters: [RawTextNoteFilter]?
    let scope: TextNoteFeedScope
    let includeReplies: Bool
    let purpose: TextNotePagePurpose
    var receivedEvents: [Event]
    let onItem: (@Sendable (FeedItem) -> Void)?
    let completion: (FeedPage<FeedItem>) -> Void
  }

  private struct EventLookupSub {
    let subscription: Subscription
    let eventID: String
    var receivedEvents: [Event]
    let completion: (RelayEventLookupPage) -> Void
  }

  private struct ThreadPageSub {
    let subscriptionID: String
    let query: ThreadRelayQuery
    var receivedEvents: [Event]
    let completion: ([Event]) -> Void
  }

  private struct ThreadEventLookupSub {
    let subscription: Subscription
    let eventID: String
    let eventKind: Int?
    var receivedEvents: [Event]
    let completion: ([Event]) -> Void
  }

  private struct ProfileSearchSub {
    let subscriptionID: String
    let query: ProfileSearchRelayQuery
    var receivedEvents: [Event]
    let completion: ([Event]) -> Void
  }

  private struct MuteListSub {
    let subscription: Subscription
    let ownerPublicKey: String
    var receivedEvents: [Event]
    let completion: (RelayMuteListPage) -> Void
  }

  @discardableResult
  func subscribeMuteList(
    ownerPublicKey: String,
    completion: @escaping (RelayMuteListPage) -> Void
  ) -> String {
    let subscription = Subscription(
      filters: [
        .init(
          authors: [ownerPublicKey],
          eventKinds: [.custom(10000)],
          limit: 1
        )
      ],
      id: UUID().uuidString
    )
    muteListSubs.append(
      MuteListSub(
        subscription: subscription,
        ownerPublicKey: ownerPublicKey,
        receivedEvents: [],
        completion: completion
      )
    )
    sendSubscribe(subscription)
    logRelay("REQ purpose=mute-list sub=\(subscription.id) owner=\(ownerPublicKey.prefix(8))")
    scheduleMuteListTimeout(subscriptionID: subscription.id)
    return subscription.id
  }

  private func scheduleMuteListTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.muteListTimeout) { [weak self] in
      self?.completeMuteList(subscriptionID: subscriptionID, reason: "timeout")
    }
  }

  private func completeMuteList(subscriptionID: String, reason: String) {
    guard let index = muteListSubs.firstIndex(where: {
      $0.subscription.id == subscriptionID
    }) else { return }

    let sub = muteListSubs.remove(at: index)
    unsubscribe(subscriptionID: subscriptionID)
    let events = sub.receivedEvents
      .sorted(by: Self.newestEventFirst)
      .map(MuteListEvent.init(event:))
    logRelay(
      "PAGE-END purpose=mute-list reason=\(reason) sub=\(subscriptionID) raw=\(events.count)"
    )
    sub.completion(
      RelayMuteListPage(events: events, completedByEOSE: reason == "eose")
    )
  }

  private func unsubscribeMuteListsForAll() {
    let subs = muteListSubs
    muteListSubs.removeAll()
    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion(RelayMuteListPage(events: [], completedByEOSE: false))
    }
  }

  @discardableResult
  func subscribeProfileSearch(
    query: ProfileSearchRelayQuery,
    completion: @escaping ([Event]) -> Void
  ) -> String {
    let subscriptionID = UUID().uuidString
    let sub = ProfileSearchSub(
      subscriptionID: subscriptionID,
      query: query,
      receivedEvents: [],
      completion: completion
    )
    profileSearchSubs.append(sub)
    sendProfileSearchSubscribe(sub)
    let mode = query.mode.isExactPublicKey ? "exact-key" : "nip50-text"
    logRelay(
      "REQ purpose=profile-search sub=\(subscriptionID) mode=\(mode) limit=\(query.limit)"
    )
    scheduleProfileSearchTimeout(subscriptionID: subscriptionID)
    return subscriptionID
  }

  func cancelProfileSearch(subscriptionID: String) {
    guard let index = profileSearchSubs.firstIndex(where: {
      $0.subscriptionID == subscriptionID
    }) else { return }

    let sub = profileSearchSubs.remove(at: index)
    unsubscribe(subscriptionID: subscriptionID)
    sub.completion([])
  }

  private func unsubscribeProfileSearchesForAll() {
    let subs = profileSearchSubs
    profileSearchSubs.removeAll()
    for sub in subs {
      unsubscribe(subscriptionID: sub.subscriptionID)
      sub.completion([])
    }
  }

  @discardableResult
  func subscribeThreadPage(
    query: ThreadRelayQuery,
    completion: @escaping ([Event]) -> Void
  ) -> String {
    let subscriptionID = UUID().uuidString
    let sub = ThreadPageSub(
      subscriptionID: subscriptionID,
      query: query,
      receivedEvents: [],
      completion: completion
    )
    threadPageSubs.append(sub)
    sendThreadPageSubscribe(sub)
    let untilDescription = query.until.map(String.init) ?? "latest"
    logRelay(
      "REQ purpose=thread-replies sub=\(subscriptionID) kinds=\(query.eventKinds) #\(query.indexedTag)=\(query.indexedValue) until=\(untilDescription) limit=\(query.limit)"
    )
    scheduleThreadPageTimeout(subscriptionID: subscriptionID)
    return subscriptionID
  }

  @discardableResult
  func subscribeThreadEvent(
    eventID: String,
    eventKind: Int?,
    completion: @escaping ([Event]) -> Void
  ) -> String {
    let eventKinds = eventKind.map { [Self.eventKind($0)] }
    let subscription = Subscription(
      filters: [
        .init(ids: [eventID], eventKinds: eventKinds, limit: 1)
      ],
      id: UUID().uuidString
    )
    let sub = ThreadEventLookupSub(
      subscription: subscription,
      eventID: eventID,
      eventKind: eventKind,
      receivedEvents: [],
      completion: completion
    )
    threadEventLookupSubs.append(sub)
    sendSubscribe(subscription)
    let kindDescription = eventKind.map(String.init) ?? "any"
    logRelay(
      "REQ purpose=thread-event sub=\(subscription.id) event=\(eventID) kind=\(kindDescription)"
    )
    scheduleThreadEventLookupTimeout(subscriptionID: subscription.id)
    return subscription.id
  }

  func cancelThreadRequest(subscriptionID: String) {
    if let index = threadPageSubs.firstIndex(where: { $0.subscriptionID == subscriptionID }) {
      let sub = threadPageSubs.remove(at: index)
      unsubscribe(subscriptionID: subscriptionID)
      sub.completion([])
      return
    }

    if let index = threadEventLookupSubs.firstIndex(where: {
      $0.subscription.id == subscriptionID
    }) {
      let sub = threadEventLookupSubs.remove(at: index)
      unsubscribe(subscriptionID: subscriptionID)
      sub.completion([])
    }
  }

  private func unsubscribeThreadRequestsForAll() {
    let pageSubs = threadPageSubs
    let lookupSubs = threadEventLookupSubs
    threadPageSubs.removeAll()
    threadEventLookupSubs.removeAll()

    for sub in pageSubs {
      unsubscribe(subscriptionID: sub.subscriptionID)
      sub.completion([])
    }
    for sub in lookupSubs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion([])
    }
  }

  private static func eventKind(_ value: Int) -> EventKind {
    switch value {
    case 0: return .setMetadata
    case 1: return .textNote
    case 2: return .recommentServer
    default: return .custom(value)
    }
  }

  private func scheduleThreadPageTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.threadPageTimeout) { [weak self] in
      self?.completeThreadPage(subscriptionID: subscriptionID, reason: "timeout")
    }
  }

  private func scheduleProfileSearchTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.profileSearchTimeout) { [weak self] in
      self?.completeProfileSearch(subscriptionID: subscriptionID, reason: "timeout")
    }
  }

  private func completeProfileSearch(subscriptionID: String, reason: String) {
    guard let index = profileSearchSubs.firstIndex(where: {
      $0.subscriptionID == subscriptionID
    }) else { return }

    let sub = profileSearchSubs.remove(at: index)
    unsubscribe(subscriptionID: subscriptionID)
    let events = sub.receivedEvents.sorted(by: Self.newestEventFirst)
    logRelay(
      "PAGE-END purpose=profile-search reason=\(reason) sub=\(subscriptionID) raw=\(events.count)"
    )
    sub.completion(events)
  }

  private func scheduleThreadEventLookupTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.threadPageTimeout) { [weak self] in
      self?.completeThreadEventLookup(subscriptionID: subscriptionID, reason: "timeout")
    }
  }

  private func completeThreadPage(subscriptionID: String, reason: String) {
    guard let index = threadPageSubs.firstIndex(where: { $0.subscriptionID == subscriptionID })
    else { return }

    let sub = threadPageSubs.remove(at: index)
    unsubscribe(subscriptionID: subscriptionID)
    let events = sub.receivedEvents.sorted(by: Self.newestEventFirst)
    logRelay(
      "PAGE-END purpose=thread-replies reason=\(reason) sub=\(subscriptionID) raw=\(events.count)"
    )
    sub.completion(events)
  }

  private func completeThreadEventLookup(subscriptionID: String, reason: String) {
    guard let index = threadEventLookupSubs.firstIndex(where: {
      $0.subscription.id == subscriptionID
    }) else { return }

    let sub = threadEventLookupSubs.remove(at: index)
    unsubscribe(subscriptionID: subscriptionID)
    let events = sub.receivedEvents
      .filter { $0.id == sub.eventID }
      .sorted(by: Self.newestEventFirst)
    logRelay(
      "PAGE-END purpose=thread-event reason=\(reason) sub=\(subscriptionID) raw=\(events.count)"
    )
    sub.completion(events)
  }

  private static func newestEventFirst(_ lhs: Event, _ rhs: Event) -> Bool {
    if lhs.createdAt.timestamp == rhs.createdAt.timestamp {
      return lhs.id < rhs.id
    }
    return lhs.createdAt.timestamp > rhs.createdAt.timestamp
  }

  private struct RepostLookupSub {
    let subscription: Subscription
    let targetEventID: String
    var receivedEvents: [Event]
  }

  /// Asks this relay for one note or NIP-22 comment by id. The page says how the
  /// relay ended: EOSE, the watchdog, or a dropped connection.
  func subscribeTextNoteEvent(
    eventID: String,
    eventKinds: [EventKind] = [.textNote],
    subscriptionID: String = UUID().uuidString,
    completion: @escaping (RelayEventLookupPage) -> Void
  ) {
    let subscription = Subscription(
      filters: [
        .init(
          ids: [eventID],
          eventKinds: eventKinds.isEmpty ? nil : eventKinds,
          limit: 1
        )
      ],
      id: subscriptionID
    )
    let lookupSub = EventLookupSub(
      subscription: subscription,
      eventID: eventID,
      receivedEvents: [],
      completion: completion
    )

    eventLookupSubs.append(lookupSub)
    sendSubscribe(subscription)
    scheduleEventLookupTimeout(subscriptionID: subscription.id)
  }

  /// Stops this caller's lookup after another source has supplied the event.
  /// Other cards can still have their own subscriptions to the same event.
  func cancelTextNoteLookup(subscriptionID: String) {
    completeEventLookup(withId: subscriptionID, outcome: .cancelled)
  }

  private func scheduleEventLookupTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.eventLookupSubscriptionTimeout) {
      [weak self] in
      self?.completeEventLookup(withId: subscriptionID, outcome: .timedOut)
    }
  }

  private func completeEventLookup(withId subscriptionID: String, outcome: SourceOutcome) {
    guard let index = eventLookupSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    let sub = eventLookupSubs.remove(at: index)
    unsubscribe(subscriptionID: sub.subscription.id)
    flushPendingEvents()

    sub.completion(
      RelayEventLookupPage(
        items: Self.lookedUpItems(sub.receivedEvents, eventID: sub.eventID),
        outcome: outcome
      )
    )
  }

  /// The note or NIP-22 comment asked for by id. A lookup names one event, so
  /// it is returned whether or not it is a reply: hiding replies is a feed rule,
  /// and applying it here made every quoted or answered reply read as "not found".
  static func lookedUpItems(_ events: [Event], eventID: String) -> [FeedItem] {
    events
      .filter { $0.id == eventID && !$0.content.isEmpty }
      .compactMap { FeedItem(networkEvent: $0, includeReplies: true) ?? FeedItem(commentEvent: $0) }
  }

  private func unsubscribeEventLookupsForAll() {
    let subs = eventLookupSubs
    eventLookupSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion(RelayEventLookupPage(items: [], outcome: .cancelled))
    }
  }

  private func enqueueRepostOriginalLookup(repostEvent event: Event, targetEventID: String) {
    var pendingEvents = pendingRepostLookupsByTargetID[targetEventID] ?? []
    guard !pendingEvents.contains(where: { $0.id == event.id }) else { return }

    pendingEvents.append(event)
    pendingRepostLookupsByTargetID[targetEventID] = pendingEvents

    if !activeRepostLookupTargetIDs.contains(targetEventID)
      && !repostLookupQueue.contains(targetEventID)
    {
      repostLookupQueue.append(targetEventID)
    }

    while repostLookupQueue.count > Self.maxQueuedRepostLookups {
      let droppedTargetID = repostLookupQueue.removeFirst()
      pendingRepostLookupsByTargetID.removeValue(forKey: droppedTargetID)
    }

    drainRepostLookupQueue()
  }

  private func drainRepostLookupQueue() {
    guard connected else { return }

    while repostLookupSubs.count < Self.maxActiveRepostLookups,
      !repostLookupQueue.isEmpty
    {
      let targetEventID = repostLookupQueue.removeFirst()
      guard pendingRepostLookupsByTargetID[targetEventID]?.isEmpty == false,
        !activeRepostLookupTargetIDs.contains(targetEventID)
      else {
        continue
      }

      startRepostLookup(targetEventID: targetEventID)
    }
  }

  private func startRepostLookup(targetEventID: String) {
    let subscription = Subscription(
      filters: [
        .init(
          ids: [targetEventID],
          eventKinds: TextNoteFeedPolicy.originalPostKinds.map { $0 == 1 ? .textNote : .custom($0) },
          limit: 1
        )
      ],
      id: UUID().uuidString
    )

    let lookupSub = RepostLookupSub(
      subscription: subscription,
      targetEventID: targetEventID,
      receivedEvents: []
    )

    activeRepostLookupTargetIDs.insert(targetEventID)
    repostLookupSubs.append(lookupSub)
    sendSubscribe(subscription)
    scheduleRepostLookupTimeout(subscriptionID: subscription.id)
  }

  private func scheduleRepostLookupTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.repostLookupSubscriptionTimeout) {
      [weak self] in
      self?.completeRepostLookup(withId: subscriptionID)
    }
  }

  private func completeRepostLookup(withId subscriptionID: String) {
    guard let index = repostLookupSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    let sub = repostLookupSubs.remove(at: index)
    activeRepostLookupTargetIDs.remove(sub.targetEventID)
    unsubscribe(subscriptionID: sub.subscription.id)
    flushPendingEvents()

    // A note the relay sent reached the event store when it was parsed.
    pendingRepostLookupsByTargetID.removeValue(forKey: sub.targetEventID)

    drainRepostLookupQueue()
  }

  private func unsubscribeRepostLookupsForAll() {
    let subs = repostLookupSubs
    repostLookupSubs.removeAll()
    repostLookupQueue.removeAll()
    pendingRepostLookupsByTargetID.removeAll()
    activeRepostLookupTargetIDs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
    }
  }

  func subscribeProfileTextNotes(forPublicKey publicKey: String) {
    unsubscribeProfileTextNotes(forPublicKey: publicKey)

    let subscription = Subscription(filters: [
      .init(
        authors: [publicKey],
        eventKinds: TextNoteFeedPolicy.eventKinds,
        limit: Self.profileTextNoteSubscriptionLimit
      )
    ])

    let profileSub = ProfileTextNoteSub(subscription: subscription, publicKey: publicKey)
    profileTextNoteSubs.append(profileSub)

    while profileTextNoteSubs.count > Self.maxProfileTextNoteSubscriptions {
      let expiredSub = profileTextNoteSubs.removeFirst()
      unsubscribe(subscriptionID: expiredSub.subscription.id)
    }

    sendSubscribe(subscription)
    scheduleProfileTextNoteTimeout(subscriptionID: subscription.id)
  }

  private func scheduleProfileTextNoteTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Self.profileTextNoteSubscriptionTimeout
    ) { [weak self] in
      guard let self,
        self.profileTextNoteSubs.contains(where: { $0.subscription.id == subscriptionID })
      else {
        return
      }

      self.flushPendingEvents()
      self.unsubscribeProfileTextNotes(withId: subscriptionID)
    }
  }

  private func unsubscribeProfileTextNotes(forPublicKey publicKey: String) {
    let matchingSubs = profileTextNoteSubs.filter { $0.publicKey == publicKey }
    profileTextNoteSubs.removeAll { $0.publicKey == publicKey }

    for sub in matchingSubs {
      unsubscribe(subscriptionID: sub.subscription.id)
    }
  }

  private func unsubscribeProfileTextNotes(withId subscriptionID: String) {
    guard let index = profileTextNoteSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    let sub = profileTextNoteSubs.remove(at: index)
    unsubscribe(subscriptionID: sub.subscription.id)
  }

  private func unsubscribeProfileTextNotesForAll() {
    let subs = profileTextNoteSubs
    profileTextNoteSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
    }
  }

  private func sendSubscribe(_ subscription: Subscription) {
    if let contactSub = contactListSubs.first(where: {
      $0.subscription.id == subscription.id && $0.subType == "followedBy"
    }) {
      guard connected else { return }
      switch FollowedByScanCoordinator.shared.acquireOrQueue(
        relay: self,
        subscriptionID: subscription.id,
        refreshID: contactSub.refreshID
      ) {
      case .sendNow:
        sendSubscribeNow(subscription)
      case .queued:
        return
      case .globalCapReached:
        completeIncompleteFollowersScan(subscriptionID: subscription.id)
      }
      return
    }

    sendSubscribeNow(subscription)
  }

  private func sendSubscribeNow(_ subscription: Subscription) {
    guard connected, let cm = try? ClientMessage.subscribe(subscription).string() else {
      return
    }

    send(cm)
  }

  private func resumeDeferredFollowersScan(subscriptionID: String) {
    guard connected,
      let sub = contactListSubs.first(where: {
        $0.subscription.id == subscriptionID && $0.subType == "followedBy"
      })
    else {
      completeIncompleteFollowersScan(subscriptionID: subscriptionID)
      return
    }

    sendSubscribeNow(sub.subscription)
  }

  private func completeIncompleteFollowersScan(subscriptionID: String) {
    guard let index = contactListSubs.firstIndex(where: {
      $0.subscription.id == subscriptionID && $0.subType == "followedBy"
    }) else {
      return
    }
    let contactSub = contactListSubs.remove(at: index)
    onFollowersPage?(
      contactSub.publicKey,
      contactSub.refreshID,
      contactSub.publicKeys,
      .incomplete
    )
    drainFollowersCoordinator(refreshID: contactSub.refreshID)
  }

  private func drainFollowersCoordinator(refreshID: UUID) {
    let actions = FollowedByScanCoordinator.shared.releaseAndDrain(relay: self, refreshID: refreshID)
    guard !actions.isEmpty else { return }

    let apply = {
      for action in actions {
        switch action {
        case .resume(let queued):
          queued.relay?.resumeDeferredFollowersScan(subscriptionID: queued.subscriptionID)
        case .complete(let queued):
          queued.relay?.completeIncompleteFollowersScan(subscriptionID: queued.subscriptionID)
        }
      }
    }
    if Thread.isMainThread {
      apply()
    } else {
      DispatchQueue.main.async(execute: apply)
    }
  }

  private func sendTextNotePageSubscribe(_ pageSub: TextNotePageSub) {
    if let rawFilters = pageSub.rawFilters {
      sendRawSubscribe(id: pageSub.subscription.id, filters: rawFilters)
    } else {
      sendSubscribe(pageSub.subscription)
    }
  }

  private func sendThreadPageSubscribe(_ sub: ThreadPageSub) {
    let filter = RawThreadFilter(
      kinds: sub.query.eventKinds,
      indexedTag: sub.query.indexedTag,
      indexedValue: sub.query.indexedValue,
      until: sub.query.until,
      limit: sub.query.limit
    )
    sendRawSubscribe(id: sub.subscriptionID, filters: [filter])
  }

  private func sendProfileSearchSubscribe(_ sub: ProfileSearchSub) {
    let filter = RawProfileSearchFilter(
      kinds: [0],
      authors: sub.query.authors,
      search: sub.query.search,
      limit: sub.query.relayLimit
    )

    sendRawSubscribe(id: sub.subscriptionID, filters: [filter])
  }

  private func sendRawSubscribe<Filter: Encodable>(id: String, filters: [Filter]) {
    guard connected,
      let idJSON = try? encodedJSONString(id),
      let filtersJSON = try? filters.map({ try encodedJSONString($0) })
    else {
      return
    }

    let message = "[\"REQ\",\(idJSON),\(filtersJSON.joined(separator: ","))]"
    send(message)
  }

  private func send(_ message: String) {
    connection?.send(message) { error in
      if let error {
        print(error)
      }
    }
  }

  private func encodedJSONString<T: Encodable>(_ value: T) throws -> String {
    String(data: try JSONEncoder().encode(value), encoding: .utf8) ?? ""
  }

  private func standardTextNoteFilters(
    scope: TextNoteFeedScope,
    since: Timestamp?,
    until: Timestamp?,
    limit: Int,
    includeReplies: Bool = false
  ) -> [EventFilter]? {
    let kinds = includeReplies ? TextNoteFeedPolicy.eventKinds : Self.feedEventKinds
    switch scope {
    case .global:
      return [
        .init(eventKinds: kinds, since: since, until: until, limit: limit)
      ]
    case .authors(let authors):
      guard !authors.isEmpty else { return [] }
      let chunks = scope.relayAuthorChunks(maximumCount: Self.maxProfileSubscriptionAuthors)
      let perFilterLimit = max(1, limit / chunks.count)
      return chunks.map { relayAuthors in
        .init(
          authors: relayAuthors,
          eventKinds: kinds,
          since: since,
          until: until,
          limit: perFilterLimit
        )
      }
    case .terms, .verse:
      return nil
    }
  }

  private func rawTextNoteFilters(
    scope: TextNoteFeedScope,
    since: Timestamp?,
    until: Timestamp?,
    limit: Int
  ) -> [RawTextNoteFilter] {
    let authors: [String]
    let hashtags: [String]

    switch scope {
    case .terms:
      authors = []
      hashtags = Array(scope.relayHashtags.prefix(16))
    case .verse(let authorSet, _):
      authors = Array(authorSet).sorted().prefix(Self.maxProfileSubscriptionAuthors).map { $0 }
      hashtags = Array(scope.relayHashtags.prefix(16))
    case .global, .authors:
      return []
    }

    let filterCount = [!authors.isEmpty, !hashtags.isEmpty].filter { $0 }.count
    guard filterCount > 0 else { return [] }

    let perFilterLimit = max(1, limit / filterCount)
    var filters: [RawTextNoteFilter] = []

    if !authors.isEmpty {
      filters.append(
        RawTextNoteFilter(
          kinds: Self.rawFeedEventKinds,
          authors: authors,
          eventReferences: nil,
          hashtags: nil,
          search: nil,
          since: since?.timestamp,
          until: until?.timestamp,
          limit: perFilterLimit
        )
      )
    }

    if !hashtags.isEmpty {
      filters.append(
        RawTextNoteFilter(
          kinds: Self.rawFeedEventKinds,
          authors: nil,
          eventReferences: nil,
          hashtags: hashtags,
          search: nil,
          since: since?.timestamp,
          until: until?.timestamp,
          limit: perFilterLimit
        )
      )
    }

    return filters
  }

  private func unsubscribe(subscriptionID: String) {
    guard connected, let cm = try? ClientMessage.unsubscribe(subscriptionID).string() else {
      return
    }

    send(cm)
  }

  func subscribeReactions() {
    if reactionSub != nil {
      unsubscribeReactions()
    }

    let since = Timestamp(date: Date().addingTimeInterval(Self.reactionHistoryWindow))
    self.reactionSub = Subscription(filters: [
      .init(eventKinds: [.custom(7)], since: since, limit: Self.reactionSubscriptionLimit)
    ])

    if let reactionSub, connected {
      if let cm = try? ClientMessage.subscribe(reactionSub).string() {
        send(cm)
      }
    }
  }

  func unsubscribeReactions() {
    if let reactionSub = reactionSub, connected {
      if let cm = try? ClientMessage.unsubscribe(reactionSub.id).string() {
        send(cm)
      }
    }
    self.reactionSub = nil
  }

  func setZapReceiptEventIDs(_ eventIDs: Set<String>) {
    let normalizedIDs = Set(
      eventIDs
        .map { $0.lowercased() }
        .filter { $0.count == 64 && hex_decode($0)?.count == 32 }
    )
    guard zapReceiptEventIDs != normalizedIDs else { return }
    zapReceiptEventIDs = normalizedIDs
    subscribeZapReceiptsForCurrentTargets()
  }

  private func subscribeZapReceiptsForCurrentTargets() {
    unsubscribeZapReceipts()
    guard !zapReceiptEventIDs.isEmpty else { return }

    zapReceiptSub = Subscription(filters: [
      .init(
        eventKinds: [.custom(9735)],
        eventTags: Array(zapReceiptEventIDs.sorted().prefix(200)),
        limit: Self.zapReceiptSubscriptionLimit
      )
    ])
    if let zapReceiptSub, connected {
      sendSubscribe(zapReceiptSub)
    }
  }

  private func unsubscribeZapReceipts() {
    if let zapReceiptSub {
      unsubscribe(subscriptionID: zapReceiptSub.id)
    }
    zapReceiptSub = nil
  }

  struct ContactListSub {
    let subscription: Subscription
    let subType: String
    var publicKey: String
    var publicKeys: Set<String>
    var refreshID = UUID()
    var since: Timestamp?
    var hasReceivedEvent = false
    var latestEvent: Event?
    var latestEventTimestamp: Timestamp?
    var oldestEventTimestamp: Timestamp?
    var newPublicKeysInPage = 0
  }

  private struct PendingThreadActivityEvent {
    let event: Event
    let targetPublicKey: String
  }

  struct FollowersRequest {
    var refreshID = UUID()
    /// Only follow lists published after this date; `nil` scans them all.
    var since: Date?
  }

  /// Without a followers request only the person's own follow list is fetched,
  /// and a followers scan already in progress keeps running.
  func subscribeContactList(
    forPublicKey publicKey: String,
    followers: FollowersRequest? = FollowersRequest(),
    includeFollowing: Bool = true
  ) {
    var replacedTypes = Set<String>()
    if includeFollowing {
      replacedTypes.insert("following")
    }
    if followers != nil {
      replacedTypes.insert("followedBy")
    }
    let isReplaced = { (sub: ContactListSub) in
      sub.publicKey == publicKey && replacedTypes.contains(sub.subType)
    }
    let existingSubs = contactListSubs.filter(isReplaced)
    contactListSubs.removeAll(where: isReplaced)

    for sub in existingSubs {
      unsubscribe(subscriptionID: sub.subscription.id)
    }

    var subs: [ContactListSub] = []
    if includeFollowing {
      let followingSub = Subscription(filters: [
        .init(authors: [publicKey], eventKinds: [.custom(3)], limit: Self.contactListFollowingLimit)
      ])
      subs.append(
        ContactListSub(
          subscription: followingSub,
          subType: "following",
          publicKey: publicKey,
          publicKeys: []
        )
      )
    }
    if let followers {
      let since = followers.since.map(Timestamp.init(date:))
      subs.append(
        ContactListSub(
          subscription: Self.followedBySubscription(for: publicKey, since: since, until: nil),
          subType: "followedBy",
          publicKey: publicKey,
          publicKeys: [],
          refreshID: followers.refreshID,
          since: since
        )
      )
    }
    contactListSubs.append(contentsOf: subs)

    for sub in subs {
      logRelay(
        "REQ purpose=contact-list subtype=\(sub.subType) sub=\(sub.subscription.id) owner=\(publicKey.prefix(8))"
      )
      sendSubscribe(sub.subscription)
    }
  }

  private static func followedBySubscription(
    for publicKey: String,
    since: Timestamp?,
    until: Timestamp?
  ) -> Subscription {
    Subscription(filters: [
      .init(
        eventKinds: [.custom(3)],
        pubKeyTags: [publicKey],
        since: since,
        until: until,
        limit: contactListFollowedByPageLimit
      )
    ])
  }

  /// Replaces a finished followers page with the page before it. `until` is
  /// inclusive, so a page that adds nobody new ends the scan.
  private func requestNextFollowedByPage(after contactSub: ContactListSub) -> Bool {
    guard contactSub.subType == "followedBy",
      contactSub.newPublicKeysInPage > 0,
      contactSub.publicKeys.count < Self.maxFollowedByScan,
      !FollowedByScanCoordinator.shared.hasReachedGlobalCap(refreshID: contactSub.refreshID),
      let oldest = contactSub.oldestEventTimestamp,
      let index = contactListSubs.firstIndex(where: { $0.subscription.id == contactSub.subscription.id })
    else {
      return false
    }

    unsubscribe(subscriptionID: contactSub.subscription.id)
    var nextPage = ContactListSub(
      subscription: Self.followedBySubscription(
        for: contactSub.publicKey,
        since: contactSub.since,
        until: oldest
      ),
      subType: contactSub.subType,
      publicKey: contactSub.publicKey,
      publicKeys: contactSub.publicKeys,
      refreshID: contactSub.refreshID,
      since: contactSub.since
    )
    nextPage.hasReceivedEvent = contactSub.hasReceivedEvent
    contactListSubs[index] = nextPage
    logRelay(
      "REQ purpose=contact-list subtype=followedBy sub=\(nextPage.subscription.id) owner=\(contactSub.publicKey.prefix(8)) until=\(oldest.timestamp) found=\(contactSub.publicKeys.count)"
    )
    sendSubscribe(nextPage.subscription)
    return true
  }

  func unsubscribeContactList(withId: String) {
    if let indexOf = self.contactListSubs.firstIndex(where: { $0.subscription.id == withId }) {
      let sub = self.contactListSubs[indexOf]
      if connected {
        if let cm = try? ClientMessage.unsubscribe(sub.subscription.id).string() {
          send(cm)
        }
      }
      self.contactListSubs.remove(at: indexOf)
      if sub.subType == "followedBy" {
        drainFollowersCoordinator(refreshID: sub.refreshID)
      }
    }
  }

  func unsubscribeContactListForAll() {
    let previousSubs = self.contactListSubs
    if connected {
      for sub in previousSubs {
        if let cm = try? ClientMessage.unsubscribe(sub.subscription.id).string() {
          send(cm)
        }
      }
    }
    self.contactListSubs.removeAll()
    for sub in previousSubs where sub.subType == "followedBy" {
      drainFollowersCoordinator(refreshID: sub.refreshID)
    }
  }

  func subscribe() {
    DispatchQueue.main.async {
      self.subscribeProfiles()
      self.subscribeTextNotes()
      self.subscribeReactions()
      self.subscribeZapReceiptsForCurrentTargets()
      for sub in self.activitySubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.activityPageSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.contactListSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.profileTextNoteSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.textNotePageSubs {
        self.sendTextNotePageSubscribe(sub)
      }
      for sub in self.threadPageSubs {
        self.sendThreadPageSubscribe(sub)
      }
      for sub in self.threadEventLookupSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.eventLookupSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.profileSearchSubs {
        self.sendProfileSearchSubscribe(sub)
      }
      for sub in self.muteListSubs {
        self.sendSubscribe(sub.subscription)
      }
      for sub in self.repostLookupSubs {
        self.sendSubscribe(sub.subscription)
      }
      self.drainRepostLookupQueue()
    }
  }

  func unsubscribe() {
    DispatchQueue.main.async {
      self.unsubscribeProfiles()
      self.unsubscribeTextNotes()
      self.unsubscribeReactions()
      self.unsubscribeZapReceipts()
      self.unsubscribeContactListForAll()
      self.unsubscribeActivityForAll()
      self.unsubscribeActivityPagesForAll()
      self.unsubscribeProfileTextNotesForAll()
      self.unsubscribeOlderTextNotePagesForAll()
      self.unsubscribeEventLookupsForAll()
      self.unsubscribeThreadRequestsForAll()
      self.unsubscribeProfileSearchesForAll()
      self.unsubscribeMuteListsForAll()
      self.unsubscribeRepostLookupsForAll()
    }
  }

  private func finishPendingRequestsForDisconnect() {
    let pendingContactSubs = contactListSubs
    let pendingTextNotePages = textNotePageSubs
    let pendingActivityPages = activityPageSubs
    let pendingEventLookups = eventLookupSubs
    let pendingThreadPages = threadPageSubs
    let pendingThreadLookups = threadEventLookupSubs
    let pendingProfileSearches = profileSearchSubs
    let pendingMuteLists = muteListSubs

    contactListSubs.removeAll()
    textNotePageSubs.removeAll()
    activityPageSubs.removeAll()
    eventLookupSubs.removeAll()
    threadPageSubs.removeAll()
    threadEventLookupSubs.removeAll()
    profileSearchSubs.removeAll()
    muteListSubs.removeAll()

    for sub in pendingContactSubs where sub.subType == "followedBy" {
      onFollowersPage?(sub.publicKey, sub.refreshID, sub.publicKeys, .incomplete)
      drainFollowersCoordinator(refreshID: sub.refreshID)
    }
    pendingTextNotePages.forEach {
      $0.completion(FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true))
    }
    pendingActivityPages.forEach { $0.completion([]) }
    pendingEventLookups.forEach {
      $0.completion(RelayEventLookupPage(items: [], outcome: .failed))
    }
    pendingThreadPages.forEach { $0.completion([]) }
    pendingThreadLookups.forEach { $0.completion([]) }
    pendingProfileSearches.forEach { $0.completion([]) }
    pendingMuteLists.forEach {
      $0.completion(RelayMuteListPage(events: [], completedByEOSE: false))
    }
  }

  func disconnect() {
    shouldReconnect = false
    isConnecting = false
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    reconnectBackoff.reset()
    flushWorkItem?.cancel()
    flushWorkItem = nil
    profileRefreshWorkItem?.cancel()
    profileRefreshWorkItem = nil
    pendingProfileEvents.removeAll()
    pendingReactionEvents.removeAll()
    pendingZapReceipts.removeAll()
    pendingZapReceiptValidation.removeAll()
    activeZapReceiptValidationIDs.removeAll()
    pendingFollowNotificationEvents.removeAll()
    pendingThreadActivityEvents.removeAll()
    profileSub = nil
    textNoteSub = nil
    reactionSub = nil
    zapReceiptSub = nil
    let discontinuedContactSubs = contactListSubs
    contactListSubs.removeAll()
    for sub in discontinuedContactSubs where sub.subType == "followedBy" {
      drainFollowersCoordinator(refreshID: sub.refreshID)
    }
    activitySubs.removeAll()
    profileTextNoteSubs.removeAll()
    finishPendingRequestsForDisconnect()
    repostLookupSubs.removeAll()
    repostLookupQueue.removeAll()
    pendingRepostLookupsByTargetID.removeAll()
    activeRepostLookupTargetIDs.removeAll()
    pingTimer?.invalidate()
    pingTimer = nil

    // A closed socket reports nothing more, so its late callbacks cannot mutate
    // the next connection's state.
    connectionID = UUID().uuidString
    let previousConnection = connection
    connection = nil
    previousConnection?.close()
    connected = false
  }

  /// The device's network came back: the next failure starts the retry
  /// delays over. A relay that had run out of retries may try again.
  func resetReconnectBackoff() {
    reconnectBackoff.reset()
  }

  private func retryConnect() {
    guard shouldReconnect, !connected, !isConnecting, reconnectWorkItem == nil else { return }

    if let delay = reconnectBackoff.nextDelay() {
      logRelay(
        "RECONNECT scheduled retry=\(reconnectBackoff.retryCount) delay=\(String(format: "%.1f", delay))"
      )
      let workItem = DispatchWorkItem { [weak self] in
        self?.reconnectWorkItem = nil
        guard let self, self.shouldReconnect, !self.connected, !self.isConnecting else { return }
        self.connect()
      }
      reconnectWorkItem = workItem
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    } else {
      shouldReconnect = false
      logRelay("RECONNECT abandoned retries=\(reconnectBackoff.retryCount)")
    }
  }

  private func owns(_ socket: any RelayConnection) -> Bool {
    connection === socket
  }

  /// Every lifecycle event of this relay's socket arrives here, on the main
  /// queue; frames arrive decoded through `handleDecodedFrame`. Events from a
  /// socket the relay no longer owns are ignored: a retired connection must not
  /// change the state of the next one.
  func handleSocketEvent(_ event: RelaySocketEvent, from socket: any RelayConnection) {
    guard owns(socket) else { return }

    switch event {
    case .opened:
      connected = true
      isConnecting = false
      shouldReconnect = true
      reconnectWorkItem?.cancel()
      reconnectWorkItem = nil
      authors.removeAll()  // TODO:
      startPing(for: socket)
      subscribe()
      logRelay("OPEN")
    case .frame(let frame):
      reconnectBackoff.recordHealthyConnection()
      if case .text(let messageString) = frame,
        let relayMessage = try? RelayMessage(text: messageString)
      {
        parse(relayMessage)
      }
    case .receiveFailed(let error):
      handleConnectionFailure(socket: socket, message: "receive=\(error)")
    case .closed(let closeCode, _):
      pingTimer?.invalidate()
      pingTimer = nil
      connected = false
      isConnecting = false
      connection = nil
      socket.close()
      finishPendingRequestsForDisconnect()
      logRelay("CLOSE code=\(closeCode)")
      if shouldReconnect && closeCode != .normalClosure && closeCode != .goingAway {
        retryConnect()
      }
    case .failed:
      // A connection that ends also fails its pending receive, which is
      // handled above.
      break
    }
  }

  private func handleConnectionFailure(socket: any RelayConnection, message: String) {
    guard owns(socket) else { return }

    logRelay("ERROR \(message)")
    pingTimer?.invalidate()
    pingTimer = nil
    connected = false
    isConnecting = false

    connection = nil
    socket.close()
    finishPendingRequestsForDisconnect()
    retryConnect()
  }

  private func startPing(for socket: any RelayConnection) {
    pingTimer?.invalidate()
    pingTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) {
      [weak self, weak socket] _ in
      guard let self, let socket, self.owns(socket) else { return }
      socket.sendPing { [weak self, weak socket] error in
        guard let self, let socket else { return }
        DispatchQueue.main.async {
          guard let error else {
            if self.owns(socket) {
              self.reconnectBackoff.recordHealthyConnection()
            }
            return
          }
          self.handleConnectionFailure(
            socket: socket,
            message: "ping=\(error.localizedDescription)"
          )
        }
      }
    }
  }

  private func enqueueProfileEvent(_ event: Event) {
    pendingProfileEvents.append(event)
    if pendingProfileEvents.count > Self.maxBufferedProfiles {
      pendingProfileEvents.removeFirst(pendingProfileEvents.count - Self.maxBufferedProfiles)
    }

    scheduleFlush(immediate: pendingProfileEvents.count >= Self.writeBatchSize)
  }

  private func enqueueReactionEvent(_ event: Event) {
    pendingReactionEvents.append(event)
    if pendingReactionEvents.count > Self.maxBufferedReactions {
      pendingReactionEvents.removeFirst(pendingReactionEvents.count - Self.maxBufferedReactions)
    }

    scheduleFlush(immediate: pendingReactionEvents.count >= Self.writeBatchSize)
  }

  private func validateZapReceiptEvent(_ event: Event) {
    guard event.kind == .custom(9735),
      !hasStoredZapReceipt(eventID: event.id),
      let encodedReceipt = try? JSONEncoder().encode(event)
    else {
      return
    }

    if let pendingReceipt = pendingZapReceiptValidation[event.id] {
      validatePendingZapReceipt(id: event.id, encodedReceipt: pendingReceipt)
      return
    }

    pendingZapReceiptValidation[event.id] = encodedReceipt
    while pendingZapReceiptValidation.count > Self.maxPendingZapReceipts,
      let oldestID = pendingZapReceiptValidation.keys.first
    {
      pendingZapReceiptValidation.removeValue(forKey: oldestID)
    }
    validatePendingZapReceipt(id: event.id, encodedReceipt: encodedReceipt)
  }

  private func validatePendingZapReceipt(id: String, encodedReceipt: Data) {
    guard activeZapReceiptValidationIDs.insert(id).inserted else { return }
    let validator = zapReceiptValidator

    Task { @MainActor [weak self] in
      let outcome = await validator.validate(encodedReceipt: encodedReceipt)
      self?.finishZapReceiptValidation(id: id, outcome: outcome)
    }
  }

  @MainActor
  private func finishZapReceiptValidation(
    id: String,
    outcome: ZapReceiptValidationOutcome
  ) {
    activeZapReceiptValidationIDs.remove(id)
    guard pendingZapReceiptValidation[id] != nil else { return }

    resolveActivityPageZapValidation(id: id, outcome: outcome)

    switch outcome {
    case .accepted(let receipt):
      pendingZapReceiptValidation.removeValue(forKey: id)
      guard NostrEventIngestionGate.shared.claim(receipt.eventID) else { return }
      pendingZapReceipts.append(receipt)
      scheduleFlush(immediate: pendingZapReceipts.count >= Self.writeBatchSize)
    case .rejected:
      pendingZapReceiptValidation.removeValue(forKey: id)
    case .deferred:
      break
    }
  }

  @MainActor
  private func resolveActivityPageZapValidation(
    id: String,
    outcome: ZapReceiptValidationOutcome
  ) {
    if case .deferred = outcome { return }

    var completedSubscriptionIDs: [String] = []
    for index in activityPageSubs.indices {
      guard activityPageSubs[index].pendingZapReceiptIDs.remove(id) != nil else { continue }
      if case .accepted(let receipt) = outcome,
        !activityPageSubs[index].validatedZapReceipts.contains(where: { $0.eventID == receipt.eventID })
      {
        activityPageSubs[index].validatedZapReceipts.append(receipt)
      }
      if activityPageSubs[index].didReachEOSE,
        activityPageSubs[index].pendingZapReceiptIDs.isEmpty
      {
        completedSubscriptionIDs.append(activityPageSubs[index].subscription.id)
      }
    }
    for subscriptionID in completedSubscriptionIDs {
      completeActivityPage(withId: subscriptionID)
    }
  }

  @MainActor
  private func retryPendingZapReceiptValidation() {
    for (id, encodedReceipt) in pendingZapReceiptValidation {
      validatePendingZapReceipt(id: id, encodedReceipt: encodedReceipt)
    }
  }

  private func hasStoredZapReceipt(eventID: String) -> Bool {
    storedZapReceipt(eventID: eventID) != nil
  }

  private func storedZapReceipt(eventID: String) -> ValidatedZapReceipt? {
    let context = ModelContext(modelContainer)
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RZapReceipt>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1
    guard let storedReceipt = try? context.fetch(descriptor).first else { return nil }
    return ValidatedZapReceipt(storedReceipt: storedReceipt)
  }

  private func enqueueFollowNotificationEvent(_ event: Event, targetPublicKey: String) {
    pendingFollowNotificationEvents.append(
      RelayFollowPersistenceEvent(
        eventID: event.id,
        followerPublicKey: event.publicKey,
        targetPublicKey: targetPublicKey,
        createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
      )
    )
    if pendingFollowNotificationEvents.count > Self.maxBufferedReactions {
      pendingFollowNotificationEvents.removeFirst(
        pendingFollowNotificationEvents.count - Self.maxBufferedReactions
      )
    }

    scheduleFlush(immediate: pendingFollowNotificationEvents.count >= Self.writeBatchSize)
  }

  private func enqueueThreadActivityEvent(_ event: Event, targetPublicKey: String) {
    pendingThreadActivityEvents.append(
      PendingThreadActivityEvent(event: event, targetPublicKey: targetPublicKey)
    )
    if pendingThreadActivityEvents.count > Self.maxBufferedReactions {
      pendingThreadActivityEvents.removeFirst(
        pendingThreadActivityEvents.count - Self.maxBufferedReactions
      )
    }

    scheduleFlush(immediate: pendingThreadActivityEvents.count >= Self.writeBatchSize)
  }

  private func scheduleFlush(immediate: Bool = false) {
    flushWorkItem?.cancel()

    let workItem = DispatchWorkItem { [weak self] in
      self?.flushPendingEvents()
    }
    flushWorkItem = workItem

    DispatchQueue.main.asyncAfter(
      deadline: .now() + (immediate ? 0 : Self.writeBatchDelay),
      execute: workItem
    )
  }

  private func flushPendingEvents() {
    if !Thread.isMainThread {
      DispatchQueue.main.async { [weak self] in
        self?.flushPendingEvents()
      }
      return
    }

    flushWorkItem?.cancel()
    flushWorkItem = nil

    let profileEvents = pendingProfileEvents
    let reactionEvents = pendingReactionEvents
    let zapReceipts = pendingZapReceipts
    let followNotificationEvents = pendingFollowNotificationEvents
    let threadActivityEvents = pendingThreadActivityEvents
    pendingProfileEvents.removeAll()
    pendingReactionEvents.removeAll()
    pendingZapReceipts.removeAll()
    pendingFollowNotificationEvents.removeAll()
    pendingThreadActivityEvents.removeAll()

    guard !profileEvents.isEmpty
      || !reactionEvents.isEmpty || !followNotificationEvents.isEmpty
      || !zapReceipts.isEmpty
      || !threadActivityEvents.isEmpty
    else {
      return
    }

    let encoder = JSONEncoder()
    let batch = RelayPersistenceBatch(
      profileEvents: profileEvents.compactMap { try? encoder.encode($0) },
      reactionEvents: reactionEvents.compactMap { try? encoder.encode($0) },
      zapReceipts: zapReceipts,
      followEvents: followNotificationEvents,
      threadActivityEvents: threadActivityEvents.compactMap { pendingEvent in
        guard let data = try? encoder.encode(pendingEvent.event) else { return nil }
        return RelayActivityPersistenceEvent(
          encodedEvent: data,
          targetPublicKey: pendingEvent.targetPublicKey
        )
      }
    )

    guard !batch.isEmpty else { return }

    let previousTask = persistenceTask
    let persistenceActor = persistenceActor
    let relay = self
    persistenceTask = Task {
      await previousTask?.value
      guard !Task.isCancelled else { return }

      let result = await persistenceActor.ingest(batch)
      await relay.applyPersistenceResult(result)
    }
  }

  @MainActor
  private func applyPersistenceResult(_ result: RelayPersistenceResult) {
    if let errorDescription = result.errorDescription {
      logRelay("PERSISTENCE error=\(errorDescription)")
      return
    }
    if result.didPersistProfiles {
      scheduleProfileRefresh()
      onProfilesPersisted?()
      retryPendingZapReceiptValidation()
    }
    onActivityItemsPersisted?(result.activityItems)
  }

  private func profileForPublicKey(
    _ publicKey: String,
    in context: ModelContext,
    profileCache: inout [String: RUserProfile]
  ) -> RUserProfile {
    if let cachedProfile = profileCache[publicKey] {
      return cachedProfile
    }

    let targetPublicKey = publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == targetPublicKey }
    )
    descriptor.fetchLimit = 1

    if let existingProfile = try? context.fetch(descriptor).first {
      profileCache[publicKey] = existingProfile
      return existingProfile
    }

    let profile = RUserProfile.createEmpty(withPublicKey: publicKey)
    context.insert(profile)
    profileCache[publicKey] = profile
    return profile
  }

  func refreshProfileSubscription() {
    scheduleProfileRefresh()
  }

  private func scheduleProfileRefresh() {
    profileRefreshWorkItem?.cancel()

    let workItem = DispatchWorkItem { [weak self] in
      self?.subscribeProfiles()
    }
    profileRefreshWorkItem = workItem

    DispatchQueue.main.asyncAfter(deadline: .now() + Self.profileRefreshDelay, execute: workItem)
  }

  private func persistContactList(_ contactSub: ContactListSub) {
    guard contactSub.subType == "following",
      let event = contactSub.latestEvent,
      let snapshot = NIP02FollowListSnapshot(event: event)
    else {
      return
    }
    let context = ModelContext(modelContainer)

    let targetPublicKey = contactSub.publicKey
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == targetPublicKey }
    )
    descriptor.fetchLimit = 1

    let existingLists = (try? context.fetch(descriptor)) ?? []
    let contactList = existingLists.first ?? RContactList.createEmpty(withPublicKey: targetPublicKey)
    if existingLists.isEmpty {
      context.insert(contactList)
    }

    let changed = contactList.applyFollowingSnapshot(snapshot, refreshedAt: Date(), in: context)

    do {
      try context.save()
      if changed { contactList.notifyCrewSourceChange(in: modelContainer) }
    } catch {
      print("Error saving contact list: \(error)")
    }
  }

  private func handleTypedFeedPost(subscriptionID id: String, event: Event) {
    let timestamp = Int64(event.createdAt.timestamp)
    guard TextNoteFeedPolicy.accepts(createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp))),
      let item = FeedItem(networkEvent: event, includeReplies: true)
    else { return }

    if let index = textNotePageSubs.firstIndex(where: { $0.subscription.id == id && $0.scope.matches(item) }) {
      textNotePageSubs[index].receivedEvents.append(event)
      if let onItem = textNotePageSubs[index].onItem,
        let feedItem = FeedItem(networkEvent: event, includeReplies: textNotePageSubs[index].includeReplies)
      {
        onItem(feedItem)
      }
    }
    guard textNoteSub?.id == id, item.isEligibleForFeed, textNoteFeedScope.matches(item) else { return }
    advanceHomeLiveCursor(to: timestamp)
    guard !NostrEventIngestionGate.shared.hasClaimed(event.id) else { return }
    if bootstrapedTextNotes {
      _ = homeLiveAdmission(event.id, timestamp, item)
    }
    _ = NostrEventIngestionGate.shared.claim(event.id)
  }

  private func handleRepostEvent(subscriptionID id: String, event: Event) {
    let eventDate = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
    guard TextNoteFeedPolicy.accepts(createdAt: eventDate) else { return }

    let pageIndex = textNotePageSubs.firstIndex(where: { $0.subscription.id == id })
    let isFeedLiveEvent = textNoteSub?.id == id
    let pageScope = pageIndex.map { textNotePageSubs[$0].scope }
    let feedItem = FeedItem(networkEvent: event)
    let scopeAllowsLookup =
      pageScope?.matches(publicKey: event.publicKey, content: event.content) == true
      || (isFeedLiveEvent && textNoteFeedScope.matches(publicKey: event.publicKey, content: event.content))

    if let pageIndex,
      let feedItem,
      textNotePageSubs[pageIndex].scope.matches(feedItem)
    {
      textNotePageSubs[pageIndex].receivedEvents.append(event)
      textNotePageSubs[pageIndex].onItem?(feedItem)
    }

    let isFeedRequestEvent =
      pageScope.map { scope in
        feedItem.map { scope.matches($0) } ?? scope.isGlobal
      } == true
      || (isFeedLiveEvent && (feedItem.map { textNoteFeedScope.matches($0) } ?? textNoteFeedScope.isGlobal))
      || scopeAllowsLookup

    guard isFeedRequestEvent else { return }

    if isFeedLiveEvent {
      advanceHomeLiveCursor(to: Int64(event.createdAt.timestamp))
    }

    // Already ingested from another relay or an earlier page: it is cached or
    // shown, so it must not be counted as a new post again.
    guard !NostrEventIngestionGate.shared.hasClaimed(event.id) else { return }

    if isFeedLiveEvent && bootstrapedTextNotes {
      let admission = homeLiveAdmission(
        event.id,
        Int64(event.createdAt.timestamp),
        feedItem
      )
      switch admission.decision {
      case .collectBacklog, .collectRefreshHandoff, .notShownInHome:
        break
      case .dropDuplicate, .dropSaturated, .dropInactive:
        return
      }
    }

    guard NostrEventIngestionGate.shared.claim(event.id) else { return }

    // The repost itself is already on its way to the event store. A repost
    // that names its note without the author's key cannot become a reference
    // row, so its note is looked up on this relay, unless the store has it;
    // the store is asked off the main thread.
    guard feedItem == nil, let originalKind = NIP18.originalKind(of: event),
      let targetEventID = NIP18.repostTargetEventID(from: event)
    else { return }
    Task { @MainActor [weak self] in
      guard await NostrEventStore.shared.hasEvent(id: targetEventID, kind: originalKind) == false else { return }
      self?.enqueueRepostOriginalLookup(repostEvent: event, targetEventID: targetEventID)
    }
  }

  func parse(_ message: RelayMessage) {
    switch message {
    case .event(let id, let event):
      // Every event except kind 3 follow lists goes to the device's event
      // store, written in batches off the main thread. Follow lists carry large
      // tag arrays and are managed by `RContactList` / `CrewGraph`.
      if event.kind.integerValue != 3 {
        eventIngester.submit(event, from: URL(string: urlString))
      }
      if event.kind == .textNote,
        !TextNoteFeedPolicy.accepts(content: event.content)
      {
        let eventDate = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
        guard TextNoteFeedPolicy.accepts(createdAt: eventDate) else { return }

        if let pageIndex = textNotePageSubs.firstIndex(where: {
          $0.subscription.id == id
        }) {
          textNotePageSubs[pageIndex].receivedEvents.append(event)
        }
        if textNoteSub?.id == id {
          advanceHomeLiveCursor(to: Int64(event.createdAt.timestamp))
        }
        return
      }

      if let muteListIndex = muteListSubs.firstIndex(where: {
        $0.subscription.id == id
          && $0.ownerPublicKey == event.publicKey
          && event.kind.integerValue == 10000
      }) {
        muteListSubs[muteListIndex].receivedEvents.append(event)
        return
      }

      if let profileSearchIndex = profileSearchSubs.firstIndex(where: {
        $0.subscriptionID == id && event.kind.integerValue == 0
      }) {
        profileSearchSubs[profileSearchIndex].receivedEvents.append(event)
        return
      }

      if let pageIndex = threadPageSubs.firstIndex(where: {
        $0.subscriptionID == id && $0.query.eventKinds.contains(event.kind.integerValue)
      }) {
        threadPageSubs[pageIndex].receivedEvents.append(event)
      }

      if let lookupIndex = threadEventLookupSubs.firstIndex(where: {
        $0.subscription.id == id
          && $0.eventID == event.id
          && ($0.eventKind == nil || $0.eventKind == event.kind.integerValue)
      }) {
        threadEventLookupSubs[lookupIndex].receivedEvents.append(event)
      }

      switch event.kind {
      case .setMetadata:
        // Verified with every other event before parsing (`receive`).
        guard NostrEventIngestionGate.shared.claim(event.id) else { return }
        enqueueProfileEvent(event)

      case .textNote:
        if let targetPublicKey = activityTargetPublicKey(for: id, event: event) {
          enqueueThreadActivityEvent(event, targetPublicKey: targetPublicKey)
        }
        if let targetPublicKey = activityPageTargetPublicKey(for: id, event: event),
          let pageIndex = activityPageSubs.firstIndex(where: { $0.subscription.id == id }),
          activityPageSubs[pageIndex].scope.includesThreadActivity,
          let item = ActivityItem(event: event, targetPublicKey: targetPublicKey),
          activityPageSubs[pageIndex].scope.includes(item.kind)
        {
          activityPageSubs[pageIndex].receivedEvents.append(event)
          enqueueThreadActivityEvent(event, targetPublicKey: targetPublicKey)
        }

        let eventDate = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
        guard TextNoteFeedPolicy.accepts(createdAt: eventDate) else { return }

        let lookupIndex = eventLookupSubs.firstIndex {
          $0.subscription.id == id && $0.eventID == event.id
        }
        let repostLookupIndex = repostLookupSubs.firstIndex {
          $0.subscription.id == id && $0.targetEventID == event.id
        }
        let pageIndex = textNotePageSubs.firstIndex(where: { $0.subscription.id == id })
        let isProfileFetchEvent = profileTextNoteSubs.contains { $0.subscription.id == id }
        let isFeedLiveEvent = textNoteSub?.id == id
        let isEventLookupEvent = lookupIndex != nil
        let isRepostLookupEvent = repostLookupIndex != nil
        let pageScope = pageIndex.map { textNotePageSubs[$0].scope }

        if let lookupIndex,
          !event.content.isEmpty
        {
          eventLookupSubs[lookupIndex].receivedEvents.append(event)
        }

        if let repostLookupIndex,
          !event.content.isEmpty
        {
          repostLookupSubs[repostLookupIndex].receivedEvents.append(event)
        }

        if let pageIndex,
          !event.content.isEmpty,
          textNotePageSubs[pageIndex].scope.matches(event)
        {
          textNotePageSubs[pageIndex].receivedEvents.append(event)
          if let onItem = textNotePageSubs[pageIndex].onItem,
            let feedItem = FeedItem(
              networkEvent: event,
              includeReplies: textNotePageSubs[pageIndex].includeReplies
            )
          {
            onItem(feedItem)
          }
        }

        let isFeedRequestEvent =
          isProfileFetchEvent
          || isEventLookupEvent
          || isRepostLookupEvent
          || pageScope?.matches(event) == true
          || (isFeedLiveEvent && textNoteFeedScope.matches(event))

        guard isFeedRequestEvent else { return }
        guard !event.content.isEmpty else { return }

        if isFeedLiveEvent {
          advanceHomeLiveCursor(to: Int64(event.createdAt.timestamp))
        }

        // Already ingested from another relay or an earlier page: it is cached
        // or shown, so it must not be counted as a new post again.
        guard !NostrEventIngestionGate.shared.hasClaimed(event.id) else { return }

        if isFeedLiveEvent && bootstrapedTextNotes,
          let feedItem = FeedItem(networkEvent: event)
        {
          let admission = homeLiveAdmission(
            event.id,
            Int64(event.createdAt.timestamp),
            feedItem
          )
          switch admission.decision {
          case .collectBacklog, .collectRefreshHandoff, .notShownInHome:
            break
          case .dropDuplicate, .dropSaturated, .dropInactive:
            return
          }
        }

        // The note is already on its way to the event store (`parse`).
        _ = NostrEventIngestionGate.shared.claim(event.id)
      case .recommentServer:
        ()
      case .custom(let kind):
        if NIP18.repostKinds.contains(kind) {
          handleRepostEvent(subscriptionID: id, event: event)
        } else if TextNoteFeedPolicy.typedPostKinds.contains(kind) {
          handleTypedFeedPost(subscriptionID: id, event: event)
        } else if kind == 3 {  // Contact list
          if let contactSub = self.contactListSubs.first(where: { $0.subscription.id == id }) {
            if let indexOf = self.contactListSubs.firstIndex(where: { $0.subscription.id == id }) {
              self.contactListSubs[indexOf].hasReceivedEvent = true

              if contactSub.subType == "following" {
                guard let candidate = NIP02FollowListSnapshot(event: event) else { return }
                if let currentEvent = self.contactListSubs[indexOf].latestEvent,
                  let current = NIP02FollowListSnapshot(event: currentEvent),
                  !candidate.isNewer(than: current)
                {
                  return
                }

                self.contactListSubs[indexOf].latestEvent = event
                self.contactListSubs[indexOf].latestEventTimestamp = event.createdAt
                self.contactListSubs[indexOf].publicKeys = Set(candidate.publicKeys)
	              } else if contactSub.subType == "followedBy" {
	                if self.contactListSubs[indexOf].publicKeys.insert(event.publicKey).inserted {
	                  self.contactListSubs[indexOf].newPublicKeysInPage += 1
	                }
	                FollowedByScanCoordinator.shared.recordFollower(
	                  event.publicKey,
	                  refreshID: contactSub.refreshID
	                )
	                let oldest = self.contactListSubs[indexOf].oldestEventTimestamp?.timestamp ?? .max
	                if event.createdAt.timestamp < oldest {
	                  self.contactListSubs[indexOf].oldestEventTimestamp = event.createdAt
	                }
	              }
	            }
	          }
	          if let targetPublicKey = activityTargetPublicKey(for: id, event: event) {
	            enqueueFollowNotificationEvent(event, targetPublicKey: targetPublicKey)
	          }
	          if let targetPublicKey = activityPageTargetPublicKey(for: id, event: event),
	            let pageIndex = activityPageSubs.firstIndex(where: { $0.subscription.id == id }),
	            activityPageSubs[pageIndex].scope.includesFollows
	          {
	            activityPageSubs[pageIndex].receivedFollowItems.append(
	              ActivityItem(
	                followEventID: event.id,
	                followerPublicKey: event.publicKey,
	                targetPublicKey: targetPublicKey,
	                createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
	              )
	            )
	            enqueueFollowNotificationEvent(event, targetPublicKey: targetPublicKey)
	          }
	        } else if kind == 7 {
	          if activityPageTargetPublicKey(for: id, event: event) != nil,
	            let pageIndex = activityPageSubs.firstIndex(where: { $0.subscription.id == id }),
	            activityPageSubs[pageIndex].scope.includesReactions
	          {
	            activityPageSubs[pageIndex].receivedEvents.append(event)
	          }

	          guard NostrEventIngestionGate.shared.claim(event.id) else { return }
	          enqueueReactionEvent(event)
        } else if kind == 9735 {
          if activityPageTargetPublicKey(for: id, event: event) != nil,
            let pageIndex = activityPageSubs.firstIndex(where: { $0.subscription.id == id }),
            activityPageSubs[pageIndex].scope.includesZaps
          {
            if let storedReceipt = storedZapReceipt(eventID: event.id) {
              if !activityPageSubs[pageIndex].validatedZapReceipts.contains(where: {
                $0.eventID == storedReceipt.eventID
              }) {
                activityPageSubs[pageIndex].validatedZapReceipts.append(storedReceipt)
              }
            } else {
              activityPageSubs[pageIndex].pendingZapReceiptIDs.insert(event.id)
            }
          }
          validateZapReceiptEvent(event)
        } else if kind == 1111 {
          let eventDate = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
          if TextNoteFeedPolicy.accepts(createdAt: eventDate),
            let lookupIndex = eventLookupSubs.firstIndex(where: {
              $0.subscription.id == id && $0.eventID == event.id
            }),
            !event.content.isEmpty
          {
            eventLookupSubs[lookupIndex].receivedEvents.append(event)
          }
          if let targetPublicKey = activityTargetPublicKey(for: id, event: event) {
            enqueueThreadActivityEvent(event, targetPublicKey: targetPublicKey)
          }
          if let targetPublicKey = activityPageTargetPublicKey(for: id, event: event),
            let pageIndex = activityPageSubs.firstIndex(where: { $0.subscription.id == id }),
            activityPageSubs[pageIndex].scope.includesThreadActivity,
            let item = ActivityItem(event: event, targetPublicKey: targetPublicKey),
            activityPageSubs[pageIndex].scope.includes(item.kind)
          {
            activityPageSubs[pageIndex].receivedEvents.append(event)
            enqueueThreadActivityEvent(event, targetPublicKey: targetPublicKey)
          }
        }
      }
    case .notice(let notice):
      print(notice)
    case .other(let others):
      if others.count >= 2 {
        let op = others[0]
        let subscriptionId = others[1]
        if op == "CLOSED" {
          if let contactSub = self.contactListSubs.first(where: {
            $0.subscription.id == subscriptionId
          }) {
            if contactSub.subType == "followedBy" {
              self.onFollowersPage?(
                contactSub.publicKey,
                contactSub.refreshID,
                contactSub.publicKeys,
                .incomplete
              )
            }
            self.unsubscribeContactList(withId: subscriptionId)
          }
          if self.textNotePageSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeOlderTextNotePage(withId: subscriptionId, reason: "closed")
          }
          if self.eventLookupSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeEventLookup(withId: subscriptionId, outcome: .refused)
          }
          if self.threadPageSubs.contains(where: { $0.subscriptionID == subscriptionId }) {
            self.completeThreadPage(subscriptionID: subscriptionId, reason: "closed")
          }
          if self.threadEventLookupSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeThreadEventLookup(subscriptionID: subscriptionId, reason: "closed")
          }
          if self.profileSearchSubs.contains(where: { $0.subscriptionID == subscriptionId }) {
            self.completeProfileSearch(subscriptionID: subscriptionId, reason: "closed")
          }
          if self.muteListSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeMuteList(subscriptionID: subscriptionId, reason: "closed")
          }
          if self.repostLookupSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeRepostLookup(withId: subscriptionId)
          }
          if self.activityPageSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeActivityPage(withId: subscriptionId, force: true)
          }
        } else if op == "EOSE" {

          // MARK: - Handle contact list EOSE
          if let contactSub = self.contactListSubs.first(where: {
            $0.subscription.id == subscriptionId
          }) {
            logRelay(
              "PAGE-END purpose=contact-list subtype=\(contactSub.subType) sub=\(subscriptionId) owner=\(contactSub.publicKey.prefix(8)) received=\(contactSub.publicKeys.count) hasEvent=\(contactSub.hasReceivedEvent)"
            )
            if contactSub.subType == "followedBy" {
              let hitScanLimit = contactSub.publicKeys.count >= Self.maxFollowedByScan
                || FollowedByScanCoordinator.shared.hasReachedGlobalCap(refreshID: contactSub.refreshID)
              let requestedNextPage = self.requestNextFollowedByPage(after: contactSub)
              if !requestedNextPage {
                self.unsubscribeContactList(withId: subscriptionId)
              }
              let state: FollowerRelayPageState
              if requestedNextPage {
                state = .morePages
              } else if hitScanLimit {
                state = .incomplete
              } else {
                state = .exhausted
              }
              self.onFollowersPage?(contactSub.publicKey, contactSub.refreshID, contactSub.publicKeys, state)
            } else {
              if contactSub.hasReceivedEvent {
                self.persistContactList(contactSub)
                self.scheduleProfileRefresh()
              }
              self.unsubscribeContactList(withId: subscriptionId)
            }
          }

          // MARK: - Handle setmetadata EOSE
          if subscriptionId == profileSub?.id && !self.bootstrapedProfiles {

            logRelay("EOSE purpose=profiles sub=\(subscriptionId)")

            self.bootstrapedProfiles = true
            self.flushPendingEvents()
          }

          // MARK: - Handle textnotes EOSE
          if subscriptionId == textNoteSub?.id && !self.bootstrapedTextNotes {

            logRelay("EOSE purpose=text-notes sub=\(subscriptionId)")

            self.bootstrapedTextNotes = true
            self.flushPendingEvents()
            self.scheduleProfileRefresh()
          }

          // MARK: - Handle older text note page EOSE
          if self.textNotePageSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeOlderTextNotePage(withId: subscriptionId, reason: "eose")
          }

          // MARK: - Handle event lookup EOSE
          if self.eventLookupSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeEventLookup(withId: subscriptionId, outcome: .answered)
          }

          // MARK: - Handle thread pages and focused-event lookups
          if self.threadPageSubs.contains(where: { $0.subscriptionID == subscriptionId }) {
            self.completeThreadPage(subscriptionID: subscriptionId, reason: "eose")
          }
          if self.threadEventLookupSubs.contains(where: {
            $0.subscription.id == subscriptionId
          }) {
            self.completeThreadEventLookup(subscriptionID: subscriptionId, reason: "eose")
          }

          if self.profileSearchSubs.contains(where: {
            $0.subscriptionID == subscriptionId
          }) {
            self.completeProfileSearch(subscriptionID: subscriptionId, reason: "eose")
          }

          if self.muteListSubs.contains(where: {
            $0.subscription.id == subscriptionId
          }) {
            self.completeMuteList(subscriptionID: subscriptionId, reason: "eose")
          }

          // MARK: - Handle repost original lookup EOSE
          if self.repostLookupSubs.contains(where: { $0.subscription.id == subscriptionId }) {
            self.completeRepostLookup(withId: subscriptionId)
          }

          // MARK: - Handle profile text notes EOSE
	          if self.profileTextNoteSubs.contains(where: { $0.subscription.id == subscriptionId }) {
	            logRelay("EOSE purpose=profile-text-notes sub=\(subscriptionId)")

	            self.flushPendingEvents()
	            self.scheduleProfileRefresh()
	            self.unsubscribeProfileTextNotes(withId: subscriptionId)
	          }

	          // MARK: - Handle activity EOSE
	          if self.activitySubs.contains(where: { $0.subscription.id == subscriptionId }) {
	            self.flushPendingEvents()
	            self.scheduleProfileRefresh()
	          }

	          // MARK: - Handle activity page EOSE
	          if self.activityPageSubs.contains(where: { $0.subscription.id == subscriptionId }) {
	            self.completeActivityPage(withId: subscriptionId, force: false)
	          }

	          // MARK: - Handle reactions EOSE
          if subscriptionId == reactionSub?.id && !self.bootstrapedReactions {

            logRelay("EOSE purpose=reactions sub=\(subscriptionId)")

            self.bootstrapedReactions = true
            self.flushPendingEvents()
          }

        }
      }
    }
  }
}
