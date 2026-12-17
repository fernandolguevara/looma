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
    - `receiveMessage()`: Listens continuously for incoming WebSocket messages and forwards them to `parse()`.
    - `parse(_:)`: Processes messages based on type (event, notice, EOSE).
      Creates, updates, or links local records (`RUserProfile`, `RTextNote`, `RContactList`) using **SwiftData**.
      Temporary in-memory storage is used before the initial data bootstrap completes.
      Incoming profile and text-note events are deduped, buffered, and saved in small batches.

 4. **Bootstrap Logic**
    - Flushes buffered profiles and notes after the first EOSE (“End of Stored Events”) signal.
    - After bootstrap, new events continue through the same bounded write buffer.

 5. **Integration**
    - Conforms to `URLSessionWebSocketDelegate` to manage WebSocket lifecycle callbacks.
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

struct RelayPersistenceEvent: Sendable {
  let encodedEvent: Data
  let origin: PersistedTextNoteSummary.Origin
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
  let textNoteEvents: [RelayPersistenceEvent]
  let repostEvents: [RelayPersistenceEvent]
  let reactionEvents: [Data]
  let zapReceipts: [ValidatedZapReceipt]
  let followEvents: [RelayFollowPersistenceEvent]
  let threadActivityEvents: [RelayActivityPersistenceEvent]
  let profileFetchedTextNoteIDs: Set<String>

  var isEmpty: Bool {
    profileEvents.isEmpty
      && textNoteEvents.isEmpty
      && repostEvents.isEmpty
      && reactionEvents.isEmpty
      && zapReceipts.isEmpty
      && followEvents.isEmpty
      && threadActivityEvents.isEmpty
      && profileFetchedTextNoteIDs.isEmpty
  }
}

struct RelayPersistenceResult: Sendable {
  let textNoteSummaries: [PersistedTextNoteSummary]
  let activityItems: [ActivityItem]
  let didPersistProfiles: Bool
  let errorDescription: String?
}

@ModelActor
actor RelayPersistenceActor {
  private static let maxStoredActivityItems = 1_000
  private static let pruneBatchSize = 150
  private var didPruneTechnicalTransportTextNotes = false
  private var reactionInsertionsSincePrune = 0
  private var zapReceiptInsertionsSincePrune = 0
  private var followInsertionsSincePrune = 0
  private var threadActivityInsertionsSincePrune = 0

  func pruneTechnicalTransportTextNotes() -> Int {
    guard !didPruneTechnicalTransportTextNotes else { return 0 }
    didPruneTechnicalTransportTextNotes = true

    let descriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate {
        $0.content.starts(with: "channel:__roster")
      }
    )

    do {
      let notes = try modelContext.fetch(descriptor)
      let rejectedNotes = notes.filter {
        TextNoteFeedPolicy.isTechnicalTransportEnvelope($0.content)
      }
      for note in rejectedNotes {
        modelContext.delete(note)
      }
      if !rejectedNotes.isEmpty {
        try modelContext.save()
      }
      return rejectedNotes.count
    } catch {
      modelContext.rollback()
      #if DEBUG
        print("[TextNoteFeedPolicy] cache prune failed error=\(error.localizedDescription)")
      #endif
      return 0
    }
  }

  func ingest(_ batch: RelayPersistenceBatch) -> RelayPersistenceResult {
    guard !batch.isEmpty else {
      return RelayPersistenceResult(
        textNoteSummaries: [],
        activityItems: [],
        didPersistProfiles: false,
        errorDescription: nil
      )
    }

    let decoder = JSONDecoder()
    var profileCache: [String: RUserProfile] = [:]
    var textNoteSummaries: [PersistedTextNoteSummary] = []
    var activityItems: [ActivityItem] = []
    var didPersistProfiles = false
    var insertedReactionCount = 0
    var insertedZapReceiptCount = 0
    var insertedFollowCount = 0
    var insertedThreadActivityCount = 0

    for data in batch.profileEvents {
      guard let event = try? decoder.decode(Event.self, from: data) else { continue }
      didPersistProfiles = upsertProfileEvent(event, profileCache: &profileCache)
        || didPersistProfiles
    }

    for pendingEvent in batch.textNoteEvents {
      guard let event = try? decoder.decode(Event.self, from: pendingEvent.encodedEvent) else {
        continue
      }
      if let summary = insertTextNoteEvent(
        event,
        origin: pendingEvent.origin,
        profileCache: &profileCache
      ) {
        textNoteSummaries.append(summary)
      }
    }

    for pendingEvent in batch.repostEvents {
      guard let event = try? decoder.decode(Event.self, from: pendingEvent.encodedEvent) else {
        continue
      }
      if let summary = insertRepostEvent(
        event,
        origin: pendingEvent.origin,
        profileCache: &profileCache
      ) {
        textNoteSummaries.append(summary)
      }
    }

    markProfileFetchedTextNotes(batch.profileFetchedTextNoteIDs)

    for data in batch.reactionEvents {
      guard let event = try? decoder.decode(Event.self, from: data),
        let reaction = insertReactionEvent(event),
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
      insertedReactionCount += 1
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

    for pendingEvent in batch.threadActivityEvents {
      guard let event = try? decoder.decode(Event.self, from: pendingEvent.encodedEvent),
        let item = insertThreadActivityEvent(
          event,
          targetPublicKey: pendingEvent.targetPublicKey,
          profileCache: &profileCache
        )
      else {
        continue
      }
      activityItems.append(item)
      insertedThreadActivityCount += 1
    }

    do {
      try modelContext.save()
      reactionInsertionsSincePrune += insertedReactionCount
      if reactionInsertionsSincePrune >= Self.pruneBatchSize {
        pruneStoredReactions()
        reactionInsertionsSincePrune = 0
      }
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
      threadActivityInsertionsSincePrune += insertedThreadActivityCount
      if threadActivityInsertionsSincePrune >= Self.pruneBatchSize {
        pruneStoredThreadActivityEvents()
        threadActivityInsertionsSincePrune = 0
      }
      return RelayPersistenceResult(
        textNoteSummaries: textNoteSummaries,
        activityItems: activityItems,
        didPersistProfiles: didPersistProfiles,
        errorDescription: nil
      )
    } catch {
      modelContext.rollback()
      return RelayPersistenceResult(
        textNoteSummaries: [],
        activityItems: [],
        didPersistProfiles: false,
        errorDescription: error.localizedDescription
      )
    }
  }

  private func upsertProfileEvent(
    _ event: Event,
    profileCache: inout [String: RUserProfile]
  ) -> Bool {
    guard let data = event.content.data(using: .utf8),
      let metadata = try? JSONDecoder().decode(NostrProfileMetadata.self, from: data)
    else {
      return false
    }

    let profile = profileForMetadataPublicKey(
      event.publicKey,
      profileCache: &profileCache
    )
    let eventDate = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
    let isPlaceholder = profile.createdAt == .distantPast
    guard isPlaceholder || eventDate >= profile.createdAt else { return false }

    let nextName = metadata.preferredName
    let nextAbout = metadata.about ?? ""
    let nextPicture = metadata.picture ?? ""
    let nextBanner = metadata.normalizedBanner
    let nextNIP05 = metadata.normalizedNIP05
    let nextLUD06 = metadata.normalizedLUD06
    let nextLUD16 = metadata.normalizedLUD16
    let metadataChanged =
      isPlaceholder
      || profile.name != nextName
      || profile.about != nextAbout
      || profile.picture != nextPicture
      || profile.banner != nextBanner
      || profile.nip05 != nextNIP05
      || profile.lud06 != nextLUD06
      || profile.lud16 != nextLUD16

    guard metadataChanged || eventDate > profile.createdAt else { return false }

    let shouldResetNIP05 = profile.nip05 != nextNIP05

    profile.name = nextName
    profile.about = nextAbout
    profile.picture = nextPicture
    profile.banner = nextBanner
    profile.nip05 = nextNIP05
    profile.lud06 = nextLUD06
    profile.lud16 = nextLUD16
    if shouldResetNIP05 {
      profile.resetNIP05Verification()
    }
    profile.createdAt = eventDate
    return metadataChanged
  }

  private func insertTextNoteEvent(
    _ event: Event,
    origin: PersistedTextNoteSummary.Origin,
    profileCache: inout [String: RUserProfile]
  ) -> PersistedTextNoteSummary? {
    guard TextNoteFeedPolicy.accepts(content: event.content) else { return nil }
    if let existing = textNote(eventID: event.id) {
      existing.backfillEventTags(from: event)
      return nil
    }

    let textNote = RTextNote.create(with: event)
    textNote.userProfile = existingProfileForPublicKey(
      event.publicKey,
      profileCache: &profileCache
    )
    modelContext.insert(textNote)
    return PersistedTextNoteSummary(
      eventId: textNote.eventId,
      publicKey: textNote.publicKey,
      content: textNote.content,
      createdAt: textNote.createdAt,
      replyEventId: textNote.replyEventId.isEmpty ? nil : textNote.replyEventId,
      hashtags: textNote.taggedHashtags,
      isSensitiveContent: textNote.isSensitiveContent,
      sensitiveContentReason: textNote.sensitiveContentReason,
      origin: origin,
      eventTags: textNote.eventTags
    )
  }

  private func insertRepostEvent(
    _ event: Event,
    origin: PersistedTextNoteSummary.Origin,
    profileCache: inout [String: RUserProfile]
  ) -> PersistedTextNoteSummary? {
    let targetTextNote: RTextNote?
    if let embeddedEvent = RRepost.embeddedTextNoteEvent(from: event) {
      guard TextNoteFeedPolicy.accepts(content: embeddedEvent.content) else { return nil }
      targetTextNote = upsertEmbeddedTextNoteEvent(embeddedEvent, profileCache: &profileCache)
    } else if let targetEventID = RRepost.targetEventID(from: event) {
      targetTextNote = textNote(eventID: targetEventID)
    } else {
      targetTextNote = nil
    }

    if let targetTextNote,
      !TextNoteFeedPolicy.accepts(content: targetTextNote.content)
    {
      return nil
    }

    let repost: RRepost
    if let existing = storedRepost(eventID: event.id) {
      guard existing.targetTextNote == nil, let targetTextNote else { return nil }
      existing.targetTextNote = targetTextNote
      existing.targetPublicKey = targetTextNote.publicKey
      repost = existing
    } else {
      guard let created = RRepost.create(with: event, targetTextNote: targetTextNote) else {
        return nil
      }
      repost = created
      modelContext.insert(repost)
    }

    repost.userProfile = existingProfileForPublicKey(
      event.publicKey,
      profileCache: &profileCache
    )

    guard let targetTextNote else {
      guard let reference = RRepost.originalReference(from: event) else { return nil }
      return PersistedTextNoteSummary(
        id: repost.eventId,
        eventId: reference.id,
        publicKey: reference.publicKey ?? repost.targetPublicKey,
        content: "",
        createdAt: repost.createdAt,
        eventCreatedAt: repost.createdAt,
        origin: origin,
        repost: FeedRepost(repost: repost),
        unresolvedRepostReference: reference
      )
    }

    return PersistedTextNoteSummary(
      id: repost.eventId,
      eventId: targetTextNote.eventId,
      publicKey: targetTextNote.publicKey,
      content: targetTextNote.content,
      createdAt: repost.createdAt,
      eventCreatedAt: targetTextNote.createdAt,
      hashtags: targetTextNote.taggedHashtags,
      isSensitiveContent: targetTextNote.isSensitiveContent,
      sensitiveContentReason: targetTextNote.sensitiveContentReason,
      origin: origin,
      repost: FeedRepost(repost: repost)
    )
  }

  private func storedRepost(eventID: String) -> RRepost? {
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RRepost>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1
    return try? modelContext.fetch(descriptor).first
  }

  private func upsertEmbeddedTextNoteEvent(
    _ event: Event,
    profileCache: inout [String: RUserProfile]
  ) -> RTextNote {
    if let existing = textNote(eventID: event.id) {
      existing.backfillEventTags(from: event)
      return existing
    }

    let textNote = RTextNote.create(with: event)
    textNote.userProfile = existingProfileForPublicKey(
      event.publicKey,
      profileCache: &profileCache
    )
    modelContext.insert(textNote)
    return textNote
  }

  private func markProfileFetchedTextNotes(_ eventIDs: Set<String>) {
    guard !eventIDs.isEmpty else { return }
    let fetchDate = Date()
    for eventID in eventIDs {
      textNote(eventID: eventID)?.lastProfileFetchDate = fetchDate
    }
  }

  private func insertReactionEvent(_ event: Event) -> RReaction? {
    guard !exists(RReaction.self, eventID: event.id),
      let reaction = RReaction.create(with: event)
    else {
      return nil
    }
    modelContext.insert(reaction)
    return reaction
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

  private func insertThreadActivityEvent(
    _ event: Event,
    targetPublicKey: String,
    profileCache: inout [String: RUserProfile]
  ) -> ActivityItem? {
    guard let threadItem = ThreadItem(event: event),
      let activityItem = ActivityItem(
        threadItem: threadItem,
        targetPublicKey: targetPublicKey,
        actorProfile: existingProfileForPublicKey(
          event.publicKey,
          profileCache: &profileCache
        )
      )
    else {
      return nil
    }

    if !exists(RThreadEvent.self, eventID: event.id),
      let storedEvent = RThreadEvent(item: threadItem)
    {
      modelContext.insert(storedEvent)
    }
    return activityItem
  }

  private func textNote(eventID: String) -> RTextNote? {
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1
    return try? modelContext.fetch(descriptor).first
  }

  private func exists<Model: PersistentModel>(_ type: Model.Type, eventID: String) -> Bool {
    if type == RRepost.self {
      let targetEventID = eventID
      var descriptor = FetchDescriptor<RRepost>(
        predicate: #Predicate { $0.eventId == targetEventID }
      )
      descriptor.fetchLimit = 1
      return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }
    if type == RReaction.self {
      let targetEventID = eventID
      var descriptor = FetchDescriptor<RReaction>(
        predicate: #Predicate { $0.eventId == targetEventID }
      )
      descriptor.fetchLimit = 1
      return ((try? modelContext.fetch(descriptor)) ?? []).isEmpty == false
    }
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
    if type == RThreadEvent.self {
      let targetEventID = eventID
      var descriptor = FetchDescriptor<RThreadEvent>(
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

  private func profileForMetadataPublicKey(
    _ publicKey: String,
    profileCache: inout [String: RUserProfile]
  ) -> RUserProfile {
    if let existing = existingProfileForPublicKey(
      publicKey,
      profileCache: &profileCache
    ) {
      return existing
    }

    let profile = RUserProfile.createEmpty(withPublicKey: publicKey)
    modelContext.insert(profile)
    profileCache[publicKey] = profile
    return profile
  }

  private func pruneStoredReactions() {
    var descriptor = FetchDescriptor<RReaction>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = Self.maxStoredActivityItems + Self.pruneBatchSize
    guard let reactions = try? modelContext.fetch(descriptor),
      reactions.count > Self.maxStoredActivityItems
    else {
      return
    }
    for reaction in reactions.dropFirst(Self.maxStoredActivityItems) {
      modelContext.delete(reaction)
    }
    try? modelContext.save()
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

  private func pruneStoredThreadActivityEvents() {
    var descriptor = FetchDescriptor<RThreadEvent>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = Self.maxStoredActivityItems + Self.pruneBatchSize
    guard let events = try? modelContext.fetch(descriptor),
      events.count > Self.maxStoredActivityItems
    else {
      return
    }
    for event in events.dropFirst(Self.maxStoredActivityItems) {
      modelContext.delete(event)
    }
    try? modelContext.save()
  }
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

final class NostrRelay: NSObject, @unchecked Sendable {

  private static let textNoteSubscriptionLimit = 80
  private static let feedEventKinds: [EventKind] = [.textNote, .custom(6)]
  private static let rawFeedEventKinds = [1, 6]
  private static let reactionHistoryWindow: TimeInterval = -6 * 60 * 60
  private static let reactionSubscriptionLimit = 500
  private static let maxBufferedTextNotes = 120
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
  private let homeLiveAdmission: (String, Int64, FeedItem?) -> HomeLiveAdmissionResult
  var onTextNotesPersisted: (([PersistedTextNoteSummary]) -> Void)?
  var onActivityItemsPersisted: (([ActivityItem]) -> Void)?
  var onProfilesPersisted: (() -> Void)?
  /// Reports every followers page with all followers found so far in the
  /// refresh; `isFinished` marks this relay's last page.
  var onFollowersPage:
    ((_ ownerPublicKey: String, _ refreshID: UUID, _ publicKeys: Set<String>, _ isFinished: Bool) -> Void)?

  var webSocketTask: URLSessionWebSocketTask?
  private var webSocketSession: URLSession?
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
  private var pendingRepostLookupsByTargetID: [String: [PendingRepostEvent]] = [:]
  private var activeRepostLookupTargetIDs = Set<String>()
  private var textNoteFeedScope: TextNoteFeedScope = .global
  private var pendingTextNoteEvents: [PendingTextNoteEvent] = []
  private var pendingRepostEvents: [PendingRepostEvent] = []
  private var pendingProfileEvents: [Event] = []
  private var pendingReactionEvents: [Event] = []
  private var pendingZapReceipts: [ValidatedZapReceipt] = []
  private var pendingZapReceiptValidation: [String: Data] = [:]
  private var activeZapReceiptValidationIDs = Set<String>()
  private var zapReceiptEventIDs = Set<String>()
  private var pendingFollowNotificationEvents: [RelayFollowPersistenceEvent] = []
  private var pendingThreadActivityEvents: [PendingThreadActivityEvent] = []
  private var profileFetchedTextNoteIDs = Set<String>()
  private var flushWorkItem: DispatchWorkItem?
  private var profileRefreshWorkItem: DispatchWorkItem?
  private var persistenceTask: Task<Void, Never>?
  private let zapReceiptValidator: ZapReceiptValidator

  init(
    urlString: String,
    modelContainer: ModelContainer,
    persistenceActor: RelayPersistenceActor,
    zapReceiptValidator: ZapReceiptValidator,
    homeLiveAdmission: @escaping (String, Int64, FeedItem?) -> HomeLiveAdmissionResult
  ) {
    self.urlString = urlString
    self.modelContainer = modelContainer
    self.persistenceActor = persistenceActor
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

    // Retire any previous attempt before installing the new connection. A URLSession
    // retains its delegate until invalidated, so keeping these sessions around lets
    // stale callbacks reopen subscriptions and schedule parallel reconnect loops.
    let previousTask = webSocketTask
    let previousSession = webSocketSession
    webSocketTask = nil
    webSocketSession = nil
    previousTask?.cancel(with: .goingAway, reason: nil)
    previousSession?.invalidateAndCancel()

    shouldReconnect = true
    isConnecting = true
    connectionID = UUID().uuidString
    let activeConnectionID = connectionID
    logRelay("CONNECT")

    let request = URLRequest.nostrRelayWebSocket(url)
    let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
    let task = session.webSocketTask(with: request)
    webSocketSession = session
    webSocketTask = task
    task.resume()
    receiveMessage(from: task, connectionID: activeConnectionID)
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
          self.webSocketTask?.send(
            .string(cm),
            completionHandler: { error in
              if let error = error {
                print(error)
              }
            })
        }
      }
    }
  }

  func unsubscribeProfiles() {
    if let profileSub = profileSub, connected {
      if let cm = try? ClientMessage.unsubscribe(profileSub.id).string() {
        self.webSocketTask?.send(
          .string(cm),
          completionHandler: { error in
            if let error {
              print(error)
            }
          })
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
        self.webSocketTask?.send(
          .string(cm),
          completionHandler: { error in
            if let error {
              print(error)
            }
          })
      }
    }
    self.textNoteSub = nil
  }

  func subscribeOlderTextNotes(
    until date: Date,
    limit: Int,
    scope: TextNoteFeedScope = .global,
    completion: @escaping ([PersistedTextNoteSummary]) -> Void
  ) {
    let until = Timestamp(date: date)
    let subscriptionID = UUID().uuidString
    let standardFilters = standardTextNoteFilters(
      scope: scope,
      since: nil,
      until: until,
      limit: limit
    )
    let rawFilters =
      standardFilters == nil
      ? rawTextNoteFilters(scope: scope, since: nil, until: until, limit: limit)
      : nil

    guard standardFilters?.isEmpty == false || rawFilters?.isEmpty == false else {
      completion([])
      return
    }

    let subscription = Subscription(filters: standardFilters ?? [], id: subscriptionID)

    let pageSub = TextNotePageSub(
      subscription: subscription,
      rawFilters: rawFilters,
      scope: scope,
      includeReplies: false,
      purpose: .older,
      receivedEvents: [],
      summaryCompletion: completion,
      feedItemCompletion: nil
    )
    textNotePageSubs.append(pageSub)
    sendTextNotePageSubscribe(pageSub)
    scheduleOlderTextNotePageTimeout(subscriptionID: subscription.id)
  }

  func subscribeOlderFeedItems(
    until date: Date,
    limit: Int,
    scope: TextNoteFeedScope = .global,
    includeReplies: Bool = false,
    completion: @escaping (FeedPage<FeedItem>) -> Void
  ) {
    let until = Timestamp(date: date)
    let subscriptionID = UUID().uuidString
    let standardFilters = standardTextNoteFilters(
      scope: scope,
      since: nil,
      until: until,
      limit: limit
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
      summaryCompletion: nil,
      feedItemCompletion: completion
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
    completion: @escaping (FeedPage<FeedItem>) -> Void
  ) {
    let subscriptionID = UUID().uuidString
    let standardFilters = standardTextNoteFilters(
      scope: scope,
      since: nil,
      until: nil,
      limit: limit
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
      summaryCompletion: nil,
      feedItemCompletion: completion
    )
    textNotePageSubs.append(pageSub)
    logRelay(
      "REQ purpose=latest-text-notes sub=\(subscriptionID) scope=\(scope.debugDescription) limit=\(limit)"
    )
    sendTextNotePageSubscribe(pageSub)
    scheduleOlderTextNotePageTimeout(subscriptionID: subscription.id)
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
    let cursor = sortedEvents.last.map {
      FeedCursor(until: max(0, Int64($0.createdAt.timestamp) - 1))
    }
    logRelay(
      "PAGE-END purpose=\(sub.purpose.logValue) reason=\(reason) sub=\(subscriptionID) scope=\(sub.scope.debugDescription) receivedEvents=\(sortedEvents.count) feedItems=\(feedItems.count)"
    )
    let summaries = feedItems
      .map {
        PersistedTextNoteSummary(
          id: $0.id,
          eventId: $0.eventId,
          publicKey: $0.pubkey,
          content: $0.content,
          createdAt: $0.createdAt,
          eventCreatedAt: $0.eventCreatedAt,
          hashtags: $0.hashtags,
          isSensitiveContent: $0.isSensitiveContent,
          sensitiveContentReason: $0.sensitiveContentReason,
          repost: $0.repost
        )
      }

    sub.summaryCompletion?(summaries)
    sub.feedItemCompletion?(
      FeedPage(
        items: feedItems,
        cursor: cursor,
        exhausted: sortedEvents.isEmpty
      )
    )
  }

  private func unsubscribeOlderTextNotePagesForAll() {
    let subs = textNotePageSubs
    textNotePageSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.summaryCompletion?([])
      sub.feedItemCompletion?(FeedPage(items: [], cursor: nil, exhausted: true))
    }
  }

  struct ActivitySub {
    let subscription: Subscription
    var publicKey: String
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

  func subscribeActivity(forPublicKey publicKey: String) {
    unsubscribeActivityForAll()

    let subscription = Subscription(filters: [
      .init(
        eventKinds: [.custom(7)],
        pubKeyTags: [publicKey],
        limit: Self.activitySubscriptionLimit
      ),
      .init(
        eventKinds: [.custom(9735)],
        pubKeyTags: [publicKey],
        limit: Self.activitySubscriptionLimit
      ),
      .init(
        eventKinds: [.custom(3)],
        pubKeyTags: [publicKey],
        limit: Self.activityFollowSubscriptionLimit
      ),
      .init(
        eventKinds: [.textNote, .custom(1111)],
        pubKeyTags: [publicKey],
        limit: Self.activitySubscriptionLimit
      ),
    ])

    let activitySub = ActivitySub(subscription: subscription, publicKey: publicKey)
    activitySubs.append(activitySub)

    while activitySubs.count > Self.maxActivitySubscriptions {
      let expiredSub = activitySubs.removeFirst()
      unsubscribe(subscriptionID: expiredSub.subscription.id)
    }

    sendSubscribe(subscription)
  }

  func subscribeOlderActivityItems(
    scope: ActivityScope,
    until date: Date,
    limit: Int,
    completion: @escaping ([ActivityItem]) -> Void
  ) {
    let until = Timestamp(date: date)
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
          limit: min(limit, Self.activityFollowPageLimit)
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

    if event.kind == .custom(3) {
      return activitySub.publicKey
    }

    guard event.tags.contains(where: {
      $0.id == "p" && $0.otherInformation.first == activitySub.publicKey
    }) else {
      return nil
    }

    return activitySub.publicKey
  }

  private func activityPageTargetPublicKey(for subscriptionID: String, event: Event) -> String? {
    guard
      let activityPageSub = activityPageSubs.first(where: { $0.subscription.id == subscriptionID })
    else {
      return nil
    }

    if event.kind == .custom(3) {
      return activityPageSub.scope.publicKey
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
    let kind: Int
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
      try container.encode([kind], forKey: DynamicCodingKey("kinds"))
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
    let summaryCompletion: (([PersistedTextNoteSummary]) -> Void)?
    let feedItemCompletion: ((FeedPage<FeedItem>) -> Void)?
  }

  private struct EventLookupSub {
    let subscription: Subscription
    let eventID: String
    var receivedEvents: [Event]
    let completion: ([FeedItem]) -> Void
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
      "REQ purpose=thread-replies sub=\(subscriptionID) kind=\(query.eventKind) #\(query.indexedTag)=\(query.indexedValue) until=\(untilDescription) limit=\(query.limit)"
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

  func subscribeTextNoteEvent(
    eventID: String,
    completion: @escaping ([FeedItem]) -> Void
  ) {
    let subscription = Subscription(
      filters: [
        .init(
          ids: [eventID],
          eventKinds: [.textNote],
          limit: 1
        )
      ],
      id: UUID().uuidString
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

  private func scheduleEventLookupTimeout(subscriptionID: String) {
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.eventLookupSubscriptionTimeout) {
      [weak self] in
      self?.completeEventLookup(withId: subscriptionID)
    }
  }

  private func completeEventLookup(withId subscriptionID: String) {
    guard let index = eventLookupSubs.firstIndex(where: { $0.subscription.id == subscriptionID })
    else {
      return
    }

    let sub = eventLookupSubs.remove(at: index)
    unsubscribe(subscriptionID: sub.subscription.id)
    flushPendingEvents()

    sub.completion(Self.lookedUpItems(sub.receivedEvents, eventID: sub.eventID))
  }

  /// The note asked for by id. A lookup names one event, so it is returned
  /// whether or not it is a reply: hiding replies is a feed rule, and applying
  /// it here made every quoted or answered reply read as "not found".
  static func lookedUpItems(_ events: [Event], eventID: String) -> [FeedItem] {
    events
      .filter { $0.id == eventID && !$0.content.isEmpty }
      .compactMap { FeedItem(networkEvent: $0, includeReplies: true) }
  }

  private func unsubscribeEventLookupsForAll() {
    let subs = eventLookupSubs
    eventLookupSubs.removeAll()

    for sub in subs {
      unsubscribe(subscriptionID: sub.subscription.id)
      sub.completion([])
    }
  }

  private func enqueueRepostOriginalLookup(
    repostEvent event: Event,
    origin: PersistedTextNoteSummary.Origin
  ) {
    guard let targetEventID = RRepost.targetEventID(from: event) else { return }

    var pendingEvents = pendingRepostLookupsByTargetID[targetEventID] ?? []
    guard !pendingEvents.contains(where: { $0.event.id == event.id }) else { return }

    pendingEvents.append(PendingRepostEvent(event: event, origin: origin))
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
          eventKinds: [.textNote],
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

    let originalEvent = sub.receivedEvents.first {
      $0.id == sub.targetEventID && !$0.content.isEmpty && $0.kind == .textNote
    }
    let pendingReposts = pendingRepostLookupsByTargetID.removeValue(forKey: sub.targetEventID) ?? []

    if originalEvent != nil {
      for pendingRepost in pendingReposts
      where NostrEventIngestionGate.shared.hasClaimed(pendingRepost.event.id)
        || NostrEventIngestionGate.shared.claim(pendingRepost.event.id)
      {
        enqueueRepostEvent(pendingRepost.event, origin: pendingRepost.origin)
      }
      flushPendingEvents()
    }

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
        eventKinds: [.textNote],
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
    guard connected, let cm = try? ClientMessage.subscribe(subscription).string() else {
      return
    }

    self.webSocketTask?.send(
      .string(cm),
      completionHandler: { error in
        if let error {
          print(error)
        }
      })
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
      kind: sub.query.eventKind,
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
    self.webSocketTask?.send(
      .string(message),
      completionHandler: { error in
        if let error {
          print(error)
        }
      })
  }

  private func encodedJSONString<T: Encodable>(_ value: T) throws -> String {
    String(data: try JSONEncoder().encode(value), encoding: .utf8) ?? ""
  }

  private func standardTextNoteFilters(
    scope: TextNoteFeedScope,
    since: Timestamp?,
    until: Timestamp?,
    limit: Int
  ) -> [EventFilter]? {
    switch scope {
    case .global:
      return [
        .init(eventKinds: Self.feedEventKinds, since: since, until: until, limit: limit)
      ]
    case .authors(let authors):
      guard !authors.isEmpty else { return [] }
      let chunks = scope.relayAuthorChunks(maximumCount: Self.maxProfileSubscriptionAuthors)
      let perFilterLimit = max(1, limit / chunks.count)
      return chunks.map { relayAuthors in
        .init(
          authors: relayAuthors,
          eventKinds: Self.feedEventKinds,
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

    self.webSocketTask?.send(
      .string(cm),
      completionHandler: { error in
        if let error {
          print(error)
        }
      })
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
        self.webSocketTask?.send(
          .string(cm),
          completionHandler: { error in
            if let error {
              print(error)
            }
          })
      }
    }
  }

  func unsubscribeReactions() {
    if let reactionSub = reactionSub, connected {
      if let cm = try? ClientMessage.unsubscribe(reactionSub.id).string() {
        self.webSocketTask?.send(
          .string(cm),
          completionHandler: { error in
            if let error {
              print(error)
            }
          })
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

  private struct PendingTextNoteEvent {
    let event: Event
    let origin: PersistedTextNoteSummary.Origin
  }

  private struct PendingRepostEvent {
    let event: Event
    let origin: PersistedTextNoteSummary.Origin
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
          self.webSocketTask?.send(
            .string(cm),
            completionHandler: { error in
              if let error {
                print(error)
              }
            })
        }
      }
      self.contactListSubs.remove(at: indexOf)
    }
  }

  func unsubscribeContactListForAll() {
    if connected {
      for sub in self.contactListSubs {
        if let cm = try? ClientMessage.unsubscribe(sub.subscription.id).string() {
          self.webSocketTask?.send(
            .string(cm),
            completionHandler: { error in
              if let error {
                print(error)
              }
            })
        }
      }
    }
    self.contactListSubs.removeAll()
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
    let pendingTextNotePages = textNotePageSubs
    let pendingActivityPages = activityPageSubs
    let pendingEventLookups = eventLookupSubs
    let pendingThreadPages = threadPageSubs
    let pendingThreadLookups = threadEventLookupSubs
    let pendingProfileSearches = profileSearchSubs
    let pendingMuteLists = muteListSubs

    textNotePageSubs.removeAll()
    activityPageSubs.removeAll()
    eventLookupSubs.removeAll()
    threadPageSubs.removeAll()
    threadEventLookupSubs.removeAll()
    profileSearchSubs.removeAll()
    muteListSubs.removeAll()

    pendingTextNotePages.forEach {
      $0.summaryCompletion?([])
      $0.feedItemCompletion?(FeedPage(items: [], cursor: nil, exhausted: true))
    }
    pendingActivityPages.forEach { $0.completion([]) }
    pendingEventLookups.forEach { $0.completion([]) }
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
    pendingTextNoteEvents.removeAll()
    pendingRepostEvents.removeAll()
    pendingReactionEvents.removeAll()
    pendingZapReceipts.removeAll()
    pendingZapReceiptValidation.removeAll()
    activeZapReceiptValidationIDs.removeAll()
    pendingFollowNotificationEvents.removeAll()
    pendingThreadActivityEvents.removeAll()
    profileFetchedTextNoteIDs.removeAll()
    profileSub = nil
    textNoteSub = nil
    reactionSub = nil
    zapReceiptSub = nil
    contactListSubs.removeAll()
    activitySubs.removeAll()
    profileTextNoteSubs.removeAll()
    finishPendingRequestsForDisconnect()
    repostLookupSubs.removeAll()
    repostLookupQueue.removeAll()
    pendingRepostLookupsByTargetID.removeAll()
    activeRepostLookupTargetIDs.removeAll()
    pingTimer?.invalidate()
    pingTimer = nil

    // Invalidate the generation before cancelling. didClose/receive completions may
    // still arrive, but they can no longer mutate the next connection's state.
    connectionID = UUID().uuidString
    let task = webSocketTask
    let session = webSocketSession
    webSocketTask = nil
    webSocketSession = nil
    task?.cancel(with: .goingAway, reason: nil)
    session?.invalidateAndCancel()
    connected = false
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

  private func owns(_ task: URLSessionWebSocketTask, connectionID: String) -> Bool {
    webSocketTask === task && self.connectionID == connectionID
  }

  private func receiveMessage(from task: URLSessionWebSocketTask, connectionID: String) {
    task.receive(completionHandler: { [weak self, weak task] result in
      guard let self, let task else { return }
      DispatchQueue.main.async {
        guard self.owns(task, connectionID: connectionID) else { return }

        switch result {
        case .success(let message):
          self.reconnectBackoff.recordHealthyConnection()
          if case .string(let messageString) = message,
            let relayMessage = try? RelayMessage(text: messageString)
          {
            self.parse(relayMessage)
          }
          self.receiveMessage(from: task, connectionID: connectionID)
        case .failure(let error):
          self.handleConnectionFailure(
            task: task,
            connectionID: connectionID,
            message: "receive=\(error)"
          )
        }
      }
    })
  }

  private func handleConnectionFailure(
    task: URLSessionWebSocketTask,
    connectionID: String,
    message: String
  ) {
    guard owns(task, connectionID: connectionID) else { return }

    logRelay("ERROR \(message)")
    pingTimer?.invalidate()
    pingTimer = nil
    connected = false
    isConnecting = false

    let session = webSocketSession
    webSocketTask = nil
    webSocketSession = nil
    task.cancel(with: .goingAway, reason: nil)
    session?.invalidateAndCancel()
    retryConnect()
  }

  private func startPing(for task: URLSessionWebSocketTask, connectionID: String) {
    pingTimer?.invalidate()
    pingTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true) {
      [weak self, weak task] _ in
      guard let self, let task, self.owns(task, connectionID: connectionID) else { return }
      task.sendPing(pongReceiveHandler: { [weak self, weak task] error in
        guard let self, let task else { return }
        DispatchQueue.main.async {
          guard let error else {
            if self.owns(task, connectionID: connectionID) {
              self.reconnectBackoff.recordHealthyConnection()
            }
            return
          }
          self.handleConnectionFailure(
            task: task,
            connectionID: connectionID,
            message: "ping=\(error.localizedDescription)"
          )
        }
      })
    }
  }

  private func enqueueProfileEvent(_ event: Event) {
    pendingProfileEvents.append(event)
    if pendingProfileEvents.count > Self.maxBufferedProfiles {
      pendingProfileEvents.removeFirst(pendingProfileEvents.count - Self.maxBufferedProfiles)
    }

    scheduleFlush(immediate: pendingProfileEvents.count >= Self.writeBatchSize)
  }

  private func enqueueTextNoteEvent(
    _ event: Event,
    origin: PersistedTextNoteSummary.Origin
  ) {
    pendingTextNoteEvents.append(PendingTextNoteEvent(event: event, origin: origin))
    if pendingTextNoteEvents.count > Self.maxBufferedTextNotes {
      pendingTextNoteEvents.removeFirst(pendingTextNoteEvents.count - Self.maxBufferedTextNotes)
    }

    scheduleFlush(immediate: pendingTextNoteEvents.count >= Self.writeBatchSize)
  }

  private func enqueueRepostEvent(
    _ event: Event,
    origin: PersistedTextNoteSummary.Origin
  ) {
    pendingRepostEvents.append(PendingRepostEvent(event: event, origin: origin))
    if pendingRepostEvents.count > Self.maxBufferedTextNotes {
      pendingRepostEvents.removeFirst(pendingRepostEvents.count - Self.maxBufferedTextNotes)
    }

    scheduleFlush(immediate: pendingRepostEvents.count >= Self.writeBatchSize)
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
    let textNoteEvents = pendingTextNoteEvents
    let repostEvents = pendingRepostEvents
    let reactionEvents = pendingReactionEvents
    let zapReceipts = pendingZapReceipts
    let followNotificationEvents = pendingFollowNotificationEvents
    let threadActivityEvents = pendingThreadActivityEvents
    let profileFetchedTextNoteIDs = self.profileFetchedTextNoteIDs
    pendingProfileEvents.removeAll()
    pendingTextNoteEvents.removeAll()
    pendingRepostEvents.removeAll()
    pendingReactionEvents.removeAll()
    pendingZapReceipts.removeAll()
    pendingFollowNotificationEvents.removeAll()
    pendingThreadActivityEvents.removeAll()
    self.profileFetchedTextNoteIDs.removeAll()

    guard !profileEvents.isEmpty || !textNoteEvents.isEmpty || !repostEvents.isEmpty
      || !reactionEvents.isEmpty || !followNotificationEvents.isEmpty
      || !zapReceipts.isEmpty
      || !threadActivityEvents.isEmpty || !profileFetchedTextNoteIDs.isEmpty
    else {
      return
    }

    let encoder = JSONEncoder()
    let batch = RelayPersistenceBatch(
      profileEvents: profileEvents.compactMap { try? encoder.encode($0) },
      textNoteEvents: textNoteEvents.compactMap { pendingEvent in
        guard let data = try? encoder.encode(pendingEvent.event) else { return nil }
        return RelayPersistenceEvent(encodedEvent: data, origin: pendingEvent.origin)
      },
      repostEvents: repostEvents.compactMap { pendingEvent in
        guard let data = try? encoder.encode(pendingEvent.event) else { return nil }
        return RelayPersistenceEvent(encodedEvent: data, origin: pendingEvent.origin)
      },
      reactionEvents: reactionEvents.compactMap { try? encoder.encode($0) },
      zapReceipts: zapReceipts,
      followEvents: followNotificationEvents,
      threadActivityEvents: threadActivityEvents.compactMap { pendingEvent in
        guard let data = try? encoder.encode(pendingEvent.event) else { return nil }
        return RelayActivityPersistenceEvent(
          encodedEvent: data,
          targetPublicKey: pendingEvent.targetPublicKey
        )
      },
      profileFetchedTextNoteIDs: profileFetchedTextNoteIDs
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
    onTextNotesPersisted?(result.textNoteSummaries)
    onActivityItemsPersisted?(result.activityItems)
  }

  private func textNote(eventID: String, in context: ModelContext) -> RTextNote? {
    let targetEventID = eventID
    var descriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { $0.eventId == targetEventID }
    )
    descriptor.fetchLimit = 1

    return try? context.fetch(descriptor).first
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
    }

    let shouldPersistEvent =
      pageScope.map { scope in
        feedItem.map { scope.matches($0) } ?? scope.isGlobal
      } == true
      || (isFeedLiveEvent && (feedItem.map { textNoteFeedScope.matches($0) } ?? textNoteFeedScope.isGlobal))
      || scopeAllowsLookup

    guard shouldPersistEvent else { return }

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

    let origin = originForRepost(isFeedLiveEvent: isFeedLiveEvent)

    if feedItem != nil
      || RRepost.targetEventID(from: event).map(hasCachedTextNote(eventID:)) == true
    {
      guard NostrEventIngestionGate.shared.claim(event.id) else { return }
      enqueueRepostEvent(event, origin: origin)
    } else {
      enqueueRepostOriginalLookup(repostEvent: event, origin: origin)
    }
  }

  private func originForRepost(isFeedLiveEvent: Bool) -> PersistedTextNoteSummary.Origin {
    isFeedLiveEvent && bootstrapedTextNotes ? .liveRelay : .historicalRelay
  }

  private func hasCachedTextNote(eventID: String) -> Bool {
    let context = ModelContext(modelContainer)
    return textNote(eventID: eventID, in: context) != nil
  }

  func parse(_ message: RelayMessage) {
    switch message {
    case .event(let id, let event):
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
        $0.subscriptionID == id && $0.query.eventKind == event.kind.integerValue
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
        guard (try? NostrEventFactory.validateEventSignature(event)) != nil else { return }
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
        }

        if isProfileFetchEvent {
          profileFetchedTextNoteIDs.insert(event.id)
        }

        let shouldPersistEvent =
          isProfileFetchEvent
          || isEventLookupEvent
          || isRepostLookupEvent
          || pageScope?.matches(event) == true
          || (isFeedLiveEvent && textNoteFeedScope.matches(event))

        guard shouldPersistEvent else { return }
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

        guard NostrEventIngestionGate.shared.claim(event.id) else { return }

        let origin: PersistedTextNoteSummary.Origin =
          isFeedLiveEvent && bootstrapedTextNotes ? .liveRelay : .historicalRelay
        enqueueTextNoteEvent(event, origin: origin)
      case .recommentServer:
        ()
      case .custom(let kind):
        if kind == 6 {
          handleRepostEvent(subscriptionID: id, event: event)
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
	                let oldest = self.contactListSubs[indexOf].oldestEventTimestamp?.timestamp ?? .max
	                if event.createdAt.timestamp < oldest {
	                  self.contactListSubs[indexOf].oldestEventTimestamp = event.createdAt
	                }
	                self.enqueueFollowNotificationEvent(event, targetPublicKey: contactSub.publicKey)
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
      ()
      if others.count == 2 {
        let op = others[0]
        let subscriptionId = others[1]
        if op == "EOSE" {

          // MARK: - Handle contact list EOSE
          if let contactSub = self.contactListSubs.first(where: {
            $0.subscription.id == subscriptionId
          }) {
            logRelay(
              "PAGE-END purpose=contact-list subtype=\(contactSub.subType) sub=\(subscriptionId) owner=\(contactSub.publicKey.prefix(8)) received=\(contactSub.publicKeys.count) hasEvent=\(contactSub.hasReceivedEvent)"
            )
            if contactSub.subType == "followedBy" {
              let requestedNextPage = self.requestNextFollowedByPage(after: contactSub)
              if !requestedNextPage {
                self.unsubscribeContactList(withId: subscriptionId)
              }
              self.onFollowersPage?(
                contactSub.publicKey,
                contactSub.refreshID,
                contactSub.publicKeys,
                !requestedNextPage
              )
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
            self.completeEventLookup(withId: subscriptionId)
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

extension NostrRelay: URLSessionWebSocketDelegate {
  func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    guard self.webSocketTask === webSocketTask else { return }

    connected = true
    isConnecting = false
    shouldReconnect = true
    reconnectWorkItem?.cancel()
    reconnectWorkItem = nil
    authors.removeAll()  // TODO:
    startPing(for: webSocketTask, connectionID: connectionID)
    subscribe()
    logRelay("OPEN")
  }

  func urlSession(
    _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
  ) {
    guard self.webSocketTask === webSocketTask else { return }

    pingTimer?.invalidate()
    pingTimer = nil
    connected = false
    isConnecting = false
    self.webSocketTask = nil
    self.webSocketSession = nil
    session.finishTasksAndInvalidate()
    logRelay("CLOSE code=\(closeCode)")
    if shouldReconnect && closeCode != .normalClosure && closeCode != .goingAway {
      retryConnect()
    }
  }
}
