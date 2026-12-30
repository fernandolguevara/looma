import AVFoundation
import GRDB
import NostrKit
import SwiftData
import SwiftUI
import XCTest

@testable import a

final class MessagingTests: XCTestCase {
  func testConversationFiltersSplitChatsByArchiveAndFollowing() {
    let following = AccountFollowing(ownerPublicKey: "me", publicKeys: ["friend", "old"])
    func peers(_ filter: ConversationFilter) -> [String] {
      ["me", "friend", "stranger", "old"].filter {
        filter.includes($0, ownerPublicKey: "me", following: following, archived: ["old"])
      }
    }

    XCTAssertEqual(peers(.all), ["me", "friend", "stranger"])
    XCTAssertEqual(peers(.following), ["me", "friend"])
    XCTAssertEqual(peers(.others), ["stranger"])
    XCTAssertEqual(peers(.archived), ["old"])
    XCTAssertFalse(
      ConversationFilter.others.includes(
        "stranger", ownerPublicKey: "me", following: nil, archived: []))
  }

  func testArchivedChatsAreSavedPerAccount() throws {
    let suite = "archived-chats-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ArchivedConversationStore(defaults: defaults)

    store.setArchived(true, peers: ["a", "b"], for: "me")
    store.setArchived(false, peers: ["a"], for: "me")

    XCTAssertEqual(store.peers(for: "me"), ["b"])
    XCTAssertEqual(store.peers(for: "other"), [])
  }

  private let currentPublicKey = String(repeating: "a", count: 64)
  private let peerPublicKey = String(repeating: "b", count: 64)

  func testPublishedRelayDisplayMergesRolesAndCopiesOneRelayPerLine() {
    let event = PublishedRelayListEvent(
      eventID: String(repeating: "e", count: 64),
      publicKey: currentPublicKey,
      kind: PublishedRelayListPolicy.outboxKind,
      createdAt: Date(timeIntervalSince1970: 100),
      tags: [
        PublishedRelayTag(url: URL(string: "wss://write.example")!, role: .write),
        PublishedRelayTag(url: URL(string: "wss://both.example")!, role: .read),
        PublishedRelayTag(url: URL(string: "wss://both.example")!, role: .write),
        PublishedRelayTag(url: URL(string: "wss://read.example")!, role: .read),
      ]
    )

    let inboxEvent = PublishedRelayListEvent(
      eventID: String(repeating: "f", count: 64),
      publicKey: currentPublicKey,
      kind: PublishedRelayListPolicy.inboxKind,
      createdAt: Date(timeIntervalSince1970: 101),
      tags: [
        PublishedRelayTag(url: URL(string: "wss://both.example")!, role: .inbox),
        PublishedRelayTag(url: URL(string: "wss://inbox.example")!, role: .inbox),
      ]
    )

    let items = PublishedRelayDisplayPolicy.items(
      outboxEvent: event,
      inboxEvent: inboxEvent
    )

    XCTAssertEqual(items.map(\.url.absoluteString), [
      "wss://both.example",
      "wss://inbox.example",
      "wss://read.example",
      "wss://write.example",
    ])
    XCTAssertEqual(items.map(\.isRead), [true, false, true, false])
    XCTAssertEqual(items.map(\.isWrite), [true, false, false, true])
    XCTAssertEqual(items.map(\.isDMInbox), [true, true, false, false])
    XCTAssertEqual(
      PublishedRelayDisplayPolicy.copyAllText(for: items),
      "wss://both.example\nwss://inbox.example\nwss://read.example\nwss://write.example"
    )
  }

  func testOfficialNotificationSignsBothCopiesLocallyAndRejectsOtherModerators() throws {
    let ownerKey = String(repeating: "1", count: 64), recipientKey = String(repeating: "2", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: ownerKey))
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let content = ModerationOfficialMessage.content(audience: "author", reportID: "case", decisionID: "decision",
      action: "block", scope: "targetAndAuthor", reason: "Verified violation")
    let notification = ModerationOfficialNotification(id: "notice", recipientPubkey: recipient, content: content, createdAt: 100)
    struct Submission: Decodable { let events: [Event] }
    let body = try notification.encryptedBody(privateKey: ownerKey, ownerPublicKey: owner)
    let events = try JSONDecoder().decode(Submission.self, from: body).events
    XCTAssertEqual(events.count, 2)
    XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("Verified violation"))
    for (key, pubkey) in [(ownerKey, owner), (recipientKey, recipient)] {
      let event = try XCTUnwrap(events.first { $0.tags.contains { $0.id == "p" && $0.otherInformation.first == pubkey } })
      let message = try NIP17MessagingCryptoProvider().open(MessagingEncryptedEnvelope(
        id: event.id, protocolKind: .nip17, recipientPublicKey: pubkey, event: event
      ), recipientPrivateKeyHex: key)
      XCTAssertEqual(message.senderPublicKey, owner)
      XCTAssertEqual(message.content, content)
      XCTAssertEqual(message.createdAt, Date(timeIntervalSince1970: 100))
    }
    XCTAssertThrowsError(try notification.encryptedBody(privateKey: recipientKey, ownerPublicKey: owner))
  }

  func testBugReportResolutionReusesTheOfficialMessageAndClearsThePendingJobAfterDelivery() throws {
    let note = "The preview keeps its frame now."
    let message = BugReportResolution.notificationText(reportID: "ticket", note: note, build: "99")
    XCTAssertTrue(message.contains(note))
    XCTAssertTrue(message.contains("Build 99"))
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    var fields: [String: Any] = [
      "id": "ticket", "reporter_pubkey": peerPublicKey, "description": "Image jumps",
      "app_version": "1.3.7", "app_build": "98", "created_at": 90,
      "resolved_at": 100, "notification_content": message,
    ]
    let pending = try decoder.decode(BugReportDetail.self, from: JSONSerialization.data(withJSONObject: fields))
    let notification = try XCTUnwrap(pending.pendingNotification)
    XCTAssertEqual(notification.id, "ticket")
    XCTAssertEqual(notification.recipientPubkey, peerPublicKey)
    XCTAssertEqual(notification.content, message)
    XCTAssertEqual(notification.createdAt, 100)

    fields["notified_at"] = 105
    let delivered = try decoder.decode(BugReportDetail.self, from: JSONSerialization.data(withJSONObject: fields))
    XCTAssertNil(delivered.pendingNotification)
    XCTAssertEqual(delivered.notificationContent, message)
  }

  func testBugReportSubmissionShowsItsOwnErrorWhenEndpointIsUnavailable() {
    let moderationMessage = "Moderation is temporarily unavailable. Please try again."
    let unavailable = "Bug reporting is currently unavailable. Please try again later."
    XCTAssertEqual(BugReportSubmission.failureMessage(for: ModerationClientError.server(404, moderationMessage)), unavailable)
    XCTAssertEqual(BugReportSubmission.failureMessage(for: ModerationClientError.server(503, moderationMessage)), unavailable)
    XCTAssertEqual(
      BugReportSubmission.failureMessage(for: URLError(.notConnectedToInternet)),
      "Couldn’t send your bug report. Check your connection and try again."
    )
  }

  @MainActor
  func testOfficialInboxCachesMessagesAndCursorTogetherWithoutCrossingIdentities() async throws {
    let ownerKey = String(repeating: "1", count: 64), recipientKey = String(repeating: "2", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: ownerKey))
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let container = try officialInboxContainer()
    let endpoint = URL(string: "https://example.com/api/moderation/")!
    let sync = try isolatedInboxSync()
    let message = try MessagingService().buildDirectMessage(currentUserPublicKey: owner, peerPublicKey: recipient, content: "Report resolved", createdAt: Date(timeIntervalSince1970: 100))
    let envelopes = try NIP17MessagingCryptoProvider().seal(message, senderPrivateKeyHex: ownerKey)
    let envelope = try XCTUnwrap(envelopes.first { $0.recipientPublicKey == recipient })
    let page = ModerationOfficialInboxPage(events: [try officialEventJSON(envelope.event)], cursor: 7, hasMore: false)
    let inserted = try await sync.ingestOfficialPage(page, endpoint: endpoint, ownerPublicKey: owner,
      privateKey: recipientKey, publicKey: recipient, modelContainer: container)
    XCTAssertEqual(inserted, 1)
    let duplicate = try await sync.ingestOfficialPage(page, endpoint: endpoint, ownerPublicKey: owner,
      privateKey: recipientKey, publicKey: recipient, modelContainer: container)
    XCTAssertEqual(duplicate, 0)
    let newSync = try isolatedInboxSync()
    let cachedCursor = try await newSync.officialCursor(publicKey: recipient, endpoint: endpoint, modelContainer: container)
    let otherCursor = try await newSync.officialCursor(publicKey: owner, endpoint: endpoint, modelContainer: container)
    XCTAssertEqual(cachedCursor, 7)
    XCTAssertEqual(otherCursor, 0)
    let rows = try ModelContext(container).fetch(FetchDescriptor<RDirectMessage>())
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.first?.content, "Report resolved")
    let sentCopy = try XCTUnwrap(envelopes.first { $0.recipientPublicKey == owner })
    _ = try await sync.ingestOfficialPage(ModerationOfficialInboxPage(events: [try officialEventJSON(sentCopy.event)], cursor: 8, hasMore: false),
      endpoint: endpoint, ownerPublicKey: owner, privateKey: ownerKey, publicKey: owner, modelContainer: container)
    let ownerCursor = try await sync.officialCursor(publicKey: owner, endpoint: endpoint, modelContainer: container)
    XCTAssertEqual(ownerCursor, 8)
  }

  @MainActor
  func testForgedOfficialSenderCannotAdvanceCursorOrInsertMessages() async throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: String(repeating: "1", count: 64)))
    let recipientKey = String(repeating: "2", count: 64), attackerKey = String(repeating: "3", count: 64)
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let attacker = try XCTUnwrap(privkey_to_pubkey(privkey: attackerKey))
    let message = try MessagingService().buildDirectMessage(currentUserPublicKey: attacker, peerPublicKey: recipient, content: "Fake official notice")
    let envelope = try XCTUnwrap(NIP17MessagingCryptoProvider().seal(message, senderPrivateKeyHex: attackerKey).first { $0.recipientPublicKey == recipient })
    let container = try officialInboxContainer(), sync = try isolatedInboxSync()
    let endpoint = URL(string: "https://example.com/api/moderation/")!
    do {
      _ = try await sync.ingestOfficialPage(ModerationOfficialInboxPage(events: [try officialEventJSON(envelope.event)], cursor: 99, hasMore: false),
        endpoint: endpoint, ownerPublicKey: owner, privateKey: recipientKey, publicKey: recipient, modelContainer: container)
      XCTFail("A different valid Nostr signer must not be accepted as the official account")
    } catch { }
    let cursor = try await sync.officialCursor(publicKey: recipient, endpoint: endpoint, modelContainer: container)
    XCTAssertEqual(cursor, 0)
    XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<RDirectMessage>()), 0)
  }

  @MainActor
  func testAddingOfficialCursorUsesAdditiveLocalMigration() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("messages.store")
    let oldSchema = Schema([RDirectMessage.self, RMessagingGiftWrapReceipt.self, RMessagingRelayCheckpoint.self])
    var original: ModelContainer? = try ModelContainer(for: oldSchema, configurations: [ModelConfiguration(schema: oldSchema, url: url)])
    var context: ModelContext? = ModelContext(try XCTUnwrap(original))
    context?.insert(RMessagingRelayCheckpoint(recipientPublicKey: currentPublicKey, relayURL: "wss://example.com", lastSuccessfulSyncAt: Date(timeIntervalSince1970: 100)))
    try context?.save()
    context = nil
    original = nil
    let newSchema = Schema([RDirectMessage.self, RMessagingGiftWrapReceipt.self, RMessagingRelayCheckpoint.self, RMessagingOfficialInboxCursor.self])
    let migrated = try ModelContainer(for: newSchema, configurations: [ModelConfiguration(schema: newSchema, url: url)])
    let migratedContext = ModelContext(migrated)
    XCTAssertEqual(try migratedContext.fetchCount(FetchDescriptor<RMessagingRelayCheckpoint>()), 1)
    migratedContext.insert(RMessagingOfficialInboxCursor(recipientPublicKey: currentPublicKey, endpoint: "https://example.com", sequence: 10))
    try migratedContext.save()
    XCTAssertEqual(try migratedContext.fetchCount(FetchDescriptor<RMessagingOfficialInboxCursor>()), 1)
  }

  private func officialInboxContainer() throws -> ModelContainer {
    let schema = Schema([RDirectMessage.self, RMessagingGiftWrapReceipt.self, RMessagingOfficialInboxCursor.self])
    return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
  }

  /// An inbox sync that keeps the gift wraps it receives in its own
  /// in-memory event store, never in the app's.
  private func isolatedInboxSync(
    cryptoProvider: MessagingCryptoProvider = NIP17MessagingCryptoProvider(),
    store: NostrEventStore? = nil,
    ingester: RelayEventIngester? = nil
  ) throws -> MessagingInboxSync {
    let store = try store ?? NostrEventStore(writer: DatabaseQueue())
    return MessagingInboxSync(
      cryptoProvider: cryptoProvider,
      store: store,
      ingester: ingester ?? RelayEventIngester(store: store)
    )
  }

  @MainActor
  func testInboxRestoresBothDirectionsWhenTheRelayChallengesAfterRefusingREQ() async throws {
    let ownerKey = String(repeating: "2", count: 64)
    let peerKey = String(repeating: "1", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: ownerKey))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerKey))
    let service = MessagingService()
    let sent = try service.buildDirectMessage(
      currentUserPublicKey: owner, peerPublicKey: peer, content: "Outgoing"
    )
    let received = try service.buildDirectMessage(
      currentUserPublicKey: peer, peerPublicKey: owner, content: "Incoming"
    )
    let crypto = NIP17MessagingCryptoProvider()
    let senderCopies = try crypto.seal(sent, senderPrivateKeyHex: ownerKey)
      .filter { $0.recipientPublicKey == owner }.map(\.event)
    let recipientCopies = try crypto.seal(received, senderPrivateKeyHex: peerKey)
      .filter { $0.recipientPublicKey == owner }.map(\.event)
    let activeRelay = try AuthenticatedRelayFixture(owner: owner, events: senderCopies, access: .open)
    let relay = try AuthenticatedRelayFixture(owner: owner, events: recipientCopies, access: .challengeAfterRefusal)
    defer {
      activeRelay.stop()
      relay.stop()
    }
    let activeEndpoint = try await activeRelay.start()
    let endpoint = try await relay.start()
    let container = try relayInboxContainer()
    let legacy = ModelContext(container)
    let checkpoint = RMessagingRelayCheckpoint(
      recipientPublicKey: owner, relayURL: endpoint.absoluteString, lastSuccessfulSyncAt: .distantFuture
    )
    let cursor = RMessagingHistoryCursor(
      recipientPublicKey: owner, relayURL: endpoint.absoluteString,
      until: .distantPast, reachedHistoryStart: true
    )
    let legacyID = "\(owner)|\(endpoint.absoluteString)"
    checkpoint.id = legacyID
    cursor.id = legacyID
    legacy.insert(checkpoint)
    legacy.insert(cursor)
    try legacy.save()
    let sync = try isolatedInboxSync()

    let recent: MessagingInboxSyncSummary = try await withCheckedThrowingContinuation { continuation in
      sync.sync(recipientPrivateKeyHex: ownerKey, relayURLs: [activeEndpoint, endpoint], modelContainer: container) {
        continuation.resume(with: $0)
      }
    }
    XCTAssertEqual(recent.insertedMessageCount, 2)
    XCTAssertEqual(recent.completedRelayCount, 2)
    let conversationID = RDirectMessage.conversationID(owner, peer)
    let transcript = try ModelContext(container).fetch(
      FetchDescriptor<RDirectMessage>(predicate: #Predicate { $0.conversationID == conversationID })
    )
    XCTAssertEqual(Set(transcript.map(\.senderPublicKey)), [owner, peer])
    let checkpoints = try ModelContext(container).fetch(FetchDescriptor<RMessagingRelayCheckpoint>())
    XCTAssertTrue(checkpoints.contains {
      $0.id == RMessagingRelayCheckpoint.checkpointID(recipientPublicKey: owner, relayURL: endpoint.absoluteString)
    })

    let history: MessagingHistoryBackfillSummary = try await withCheckedThrowingContinuation { continuation in
      sync.backfill(recipientPrivateKeyHex: ownerKey, relayURLs: [endpoint], modelContainer: container) {
        continuation.resume(with: $0)
      }
    }
    XCTAssertTrue(history.reachedHistoryStart)
    XCTAssertEqual(history.advancedRelayCount, 1, "Replay the history range even if the legacy cursor said it was empty")
  }

  @MainActor
  func testInboxRefusalDoesNotCreateCoverage() async throws {
    let ownerKey = String(repeating: "2", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: ownerKey))
    let relay = try AuthenticatedRelayFixture(owner: owner, access: .restricted)
    defer { relay.stop() }
    let endpoint = try await relay.start()
    let container = try relayInboxContainer()
    let sync = try isolatedInboxSync()

    let recent: Result<MessagingInboxSyncSummary, Error> = await withCheckedContinuation { continuation in
      sync.sync(recipientPrivateKeyHex: ownerKey, relayURLs: [endpoint], modelContainer: container) {
        continuation.resume(returning: $0)
      }
    }
    XCTAssertThrowsError(try recent.get())
    let history: MessagingHistoryBackfillSummary = try await withCheckedThrowingContinuation { continuation in
      sync.backfill(recipientPrivateKeyHex: ownerKey, relayURLs: [endpoint], modelContainer: container) {
        continuation.resume(with: $0)
      }
    }
    XCTAssertFalse(history.reachedHistoryStart)
    XCTAssertEqual(history.failedRelayURLs, [endpoint])
    let context = ModelContext(container)
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RMessagingRelayCheckpoint>()), 0)
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RMessagingHistoryCursor>()), 0)
  }

  func testConversationRelayLookupRespectsExternalRelayPermission() throws {
    let configured = try XCTUnwrap(URL(string: "wss://configured.example"))
    let external = try XCTUnwrap(URL(string: "wss://peer.example"))
    let unused = try XCTUnwrap(URL(string: "wss://unused.example"))
    let advertised = [configured, external, external]
    XCTAssertEqual(ConversationInboxRelayPolicy.supplementalURLs(
      advertised: advertised, configuredRelays: [configured, unused], allowsExternalRelayReads: false
    ), [configured])
    XCTAssertEqual(ConversationInboxRelayPolicy.supplementalURLs(
      advertised: advertised, configuredRelays: [configured, unused], allowsExternalRelayReads: true
    ), [configured, external])
  }

  @MainActor
  func testConversationRecoveryKeepsOnlyThatPeerAndDoesNotExpandInbox() async throws {
    let ownerKey = String(repeating: "2", count: 64)
    let peerKey = String(repeating: "1", count: 64)
    let differentKey = String(repeating: "3", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: ownerKey))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerKey))
    let differentPeer = try XCTUnwrap(privkey_to_pubkey(privkey: differentKey))
    let service = MessagingService()
    let message = try service.buildDirectMessage(
      currentUserPublicKey: peer, peerPublicKey: owner, content: "From this conversation"
    )
    let otherMessage = try service.buildDirectMessage(
      currentUserPublicKey: differentPeer, peerPublicKey: owner, content: "From another conversation"
    )
    let crypto = NIP17MessagingCryptoProvider()
    let incoming = try XCTUnwrap(
      crypto.seal(message, senderPrivateKeyHex: peerKey).first { $0.recipientPublicKey == owner }?.event
    )
    let other = try XCTUnwrap(
      crypto.seal(otherMessage, senderPrivateKeyHex: differentKey).first { $0.recipientPublicKey == owner }?.event
    )
    let relay = try AuthenticatedRelayFixture(
      owner: owner, events: [incoming, other], access: .challengeAfterRefusal
    )
    defer { relay.stop() }
    let endpoint = try await relay.start()
    let container = try relayInboxContainer()
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let sync = try isolatedInboxSync(store: store, ingester: ingester)
    var inserted = 0

    for _ in 0..<2 {
      await sync.recoverConversation(
        peerPublicKey: peer, recipientPublicKey: owner, recipientPrivateKeyHex: ownerKey,
        relayURLs: [endpoint], modelContainer: container
      ) { inserted += $0 }
    }
    await ingester.flushNow()

    let context = ModelContext(container)
    XCTAssertEqual(inserted, 1)
    XCTAssertEqual(try context.fetch(FetchDescriptor<RDirectMessage>()).map(\.senderPublicKey), [peer])
    let receipts = try context.fetch(FetchDescriptor<RMessagingGiftWrapReceipt>())
    XCTAssertEqual(receipts.map(\.giftWrapEventID), [incoming.id])
    XCTAssertTrue(receipts.allSatisfy { $0.relayURLs.isEmpty })
    XCTAssertEqual(store.eventsNow(matching: StoreFilter()).map(\.id), [incoming.id])
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RMessagingRelayCheckpoint>()), 0)
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RMessagingHistoryCursor>()), 0)
  }

  private func relayInboxContainer() throws -> ModelContainer {
    let schema = Schema([
      RDirectMessage.self, RMessagingGiftWrapReceipt.self,
      RMessagingRelayCheckpoint.self, RMessagingHistoryCursor.self,
    ])
    return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
  }

  @MainActor
  func testReceivedGiftWrapsAreKeptInTheEventStoreAndOpenedFromThere() async throws {
    let senderKey = String(repeating: "1", count: 64), recipientKey = String(repeating: "2", count: 64)
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderKey))
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let message = try MessagingService().buildDirectMessage(
      currentUserPublicKey: sender, peerPublicKey: recipient, content: "Kept sealed"
    )
    let wrap = try XCTUnwrap(
      NIP17MessagingCryptoProvider().seal(message, senderPrivateKeyHex: senderKey)
        .first { $0.recipientPublicKey == recipient }?.event
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let sync = try isolatedInboxSync(store: store, ingester: ingester)
    let messages = try officialInboxContainer()

    let delivered: MessagingInboxSyncSummary = try await withCheckedThrowingContinuation { continuation in
      sync.ingestLiveGiftWrap(
        wrap, relayURL: URL(string: "wss://relay.example")!,
        recipientPrivateKeyHex: recipientKey, recipientPublicKey: recipient,
        modelContainer: messages
      ) { continuation.resume(with: $0) }
    }
    await ingester.flushNow()

    XCTAssertEqual(delivered.insertedMessageCount, 1)
    // Only the signed, encrypted wrap is stored; the text stays out of it.
    XCTAssertEqual(store.eventsNow(matching: StoreFilter()).map(\.id), [wrap.id])

    // A device whose messages are gone (or that may open more now) reads the
    // wrap from the store, once, without any relay.
    let emptyMessages = try officialInboxContainer()
    let opened = try MessagingInboxSync.openStoredGiftWraps(
      recipientPrivateKeyHex: recipientKey, recipientPublicKey: recipient,
      modelContainer: emptyMessages, cryptoProvider: NIP17MessagingCryptoProvider(), store: store
    )
    let openedAgain = try MessagingInboxSync.openStoredGiftWraps(
      recipientPrivateKeyHex: recipientKey, recipientPublicKey: recipient,
      modelContainer: emptyMessages, cryptoProvider: NIP17MessagingCryptoProvider(), store: store
    )
    XCTAssertEqual(opened, 1)
    XCTAssertEqual(openedAgain, 0)
    let rows = try ModelContext(emptyMessages).fetch(FetchDescriptor<RDirectMessage>())
    XCTAssertEqual(rows.map(\.content), ["Kept sealed"])
    let receipt = try XCTUnwrap(ModelContext(emptyMessages).fetch(FetchDescriptor<RMessagingGiftWrapReceipt>()).first)
    XCTAssertTrue(receipt.relayURLs.isEmpty)
  }

  private func officialEventJSON(_ event: Event) throws -> String {
    String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
  }

  func testDirectMessageDeduplicatorUsesRumorIdentityAndKeepsBestState() {
    let failed = directMessageItem(
      id: "local-z",
      rumorID: String(repeating: "C", count: 64),
      deliveryState: "failed",
      wrapEventIDs: ["wrap-a"],
      relayURLs: ["wss://relay.one"]
    )
    let sent = directMessageItem(
      id: "local-a",
      rumorID: String(repeating: "c", count: 64),
      deliveryState: "sent",
      wrapEventIDs: ["wrap-b"],
      relayURLs: ["WSS://RELAY.ONE", "wss://relay.two"]
    )

    let result = DirectMessageDeduplicator.orderedUnique([failed, sent])

    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result.first?.id, sent.id)
    XCTAssertEqual(result.first?.deliveryState, "sent")
    XCTAssertEqual(Set(result.first?.wrapEventIds ?? []), ["wrap-a", "wrap-b"])
    XCTAssertEqual(
      Set((result.first?.relayURLs ?? []).map { $0.lowercased() }),
      ["wss://relay.one", "wss://relay.two"]
    )
  }

  @MainActor
  func testOptimisticAttachmentKeepsStableRowIdentityWhenCompleted() throws {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let localID = "local-attachment"
    let rumorID = String(repeating: "d", count: 64)
    let localAttachment = MessagingLocalAttachment(
      fileURL: URL(fileURLWithPath: "/tmp/photo.jpg"),
      mimeType: "image/jpeg",
      fileName: "photo.jpg"
    )
    let message = RDirectMessage(
      id: localID,
      rumorId: localID,
      conversationID: RDirectMessage.conversationID(currentPublicKey, peerPublicKey),
      peerPubkey: peerPublicKey,
      senderPublicKey: currentPublicKey,
      recipientPublicKey: peerPublicKey,
      content: localAttachment.displayLabel,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      isFromCurrentUser: true,
      deliveryState: "sending",
      eventKind: MessagingFileAttachment.eventKind,
      localAttachment: localAttachment
    )
    context.insert(message)
    try context.save()

    let pending = try XCTUnwrap(
      DirectMessageRepository.fetchConversationPage(
        activePublicKey: currentPublicKey,
        peerPublicKey: peerPublicKey,
        cursor: nil,
        limit: 10,
        modelContainer: container
      ).items.first
    )
    XCTAssertEqual(pending.id, localID)
    XCTAssertEqual(pending.localAttachment, localAttachment)
    XCTAssertEqual(pending.deliveryState, "sending")

    let remoteAttachment = MessagingFileAttachment(
      url: "https://cdn.example/photo.bin",
      mimeType: "image/jpeg",
      decryptionKey: String(repeating: "01", count: 32),
      decryptionNonce: String(repeating: "02", count: 12),
      encryptedHash: String(repeating: "a", count: 64),
      originalHash: String(repeating: "b", count: 64),
      fileName: "photo.jpg"
    )
    message.rumorId = rumorID
    message.content = remoteAttachment.url
    message.attachment = remoteAttachment
    message.localAttachment = nil
    message.deliveryState = "sent"
    try context.save()

    let completed = try XCTUnwrap(
      DirectMessageRepository.fetchConversationPage(
        activePublicKey: currentPublicKey,
        peerPublicKey: peerPublicKey,
        cursor: nil,
        limit: 10,
        modelContainer: container
      ).items.first
    )
    XCTAssertEqual(completed.id, localID)
    XCTAssertEqual(completed.rumorId, rumorID)
    XCTAssertEqual(completed.attachment, remoteAttachment)
    XCTAssertNil(completed.localAttachment)
    XCTAssertEqual(completed.deliveryState, "sent")
  }

  func testInboxParserDeduplicatesWrapsThenCoalescesRumors() throws {
    let recipientPrivateKey = String(repeating: "01", count: 32)
    let recipientPublicKey = try XCTUnwrap(privkey_to_pubkey(privkey: recipientPrivateKey))
    let firstWrap = try giftWrap(
      privateKeyHex: String(repeating: "02", count: 32),
      recipientPublicKey: recipientPublicKey,
      content: "first"
    )
    let secondWrap = try giftWrap(
      privateKeyHex: String(repeating: "03", count: 32),
      recipientPublicKey: recipientPublicKey,
      content: "second"
    )
    let wrongRecipient = try giftWrap(
      privateKeyHex: String(repeating: "04", count: 32),
      recipientPublicKey: String(repeating: "d", count: 64),
      content: "ignored"
    )
    let parser = MessagingInboxEventParser(
      cryptoProvider: StubMessagingCryptoProvider(
        recipientPublicKey: recipientPublicKey,
        peerPublicKey: peerPublicKey
      )
    )

    let result = parser.parse(
      [firstWrap, firstWrap, secondWrap, wrongRecipient],
      recipientPrivateKeyHex: recipientPrivateKey,
      recipientPublicKey: recipientPublicKey
    )

    XCTAssertEqual(result.count, 1)
    XCTAssertEqual(result.first?.message.id, StubMessagingCryptoProvider.rumorID)
    XCTAssertEqual(Set(result.first?.wrapEventIds ?? []), [firstWrap.id, secondWrap.id])
  }

  func testChatUsesTheFeedContentParserForPlainTextAndWebLinks() {
    let presentation = EventRenderCache.shared.rendered(
      id: UUID().uuidString,
      content: "hello **world** https://example.com/song"
    )

    XCTAssertEqual(presentation.linkPreview?.sourceURL.absoluteString, "https://example.com/song")
    XCTAssertEqual(
      String(presentation.contentWithoutImageLinks?.characters ?? AttributedString().characters),
      "hello **world** example.com/song"
    )
    XCTAssertEqual(
      String(presentation.contentFormatted?.characters ?? AttributedString().characters),
      "hello **world** https://example.com/song"
    )
  }

  func testChatVisibleDateUsesTheTopmostVisibleMessage() throws {
    let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
    let newerDate = olderDate.addingTimeInterval(60)
    let messages = [
      chatMessage(id: "older", createdAt: olderDate),
      chatMessage(id: "newer", createdAt: newerDate),
    ]

    XCTAssertEqual(
      ChatVisibleDateResolver.topmostDate(
        in: messages,
        visibleMessageIDs: ["older", "newer"]
      ),
      olderDate
    )
    XCTAssertEqual(
      ChatVisibleDateResolver.topmostDate(
        in: messages,
        visibleMessageIDs: ["newer"]
      ),
      newerDate
    )
    XCTAssertNil(
      ChatVisibleDateResolver.topmostDate(
        in: messages,
        visibleMessageIDs: []
      )
    )
  }

  func testConversationRefreshMergesRecentChangesWithoutDroppingLoadedHistory() {
    let loadedOlder = directMessageItem(
      id: "older",
      rumorID: "rumor-older",
      deliveryState: "sent",
      wrapEventIDs: [],
      createdAt: Date(timeIntervalSince1970: 1_600_000_000)
    )
    let pending = directMessageItem(
      id: "pending",
      rumorID: "rumor-current",
      deliveryState: "sending",
      wrapEventIDs: []
    )
    let delivered = directMessageItem(
      id: "delivered",
      rumorID: "rumor-current",
      deliveryState: "sent",
      wrapEventIDs: ["wrap"]
    )
    let incoming = directMessageItem(
      id: "incoming",
      rumorID: "rumor-new",
      deliveryState: "sent",
      wrapEventIDs: []
    )

    let refreshed = DirectMessageWindowMerger.refreshing(
      visible: [loadedOlder, pending],
      latest: [delivered, incoming]
    )

    XCTAssertEqual(refreshed.count, 3)
    XCTAssertTrue(refreshed.contains { $0.id == loadedOlder.id })
    XCTAssertEqual(
      refreshed.first { $0.dedupeKey == delivered.dedupeKey }?.deliveryState,
      "sent"
    )
    XCTAssertTrue(refreshed.contains { $0.id == incoming.id })
  }

  func testConversationRefreshReplacesARowWhoseRumorIDChanged() {
    let localAttachment = directMessageItem(
      id: "local-voice",
      rumorID: "local-voice",
      deliveryState: "sending",
      wrapEventIDs: []
    )
    let uploadedAttachment = directMessageItem(
      id: "local-voice",
      rumorID: String(repeating: "f", count: 64),
      deliveryState: "sending",
      wrapEventIDs: []
    )

    let refreshed = DirectMessageWindowMerger.refreshing(
      visible: [localAttachment],
      latest: [uploadedAttachment]
    )

    XCTAssertEqual(refreshed.map(\.id), ["local-voice"])
    XCTAssertEqual(refreshed.first?.rumorId, uploadedAttachment.rumorId)
  }

  func testConversationRefreshDropsRowsDeletedInsideTheLatestWindow() {
    let kept = directMessageItem(
      id: "kept",
      rumorID: "rumor-kept",
      deliveryState: "sent",
      wrapEventIDs: [],
      createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let deleted = directMessageItem(
      id: "deleted",
      rumorID: "rumor-deleted",
      deliveryState: "failed",
      wrapEventIDs: [],
      createdAt: Date(timeIntervalSince1970: 1_700_000_010)
    )

    XCTAssertEqual(
      DirectMessageWindowMerger.refreshing(visible: [kept, deleted], latest: [kept]).map(\.id),
      ["kept"]
    )
    XCTAssertTrue(
      DirectMessageWindowMerger.refreshing(visible: [kept], latest: []).isEmpty
    )
  }

  func testConversationRefreshNeverGrowsTheWindowAboveItsOldestRow() {
    func item(_ id: String, at timestamp: TimeInterval) -> DirectMessageItem {
      directMessageItem(
        id: id,
        rumorID: "rumor-\(id)",
        deliveryState: "sent",
        wrapEventIDs: [],
        createdAt: Date(timeIntervalSince1970: timestamp)
      )
    }
    let backfilled = item("backfilled", at: 1_600_000_000)
    let visible = item("visible", at: 1_700_000_000)
    let incoming = item("incoming", at: 1_700_000_100)

    XCTAssertEqual(
      DirectMessageWindowMerger.refreshing(
        visible: [visible],
        latest: [backfilled, visible, incoming]
      ).map(\.id),
      ["visible", "incoming"]
    )
  }

  func testConversationRefreshReplacesADisconnectedWindowToKeepPaginationContinuous() {
    let visible = [
      directMessageItem(
        id: "visible",
        rumorID: "rumor-visible",
        deliveryState: "sent",
        wrapEventIDs: []
      )
    ]
    let latest = [
      directMessageItem(
        id: "latest",
        rumorID: "rumor-latest",
        deliveryState: "sent",
        wrapEventIDs: []
      )
    ]

    XCTAssertTrue(
      DirectMessageWindowMerger.shouldReplaceVisibleWindow(
        visible: visible,
        latest: latest
      )
    )
    XCTAssertFalse(
      DirectMessageWindowMerger.shouldReplaceVisibleWindow(
        visible: visible,
        latest: visible
      )
    )
  }

  func testConversationPaginationDoesNotSkipMessagesWithTheSameTimestamp() async throws {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)

    for id in ["a", "b", "c", "d", "e"] {
      context.insert(
        RDirectMessage(
          id: id,
          conversationID: RDirectMessage.conversationID(currentPublicKey, peerPublicKey),
          peerPubkey: peerPublicKey,
          senderPublicKey: currentPublicKey,
          recipientPublicKey: peerPublicKey,
          content: id,
          createdAt: createdAt
        )
      )
    }
    try context.save()

    let firstPage = DirectMessageRepository.fetchConversationPage(
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      cursor: nil,
      limit: 2,
      modelContainer: container
    )
    let secondPage = DirectMessageRepository.fetchConversationPage(
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      cursor: try XCTUnwrap(firstPage.cursor),
      limit: 2,
      modelContainer: container
    )
    let thirdPage = DirectMessageRepository.fetchConversationPage(
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      cursor: try XCTUnwrap(secondPage.cursor),
      limit: 2,
      modelContainer: container
    )

    XCTAssertEqual(
      Set((firstPage.items + secondPage.items + thirdPage.items).map(\.id)),
      ["a", "b", "c", "d", "e"]
    )

    let asyncPage = await DirectMessageRepository.fetchConversationPageAsync(
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      cursor: nil,
      limit: 2,
      modelContainer: container
    )
    let asyncSummaries = await DirectMessageRepository.fetchConversationSummariesAsync(
      activePublicKey: currentPublicKey,
      limit: 20,
      modelContainer: container
    )

    XCTAssertEqual(asyncPage.items.count, 2)
    XCTAssertEqual(asyncSummaries.map(\.peerPublicKey), [peerPublicKey])
  }

  @MainActor
  func testConversationControllerPublishesInitialPageAsOneReadyState() async throws {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    context.insert(
      RDirectMessage(
        id: "latest",
        conversationID: RDirectMessage.conversationID(currentPublicKey, peerPublicKey),
        peerPubkey: peerPublicKey,
        senderPublicKey: peerPublicKey,
        recipientPublicKey: currentPublicKey,
        content: "latest",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
      )
    )
    try context.save()

    let controller = DirectConversationController()
    controller.configure(
      modelContainer: container,
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey
    )

    for _ in 0..<100 where !controller.hasLoadedInitialPage {
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    XCTAssertTrue(controller.hasLoadedInitialPage)
    XCTAssertFalse(controller.isLoadingInitial)
    XCTAssertEqual(controller.visibleItems.map(\.id), ["latest"])
  }

  func testHistoryCursorOnlyEndsOnAnEmptyPageClosedByEOSE() {
    XCTAssertEqual(
      MessagingHistoryCursorPolicy.outcome(pageTimestamps: [300, 120, 200], completedByEOSE: true),
      .advanced(until: 119)
    )
    XCTAssertEqual(
      MessagingHistoryCursorPolicy.outcome(pageTimestamps: [], completedByEOSE: true),
      .reachedHistoryStart
    )
    XCTAssertEqual(
      MessagingHistoryCursorPolicy.outcome(pageTimestamps: [], completedByEOSE: false),
      .unchanged
    )
    XCTAssertEqual(
      MessagingHistoryCursorPolicy.outcome(pageTimestamps: [120, 200], completedByEOSE: false),
      .unchanged
    )
  }

  @MainActor
  func testOlderHistoryBackfillsFromRelaysWhenTheLocalStoreRunsDry() async throws {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let conversationID = RDirectMessage.conversationID(currentPublicKey, peerPublicKey)
    func insertMessage(_ id: String, at timestamp: TimeInterval) {
      context.insert(
        RDirectMessage(
          id: id,
          conversationID: conversationID,
          peerPubkey: peerPublicKey,
          senderPublicKey: peerPublicKey,
          recipientPublicKey: currentPublicKey,
          content: id,
          createdAt: Date(timeIntervalSince1970: timestamp)
        )
      )
    }
    insertMessage("recent", at: 1_700_000_000)
    try context.save()

    var outcomes: [MessagingHistoryBackfillOutcome] = [
      .loaded(insertedMessageCount: 0),
      .failed,
    ]
    var backfillCount = 0
    let controller = DirectConversationController()
    controller.configure(
      modelContainer: container,
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      historyBackfill: {
        backfillCount += 1
        return outcomes.isEmpty ? .reachedHistoryStart : outcomes.removeFirst()
      }
    )
    for _ in 0..<100 where !controller.hasLoadedInitialPage {
      try await Task.sleep(nanoseconds: 10_000_000)
    }

    controller.loadOlder()
    XCTAssertEqual(controller.olderHistoryState, .loading)
    for _ in 0..<100 where controller.olderHistoryState == .loading {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(controller.olderHistoryState, .failed)
    XCTAssertEqual(backfillCount, 2)

    insertMessage("backfilled", at: 1_600_000_000)
    try context.save()
    controller.loadOlder()
    for _ in 0..<100 where controller.olderHistoryState == .loading {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(controller.olderHistoryState, .available)
    XCTAssertEqual(controller.visibleItems.map(\.id), ["backfilled", "recent"])

    controller.loadOlder()
    for _ in 0..<100 where controller.olderHistoryState == .loading {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(controller.olderHistoryState, .reachedStart)
    XCTAssertEqual(backfillCount, 3)

    controller.loadOlder()
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(controller.olderHistoryState, .reachedStart)
    XCTAssertEqual(backfillCount, 3)
  }

  func testVoiceMessageGestureCancelsOnlyAfterCrossingLeftThreshold() {
    XCTAssertFalse(
      VoiceMessageRecordingPolicy.shouldCancel(horizontalTranslation: 20)
    )
    XCTAssertFalse(
      VoiceMessageRecordingPolicy.shouldCancel(horizontalTranslation: -71)
    )
    XCTAssertTrue(
      VoiceMessageRecordingPolicy.shouldCancel(horizontalTranslation: -72)
    )
  }

  func testVoiceMessageSeekingRequiresAClearlyHorizontalDrag() {
    XCTAssertEqual(
      VoiceMessageSeekGesturePolicy.direction(
        for: CGSize(width: 30, height: 8)
      ),
      .horizontal
    )
    XCTAssertEqual(
      VoiceMessageSeekGesturePolicy.direction(
        for: CGSize(width: 8, height: 30)
      ),
      .vertical
    )
    XCTAssertEqual(
      VoiceMessageSeekGesturePolicy.direction(
        for: CGSize(width: 12, height: 11)
      ),
      .vertical
    )
  }

  func testPageSwipeNeedsAMoreClearlySidewaysMovementThanSeeking() {
    let slightlySideways = CGSize(width: 14, height: 10)
    XCTAssertEqual(HorizontalPanPolicy.seek.direction(for: slightlySideways), .horizontal)
    XCTAssertEqual(HorizontalPanPolicy.pageSwipe.direction(for: slightlySideways), .vertical)
    XCTAssertEqual(HorizontalPanPolicy.pageSwipe.direction(for: CGSize(width: -40, height: 10)), .horizontal)
    XCTAssertTrue(HorizontalPanPolicy.pageSwipe.cancelsTouchesInView)
    XCTAssertFalse(HorizontalPanPolicy.seek.cancelsTouchesInView)
  }

  func testVoiceMessageDurationUsesMinuteClockFormatting() {
    XCTAssertEqual(VoiceMessageRecordingPolicy.durationString(0), "0:00")
    XCTAssertEqual(VoiceMessageRecordingPolicy.durationString(9.9), "0:09")
    XCTAssertEqual(VoiceMessageRecordingPolicy.durationString(65), "1:05")
  }

  func testVoiceMessagePlaybackFormatsDurationAndSamplesRealAudio() async throws {
    XCTAssertEqual(VoiceMessagePlaybackTime.string(.nan), "0:00")
    XCTAssertEqual(VoiceMessagePlaybackTime.string(125), "2:05")

    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("wav")
    defer { try? FileManager.default.removeItem(at: url) }

    let format = try XCTUnwrap(
      AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
    )
    let frameCount: AVAudioFrameCount = 44_100
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
    )
    buffer.frameLength = frameCount
    let samples = try XCTUnwrap(buffer.floatChannelData?[0])

    for frame in 0..<Int(frameCount) {
      let amplitude: Float = frame < Int(frameCount / 2) ? 0.08 : 0.75
      samples[frame] = amplitude * sin(Float(frame) * 0.08)
    }

    try autoreleasepool {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }

    let waveform = await VoiceMessageWaveform.load(from: url)

    XCTAssertEqual(waveform.samples.count, VoiceMessageWaveform.placeholderSamples.count)
    XCTAssertEqual(waveform.duration, 1, accuracy: 0.01)
    XCTAssertGreaterThan(
      waveform.samples.suffix(waveform.samples.count / 2).reduce(0, +),
      waveform.samples.prefix(waveform.samples.count / 2).reduce(0, +)
    )
  }

  func testMediaDerivativeStoreReusesStoredWaveformWithoutReadingTheAudio() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("wav")
    defer {
      try? FileManager.default.removeItem(at: directory)
      try? FileManager.default.removeItem(at: url)
    }

    let format = try XCTUnwrap(
      AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)
    )
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 22_050))
    buffer.frameLength = 22_050
    let samples = try XCTUnwrap(buffer.floatChannelData?[0])
    for frame in 0..<Int(buffer.frameLength) {
      samples[frame] = 0.5 * sin(Float(frame) * 0.08)
    }
    try autoreleasepool {
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }

    let derived = await ChatMediaDerivativeStore(directory: directory).waveform(for: url)
    XCTAssertEqual(derived.duration, 0.5, accuracy: 0.01)

    try FileManager.default.removeItem(at: url)
    let relaunchedStore = ChatMediaDerivativeStore(directory: directory)
    XCTAssertNil(relaunchedStore.cachedWaveform(for: url))

    let stored = await relaunchedStore.waveform(for: url)
    XCTAssertEqual(stored.duration, derived.duration)
    XCTAssertEqual(stored.samples, derived.samples)
    XCTAssertEqual(relaunchedStore.cachedWaveform(for: url)?.samples, derived.samples)
  }

  @MainActor
  func testVoicePlaybackCoordinatorPausesThePreviousAudio() {
    let coordinator = VoiceMessagePlaybackCoordinator()
    let first = StubVoiceMessagePlayback()
    let second = StubVoiceMessagePlayback()

    coordinator.activate(first)
    coordinator.activate(first)
    XCTAssertEqual(first.pauseCount, 0)

    coordinator.activate(second)
    XCTAssertEqual(first.pauseCount, 1)
    XCTAssertEqual(second.pauseCount, 0)

    coordinator.deactivate(second)
    coordinator.activate(first)
    XCTAssertEqual(second.pauseCount, 0)

    let pauseCountBeforeManualPause = first.pauseCount
    coordinator.pauseActivePlayback()
    coordinator.pauseActivePlayback()
    XCTAssertEqual(first.pauseCount, pauseCountBeforeManualPause + 1)
  }

  func testFinishedVoicePlaybackAlwaysRestartsFromTheBeginning() {
    XCTAssertTrue(
      VoiceMessagePlaybackPolicy.shouldRestart(
        currentTime: 0,
        duration: 0,
        didReachEnd: true
      )
    )
    XCTAssertTrue(
      VoiceMessagePlaybackPolicy.shouldRestart(
        currentTime: 9.98,
        duration: 10,
        didReachEnd: false
      )
    )
    XCTAssertFalse(
      VoiceMessagePlaybackPolicy.shouldRestart(
        currentTime: 4,
        duration: 10,
        didReachEnd: false
      )
    )
  }

  func testInboxSyncPolicyOverlapsGiftWrapTimestampJitter() {
    let now = Date(timeIntervalSince1970: 2_000_000)
    let lastSuccessfulSync = now.addingTimeInterval(-300)

    XCTAssertEqual(
      MessagingInboxSyncPolicy.since(lastSuccessfulSyncAt: nil, now: now),
      now.addingTimeInterval(-MessagingInboxSyncPolicy.initialHistoryInterval)
    )
    XCTAssertEqual(
      MessagingInboxSyncPolicy.since(lastSuccessfulSyncAt: lastSuccessfulSync, now: now),
      lastSuccessfulSync.addingTimeInterval(-MessagingInboxSyncPolicy.giftWrapTimestampOverlap)
    )
  }

  @MainActor
  func testPreviouslyRejectedSelfChatIsRecoveredOnce() async throws {
    let recipientKey = String(repeating: "2", count: 64)
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let message = try MessagingService().buildDirectMessage(
      currentUserPublicKey: recipient, peerPublicKey: recipient, content: "Recovered"
    )
    let event = try XCTUnwrap(NIP17MessagingCryptoProvider().seal(message, senderPrivateKeyHex: recipientKey).first?.event)
    let container = try officialInboxContainer()
    let context = ModelContext(container)
    context.insert(RMessagingGiftWrapReceipt(
      giftWrapEventID: event.id, recipientPublicKey: recipient, createdAt: Date(),
      rumorID: nil, relayURLs: ["wss://first.example"]
    ))
    try context.save()

    let inboxSync = try isolatedInboxSync()
    func ingest() async throws -> MessagingInboxSyncSummary {
      try await withCheckedThrowingContinuation { continuation in
        inboxSync.ingestLiveGiftWrap(
          event, relayURL: URL(string: "wss://second.example")!,
          recipientPrivateKeyHex: recipientKey, recipientPublicKey: recipient, modelContainer: container
        ) { continuation.resume(with: $0) }
      }
    }
    let recovered = try await ingest()
    let duplicate = try await ingest()
    XCTAssertEqual(recovered.insertedMessageCount, 1)
    XCTAssertEqual(duplicate.decryptedGiftWrapCount, 0)
    let page = DirectMessageRepository.fetchConversationPage(
      activePublicKey: recipient, peerPublicKey: recipient, cursor: nil, limit: 10, modelContainer: container
    )
    XCTAssertEqual(page.items.map(\.content), ["Recovered"])
  }

  @MainActor
  func testRejectedGiftWrapIsNotOpenedAgainUntilTheParserVersionChanges() async throws {
    let recipientKey = String(repeating: "2", count: 64)
    let recipient = try XCTUnwrap(privkey_to_pubkey(privkey: recipientKey))
    let event = try giftWrap(
      privateKeyHex: String(repeating: "3", count: 64),
      recipientPublicKey: recipient,
      content: "invalid encrypted content"
    )
    let cryptoProvider = RejectingMessagingCryptoProvider()
    let sync = try isolatedInboxSync(cryptoProvider: cryptoProvider)
    let container = try officialInboxContainer()

    func ingest() async throws {
      _ = try await withCheckedThrowingContinuation { continuation in
        sync.ingestLiveGiftWrap(
          event,
          relayURL: URL(string: "wss://relay.example")!,
          recipientPrivateKeyHex: recipientKey,
          recipientPublicKey: recipient,
          modelContainer: container
        ) { continuation.resume(with: $0) }
      }
    }

    try await ingest()
    try await ingest()

    XCTAssertEqual(cryptoProvider.openCount, 1)
    let receipt = try XCTUnwrap(
      ModelContext(container).fetch(FetchDescriptor<RMessagingGiftWrapReceipt>()).first
    )
    XCTAssertNotNil(receipt.lastOpenAttemptVersion)
    XCTAssertNil(receipt.rumorID)
  }

  func testInboxSyncPaginationMovesBackwardWithoutCrossingSince() {
    XCTAssertEqual(
      MessagingInboxSyncPolicy.nextUntil(
        pageTimestamps: [500, 450, 475],
        sinceTimestamp: 100,
        currentUntil: nil
      ),
      449
    )
    XCTAssertNil(
      MessagingInboxSyncPolicy.nextUntil(
        pageTimestamps: [100, 120],
        sinceTimestamp: 100,
        currentUntil: nil
      )
    )
    XCTAssertNil(
      MessagingInboxSyncPolicy.nextUntil(
        pageTimestamps: [500],
        sinceTimestamp: 100,
        currentUntil: 400
      )
    )
  }

  @MainActor
  func testInboxStateIsScopedByRecipientKeypairAndRelay() throws {
    let schema = Schema([
      RMessagingRelayCheckpoint.self,
      RMessagingGiftWrapReceipt.self,
    ])
    let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let relayURL = "wss://relay.example"
    let wrapEventID = String(repeating: "c", count: 64)
    let syncDate = Date(timeIntervalSince1970: 1_000)

    context.insert(
      RMessagingRelayCheckpoint(
        recipientPublicKey: currentPublicKey,
        relayURL: relayURL,
        lastSuccessfulSyncAt: syncDate
      )
    )
    context.insert(
      RMessagingRelayCheckpoint(
        recipientPublicKey: peerPublicKey,
        relayURL: relayURL,
        lastSuccessfulSyncAt: syncDate.addingTimeInterval(1)
      )
    )
    context.insert(
      RMessagingGiftWrapReceipt(
        giftWrapEventID: wrapEventID,
        recipientPublicKey: currentPublicKey,
        createdAt: syncDate,
        rumorID: nil,
        relayURLs: [relayURL]
      )
    )
    context.insert(
      RMessagingGiftWrapReceipt(
        giftWrapEventID: wrapEventID,
        recipientPublicKey: peerPublicKey,
        createdAt: syncDate,
        rumorID: nil,
        relayURLs: [relayURL]
      )
    )
    try context.save()

    let checkpoints = try context.fetch(FetchDescriptor<RMessagingRelayCheckpoint>())
    let receipts = try context.fetch(FetchDescriptor<RMessagingGiftWrapReceipt>())

    XCTAssertEqual(checkpoints.count, 2)
    XCTAssertEqual(Set(checkpoints.map(\.recipientPublicKey)), [currentPublicKey, peerPublicKey])
    XCTAssertEqual(receipts.count, 2)
    XCTAssertEqual(Set(receipts.map(\.recipientPublicKey)), [currentPublicKey, peerPublicKey])
    XCTAssertEqual(Set(receipts.map(\.giftWrapEventID)), [wrapEventID])
    XCTAssertEqual(Set(receipts.map(\.id)).count, 2)
  }

  func testTransientDMRelayLookupFailureIsNotReportedAsMissingAdvertisement() {
    XCTAssertEqual(
      MessagingError.recipientInboxLookupFailed.userMessage,
      "Could not check this user's DM relays. Check your connection and try again."
    )
    XCTAssertNotEqual(
      MessagingError.recipientInboxLookupFailed.userMessage,
      MessagingError.recipientInboxUnavailable.userMessage
    )
  }

  func testMissingRemoteFileStoreRemembersAndForgetsAHash() {
    let defaults = UserDefaults(suiteName: "NIP17MissingRemoteFileStoreTests")!
    defaults.removePersistentDomain(forName: "NIP17MissingRemoteFileStoreTests")
    let hash = "AbC"

    XCTAssertFalse(NIP17MissingRemoteFileStore.contains(hash, defaults: defaults))
    NIP17MissingRemoteFileStore.remember(hash, defaults: defaults)
    XCTAssertTrue(NIP17MissingRemoteFileStore.contains(hash.uppercased(), defaults: defaults))
    NIP17MissingRemoteFileStore.forget("  abc  ", defaults: defaults)
    XCTAssertFalse(NIP17MissingRemoteFileStore.contains(hash, defaults: defaults))
  }

  func testAttachmentDownloadTimeoutInvitesRetry() {
    XCTAssertEqual(
      MessagingFileError.downloadTimedOut.errorDescription,
      "The attachment download timed out."
    )
    XCTAssertTrue(MessagingFileError.downloadTimedOut.isRetryable)
    XCTAssertTrue(MessagingFileError.downloadFailed.isRetryable)
    XCTAssertFalse(MessagingFileError.remoteFileUnavailable.isRetryable)
    XCTAssertFalse(MessagingFileError.invalidDescriptor.isRetryable)
  }

  func testNIP17FileMessageRoundTripsAndDecryptsOriginalBytes() async throws {
    let senderPrivateKey = String(repeating: "01", count: 32)
    let recipientPrivateKey = String(repeating: "02", count: 32)
    let senderPublicKey = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKey))
    let recipientPublicKey = try XCTUnwrap(privkey_to_pubkey(privkey: recipientPrivateKey))
    let plaintext = Data("private attachment bytes".utf8)
    let sourceURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("txt")
    try plaintext.write(to: sourceURL)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let encrypted = try await NIP17FileCrypto.encrypt(
      FileCloudUploadFile(
        fileURL: sourceURL,
        fileName: "note.txt",
        mimeType: "text/plain",
        byteCount: Int64(plaintext.count)
      )
    )
    defer { try? FileManager.default.removeItem(at: encrypted.disposableURL) }
    let attachment = encrypted.attachment(
      uploadURL: try XCTUnwrap(URL(string: "https://blossom.example.com/\(encrypted.encryptedHash).bin"))
    )
    let message = try MessagingService().buildFileMessage(
      currentUserPublicKey: senderPublicKey,
      peerPublicKey: recipientPublicKey,
      attachment: attachment,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
    let provider = NIP17MessagingCryptoProvider()
    let envelope = try XCTUnwrap(
      provider.seal(message, senderPrivateKeyHex: senderPrivateKey)
        .first(where: { $0.recipientPublicKey == recipientPublicKey })
    )

    let opened = try provider.open(
      envelope,
      recipientPrivateKeyHex: recipientPrivateKey
    )
    let openedAttachment = try XCTUnwrap(opened.attachment)
    let encryptedData = try Data(contentsOf: encrypted.disposableURL)
    let decrypted = try NIP17FileCrypto.decrypt(encryptedData, attachment: openedAttachment)
    let cachedURL = try await NIP17FileCrypto.cacheDecryptedSource(
      sourceURL,
      for: openedAttachment
    )
    defer { try? FileManager.default.removeItem(at: cachedURL) }

    XCTAssertEqual(opened.eventKind, MessagingFileAttachment.eventKind)
    XCTAssertEqual(opened.senderPublicKey, senderPublicKey)
    XCTAssertEqual(openedAttachment, attachment)
    XCTAssertEqual(decrypted, plaintext)
    XCTAssertEqual(NIP17FileCrypto.cachedDecryptedURL(for: openedAttachment), cachedURL)
    XCTAssertEqual(try Data(contentsOf: cachedURL), plaintext)
  }

  func testNIP17FileCryptoRejectsModifiedCiphertext() async throws {
    let plaintext = Data("untouched".utf8)
    let sourceURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("txt")
    try plaintext.write(to: sourceURL)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let encrypted = try await NIP17FileCrypto.encrypt(
      FileCloudUploadFile(
        fileURL: sourceURL,
        fileName: "note.txt",
        mimeType: "text/plain",
        byteCount: Int64(plaintext.count)
      )
    )
    defer { try? FileManager.default.removeItem(at: encrypted.disposableURL) }
    let attachment = encrypted.attachment(
      uploadURL: try XCTUnwrap(URL(string: "https://blossom.example.com/blob.bin"))
    )
    var encryptedData = try Data(contentsOf: encrypted.disposableURL)
    encryptedData[0] ^= 0xff

    XCTAssertThrowsError(
      try NIP17FileCrypto.decrypt(encryptedData, attachment: attachment)
    ) { error in
      guard case MessagingFileError.decryptionFailed = error else {
        return XCTFail("Expected authenticated decryption to fail, got \(error)")
      }
    }
  }

  @MainActor
  func testProfileSnapshotRepositoryFetchesOnlyRequestedProfiles() throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let requested = RUserProfile(
      publicKey: currentPublicKey,
      name: "Current",
      picture: "https://example.com/current.png"
    )
    let unrelated = RUserProfile(publicKey: peerPublicKey, name: "Unrelated")
    context.insert(requested)
    context.insert(unrelated)
    try context.save()

    let snapshots = UserProfileSnapshotRepository.fetch(
      publicKeys: [currentPublicKey],
      modelContainer: container
    )

    XCTAssertEqual(snapshots.count, 1)
    XCTAssertEqual(snapshots[currentPublicKey]?.name, "Current")
    XCTAssertEqual(
      snapshots[currentPublicKey]?.avatarURL?.absoluteString,
      "https://example.com/current.png"
    )
    XCTAssertNil(snapshots[peerPublicKey])
  }

  @MainActor
  func testRestrictedSenderCannotQueueTextOrAttachments() throws {
    let harness = try OutboxHarness()
    harness.contentSafety.applyModerationPolicy(ModerationPolicy(
      schemaVersion: 1, revision: 1, blockedPublicKeys: [harness.sender.publicKey], hiddenEventIDs: []
    ))
    XCTAssertThrowsError(try harness.outbox.sendText("Not sent", to: peerPublicKey, from: harness.sender))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
    try Data("Attachment".utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let attachment = try ComposerAttachment(sourceURL: url)
    XCTAssertThrowsError(try harness.outbox.sendAttachments([attachment], to: peerPublicKey, from: harness.sender))
    XCTAssertTrue(try harness.rows().isEmpty)
    XCTAssertEqual(harness.transport.pendingCount, 0)
  }

  @MainActor
  func testNewRestrictionStopsQueuedSendBeforeDelivery() async throws {
    let harness = try OutboxHarness()
    try harness.outbox.sendText("Queued", to: peerPublicKey, from: harness.sender)
    harness.contentSafety.applyModerationPolicy(ModerationPolicy(
      schemaVersion: 1, revision: 1, blockedPublicKeys: [harness.sender.publicKey], hiddenEventIDs: []
    ))
    try await harness.waitUntil { harness.outbox.deliveringMessageIDs.isEmpty }
    let message = try XCTUnwrap(harness.rows().first)
    XCTAssertEqual(message.deliveryState, "failed")
    XCTAssertEqual(harness.transport.pendingCount, 0)
    harness.outbox.retry(messageID: message.id, from: harness.sender)
    XCTAssertTrue(harness.outbox.deliveringMessageIDs.isEmpty)
    XCTAssertEqual(harness.transport.pendingCount, 0)
  }

  @MainActor
  func testRestrictionWhileResolvingRelaysPreventsPublication() async throws {
    let resolver = HoldingRelayResolver()
    let harness = try OutboxHarness(relayResolver: resolver)
    try harness.outbox.sendText("Waiting for relays", to: peerPublicKey, from: harness.sender)
    try await harness.waitUntil { resolver.hasPending }
    harness.contentSafety.applyModerationPolicy(ModerationPolicy(
      schemaVersion: 1, revision: 1, blockedPublicKeys: [harness.sender.publicKey], hiddenEventIDs: []
    ))
    resolver.complete()
    try await harness.waitUntil { harness.outbox.deliveringMessageIDs.isEmpty }
    XCTAssertEqual(harness.transport.pendingCount, 0)
    XCTAssertEqual(try harness.rows().first?.deliveryState, "failed")
  }

  @MainActor
  func testOutboxPersistsEveryMessageImmediatelyAndDeliversThemIndependently() async throws {
    let harness = try OutboxHarness()

    try harness.outbox.sendText("first", to: peerPublicKey, from: harness.sender)
    try harness.outbox.sendText("second", to: peerPublicKey, from: harness.sender)

    let pendingRows = try harness.rows()
    XCTAssertEqual(pendingRows.map(\.deliveryState), ["sending", "sending"])
    XCTAssertEqual(harness.outbox.deliveringMessageIDs.count, 2)

    try await harness.waitUntil { harness.transport.pendingCount == 2 }

    harness.transport.completeLast(.success(MessagingTransportReceipt(acceptedRelayURLs: harness.sender.relayURLs)))
    try await harness.waitUntil { try harness.rows().filter { $0.deliveryState == "sent" }.count == 1 }

    let partiallyDelivered = try harness.rows()
    XCTAssertEqual(Set(partiallyDelivered.map(\.deliveryState)), ["sending", "sent"])
    XCTAssertEqual(
      partiallyDelivered.first { $0.deliveryState == "sent" }?.relayURLs,
      ["wss://relay.example"]
    )
    XCTAssertEqual(harness.outbox.deliveringMessageIDs.count, 1)

    harness.transport.completeLast(.success(MessagingTransportReceipt(acceptedRelayURLs: [])))
    try await harness.waitUntil { harness.outbox.deliveringMessageIDs.isEmpty }

    XCTAssertEqual(try harness.rows().map(\.deliveryState), ["sent", "sent"])
  }

  @MainActor
  func testOutboxRecordsDeliveryFailureOnTheMessageAndAllowsRetry() async throws {
    let harness = try OutboxHarness()

    try harness.outbox.sendText("offline", to: peerPublicKey, from: harness.sender)
    try await harness.waitUntil { harness.transport.pendingCount == 1 }
    harness.transport.completeLast(.failure(MessagingError.transportUnavailable))
    try await harness.waitUntil { harness.outbox.deliveringMessageIDs.isEmpty }

    let failed = try XCTUnwrap(harness.rows().first)
    XCTAssertEqual(failed.deliveryState, "failed")
    XCTAssertEqual(failed.errorMessage, MessagingError.transportUnavailable.userMessage)

    harness.outbox.retry(messageID: failed.id, from: harness.sender)
    XCTAssertEqual(try harness.rows().first?.deliveryState, "sending")
    XCTAssertTrue(harness.outbox.isDelivering(messageID: failed.id))

    try await harness.waitUntil { harness.transport.pendingCount == 1 }
    harness.transport.completeLast(.success(MessagingTransportReceipt(acceptedRelayURLs: [])))
    try await harness.waitUntil { harness.outbox.deliveringMessageIDs.isEmpty }

    XCTAssertEqual(try harness.rows().first?.deliveryState, "sent")
    XCTAssertNil(try harness.rows().first?.errorMessage)
  }

  @MainActor
  func testOutboxMarksSendsInterruptedByAPreviousLaunchAsFailed() throws {
    let harness = try OutboxHarness()
    let context = ModelContext(harness.container)
    context.insert(
      RDirectMessage(
        id: "stale",
        conversationID: RDirectMessage.conversationID(harness.sender.publicKey, peerPublicKey),
        peerPubkey: peerPublicKey,
        senderPublicKey: harness.sender.publicKey,
        recipientPublicKey: peerPublicKey,
        content: "left behind",
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        isFromCurrentUser: true,
        deliveryState: "sending"
      )
    )
    try context.save()

    harness.outbox.recoverInterruptedSends()

    let recovered = try XCTUnwrap(harness.rows().first)
    XCTAssertEqual(recovered.deliveryState, "failed")
    XCTAssertEqual(recovered.errorMessage, "Sending was interrupted.")
  }

  func testChatBubbleRowsResolveGroupingFromNeighbors() {
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    let messages = [
      ChatMessage(id: "a1", authorPublicKey: currentPublicKey, content: "1", createdAt: base),
      ChatMessage(id: "a2", authorPublicKey: currentPublicKey, content: "2", createdAt: base),
      ChatMessage(id: "b1", authorPublicKey: peerPublicKey, content: "3", createdAt: base),
      ChatMessage(id: "a3", authorPublicKey: currentPublicKey, content: "4", createdAt: base),
    ]

    let rows = ChatBubbleRow.rows(for: messages, currentUserPublicKey: currentPublicKey)

    XCTAssertEqual(rows.map(\.id), ["a1", "a2", "b1", "a3"])
    XCTAssertEqual(rows.map(\.isFromCurrentUser), [true, true, false, true])
    XCTAssertEqual(rows.map(\.isFirstInGroup), [true, false, true, true])
    XCTAssertEqual(rows.map(\.isLastInGroup), [false, true, true, true])
    XCTAssertEqual(rows.map(\.endsGroupBeforeNext), [false, true, true, false])
  }

  private func directMessageItem(
    id: String,
    rumorID: String,
    deliveryState: String,
    wrapEventIDs: [String],
    relayURLs: [String] = [],
    createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
  ) -> DirectMessageItem {
    DirectMessageItem(
      id: id,
      rumorId: rumorID,
      conversationID: RDirectMessage.conversationID(currentPublicKey, peerPublicKey),
      peerPublicKey: peerPublicKey,
      senderPublicKey: currentPublicKey,
      recipientPublicKey: peerPublicKey,
      content: "hello",
      createdAt: createdAt,
      isFromCurrentUser: true,
      deliveryState: deliveryState,
      errorMessage: deliveryState == "failed" ? "failed" : nil,
      wrapEventIds: wrapEventIDs,
      protocolKind: MessagingProtocolKind.nip17.rawValue,
      relayURLs: relayURLs
    )
  }

  private func chatMessage(id: String, createdAt: Date) -> ChatMessage {
    ChatMessage(
      id: id,
      authorPublicKey: currentPublicKey,
      content: "hello",
      createdAt: createdAt
    )
  }

  private func giftWrap(
    privateKeyHex: String,
    recipientPublicKey: String,
    content: String
  ) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(1059),
      tags: [.pubKey(publicKey: recipientPublicKey)],
      content: content,
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 1_700_000_000))
    )
  }
}

@MainActor
private struct OutboxHarness {
  let container: ModelContainer
  let transport: HoldingMessagingTransport
  let outbox: DirectMessageOutbox
  let sender: DirectMessageSender
  let contentSafety: ContentSafetyStore

  init(relayResolver: MessagingRelayResolver = LocalOnlyRelayResolver()) throws {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    container = try ModelContainer(for: schema, configurations: [configuration])
    transport = HoldingMessagingTransport()
    contentSafety = ContentSafetyStore(defaults: UserDefaults(suiteName: UUID().uuidString)!)

    let privateKeyHex = String(repeating: "01", count: 32)
    sender = try XCTUnwrap(
      DirectMessageSender(
        privateKeyHex: privateKeyHex,
        relayURLs: [try XCTUnwrap(URL(string: "wss://relay.example"))]
      )
    )
    outbox = DirectMessageOutbox(
      modelContainer: container,
      contentSafety: contentSafety,
      messagingService: MessagingService(
        cryptoProvider: SealingStubCryptoProvider(),
        transport: transport,
        relayResolver: relayResolver
      )
    )
  }

  func rows() throws -> [RDirectMessage] {
    try ModelContext(container).fetch(
      FetchDescriptor<RDirectMessage>(sortBy: [SortDescriptor(\.createdAt)])
    )
    .sorted { $0.content < $1.content }
  }

  func waitUntil(
    attempts: Int = 200,
    _ condition: () throws -> Bool
  ) async throws {
    for _ in 0..<attempts {
      if try condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Condition was not met in time")
  }
}

/// Keeps every publish request open until the test releases it, so tests can
/// observe messages that are still in flight.
private final class HoldingMessagingTransport: MessagingTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var completions: [(Result<MessagingTransportReceipt, Error>) -> Void] = []

  var pendingCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return completions.count
  }

  func publish(
    _ routes: [MessagingPublishRoute],
    authPrivateKeyHex: String?,
    completion: @escaping (Result<MessagingTransportReceipt, Error>) -> Void
  ) {
    // Relay-list publishes (kind 10050) are not part of the delivery under
    // test, so let them succeed immediately.
    let isInboxRelayList = routes.allSatisfy { route in
      if case .custom(10050) = route.envelope.event.kind { return true }
      return false
    }
    if isInboxRelayList {
      completion(.success(MessagingTransportReceipt(acceptedRelayURLs: [])))
      return
    }

    lock.lock()
    completions.append(completion)
    lock.unlock()
  }

  func completeLast(_ result: Result<MessagingTransportReceipt, Error>) {
    lock.lock()
    let completion = completions.popLast()
    lock.unlock()
    completion?(result)
  }
}

private final class HoldingRelayResolver: MessagingRelayResolver {
  private var pending: (() -> Void)?
  var hasPending: Bool { pending != nil }

  func resolveRoutes(
    for envelopes: [MessagingEncryptedEnvelope],
    senderPublicKey: String,
    peerPublicKey: String,
    localRelayURLs: [URL],
    completion: @escaping (Result<[MessagingPublishRoute], Error>) -> Void
  ) {
    pending = {
      completion(.success(envelopes.map {
        MessagingPublishRoute(envelope: $0, relayURLs: localRelayURLs, isRequired: true)
      }))
    }
  }

  func complete() {
    let operation = pending
    pending = nil
    operation?()
  }
}

private struct LocalOnlyRelayResolver: MessagingRelayResolver {
  func resolveRoutes(
    for envelopes: [MessagingEncryptedEnvelope],
    senderPublicKey: String,
    peerPublicKey: String,
    localRelayURLs: [URL],
    completion: @escaping (Result<[MessagingPublishRoute], Error>) -> Void
  ) {
    completion(.success(envelopes.map {
      MessagingPublishRoute(envelope: $0, relayURLs: localRelayURLs, isRequired: true)
    }))
  }
}

private struct SealingStubCryptoProvider: MessagingCryptoProvider {
  let protocolKind = MessagingProtocolKind.nip17

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope] {
    guard case .direct(let peerPublicKey) = message.conversation.kind else {
      throw MessagingError.invalidConversation
    }
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: senderPrivateKeyHex,
      kind: .custom(1059),
      tags: [.pubKey(publicKey: peerPublicKey)],
      content: message.id,
      createdAt: Timestamp(date: message.createdAt)
    )
    return [
      MessagingEncryptedEnvelope(
        id: event.id,
        protocolKind: protocolKind,
        recipientPublicKey: peerPublicKey,
        event: event
      )
    ]
  }

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage {
    throw MessagingError.cryptoUnavailable(protocolKind: protocolKind)
  }
}

@MainActor
private final class StubVoiceMessagePlayback: VoiceMessagePlaybackCoordinating {
  private(set) var pauseCount = 0

  func pauseForCompetingPlayback() {
    pauseCount += 1
  }
}

private struct StubMessagingCryptoProvider: MessagingCryptoProvider {
  static let rumorID = String(repeating: "e", count: 64)

  let recipientPublicKey: String
  let peerPublicKey: String
  let protocolKind = MessagingProtocolKind.nip17

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope] {
    []
  }

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage {
    MessagingPlaintextMessage(
      id: Self.rumorID,
      conversation: .direct(
        currentUserPublicKey: recipientPublicKey,
        peerPublicKey: peerPublicKey
      ),
      senderPublicKey: peerPublicKey,
      content: "hello",
      createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
  }
}

private final class RejectingMessagingCryptoProvider: MessagingCryptoProvider {
  let protocolKind = MessagingProtocolKind.nip17

  private let lock = NSLock()
  private var storedOpenCount = 0

  var openCount: Int {
    lock.withLock { storedOpenCount }
  }

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope] {
    []
  }

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage {
    lock.withLock { storedOpenCount += 1 }
    throw MessagingError.decryptionUnavailable(protocolKind: protocolKind)
  }
}

@MainActor
final class ChatTranscriptScrollingTests: XCTestCase {
  private struct Row: Identifiable, Equatable {
    let id: String
    let height: CGFloat
  }

  private final class Model: ObservableObject {
    @Published var rows: [Row]

    init(rows: [Row]) {
      self.rows = rows
    }
  }

  private struct Harness: View {
    @ObservedObject var model: Model

    var body: some View {
      ChatTranscriptView(
        rows: model.rows,
        header: .available,
        isOutgoing: { _ in false },
        rowContent: { row in Color.blue.frame(height: row.height) },
        headerContent: { _ in Color.clear.frame(height: 44) },
        onUserScroll: {},
        onNearTopChange: { _ in },
        onScrollActivityChange: { _ in },
        onTopVisibleRowChange: { _ in }
      )
    }
  }

  private static func rows(_ prefix: String, count: Int) -> [Row] {
    (0..<count).map { index in
      Row(id: "\(prefix)-\(index)", height: [36, 220, 64, 300, 48, 150][index % 6])
    }
  }

  private func settle() async throws {
    for _ in 0..<5 {
      try await Task.sleep(nanoseconds: 60_000_000)
    }
  }

  /// Following the newest message scrolls with an animation, so its end is
  /// awaited rather than assumed after a fixed delay.
  private func waitUntil(timeout: TimeInterval = 3, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
  }

  private func frame(of rowID: String, in collectionView: UICollectionView, model: Model) -> CGRect? {
    guard let index = model.rows.firstIndex(where: { $0.id == rowID }) else { return nil }
    return collectionView.layoutAttributesForItem(at: IndexPath(item: index + 1, section: 0))?.frame
  }

  func testTranscriptStartsAtBottomKeepsReadingRowOnPrependAndFollowsBottomOnResize() async throws {
    let model = Model(rows: Self.rows("recent", count: 60))
    let host = UIHostingController(rootView: Harness(model: model))
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()

    let collectionView = try XCTUnwrap(
      host.view.firstSubview(ofType: ChatTranscriptCollectionView.self)
    )
    XCTAssertEqual(collectionView.distanceFromBottom, 0, accuracy: 0.5)
    XCTAssertTrue(
      collectionView.indexPathsForVisibleItems.contains(IndexPath(item: 60, section: 0))
    )

    collectionView.followsBottom = false
    collectionView.setContentOffset(CGPoint(x: 0, y: 900), animated: false)
    try await settle()
    let readingRow = "recent-10"
    let readingY = try XCTUnwrap(frame(of: readingRow, in: collectionView, model: model)).minY
      - collectionView.contentOffset.y

    model.rows = Self.rows("older", count: 24) + model.rows
    try await settle()
    let readingYAfterPrepend = try XCTUnwrap(frame(of: readingRow, in: collectionView, model: model)).minY
      - collectionView.contentOffset.y
    XCTAssertEqual(readingYAfterPrepend, readingY, accuracy: 0.5)

    collectionView.followsBottom = true
    collectionView.setContentOffset(
      CGPoint(x: 0, y: collectionView.contentSize.height - collectionView.bounds.height),
      animated: false
    )
    try await settle()
    window.frame.size.height = 420
    try await settle()
    XCTAssertEqual(collectionView.distanceFromBottom, 0, accuracy: 0.5)

    model.rows.append(Row(id: "incoming", height: 80))
    try await settle()
    try await waitUntil { abs(collectionView.distanceFromBottom) < 0.5 }
    XCTAssertEqual(collectionView.distanceFromBottom, 0, accuracy: 0.5)
    XCTAssertTrue(
      collectionView.indexPathsForVisibleItems.contains(IndexPath(item: model.rows.count, section: 0))
    )
  }
}

private extension UIView {
  func firstSubview<View: UIView>(ofType type: View.Type) -> View? {
    for subview in subviews {
      if let match = subview as? View ?? subview.firstSubview(ofType: type) {
        return match
      }
    }
    return nil
  }
}

final class RelayHealthTests: XCTestCase {
  private let relay = "wss://relay.example"
  private let now = Date(timeIntervalSince1970: 2_000_000_000)

  private func check(_ status: RelayHealthStatus, daysAgo: Double = 0) -> RelayCheck {
    RelayCheck(status: status, date: now.addingTimeInterval(-daysAgo * 86_400), seconds: 0.2)
  }

  func testOnlyFinishedChecksHaveAStatus() {
    func status(_ outcome: SourceOutcome, isWriteOnly: Bool = false) -> RelayHealthStatus? {
      RelayHealthStatus(outcome: outcome, isWriteOnly: isWriteOnly, seconds: 0.2)
    }
    XCTAssertEqual(status(.answered), .working)
    XCTAssertEqual(status(.refused, isWriteOnly: true), .writeOnly)
    XCTAssertEqual(status(.refused), .accessDenied)
    XCTAssertEqual(status(.timedOut), .notResponding)
    XCTAssertNil(status(.cancelled))
    XCTAssertNil(status(.deferred))
  }

  func testCountsCoverSevenDaysAndRepeatedFailuresAreOneEntry() {
    var log = RelayHealthLog()
    log.record(check(.working, daysAgo: 8), for: relay)
    log.record(check(.writeOnly, daysAgo: 1), for: relay)
    log.record(check(.notResponding), for: relay + "/", reason: "Couldn’t connect")
    log.record(check(.notResponding), for: relay, reason: "Couldn’t connect")

    XCTAssertEqual(log.counts(relay, now: now), RelayDayCount(successes: 1, failures: 2))
    XCTAssertEqual(log.failures.map(\.count), [2])
  }

  func testAnUnconfirmedWriteDoesNotChangeTheLastAcknowledgementOrReadStatus() {
    var log = RelayHealthLog()
    log.recordPublication(accepted: true, for: relay, at: now)
    log.record(check(.writeOnly), for: relay)
    log.recordPublication(accepted: nil, for: relay, at: now.addingTimeInterval(1))

    XCTAssertEqual(log.relay(relay)?.lastCheck?.status, .writeOnly)
    XCTAssertEqual(log.relay(relay)?.lastPublication, RelayPublication(accepted: true, date: now))
    XCTAssertEqual(log.failures.map(\.reason), ["Didn’t confirm the event"])
  }

  @MainActor
  func testOnlyRelayAcknowledgementsConfirmOrRejectPublication() async throws {
    let key = String(repeating: "2", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let accepts = try AuthenticatedRelayFixture(owner: owner, access: .open)
    let refuses = try AuthenticatedRelayFixture(owner: owner, access: .restricted)
    defer {
      accepts.stop()
      refuses.stop()
    }
    let acceptingURL = try await accepts.start()
    let refusingURL = try await refuses.start()
    let safety = ContentSafetyStore()
    let post = try PostEventContent(
      privateKeyHex: key,
      draft: NostrWriteEventDraft(kind: .custom(10050), tags: [], content: "", nips: [.nip01])
    )

    func send(to url: URL) async -> Error? {
      await withCheckedContinuation { (continuation: CheckedContinuation<Error?, Never>) in
        post.sendToNostr(relayUrl: url, contentSafety: safety) { result in
          switch result {
          case .success: continuation.resume(returning: nil)
          case .failure(let error): continuation.resume(returning: error)
          }
        }
      }
    }

    let accepted = await send(to: acceptingURL)
    let refused = await send(to: refusingURL)
    XCTAssertEqual(RelayHealthStore.acknowledgement(for: accepted), true)
    XCTAssertEqual(RelayHealthStore.acknowledgement(for: refused), false)
    XCTAssertNil(RelayHealthStore.acknowledgement(for: NostrPublishError.relayTimeout(acceptingURL)))
  }

  func testPostsAreAtRiskOnlyWhenFewerThanTwoRelaysWork() {
    let relays = ["wss://one.example", "wss://two.example", "wss://three.example"]
    var log = RelayHealthLog()
    log.record(check(.notResponding), for: relays[0])
    XCTAssertEqual(log.relaysPuttingPostsAtRisk(writeRelays: relays, now: now), [])

    log.recordPublication(accepted: false, for: relays[1], at: now)
    log.record(check(.working), for: relays[1])
    XCTAssertEqual(
      log.relaysPuttingPostsAtRisk(writeRelays: relays, now: now), [relays[0], relays[1]])

    log.recordPublication(accepted: true, for: relays[1], at: now)
    XCTAssertEqual(log.relaysPuttingPostsAtRisk(writeRelays: relays, now: now), [])
  }

  @MainActor
  func testReplacingWriteRelayKeepsItsReadAndInboxRolesAcrossReload() throws {
    let suite = "RelayReplacementTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let container = try ModelContainer(
      for: RelayItem.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let original = "wss://original.example"
    let replacement = "wss://replacement.example"
    let other = "wss://other.example"
    let relays = StoredRelays(modelContainer: container, defaults: defaults)
    relays.activate(ownerPublicKey: String(repeating: "a", count: 64))
    XCTAssertTrue(relays.activateOrAdd(address: original, reads: true, writes: true, isDmInbox: true))
    XCTAssertTrue(relays.activateOrAdd(address: other, reads: true, writes: true, isDmInbox: false))
    XCTAssertFalse(relays.replaceWriteRelay(original, with: other))
    XCTAssertEqual(Set(relays.writeRelayAddresses), [original, other])

    XCTAssertTrue(relays.replaceWriteRelay(original, with: replacement))

    let reloaded = StoredRelays(modelContainer: container, defaults: defaults)
    XCTAssertEqual(Set(reloaded.writeRelayAddresses), [replacement, other])
    XCTAssertEqual(Set(reloaded.readRelayAddresses), [original, replacement, other])
    XCTAssertEqual(reloaded.dmInboxRelayAddresses, [original])
    XCTAssertFalse(reloaded.replaceWriteRelay(original, with: "wss://unexpected.example"))
    XCTAssertFalse(reloaded.activeRelayAddresses.contains("wss://unexpected.example"))
  }

  func testFailureListIsBounded() {
    var log = RelayHealthLog()
    for index in 0..<(RelayHealthLog.maximumFailures + 10) {
      log.recordPublication(accepted: false, for: relay, reason: "reason \(index)", at: now)
    }

    XCTAssertEqual(log.failures.count, RelayHealthLog.maximumFailures)
    XCTAssertEqual(log.failures.first?.reason, "reason \(RelayHealthLog.maximumFailures + 9)")
  }
}

final class PublishedRelayListTests: XCTestCase {
  private let ownerPrivateKeyHex = String(repeating: "02", count: 32)

  private var ownerPublicKey: String {
    privkey_to_pubkey(privkey: ownerPrivateKeyHex) ?? ""
  }

  private func url(_ string: String) -> URL {
    URL(string: string)!
  }

  private func withIsolatedStoredRelayDefaults<T>(
    ownerPublicKey: String,
    operation: (_ normalizedOwnerPublicKey: String) throws -> T
  ) rethrows -> T {
    let normalizedOwnerPublicKey = ownerPublicKey.lowercased()
    let keys = [
      "storedRelays.items.v1",
      "storedRelays.items.v1.owner",
      "storedRelays.activeOwner.v2",
      "storedRelays.items.v2.\(normalizedOwnerPublicKey)",
      "storedRelays.adoptedPublishedRelayOwners.v1",
    ]
    let defaults = UserDefaults.standard
    let savedValues = keys.map { (key: $0, value: defaults.object(forKey: $0)) }

    keys.forEach(defaults.removeObject(forKey:))
    defer {
      for (key, value) in savedValues {
        if let value {
          defaults.set(value, forKey: key)
        } else {
          defaults.removeObject(forKey: key)
        }
      }
    }

    return try operation(normalizedOwnerPublicKey)
  }

  private func signedList(
    kind: Int,
    tags: [EventTag],
    createdAt: TimeInterval
  ) throws -> PublishedRelayListEvent {
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: ownerPrivateKeyHex,
      kind: .custom(kind),
      tags: tags,
      content: "",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: createdAt))
    )
    return try XCTUnwrap(PublishedRelayListPolicy.parsedEvent(from: event))
  }

  private func inboxList(_ relays: [String], at createdAt: TimeInterval) throws -> PublishedRelayListEvent {
    try signedList(
      kind: PublishedRelayListPolicy.inboxKind,
      tags: relays.map { EventTag(id: "relay", otherInformation: $0) },
      createdAt: createdAt
    )
  }

  func testRelayListParserReadsNIP65MarkersAndNIP17Relays() throws {
    let outbox = try signedList(
      kind: PublishedRelayListPolicy.outboxKind,
      tags: [
        EventTag(id: "r", otherInformation: "wss://both.example"),
        EventTag(id: "r", otherInformation: "wss://read.example", "read"),
        EventTag(id: "r", otherInformation: "wss://write.example/", "write"),
        EventTag(id: "r", otherInformation: "ws://cleartext.example"),
      ],
      createdAt: 100
    )
    XCTAssertEqual(
      outbox.urls(for: .read).map(\.absoluteString),
      ["wss://both.example", "wss://read.example"]
    )
    XCTAssertEqual(
      outbox.urls(for: .write).map(\.absoluteString),
      ["wss://both.example", "wss://write.example"]
    )

    let inbox = try inboxList(["wss://dm.example", "WSS://DM.example"], at: 100)
    XCTAssertEqual(inbox.urls(for: .inbox).map(\.absoluteString), ["wss://dm.example"])
  }

  func testCurrentAdIsTheNewestVersionWhileRecoveryKeepsEveryVersion() throws {
    let first = try inboxList(["wss://old-a.example", "wss://old-b.example"], at: 100)
    let second = try inboxList(["wss://middle.example"], at: 200)
    let latest = try inboxList(["wss://new.example"], at: 300)
    let events = [second, latest, first]

    XCTAssertEqual(
      PublishedRelayListPolicy.currentAd(in: events, kind: PublishedRelayListPolicy.inboxKind)?.eventID,
      latest.eventID
    )
    XCTAssertEqual(
      Set(PublishedRelayListPolicy.recoveryURLs(in: events, kind: PublishedRelayListPolicy.inboxKind).map(\.absoluteString)),
      ["wss://old-a.example", "wss://old-b.example", "wss://middle.example", "wss://new.example"]
    )
  }

  func testInboxProposalKeepsTheCurrentAdAndNeverExceedsThreeRelays() throws {
    let current = [url("wss://current.example")]
    let proposed = PublishedRelayListPolicy.preferredInboxRelays(
      localInbox: [url("wss://local-a.example"), url("wss://local-b.example"), url("wss://local-c.example")],
      localWrite: [],
      currentAd: current,
      recovery: current + [url("wss://older.example")]
    )
    XCTAssertEqual(
      proposed.map(\.absoluteString),
      ["wss://current.example", "wss://local-a.example", "wss://local-b.example"]
    )

    let currentAd = try inboxList(proposed.map(\.absoluteString), at: 100)
    XCTAssertFalse(
      PublishedRelayListPolicy.shouldPublish(
        proposed: proposed.reversed().map { PublishedRelayTag(url: $0, role: .inbox) },
        currentAd: currentAd
      ),
      "Reordering the same relays must not sign a replacement"
    )
    XCTAssertTrue(
      PublishedRelayListPolicy.shouldPublish(
        proposed: [PublishedRelayTag(url: url("wss://other.example"), role: .inbox)],
        currentAd: currentAd
      )
    )
  }

  func testOutboxReplacementCannotDropCurrentWriteRelays() throws {
    let current = try signedList(
      kind: PublishedRelayListPolicy.outboxKind,
      tags: [
        EventTag(id: "r", otherInformation: "wss://relay.primal.net"),
        EventTag(id: "r", otherInformation: "wss://read.example", "read"),
      ],
      createdAt: 100
    )

    let replacementWithoutCurrent = PublishedRelayListPolicy.outboxTags(
      readURLs: [url("wss://relay.damus.io"), url("wss://nostr.mom")],
      writeURLs: [url("wss://relay.damus.io"), url("wss://nostr.mom")]
    )
    XCTAssertEqual(
      PublishedRelayListPolicy.removedCurrentWriteURLs(
        proposed: replacementWithoutCurrent,
        currentAd: current
      ).map(\.absoluteString),
      ["wss://relay.primal.net"]
    )

    let safeReplacement = PublishedRelayListPolicy.outboxTags(
      readURLs: [url("wss://relay.primal.net"), url("wss://relay.damus.io"), url("wss://nostr.mom")],
      writeURLs: [url("wss://relay.primal.net"), url("wss://relay.damus.io"), url("wss://nostr.mom")]
    )
    XCTAssertTrue(
      PublishedRelayListPolicy.removedCurrentWriteURLs(
        proposed: safeReplacement,
        currentAd: current
      ).isEmpty
    )
  }

  @MainActor
  func testLedgerKeepsReplacedVersionsAndHistoryScopeIncludesReceipts() throws {
    let schema = Schema([RPublishedRelayObservation.self, RMessagingGiftWrapReceipt.self])
    let container = try ModelContainer(
      for: schema,
      configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
    )
    let context = ModelContext(container)
    let old = try inboxList(["wss://old.example"], at: 100)
    let latest = try inboxList(["wss://new.example"], at: 200)
    try PublishedRelayListStore.persist([old], in: context)
    try PublishedRelayListStore.persist([latest, old], in: context)

    XCTAssertEqual(
      PublishedRelayListStore.events(ownerPublicKey: ownerPublicKey, in: context).count,
      2
    )

    context.insert(
      RMessagingGiftWrapReceipt(
        giftWrapEventID: String(repeating: "c", count: 64),
        recipientPublicKey: ownerPublicKey,
        createdAt: Date(timeIntervalSince1970: 50),
        rumorID: nil,
        relayURLs: ["wss://delivered.example"]
      )
    )
    try context.save()

    let active = [url("wss://active.example")]
    XCTAssertEqual(
      Set(
        PublishedRelayListStore.inboxRecoveryURLs(
          ownerPublicKey: ownerPublicKey,
          activeRelayURLs: active,
          modelContainer: container
        ).map(\.absoluteString)
      ),
      ["wss://active.example", "wss://old.example", "wss://new.example", "wss://delivered.example"]
    )
    XCTAssertEqual(
      Set(
        PublishedRelayListStore.inboxLiveURLs(
          ownerPublicKey: ownerPublicKey,
          activeRelayURLs: active,
          modelContainer: container
        ).map(\.absoluteString)
      ),
      ["wss://active.example", "wss://new.example"]
    )
  }

  @MainActor
  func testRelayListsAreNeverSignedWithoutReadingThePublishedVersions() async throws {
    let schema = Schema([RPublishedRelayObservation.self, RMessagingGiftWrapReceipt.self])
    let container = try ModelContainer(
      for: schema,
      configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
    )
    let transport = RecordingMessagingTransport()
    let unreachable = url("wss://127.0.0.1:9")
    let coordinator = PublishedRelayListCoordinator(
      indexerRelayURLs: [],
      ownedIdentityEventFetcher: { _ in [] }
    )

    do {
      try await coordinator.publishAdvertisedLists(
        privateKeyHex: ownerPrivateKeyHex,
        publicKey: ownerPublicKey,
        roles: LocalRelayRoles(active: [unreachable], read: [unreachable], write: [unreachable], inbox: [unreachable]),
        modelContainer: container,
        messagingService: MessagingService(transport: transport),
        includeOutbox: true,
        includeInbox: true
      )
      XCTFail("Publishing must stop when no relay answered the harvest")
    } catch MessagingError.relayListHarvestIncomplete {
    }
    XCTAssertTrue(transport.publishedEvents.isEmpty)
  }

  @MainActor
  func testExplicitPublishRefreshesUnchangedListsForRecoveryDestinations() async throws {
    let schema = Schema([RPublishedRelayObservation.self, RMessagingGiftWrapReceipt.self])
    let container = try ModelContainer(
      for: schema,
      configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
    )
    let relay = url("wss://127.0.0.1:9")
    let outbox = try NostrEventFactory.signedEvent(
      privateKeyHex: ownerPrivateKeyHex,
      kind: .custom(PublishedRelayListPolicy.outboxKind),
      tags: [EventTag(id: "r", otherInformation: relay.absoluteString)],
      content: "",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 100))
    )
    let inbox = try NostrEventFactory.signedEvent(
      privateKeyHex: ownerPrivateKeyHex,
      kind: .custom(PublishedRelayListPolicy.inboxKind),
      tags: [EventTag(id: "relay", otherInformation: relay.absoluteString)],
      content: "",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 100))
    )
    let coordinator = PublishedRelayListCoordinator(
      indexerRelayURLs: [],
      ownedIdentityEventFetcher: { _ in [outbox, inbox] }
    )
    let transport = RecordingMessagingTransport()
    let service = MessagingService(
      transport: transport,
      ownedIdentityEventSink: { _ in }
    )

    try await coordinator.publishAdvertisedLists(
      privateKeyHex: ownerPrivateKeyHex,
      publicKey: ownerPublicKey,
      roles: LocalRelayRoles(active: [relay], read: [relay], write: [relay], inbox: [relay]),
      modelContainer: container,
      messagingService: service,
      includeOutbox: true,
      includeInbox: true
    )

    XCTAssertEqual(
      Set(transport.publishedEvents.map(\.event.kind.integerValue)),
      [PublishedRelayListPolicy.outboxKind, PublishedRelayListPolicy.inboxKind]
    )
  }

  func testOutboxRelayListUsesNIP65MarkersAndReachesWriteRelaysAndIndexers() async throws {
    let transport = RecordingMessagingTransport()
    let service = MessagingService(transport: transport, ownedIdentityEventSink: { _ in })
    let both = url("wss://both.example")
    let readOnly = url("wss://read.example")
    let writeOnly = url("wss://write.example")

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      service.publishOutboxRelayList(
        privateKeyHex: ownerPrivateKeyHex,
        tags: PublishedRelayListPolicy.outboxTags(readURLs: [both, readOnly], writeURLs: [both, writeOnly]),
        publishRelayURLs: [url("wss://active.example")]
      ) { continuation.resume(with: $0) }
    }

    let published = try XCTUnwrap(transport.publishedEvents.first)
    XCTAssertEqual(published.event.kind, .custom(PublishedRelayListPolicy.outboxKind))
    XCTAssertEqual(
      published.event.tags.map { [$0.id] + $0.otherInformation },
      [
        ["r", "wss://both.example"],
        ["r", "wss://read.example", "read"],
        ["r", "wss://write.example", "write"],
      ]
    )
    let targets = Set(published.relayURLs.map(\.absoluteString))
    XCTAssertTrue(targets.isSuperset(of: ["wss://both.example", "wss://write.example", "wss://active.example"]))
    XCTAssertFalse(targets.contains("wss://read.example"))
    XCTAssertTrue(targets.isSuperset(of: PublishedRelayListPolicy.indexerRelayURLs.map(\.absoluteString)))
  }

  func testInboxRelayListReachesInboxActiveRelaysAndIndexers() async throws {
    let transport = RecordingMessagingTransport()
    let service = MessagingService(transport: transport, ownedIdentityEventSink: { _ in })
    let inbox = url("wss://inbox.example")
    let active = url("wss://active.example")

    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      service.publishInboxRelayList(
        privateKeyHex: ownerPrivateKeyHex,
        relayURLs: [inbox],
        publishRelayURLs: [active]
      ) { continuation.resume(with: $0) }
    }

    let published = try XCTUnwrap(transport.publishedEvents.first)
    XCTAssertEqual(published.event.kind, .custom(PublishedRelayListPolicy.inboxKind))
    XCTAssertEqual(
      published.event.tags.map { [$0.id] + $0.otherInformation },
      [["relay", "wss://inbox.example"]]
    )
    let targets = Set(published.relayURLs.map(\.absoluteString))
    XCTAssertTrue(targets.isSuperset(of: [inbox.absoluteString, active.absoluteString]))
    XCTAssertTrue(targets.isSuperset(of: PublishedRelayListPolicy.indexerRelayURLs.map(\.absoluteString)))
  }

  func testDMRelayDiscoveryIncludesLocalRelaysAndIndexers() {
    let local = url("wss://local.example")
    let discovery = NIP17MessagingRelayResolver.discoveryRelayURLs(localRelayURLs: [local, local])

    XCTAssertEqual(discovery.first, local)
    XCTAssertEqual(Set(discovery.map(\.absoluteString)).count, discovery.count)
    XCTAssertTrue(
      Set(discovery.map(\.absoluteString))
        .isSuperset(of: PublishedRelayListPolicy.indexerRelayURLs.map(\.absoluteString))
    )
  }

  func testHistoryBackfillExcludesFailingRelaysInsteadOfFailingTheInbox() {
    var unreachable = Set<String>()
    var didLoadPage = false
    let deadRelay = url("wss://dead.example")

    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcome(
        for: MessagingHistoryBackfillSummary(
          insertedMessageCount: 0,
          advancedRelayCount: 0,
          reachedHistoryStart: false,
          failedRelayURLs: [deadRelay]
        ),
        relayCount: 2,
        unreachableRelayKeys: &unreachable,
        didLoadPage: &didLoadPage
      ),
      .loaded(insertedMessageCount: 0),
      "Excluding a dead relay is progress; paging continues on the others"
    )
    XCTAssertEqual(unreachable, ["wss://dead.example"])
    XCTAssertTrue(didLoadPage)

    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcome(
        for: MessagingHistoryBackfillSummary(
          insertedMessageCount: 0,
          advancedRelayCount: 0,
          reachedHistoryStart: true
        ),
        relayCount: 1,
        unreachableRelayKeys: &unreachable,
        didLoadPage: &didLoadPage
      ),
      .reachedHistoryStart
    )
    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcomeWithoutReachableRelays(didLoadPage: true),
      .reachedHistoryStart
    )
  }

  func testHistoryBackfillFailsWhenNoRelayEverAnswered() {
    var unreachable = Set<String>()
    var didLoadPage = false
    let relays = [url("wss://a.example"), url("wss://b.example")]

    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcome(
        for: MessagingHistoryBackfillSummary(
          insertedMessageCount: 0,
          advancedRelayCount: 0,
          reachedHistoryStart: false,
          failedRelayURLs: relays
        ),
        relayCount: relays.count,
        unreachableRelayKeys: &unreachable,
        didLoadPage: &didLoadPage
      ),
      .loaded(insertedMessageCount: 0)
    )
    XCTAssertFalse(didLoadPage)
    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcomeWithoutReachableRelays(didLoadPage: didLoadPage),
      .failed
    )
    XCTAssertEqual(
      MessagingHistoryBackfillPolicy.outcome(
        for: MessagingHistoryBackfillSummary(
          insertedMessageCount: 0,
          advancedRelayCount: 0,
          reachedHistoryStart: false,
          failedRelayURLs: relays
        ),
        relayCount: relays.count,
        unreachableRelayKeys: &unreachable,
        didLoadPage: &didLoadPage
      ),
      .failed,
      "Failures already excluded are not progress"
    )
  }

  @MainActor
  func testEmptyConversationSearchesRelayHistoryWithoutAScroll() async throws {
    let currentPublicKey = String(repeating: "a", count: 64)
    let peerPublicKey = String(repeating: "b", count: 64)
    let schema = Schema([RDirectMessage.self])
    let container = try ModelContainer(
      for: schema,
      configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let context = ModelContext(container)

    var backfillCount = 0
    let controller = DirectConversationController()
    controller.configure(
      modelContainer: container,
      activePublicKey: currentPublicKey,
      peerPublicKey: peerPublicKey,
      historyBackfill: {
        backfillCount += 1
        if backfillCount == 1 {
          return .loaded(insertedMessageCount: 0)
        }
        guard backfillCount == 2 else { return .reachedHistoryStart }
        context.insert(
          RDirectMessage(
            id: "months-old",
            conversationID: RDirectMessage.conversationID(currentPublicKey, peerPublicKey),
            peerPubkey: peerPublicKey,
            senderPublicKey: peerPublicKey,
            recipientPublicKey: currentPublicKey,
            content: "months-old",
            createdAt: Date(timeIntervalSince1970: 1_500_000_000)
          )
        )
        try? context.save()
        return .loaded(insertedMessageCount: 1)
      }
    )

    for _ in 0..<200 where controller.visibleItems.isEmpty {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(controller.visibleItems.map(\.id), ["months-old"])
    XCTAssertGreaterThanOrEqual(backfillCount, 2, "Pages that only carried other peers keep the search going")
    XCTAssertEqual(controller.olderHistoryState, .available)
  }

  @MainActor
  func testEmptyConversationReportsTheStartWhenRelaysHoldNothing() async throws {
    let schema = Schema([RDirectMessage.self])
    let container = try ModelContainer(
      for: schema,
      configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let controller = DirectConversationController()
    controller.configure(
      modelContainer: container,
      activePublicKey: String(repeating: "a", count: 64),
      peerPublicKey: String(repeating: "b", count: 64),
      historyBackfill: { .reachedHistoryStart }
    )

    for _ in 0..<200 where controller.olderHistoryState != .reachedStart {
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertEqual(controller.olderHistoryState, .reachedStart)
    XCTAssertTrue(controller.visibleItems.isEmpty)
  }

  @MainActor
  func testHarvestSavesOldRelaysDisconnectedAndAdoptsTheCurrentInbox() throws {
    try withIsolatedStoredRelayDefaults(ownerPublicKey: ownerPublicKey) { ownerPublicKey in
      let container = try ModelContainer(
        for: Schema([RelayItem.self]),
        configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
      )
      let storedRelays = StoredRelays(modelContainer: container)
      storedRelays.activate(ownerPublicKey: ownerPublicKey)
      XCTAssertTrue(storedRelays.addItem(address: "wss://active.example"))

      let outbox = try signedList(
        kind: PublishedRelayListPolicy.outboxKind,
        tags: [EventTag(id: "r", otherInformation: "wss://write.example", "write")],
        createdAt: 300
      )
      storedRelays.applyHarvest([
        try inboxList(["wss://retired.example"], at: 100),
        try inboxList(["wss://active.example", "wss://write.example"], at: 200),
        outbox,
      ])

      func item(_ address: String, in relays: StoredRelays) throws -> RelayItem {
        try XCTUnwrap(relays.relayItems.first { $0.address == address })
      }
      XCTAssertTrue(storedRelays.isActive(try item("wss://active.example", in: storedRelays)))
      XCTAssertTrue(try item("wss://active.example", in: storedRelays).isDmInbox)
      XCTAssertFalse(storedRelays.isActive(try item("wss://retired.example", in: storedRelays)))
      XCTAssertFalse(try item("wss://retired.example", in: storedRelays).isDmInbox)
      let write = try item("wss://write.example", in: storedRelays)
      XCTAssertFalse(storedRelays.isActive(write))
      XCTAssertTrue(write.writes)
      XCTAssertFalse(write.reads)
      XCTAssertEqual(storedRelays.dmInboxRelayAddresses, ["wss://active.example"])

      let reloaded = StoredRelays(modelContainer: try ModelContainer(
        for: Schema([RelayItem.self]),
        configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
      ))
      XCTAssertTrue(try item("wss://active.example", in: reloaded).isDmInbox)
      XCTAssertTrue(try item("wss://write.example", in: reloaded).writes)
      XCTAssertFalse(try item("wss://write.example", in: reloaded).reads)
    }
  }

  @MainActor
  func testImportedIdentityAdoptsItsPublishedOutboxOnlyOnce() throws {
    try withIsolatedStoredRelayDefaults(ownerPublicKey: ownerPublicKey) { ownerPublicKey in
      let container = try ModelContainer(
        for: Schema([RelayItem.self]),
        configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
      )
      let storedRelays = StoredRelays(modelContainer: container)
      storedRelays.activate(ownerPublicKey: ownerPublicKey)
      XCTAssertTrue(storedRelays.addItem(address: "wss://discovery.example"))

      let outbox = try signedList(
        kind: PublishedRelayListPolicy.outboxKind,
        tags: [
          EventTag(id: "r", otherInformation: "wss://read.example", "read"),
          EventTag(id: "r", otherInformation: "wss://write.example", "write"),
        ],
        createdAt: 400
      )
      let events = [outbox]
      storedRelays.applyHarvest(events)

      XCTAssertTrue(
        storedRelays.adoptPublishedConfigurationIfNeeded(
          ownerPublicKey: ownerPublicKey,
          events: events
        )
      )

      func item(_ address: String) throws -> RelayItem {
        try XCTUnwrap(storedRelays.relayItems.first { $0.address == address })
      }

      XCTAssertFalse(storedRelays.isActive(try item("wss://discovery.example")))
      XCTAssertTrue(storedRelays.isActive(try item("wss://read.example")))
      XCTAssertTrue(try item("wss://read.example").reads)
      XCTAssertFalse(try item("wss://read.example").writes)
      XCTAssertTrue(storedRelays.isActive(try item("wss://write.example")))
      XCTAssertFalse(try item("wss://write.example").reads)
      XCTAssertTrue(try item("wss://write.example").writes)

      storedRelays.setActive(false, for: try item("wss://read.example"))
      XCTAssertFalse(
        storedRelays.adoptPublishedConfigurationIfNeeded(
          ownerPublicKey: ownerPublicKey,
          events: events
        )
      )
      XCTAssertFalse(storedRelays.isActive(try item("wss://read.example")))
    }
  }

}

final class MessagingSentCopyRepairTests: XCTestCase {
  private let senderPrivateKeyHex = String(repeating: "03", count: 32)
  private let peerPrivateKeyHex = String(repeating: "04", count: 32)

  func testRepairReSealsTheSameRumorOnlyForTheSender() throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let original = try MessagingService().buildDirectMessage(
      currentUserPublicKey: sender,
      peerPublicKey: peer,
      content: "Hi!",
      createdAt: Date(timeIntervalSince1970: 1_758_940_000)
    )
    let row = MessagingSentCopyRepair.SentRow(
      rowID: original.id,
      rumorID: original.id,
      peerPublicKey: peer,
      content: original.content,
      createdAt: original.createdAt,
      eventKind: 14,
      attachment: nil,
      wrapEventIDs: []
    )

    let repair = MessagingSentCopyRepair(transport: RecordingMessagingTransport())
    let envelope = try XCTUnwrap(repair.selfCopy(of: row, senderPublicKey: sender, privateKeyHex: senderPrivateKeyHex))
    XCTAssertEqual(envelope.recipientPublicKey, sender)
    XCTAssertEqual(envelope.event.kind, .custom(1059))

    let opened = try NIP17MessagingCryptoProvider().open(envelope, recipientPrivateKeyHex: senderPrivateKeyHex)
    XCTAssertEqual(opened.id, original.id, "Other devices deduplicate the repaired copy by rumor id")
    XCTAssertEqual(opened.content, "Hi!")
  }

  func testRepairRefusesARowThatNoLongerMatchesItsRumor() throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let original = try MessagingService().buildDirectMessage(
      currentUserPublicKey: sender,
      peerPublicKey: peer,
      content: "Hi!"
    )
    let edited = MessagingSentCopyRepair.SentRow(
      rowID: original.id,
      rumorID: original.id,
      peerPublicKey: peer,
      content: "Hi again",
      createdAt: original.createdAt,
      eventKind: 14,
      attachment: nil,
      wrapEventIDs: []
    )

    XCTAssertNil(
      MessagingSentCopyRepair(transport: RecordingMessagingTransport())
        .selfCopy(of: edited, senderPublicKey: sender, privateKeyHex: senderPrivateKeyHex)
    )
  }

  func testRepairReSealsAFileMessageWithTheSameRumor() throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let attachment = MessagingFileAttachment(
      url: "https://example.com/photo.jpg",
      mimeType: "image/jpeg",
      decryptionKey: "k",
      decryptionNonce: "n",
      encryptedHash: "ab"
    )
    let original = try MessagingService().buildFileMessage(
      currentUserPublicKey: sender,
      peerPublicKey: peer,
      attachment: attachment,
      createdAt: Date(timeIntervalSince1970: 1_758_940_000)
    )
    let row = MessagingSentCopyRepair.SentRow(
      rowID: original.id,
      rumorID: original.id,
      peerPublicKey: peer,
      content: original.content,
      createdAt: original.createdAt,
      eventKind: original.eventKind,
      attachment: original.attachment,
      wrapEventIDs: []
    )

    let envelope = try XCTUnwrap(
      MessagingSentCopyRepair(transport: RecordingMessagingTransport())
        .selfCopy(of: row, senderPublicKey: sender, privateKeyHex: senderPrivateKeyHex)
    )
    let opened = try NIP17MessagingCryptoProvider().open(envelope, recipientPrivateKeyHex: senderPrivateKeyHex)
    XCTAssertEqual(opened.id, original.id)
    XCTAssertEqual(opened.eventKind, MessagingFileAttachment.eventKind)
    XCTAssertEqual(opened.attachment, attachment)
  }

  func testRepairPublishesAMissingSelfCopyAndRecordsTheWrap() async throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let original = try MessagingService().buildDirectMessage(
      currentUserPublicKey: sender,
      peerPublicKey: peer,
      content: "Hi!",
      createdAt: Date(timeIntervalSince1970: 1_758_940_000)
    )
    let container = try inMemoryContainer()
    let context = ModelContext(container)
    context.insert(
      RDirectMessage(
        id: original.id,
        rumorId: original.id,
        conversationID: "conversation",
        peerPubkey: peer,
        senderPublicKey: sender,
        recipientPublicKey: peer,
        content: original.content,
        createdAt: original.createdAt,
        isFromCurrentUser: true
      )
    )
    try context.save()

    let transport = RecordingMessagingTransport()
    var repair = MessagingSentCopyRepair(transport: transport)
    repair.republishSpacing = .zero
    repair.lookupStoredWrapIDs = { _, _, _ in MessagingStoredWrapLookup(ids: [], relayURLs: []) }
    let summary = await repair.run(
      privateKeyHex: senderPrivateKeyHex,
      relayURLs: [URL(string: "wss://relay.example")!],
      modelContainer: container
    )

    XCTAssertTrue(summary.didComplete)
    XCTAssertEqual(summary.republishedCount, 1)
    XCTAssertEqual(transport.publishedEvents.count, 1)
    XCTAssertEqual(transport.publishedEvents.first?.event.kind, .custom(1059))
    let stored = try ModelContext(container).fetch(FetchDescriptor<RDirectMessage>())
    XCTAssertEqual(stored.first?.wrapEventIds.count, 1)
  }

  func testRepairSkipsARowWhoseSelfWrapIsAlreadyStored() async throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let container = try inMemoryContainer()
    let context = ModelContext(container)
    context.insert(
      RDirectMessage(
        id: "rumor",
        conversationID: "conversation",
        peerPubkey: peer,
        senderPublicKey: sender,
        recipientPublicKey: peer,
        content: "Hi!",
        createdAt: Date(timeIntervalSince1970: 1_758_940_000),
        isFromCurrentUser: true,
        wrapEventIds: ["wrap-already-there"]
      )
    )
    try context.save()

    let transport = RecordingMessagingTransport()
    var repair = MessagingSentCopyRepair(transport: transport)
    repair.republishSpacing = .zero
    repair.lookupStoredWrapIDs = { ids, _, relays in
      MessagingStoredWrapLookup(ids: Set(ids), relayURLs: relays)
    }
    let summary = await repair.run(
      privateKeyHex: senderPrivateKeyHex,
      relayURLs: [URL(string: "wss://relay.example")!],
      modelContainer: container
    )

    XCTAssertTrue(summary.didReachRelays)
    XCTAssertTrue(summary.didComplete)
    XCTAssertEqual(summary.republishedCount, 0)
    XCTAssertTrue(transport.publishedEvents.isEmpty)
  }

  func testRepairPublishesNothingWhenNoRelayAnswers() async throws {
    let sender = try XCTUnwrap(privkey_to_pubkey(privkey: senderPrivateKeyHex))
    let peer = try XCTUnwrap(privkey_to_pubkey(privkey: peerPrivateKeyHex))
    let container = try inMemoryContainer()
    let context = ModelContext(container)
    context.insert(
      RDirectMessage(
        id: "rumor",
        conversationID: "conversation",
        peerPubkey: peer,
        senderPublicKey: sender,
        recipientPublicKey: peer,
        content: "Hi!",
        createdAt: Date(timeIntervalSince1970: 1_758_940_000),
        isFromCurrentUser: true,
        wrapEventIds: ["wrap-missing"]
      )
    )
    try context.save()

    let transport = RecordingMessagingTransport()
    var repair = MessagingSentCopyRepair(transport: transport)
    repair.republishSpacing = .zero
    repair.lookupStoredWrapIDs = { _, _, _ in nil }
    let summary = await repair.run(
      privateKeyHex: senderPrivateKeyHex,
      relayURLs: [URL(string: "wss://relay.example")!],
      modelContainer: container
    )

    XCTAssertFalse(summary.didReachRelays)
    XCTAssertFalse(summary.didComplete)
    XCTAssertEqual(summary.republishedCount, 0)
    XCTAssertTrue(transport.publishedEvents.isEmpty)
  }

  func testAuditRunsAgainOnlyAfterItsInterval() {
    let defaults = UserDefaults(suiteName: "MessagingSentCopyRepairTests.\(UUID().uuidString)")!
    let publicKey = String(repeating: "a", count: 64)
    let now = Date()
    XCTAssertTrue(MessagingSentCopyRepair.isAuditDue(for: publicKey, now: now, defaults: defaults))
    defaults.set(now, forKey: MessagingSentCopyRepair.lastAuditKey(for: publicKey))
    XCTAssertFalse(MessagingSentCopyRepair.isAuditDue(for: publicKey, now: now.addingTimeInterval(60), defaults: defaults))
    XCTAssertTrue(
      MessagingSentCopyRepair.isAuditDue(
        for: publicKey,
        now: now.addingTimeInterval(MessagingSentCopyRepair.auditInterval),
        defaults: defaults
      )
    )
  }

  private func inMemoryContainer() throws -> ModelContainer {
    let schema = Schema([RDirectMessage.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: [configuration])
  }
}

private final class RecordingMessagingTransport: MessagingTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var routes: [MessagingPublishRoute] = []

  var publishedEvents: [(event: Event, relayURLs: [URL])] {
    lock.lock()
    defer { lock.unlock() }
    return routes.map { ($0.envelope.event, $0.relayURLs) }
  }

  func publish(
    _ routes: [MessagingPublishRoute],
    authPrivateKeyHex: String?,
    completion: @escaping (Result<MessagingTransportReceipt, Error>) -> Void
  ) {
    lock.lock()
    self.routes.append(contentsOf: routes)
    lock.unlock()
    completion(.success(MessagingTransportReceipt(acceptedRelayURLs: routes.flatMap(\.relayURLs))))
  }
}
