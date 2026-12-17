import Foundation
import GRDB
import NostrKit
import SwiftData
import SwiftUI
import XCTest

@testable import a

final class HomeFeedBackpressureTests: XCTestCase {
  /// Cache tests read SwiftData rows only, never the app's shared event store.
  private let emptyStore = try! NostrEventStore(writer: DatabaseQueue())

  func testAuthorOutboxAppliesToCrewAlwaysAndToProfilesOnlyWhenExternalReadsAreAllowed() {
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)

    // Crew's outbox routing is its documented exception to External Relay Reads.
    for allowed in [true, false] {
      XCTAssertEqual(
        AuthorOutboxFeed.authors(for: .crew(pubkeys: [bob, alice]), allowsExternalRelayReads: allowed),
        [alice, bob]
      )
    }
    XCTAssertEqual(
      AuthorOutboxFeed.authors(for: .profile(pubkey: bob), allowsExternalRelayReads: true),
      [bob]
    )
    XCTAssertTrue(
      AuthorOutboxFeed.authors(for: .profile(pubkey: bob), allowsExternalRelayReads: false).isEmpty
    )
    XCTAssertTrue(AuthorOutboxFeed.authors(for: .global, allowsExternalRelayReads: true).isEmpty)
    XCTAssertTrue(
      AuthorOutboxFeed.authors(
        for: .verse(authors: [alice], hashtags: ["nostr"]),
        allowsExternalRelayReads: true
      ).isEmpty
    )
  }

  func testFollowChangeAsksWhenOnlySomeRelaysReturnTheFollowList() {
    func result(answered: Int, of requested: Int) -> NIP02FollowListFetchResult {
      NIP02FollowListFetchResult(
        didCompleteAllRelays: answered == requested,
        snapshot: nil,
        completedRelayCount: answered,
        requestedRelayCount: requested
      )
    }

    XCTAssertEqual(
      FollowListReadDecision(result: result(answered: 3, of: 3), acceptsIncompleteRead: false),
      .proceed
    )
    XCTAssertEqual(
      FollowListReadDecision(result: result(answered: 2, of: 3), acceptsIncompleteRead: false),
      .needsConfirmation(answeredRelayCount: 2, requestedRelayCount: 3)
    )
    // Confirmed by the person: build on what the answering relays returned.
    XCTAssertEqual(
      FollowListReadDecision(result: result(answered: 2, of: 3), acceptsIncompleteRead: true),
      .proceed
    )
    // Nothing to build on, confirmed or not.
    for accepts in [false, true] {
      XCTAssertEqual(
        FollowListReadDecision(result: result(answered: 0, of: 3), acceptsIncompleteRead: accepts),
        .unavailable
      )
    }
  }

  func testAuthorOutboxGroupsAuthorsByRelayAndExcludesConfiguredRelays() throws {
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)
    let configured = try XCTUnwrap(URL(string: "wss://configured.example"))
    let shared = try XCTUnwrap(URL(string: "wss://shared.example"))
    let aliceOnly = try XCTUnwrap(URL(string: "wss://alice.example"))

    let groups = AuthorOutboxFeed.relayGroups(
      authors: [alice, bob],
      writeRelayURLsByAuthor: [
        alice: [configured, shared, aliceOnly],
        bob: [shared],
      ],
      excluding: [configured]
    )

    XCTAssertEqual(groups.map(\.relayURL), [shared, aliceOnly])
    XCTAssertEqual(groups[0].authors, [alice, bob])
    XCTAssertEqual(groups[1].authors, [alice])
  }

  func testAuthorOutboxConnectionLimitDoesNotTruncateRelayCoverage() throws {
    let authors = (0..<12).map { index in
      String(format: "%064x", index + 1)
    }
    let relays = try authors.indices.map { index in
      try XCTUnwrap(URL(string: "wss://relay-\(index).example"))
    }
    let relaysByAuthor = Dictionary(
      uniqueKeysWithValues: zip(authors, relays.map { [$0] })
    )
    let groups = AuthorOutboxFeed.relayGroups(
      authors: authors,
      writeRelayURLsByAuthor: relaysByAuthor,
      excluding: []
    )

    XCTAssertGreaterThan(groups.count, AuthorOutboxFeed.maximumRelayConnections)
    XCTAssertEqual(groups.count, authors.count)
    XCTAssertEqual(Set(groups.flatMap(\.authors)), Set(authors))
  }

  func testAuthorOutboxChunksLargeAuthorGroupsWithoutDroppingCoverage() {
    let authors = (0..<401).map { String(format: "%064x", $0 + 1) }
    let chunks = AuthorOutboxFeed.authorChunks(authors)

    XCTAssertEqual(chunks.map(\.count), [160, 160, 81])
    XCTAssertEqual(chunks.flatMap { $0 }, authors)
  }

  func testCoveredHomeCannotRestartOrResumePresentation() {
    XCTAssertFalse(
      HomeSessionLifecycle.canStart(
        viewIsVisible: true,
        navigationIsAtRoot: false,
        initialLoadIsAllowed: true
      )
    )
  }

  func testVisibleRootHomeCanStart() {
    XCTAssertTrue(
      HomeSessionLifecycle.canStart(
        viewIsVisible: true,
        navigationIsAtRoot: true,
        initialLoadIsAllowed: true
      )
    )
  }

  func testOpaqueTokenDumpIsRejectedButBase64ImageStaysPublishable() {
    let blob = "sbkimdm1:" + String(repeating: "Ab3+/xyzQW", count: 12)
    XCTAssertFalse(TextNoteFeedPolicy.accepts(content: blob))

    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
    XCTAssertNotNil(InlineNoteImage.match(in: png))
    XCTAssertTrue(TextNoteFeedPolicy.accepts(content: png))
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(content: png.enumerated().map { index, character in
        index > 0 && index.isMultiple(of: 40) ? "\n\(character)" : String(character)
      }.joined())
    )
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(
        content: "See https://example.com/" + String(repeating: "a", count: 120)
      )
    )
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(content: "nevent1" + String(repeating: "qqp", count: 40))
    )
    XCTAssertTrue(TextNoteFeedPolicy.accepts(content: String(repeating: "hola mundo ", count: 20)))
  }

  func testMachineReadableDocumentIsRejectedWithoutHidingHumanText() {
    let payload = """
      {"type":"zone_presence","zone":"7gS9HiiyJAlzX6DpcYoq","devicePk":"0f92","swarm":"70.162.9.155:4040","role":"gateway","relays":["ws://10.0.30.44:7447"],"hostPlatform":"linux","serviceVersion":"0.1.3"}
      """

    XCTAssertFalse(TextNoteFeedPolicy.accepts(content: payload))
    XCTAssertFalse(
      TextNoteFeedPolicy.accepts(
        content: """
          ```json
          {"type":"zone_presence","role":"gateway"}
          ```
          """
      )
    )
    XCTAssertFalse(TextNoteFeedPolicy.accepts(content: #"["ws://10.0.30.44:7447","wss://relay.example"]"#))
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(
        content: #"El dijo "no" y ella respondió "sí", y después {esto} no es un evento."#
      )
    )
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(
        content: "Mirá este payload:\n{\"type\":\"zone_presence\",\"role\":\"gateway\"}"
      )
    )
    XCTAssertTrue(TextNoteFeedPolicy.accepts(content: "\"just a thought\""))
    XCTAssertTrue(TextNoteFeedPolicy.accepts(content: "{not json"))
  }

  func testTechnicalRosterEnvelopeIsRejectedWithoutHidingHumanText() {
    let payload = String(repeating: "a1", count: 96)

    XCTAssertFalse(
      TextNoteFeedPolicy.accepts(content: "channel:__roster\n\(payload)")
    )
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(content: "I saw channel:__roster in a debug log")
    )
    XCTAssertTrue(
      TextNoteFeedPolicy.accepts(content: "channel:__roster\nnot-an-encrypted-payload")
    )
  }

  func testNetworkFeedRejectsMarkedAndLegacyReplies() throws {
    let rootID = String(repeating: "b", count: 64)
    let markedReply = try textNoteEvent(
      id: "1",
      tags: [["e", rootID, "", "root"]]
    )
    let legacyReply = try textNoteEvent(
      id: "2",
      tags: [["e", rootID]]
    )

    XCTAssertNil(FeedItem(networkEvent: markedReply))
    XCTAssertNil(FeedItem(networkEvent: legacyReply))
    XCTAssertNotNil(FeedItem(networkEvent: markedReply, includeReplies: true))
    XCTAssertNotNil(FeedItem(networkEvent: legacyReply, includeReplies: true))
  }

  func testBareRepostRemainsVisibleAsTypedOriginalReference() throws {
    let repostID = String(repeating: "6", count: 64)
    let reposter = String(repeating: "a", count: 64)
    let originalID = String(repeating: "b", count: 64)
    let originalAuthor = String(repeating: "c", count: 64)
    let relayHint = "wss://author.example.com"
    let object: [String: Any] = [
      "id": repostID,
      "pubkey": reposter,
      "created_at": 1_700_000_000,
      "kind": 6,
      "tags": [
        ["e", originalID, relayHint],
        ["p", originalAuthor],
      ],
      "content": "",
      "sig": String(repeating: "0", count: 128),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    let event = try JSONDecoder().decode(Event.self, from: data)

    let item = try XCTUnwrap(FeedItem(networkEvent: event))

    XCTAssertEqual(item.id, repostID)
    XCTAssertEqual(item.eventId, originalID)
    XCTAssertEqual(item.pubkey, originalAuthor)
    XCTAssertEqual(item.repost?.publicKey, reposter)
    XCTAssertEqual(item.unresolvedRepostReference?.id, originalID)
    XCTAssertEqual(item.unresolvedRepostReference?.publicKey, originalAuthor)
    XCTAssertEqual(item.unresolvedRepostReference?.kind, 1)
    XCTAssertEqual(item.unresolvedRepostReference?.relayHints, [relayHint])

    let storedShell = RRepost(
      eventId: repostID,
      publicKey: reposter,
      createdAt: Date(timeIntervalSince1970: 1_700_000_000),
      targetEventId: originalID,
      targetPublicKey: originalAuthor
    )
    let restored = try XCTUnwrap(FeedItem(repost: storedShell))
    XCTAssertEqual(restored.id, repostID)
    XCTAssertEqual(restored.unresolvedRepostReference?.id, originalID)
    XCTAssertEqual(restored.unresolvedRepostReference?.publicKey, originalAuthor)
  }

  @MainActor
  func testBareRepostPersistenceLinksResolvedOriginalInPlace() async throws {
    let schema = Schema([
      RTextNote.self, RRepost.self, RUserProfile.self, RContactList.self,
      RFollowNotification.self, RReaction.self, RZapReceipt.self, RThreadEvent.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let repostID = String(repeating: "6", count: 64)
    let reposter = String(repeating: "a", count: 64)
    let originalID = String(repeating: "b", count: 64)
    let originalAuthor = String(repeating: "c", count: 64)

    func eventData(
      id: String,
      publicKey: String,
      kind: Int,
      tags: [[String]],
      content: String
    ) throws -> Data {
      let object: [String: Any] = [
        "id": id,
        "pubkey": publicKey,
        "created_at": 1_700_000_000,
        "kind": kind,
        "tags": tags,
        "content": content,
        "sig": String(repeating: "0", count: 128),
      ]
      let encoded = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
      let event = try JSONDecoder().decode(Event.self, from: encoded)
      return try JSONEncoder().encode(event)
    }

    let repostData = try eventData(
      id: repostID,
      publicKey: reposter,
      kind: 6,
      tags: [["e", originalID], ["p", originalAuthor]],
      content: ""
    )
    let shellResult = await persistence.ingest(
      RelayPersistenceBatch(
        profileEvents: [],
        textNoteEvents: [],
        repostEvents: [RelayPersistenceEvent(encodedEvent: repostData, origin: .liveRelay)],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [],
        threadActivityEvents: [],
        profileFetchedTextNoteIDs: []
      )
    )

    XCTAssertNil(shellResult.errorDescription)
    XCTAssertEqual(shellResult.textNoteSummaries.first?.id, repostID)
    XCTAssertEqual(shellResult.textNoteSummaries.first?.unresolvedRepostReference?.id, originalID)
    var storedReposts = try ModelContext(container).fetch(FetchDescriptor<RRepost>())
    XCTAssertEqual(storedReposts.count, 1)
    XCTAssertNil(storedReposts.first?.targetTextNote)

    let originalData = try eventData(
      id: originalID,
      publicKey: originalAuthor,
      kind: 1,
      tags: [],
      content: "Resolved original"
    )
    let resolvedResult = await persistence.ingest(
      RelayPersistenceBatch(
        profileEvents: [],
        textNoteEvents: [
          RelayPersistenceEvent(encodedEvent: originalData, origin: .historicalRelay)
        ],
        repostEvents: [
          RelayPersistenceEvent(encodedEvent: repostData, origin: .historicalRelay)
        ],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [],
        threadActivityEvents: [],
        profileFetchedTextNoteIDs: []
      )
    )

    XCTAssertNil(resolvedResult.errorDescription)
    let resolvedSummary = try XCTUnwrap(
      resolvedResult.textNoteSummaries.first(where: { $0.id == repostID })
    )
    XCTAssertNil(resolvedSummary.unresolvedRepostReference)
    XCTAssertEqual(resolvedSummary.content, "Resolved original")
    storedReposts = try ModelContext(container).fetch(FetchDescriptor<RRepost>())
    XCTAssertEqual(storedReposts.first?.targetTextNote?.eventId, originalID)
  }

  func testProfileFeedFiltersExposeAllAndSeparateNotesRepliesRepostsAndMentions() {
    let post = item("post", at: 4)
    let reply = feedItem("reply", at: 3, replyTo: String(repeating: "a", count: 64))
    let repost = feedItem(
      "repost",
      at: 2,
      repost: FeedRepost(
        eventId: "repost-event",
        publicKey: "actor",
        createdAt: Date(timeIntervalSince1970: 2),
        createdAtTimestamp: 2
      )
    )
    let mention = feedItem(
      "mention",
      at: 1,
      tags: [NostrTag(id: "p", values: [String(repeating: "b", count: 64)])]
    )

    XCTAssertTrue(ProfileFeedFilter.posts.matches(post))
    XCTAssertTrue(ProfileFeedFilter.replies.matches(reply))
    XCTAssertTrue(ProfileFeedFilter.reposts.matches(repost))
    XCTAssertTrue(ProfileFeedFilter.mentions.matches(mention))

    let items = [post, reply, repost, mention]
    XCTAssertEqual(items.filter(ProfileFeedFilter.all.matches).count, items.count)

    for filter in [
      ProfileFeedFilter.posts,
      .replies,
      .reposts,
      .mentions,
    ] {
      XCTAssertEqual([post, reply, repost, mention].filter(filter.matches).count, 1)
    }
  }

  func testEventMentionAndQuoteRemainEligibleForFeed() throws {
    let targetID = String(repeating: "b", count: 64)
    let eventMention = try textNoteEvent(
      id: "3",
      tags: [["e", targetID, "", "mention"]]
    )
    let quote = try textNoteEvent(
      id: "4",
      tags: [["q", targetID]]
    )

    XCTAssertNotNil(FeedItem(networkEvent: eventMention))
    XCTAssertNotNil(FeedItem(networkEvent: quote))
  }

  func testPersistedReplySummaryIsNotEligibleForFeed() {
    let summary = PersistedTextNoteSummary(
      eventId: String(repeating: "1", count: 64),
      publicKey: String(repeating: "a", count: 64),
      content: "A reply",
      createdAt: Date(),
      replyEventId: String(repeating: "b", count: 64)
    )

    let item = FeedItem(summary: summary)
    XCTAssertTrue(item.isReply)
    XCTAssertFalse(item.isEligibleForFeed)
  }

  @MainActor
  func testStoredNotesKeepTheReplyContextOfTheirParent() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let parent = String(repeating: "b", count: 64)
    let parentAuthor = String(repeating: "c", count: 64)
    let hint = "wss://relay.example.com"
    let object: [String: Any] = [
      "id": String(repeating: "e", count: 64),
      "pubkey": String(repeating: "d", count: 64),
      "created_at": 1_700_000_000,
      "kind": 1,
      "tags": [["e", parent, hint, "reply", parentAuthor], ["p", parentAuthor], ["t", "nostr"]],
      "content": "Same",
      "sig": String(repeating: "0", count: 128),
    ]
    let event = try JSONDecoder().decode(
      Event.self,
      from: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    )

    // Through the store and back: the answered note keeps its author and hint.
    let context = ModelContext(container)
    context.insert(RTextNote.create(with: event))
    try context.save()
    let eventID = event.id
    let stored = try XCTUnwrap(
      ModelContext(container).fetch(
        FetchDescriptor<RTextNote>(predicate: #Predicate { $0.eventId == eventID })
      ).first
    )
    XCTAssertEqual(stored.eventTags, [NostrTag(id: "e", values: [parent, hint, "reply", parentAuthor])])
    let reference = ThreadReplyContext(feedItem: FeedItem(textNote: stored))?.parentEventReference
    XCTAssertEqual(reference?.id, parent)
    XCTAssertEqual(reference?.publicKey, parentAuthor)
    XCTAssertEqual(reference?.relayHints, [hint])

    // A note stored before its tags were kept gets them when it arrives again.
    let older = RTextNote(
      eventId: "older",
      publicKey: event.publicKey,
      content: "Same",
      createdAt: Date(),
      replyEventId: parent
    )
    XCTAssertNil(ThreadReplyContext(feedItem: FeedItem(textNote: older))?.parentAuthorPublicKey)
    older.backfillEventTags(from: event)
    XCTAssertEqual(
      ThreadReplyContext(feedItem: FeedItem(textNote: older))?.parentAuthorPublicKey,
      parentAuthor
    )
  }

  @MainActor
  func testCachedFeedKeepsReplyStoredButOmitsItFromTimeline() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let now = Date()
    let rootID = String(repeating: "b", count: 64)

    context.insert(
      RTextNote(
        eventId: "reply",
        publicKey: String(repeating: "a", count: 64),
        content: "A reply",
        createdAt: now,
        rootEventId: rootID,
        replyEventId: rootID
      )
    )
    context.insert(
      RTextNote(
        eventId: "root",
        publicKey: String(repeating: "c", count: 64),
        content: "A root post",
        createdAt: now.addingTimeInterval(-1)
      )
    )
    try context.save()

    let items = HomeFeedController.cachedItems(
      in: container,
      scope: .global,
      through: now,
      limit: 12,
      fetchLimit: 96,
      store: emptyStore
    )

    XCTAssertEqual(items.map(\.id), ["root"])
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RTextNote>()), 2)
  }

  @MainActor
  func testWaitingPostsAreReadBackFromTheCacheWithTheScopeRules() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let now = Date()
    let rootID = String(repeating: "b", count: 64)

    context.insert(
      RTextNote(eventId: "waiting", publicKey: String(repeating: "a", count: 64), content: "New post", createdAt: now)
    )
    context.insert(
      RTextNote(
        eventId: "waiting-reply",
        publicKey: String(repeating: "a", count: 64),
        content: "A reply",
        createdAt: now,
        rootEventId: rootID,
        replyEventId: rootID
      )
    )
    context.insert(
      RTextNote(eventId: "other", publicKey: String(repeating: "c", count: 64), content: "Not waiting", createdAt: now)
    )
    try context.save()

    let items = HomeFeedController.cachedItems(
      in: container,
      scope: .global,
      ids: ["waiting", "waiting-reply", "missing"],
      store: emptyStore
    )

    XCTAssertEqual(items.map(\.id), ["waiting"])
  }

  func testRelaySocketsNeverNegotiateCompression() throws {
    let url = try XCTUnwrap(URL(string: "wss://relay.example.com"))
    let request = URLRequest.nostrRelayWebSocket(url)

    XCTAssertEqual(request.url, url)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-WebSocket-Extensions"), "")
  }

  @MainActor
  func testProfileCacheIncludesAuthoredReplies() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let publicKey = String(repeating: "a", count: 64)
    let rootID = String(repeating: "b", count: 64)

    context.insert(
      RTextNote(
        eventId: "profile-reply",
        publicKey: publicKey,
        content: "An authored reply",
        createdAt: Date(),
        rootEventId: rootID,
        replyEventId: rootID
      )
    )
    try context.save()

    let profileItems = HomeFeedController.cachedItems(
      in: container,
      scope: .profile(pubkey: publicKey),
      through: Date().addingTimeInterval(1),
      limit: 12,
      fetchLimit: 96,
      store: emptyStore
    )
    let globalItems = HomeFeedController.cachedItems(
      in: container,
      scope: .global,
      through: Date().addingTimeInterval(1),
      limit: 12,
      fetchLimit: 96,
      store: emptyStore
    )

    XCTAssertEqual(profileItems.map(\.id), ["profile-reply"])
    XCTAssertTrue(globalItems.isEmpty)
  }

  @MainActor
  func testProfileCacheFiltersByAuthorBeforeApplyingFetchLimit() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let targetPublicKey = String(repeating: "a", count: 64)
    let now = Date()

    context.insert(
      RTextNote(
        eventId: "target-note",
        publicKey: targetPublicKey,
        content: "profile note",
        createdAt: now.addingTimeInterval(-1_000)
      )
    )

    for index in 0..<320 {
      context.insert(
        RTextNote(
          eventId: "global-\(index)",
          publicKey: String(repeating: "b", count: 64),
          content: "global note",
          createdAt: now.addingTimeInterval(TimeInterval(-index))
        )
      )
    }
    try context.save()

    let items = HomeFeedController.cachedItems(
      in: container,
      scope: .profile(pubkey: targetPublicKey),
      through: now,
      limit: 12,
      fetchLimit: 288,
      store: emptyStore
    )

    XCTAssertEqual(items.map(\.id), ["target-note"])
  }

  @MainActor
  func testCachedFeedOmitsTechnicalRosterEnvelopes() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let now = Date()
    let payload = String(repeating: "ef", count: 96)

    context.insert(
      RTextNote(
        eventId: "technical-note",
        publicKey: String(repeating: "a", count: 64),
        content: "channel:__roster\n\(payload)",
        createdAt: now
      )
    )
    context.insert(
      RTextNote(
        eventId: "human-note",
        publicKey: String(repeating: "b", count: 64),
        content: "hello",
        createdAt: now.addingTimeInterval(-1)
      )
    )
    try context.save()

    let items = HomeFeedController.cachedItems(
      in: container,
      scope: .global,
      through: now,
      limit: 12,
      fetchLimit: 96,
      store: emptyStore
    )

    XCTAssertEqual(items.map(\.id), ["human-note"])
  }

  @MainActor
  func testTechnicalRosterCachePruneRemovesOnlyMachineEnvelopes() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let payload = String(repeating: "42", count: 96)

    context.insert(
      RTextNote(
        eventId: "technical-note",
        publicKey: String(repeating: "a", count: 64),
        content: "channel:__roster\n\(payload)",
        createdAt: Date()
      )
    )
    context.insert(
      RTextNote(
        eventId: "human-note",
        publicKey: String(repeating: "b", count: 64),
        content: "channel:__roster\nthis is a human-readable note",
        createdAt: Date()
      )
    )
    try context.save()

    let persistence = RelayPersistenceActor(modelContainer: container)
    let firstPruneCount = await persistence.pruneTechnicalTransportTextNotes()
    let secondPruneCount = await persistence.pruneTechnicalTransportTextNotes()
    XCTAssertEqual(firstPruneCount, 1)
    XCTAssertEqual(secondPruneCount, 0)

    let remainingNotes = try ModelContext(container).fetch(FetchDescriptor<RTextNote>())
    XCTAssertEqual(remainingNotes.map(\.eventId), ["human-note"])
  }

  @MainActor
  func testProfileInitialPageMergesCachedAndRelayItemsWithoutGapsOrDuplicates() {
    let cachedItems = [
      item("newest", at: 50),
      item("cached-older", at: 20),
      item("isolated-stale-cache", at: 1),
    ]
    let relayItems = [
      item("newest", at: 50),
      item("missing-newer", at: 40),
      item("missing-middle", at: 30),
      item("cached-older", at: 20),
      item("oldest", at: 10),
    ]

    let presentation = HomeFeedController.initialPagePresentation(
      cachedItems: cachedItems,
      relayItems: relayItems,
      visibleLimit: 3,
      bufferLimit: 2
    )

    XCTAssertEqual(
      presentation.visibleItems.map(\.id),
      ["newest", "missing-newer", "missing-middle"]
    )
    XCTAssertEqual(
      presentation.bufferedItems.map(\.id),
      ["cached-older", "oldest"]
    )
    XCTAssertFalse(
      presentation.bufferedItems.contains { $0.id == "isolated-stale-cache" }
    )
  }

  @MainActor
  func testProfileInitialPageKeepsCachedItemsWhenRelayIsUnavailable() {
    let presentation = HomeFeedController.initialPagePresentation(
      cachedItems: [item("cached", at: 20), item("older", at: 10)],
      relayItems: [],
      visibleLimit: 1,
      bufferLimit: 1
    )

    XCTAssertEqual(presentation.visibleItems.map(\.id), ["cached"])
    XCTAssertEqual(presentation.bufferedItems.map(\.id), ["older"])
  }

  @MainActor
  func testFollowersArePagedThroughARelayAndReportedPageByPage() throws {
    let schema = Schema([
      RTextNote.self, RRepost.self, RUserProfile.self, RContactList.self, RFollowNotification.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com",
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    let target = String(repeating: "c", count: 64)
    var reports: [(count: Int, isFinished: Bool)] = []
    relay.onFollowersPage = { owner, _, publicKeys, isFinished in
      XCTAssertEqual(owner, target)
      reports.append((publicKeys.count, isFinished))
    }
    func followersSubscription() -> Subscription? {
      relay.contactListSubs.first { $0.subType == "followedBy" }?.subscription
    }
    func deliverPage(followers: [(follower: Int, createdAt: Int)]) throws {
      let subscriptionID = try XCTUnwrap(followersSubscription()?.id)
      for (follower, createdAt) in followers {
        let event = """
          ["EVENT","\(subscriptionID)",{"id":"\(String(format: "%064x", follower * 1_000 + createdAt))",\
          "pubkey":"\(String(format: "%064x", follower))","created_at":\(createdAt),"kind":3,\
          "tags":[["p","\(target)"]],"content":"","sig":"\(String(repeating: "0", count: 128))"}]
          """
        relay.parse(try RelayMessage(text: event))
      }
      relay.parse(try RelayMessage(text: #"["EOSE","\#(subscriptionID)"]"#))
    }

    let since = Date(timeIntervalSince1970: 50)
    relay.subscribeContactList(
      forPublicKey: target,
      followers: NostrRelay.FollowersRequest(since: since)
    )
    XCTAssertEqual(followersSubscription()?.filters.first?.since?.timestamp, 50)

    try deliverPage(followers: [(1, 300), (2, 200), (3, 100)])
    XCTAssertEqual(followersSubscription()?.filters.first?.until?.timestamp, 100)
    XCTAssertEqual(followersSubscription()?.filters.first?.since?.timestamp, 50)

    relay.subscribeContactList(forPublicKey: target, followers: nil)
    XCTAssertNotNil(followersSubscription(), "Refreshing the follow list keeps the scan running")

    try deliverPage(followers: [(3, 100), (4, 90)])
    try deliverPage(followers: [(4, 90)])
    XCTAssertNil(followersSubscription())
    XCTAssertEqual(reports.map(\.count), [3, 4, 4])
    XCTAssertEqual(reports.map(\.isFinished), [false, false, true])
  }

  @MainActor
  func testPullRefreshArmsOnlyUnderAFingerAndRefreshesOncePerRelease() async {
    let pullRefresh = FeedPullRefresh()

    pullRefresh.updatePull(distance: 36, isTracking: true)
    XCTAssertEqual(pullRefresh.progress, 0.5)
    XCTAssertFalse(pullRefresh.dragEnded())

    pullRefresh.updatePull(distance: 90, isTracking: false)
    XCTAssertEqual(pullRefresh.progress, 1)
    XCTAssertFalse(pullRefresh.isArmed, "Bouncing past the trigger does not arm it")

    pullRefresh.updatePull(distance: 90, isTracking: true)
    XCTAssertTrue(pullRefresh.dragEnded())

    var refreshCount = 0
    let finished = expectation(description: "refresh finished")
    pullRefresh.refresh {
      refreshCount += 1
      finished.fulfill()
    }
    pullRefresh.refresh { refreshCount += 1 }
    XCTAssertTrue(pullRefresh.isRefreshing)
    XCTAssertFalse(pullRefresh.isArmed)

    await fulfillment(of: [finished], timeout: 1)
    await Task.yield()
    XCTAssertEqual(refreshCount, 1)
    XCTAssertFalse(pullRefresh.isRefreshing)
  }

  func testFollowersAreRescannedWeeklyAndOtherwiseFetchedIncrementally() {
    let now = Date(timeIntervalSince1970: 10_000_000)
    let minute: TimeInterval = 60
    let day: TimeInterval = 24 * 60 * minute

    XCTAssertEqual(FollowerRefreshPlan.plan(refreshedAt: nil, fullScanAt: nil, now: now, force: false), .full)
    XCTAssertEqual(
      FollowerRefreshPlan.plan(refreshedAt: now, fullScanAt: now - 8 * day, now: now, force: false),
      .full
    )
    XCTAssertEqual(
      FollowerRefreshPlan.plan(refreshedAt: now - 5 * minute, fullScanAt: now - day, now: now, force: false),
      .skip
    )
    XCTAssertEqual(
      FollowerRefreshPlan.plan(refreshedAt: now - 5 * minute, fullScanAt: now - day, now: now, force: true),
      .incremental(since: now - 15 * minute)
    )
    XCTAssertEqual(
      FollowerRefreshPlan.plan(refreshedAt: now - 2 * day, fullScanAt: now - 3 * day, now: now, force: false),
      .incremental(since: now - 2 * day - 10 * minute)
    )
  }

  func testFollowerRefreshCompletesOnceEveryRelayFinishes() {
    var session = FollowerRefreshSession(
      startedAt: Date(),
      isFullScan: true,
      relayURLs: ["wss://one", "wss://two"]
    )

    session.record(["a", "b"], from: "wss://one", isFinished: false)
    session.record(["b", "c"], from: "wss://two", isFinished: true)
    XCTAssertFalse(session.isComplete)

    session.record(["a", "b", "d"], from: "wss://one", isFinished: true)
    XCTAssertTrue(session.isComplete)
    XCTAssertEqual(session.publicKeys, ["a", "b", "c", "d"])
  }

  func testContactListDistinguishesUnknownFromResolvedEmptyLists() {
    let contactList = RContactList.createEmpty(withPublicKey: "owner")

    XCTAssertFalse(contactList.hasResolvedFollowing)
    XCTAssertFalse(contactList.hasResolvedFollowers)

    contactList.followingRefreshedAt = Date()
    contactList.followedByRefreshedAt = Date()

    XCTAssertTrue(contactList.hasResolvedFollowing)
    XCTAssertTrue(contactList.hasResolvedFollowers)
    XCTAssertEqual(contactList.visibleFollowingCount, 0)
    XCTAssertEqual(contactList.visibleFollowedByCount, 0)
  }

  @MainActor
  func testFollowerCandidatesPublishKeysAndCountTogether() throws {
    let schema = Schema([RUserProfile.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let contactList = RContactList.createEmpty(withPublicKey: "owner")
    context.insert(contactList)

    contactList.mergeFollowerCandidates(["b", "a"], in: context)

    XCTAssertEqual(contactList.effectiveFollowedByPublicKeys, ["a", "b"])
    XCTAssertEqual(contactList.visibleFollowedByCount, 2)
    XCTAssertTrue(contactList.hasResolvedFollowers)

    contactList.mergeFollowerCandidates(["c", "a"], in: context)

    XCTAssertEqual(contactList.effectiveFollowedByPublicKeys, ["a", "b", "c"])
    XCTAssertEqual(contactList.visibleFollowedByCount, 3)

    // Candidates are a lower bound until a scan completes.
    XCTAssertTrue(contactList.isFollowersCountPartial)
    contactList.followedByRefreshedAt = Date()
    XCTAssertFalse(contactList.isFollowersCountPartial)
  }

  @MainActor
  func testFollowNotificationsPersistOneRelationshipWithoutKind3Payload() async throws {
    let schema = Schema([
      RTextNote.self, RRepost.self, RUserProfile.self, RContactList.self,
      RFollowNotification.self, RReaction.self, RZapReceipt.self, RThreadEvent.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let follower = String(repeating: "b", count: 64)
    let target = String(repeating: "a", count: 64)
    let eventID = String(repeating: "f", count: 64)
    let createdAt = Date(timeIntervalSince1970: 1_700_000_000)

    let result = await persistence.ingest(
      RelayPersistenceBatch(
        profileEvents: [],
        textNoteEvents: [],
        repostEvents: [],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [
          RelayFollowPersistenceEvent(
            eventID: eventID,
            followerPublicKey: follower,
            targetPublicKey: target,
            createdAt: createdAt
          )
        ],
        threadActivityEvents: [],
        profileFetchedTextNoteIDs: []
      )
    )

    XCTAssertNil(result.errorDescription)
    XCTAssertEqual(result.activityItems.map(\.kind), [.follow])
    XCTAssertEqual(result.activityItems.first?.actorPublicKey, follower)
    XCTAssertEqual(
      result.activityItems.first?.id,
      ActivityItem.followRelationshipID(
        followerPublicKey: follower,
        targetPublicKey: target
      )
    )
    XCTAssertEqual(result.activityItems.first?.context, "Follows you")

    var stored = try ModelContext(container).fetch(FetchDescriptor<RFollowNotification>())
    XCTAssertEqual(
      stored.map(\.eventId),
      [ActivityItem.followRelationshipID(followerPublicKey: follower, targetPublicKey: target)]
    )
    XCTAssertEqual(stored.map(\.sourceEventId), [eventID])
    XCTAssertEqual(stored.first?.followerPublicKey, follower)
    XCTAssertEqual(stored.first?.targetPublicKey, target)

    let newerEventID = String(repeating: "e", count: 64)
    let newerDate = createdAt.addingTimeInterval(60)
    let newerResult = await persistence.ingest(
      RelayPersistenceBatch(
        profileEvents: [],
        textNoteEvents: [],
        repostEvents: [],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [
          RelayFollowPersistenceEvent(
            eventID: eventID,
            followerPublicKey: follower,
            targetPublicKey: target,
            createdAt: createdAt
          ),
          RelayFollowPersistenceEvent(
            eventID: newerEventID,
            followerPublicKey: follower,
            targetPublicKey: target,
            createdAt: newerDate
          )
        ],
        threadActivityEvents: [],
        profileFetchedTextNoteIDs: []
      )
    )

    XCTAssertEqual(newerResult.activityItems.first?.id, result.activityItems.first?.id)
    stored = try ModelContext(container).fetch(FetchDescriptor<RFollowNotification>())
    XCTAssertEqual(stored.count, 1)
    XCTAssertEqual(
      stored.first?.eventId,
      ActivityItem.followRelationshipID(followerPublicKey: follower, targetPublicKey: target)
    )
    XCTAssertEqual(stored.first?.sourceEventId, newerEventID)
    XCTAssertEqual(stored.first?.createdAt, newerDate)
  }

  @MainActor
  func testFollowPersistenceScopesOneKind3ToEachStoredTarget() async throws {
    let schema = Schema([
      RTextNote.self, RRepost.self, RUserProfile.self, RContactList.self,
      RFollowNotification.self, RReaction.self, RZapReceipt.self, RThreadEvent.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let follower = String(repeating: "b", count: 64)
    let firstTarget = String(repeating: "a", count: 64)
    let secondTarget = String(repeating: "c", count: 64)
    let sourceEventID = String(repeating: "f", count: 64)

    let result = await persistence.ingest(
      RelayPersistenceBatch(
        profileEvents: [],
        textNoteEvents: [],
        repostEvents: [],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [firstTarget, secondTarget].map {
          RelayFollowPersistenceEvent(
            eventID: sourceEventID,
            followerPublicKey: follower,
            targetPublicKey: $0,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
          )
        },
        threadActivityEvents: [],
        profileFetchedTextNoteIDs: []
      )
    )

    XCTAssertNil(result.errorDescription)
    XCTAssertEqual(result.activityItems.count, 2)
    let stored = try ModelContext(container).fetch(FetchDescriptor<RFollowNotification>())
    XCTAssertEqual(stored.count, 2)
    XCTAssertEqual(Set(stored.map(\.sourceEventId)), [sourceEventID])
    XCTAssertEqual(
      Set(stored.map(\.eventId)),
      Set([firstTarget, secondTarget].map {
        ActivityItem.followRelationshipID(followerPublicKey: follower, targetPublicKey: $0)
      })
    )
  }

  func testSectionSwipeCommitsByDistanceOrSpeedAndCancelsOnAFlickBack() {
    let width: CGFloat = 400
    XCTAssertEqual(FeedSectionPaging.step(translation: -130, velocity: 0, width: width), 1, "Far enough left goes to the next")
    XCTAssertEqual(FeedSectionPaging.step(translation: 130, velocity: 0, width: width), -1)
    XCTAssertEqual(FeedSectionPaging.step(translation: -40, velocity: 0, width: width), 0, "A short swipe stays")
    XCTAssertEqual(FeedSectionPaging.step(translation: -40, velocity: -900, width: width), 1, "A fast flick commits")
    XCTAssertEqual(FeedSectionPaging.step(translation: -200, velocity: 900, width: width), 0, "A flick back cancels")
  }

  func testSectionSwipeResistsPastTheEndsAndLabelsFadeWithDistance() {
    XCTAssertEqual(FeedSectionPaging.shownTranslation(100, hasPrevious: false, hasNext: true), 25)
    XCTAssertEqual(FeedSectionPaging.shownTranslation(-100, hasPrevious: false, hasNext: true), -100)
    XCTAssertEqual(FeedSectionPaging.labelOpacity(distance: 0), 1)
    XCTAssertLessThan(FeedSectionPaging.labelOpacity(distance: 1), 0.5)
    XCTAssertGreaterThan(FeedSectionPaging.labelOpacity(distance: 2), 0)
  }

  func testIncomingSectionStaysExactlyBesideTheSelectedPage() {
    let width: CGFloat = 400
    XCTAssertEqual(FeedSectionPaging.incomingOffset(translation: -200, width: width), 200)
    XCTAssertEqual(FeedSectionPaging.incomingOffset(translation: -width, width: width), 0)
    XCTAssertEqual(FeedSectionPaging.incomingOffset(translation: 200, width: width), -200)
    XCTAssertEqual(FeedSectionPaging.incomingOffset(translation: width, width: width), 0)
  }

  func testSelectorCentersTheSelectedLabelAndSlidesBetweenLabels() {
    let centers = FeedSectionPaging.centers(widths: [60, 40, 80], spacing: 20)
    XCTAssertEqual(centers, [30, 100, 180])
    XCTAssertEqual(FeedSectionPaging.rowWidth(widths: [60, 40, 80], spacing: 20), 220)
    XCTAssertEqual(FeedSectionPaging.center(at: 1, in: centers), 100)
    XCTAssertEqual(FeedSectionPaging.center(at: 1.5, in: centers), 140, "Halfway through a swipe")
    XCTAssertEqual(FeedSectionPaging.center(at: -0.3, in: centers), 30, "Past the first label stays on it")
  }

  func testIncomingSectionBlurClearsWithTheSwipe() {
    XCTAssertEqual(FeedSectionPaging.incomingBlur(progress: 0), FeedSectionPaging.maximumBlur)
    XCTAssertEqual(FeedSectionPaging.incomingBlur(progress: 0.5), FeedSectionPaging.maximumBlur / 2)
    XCTAssertEqual(FeedSectionPaging.incomingBlur(progress: 1), 0)
  }

  func testHomeFeedPresentationCacheIsBoundedAndKeepsRecentlyUsedScopes() {
    let crew = FeedScope.crew(pubkeys: ["crew"])
    let verse = FeedScope.verse(authors: [], hashtags: ["swift"])
    var cache = HomeFeedPresentationCache<String>(capacity: 2)

    cache.store("global", for: .global)
    cache.store("crew", for: crew)
    XCTAssertEqual(cache.value(for: .global), "global")

    cache.store("verse", for: verse)

    XCTAssertEqual(cache.count, 2)
    XCTAssertNil(cache.value(for: crew))
    XCTAssertEqual(cache.value(for: .global), "global")
    XCTAssertEqual(cache.value(for: verse), "verse")
  }

  func testHomeFeedBootstrapQueueRunsOneRequestAndKeepsOnlyLatestPendingScope() {
    let crew = FeedScope.crew(pubkeys: ["crew"])
    let verse = FeedScope.verse(authors: [], hashtags: ["swift"])
    var queue = HomeFeedBootstrapQueue()

    XCTAssertTrue(queue.request(.global))
    XCTAssertFalse(queue.request(crew))
    XCTAssertFalse(queue.request(verse))
    XCTAssertEqual(queue.activeScope, .global)
    XCTAssertEqual(queue.pendingScope, verse)

    XCTAssertEqual(queue.completeActive(), verse)
    XCTAssertNil(queue.completeActive())
  }

  func testSectionPreviewsPrepareEachTargetOnceAndDropOtherSections() {
    let crew = FeedScope.crew(pubkeys: ["crew"])
    let verse = FeedScope.verse(authors: [], hashtags: ["swift"])
    var previews = HomeFeedSectionPreviews<String>()

    XCTAssertFalse(previews.setTargets([crew, verse]))
    XCTAssertEqual(previews.nextTarget, crew)
    previews.markPrepared(crew)
    XCTAssertTrue(previews.store(["a", "b", "c"], for: crew))
    XCTAssertEqual(previews.nextTarget, verse)
    previews.markPrepared(verse)
    XCTAssertNil(previews.nextTarget)

    // A section that is not a target keeps no page.
    XCTAssertFalse(previews.store(["x"], for: .global))
    XCTAssertNil(previews.page(for: .global))

    // Committing Crew makes Global and My Verse the targets: Crew's page is
    // dropped, My Verse stays prepared and Global is next.
    XCTAssertTrue(previews.setTargets([.global, verse]))
    XCTAssertNil(previews.page(for: crew))
    XCTAssertEqual(previews.nextTarget, .global)
  }

  func testSectionPreviewKeepsItsPlaceholderUntilItHasRows() {
    let crew = FeedScope.crew(pubkeys: ["crew"])
    var previews = HomeFeedSectionPreviews<String>()
    _ = previews.setTargets([crew])

    XCTAssertFalse(previews.store([], for: crew))
    XCTAssertNil(previews.page(for: crew))
    XCTAssertTrue(previews.store(["a"], for: crew))
    XCTAssertTrue(previews.store([], for: crew))
    XCTAssertNil(previews.page(for: crew))
  }

  func testSectionPreviewAsksTheRelaysOnlyBelowThreeSavedRows() {
    XCTAssertTrue(HomeFeedSectionPreviews<String>.needsRelayPage(savedRows: 0))
    XCTAssertTrue(HomeFeedSectionPreviews<String>.needsRelayPage(savedRows: 2))
    XCTAssertFalse(HomeFeedSectionPreviews<String>.needsRelayPage(savedRows: 3))
  }

  func testFeedScopeSelectsNotesOnlyWhenItsFilterNamesSomething() {
    XCTAssertTrue(FeedScope.global.selectsNotes)
    XCTAssertFalse(FeedScope.crew(pubkeys: []).selectsNotes)
    XCTAssertTrue(FeedScope.crew(pubkeys: ["a"]).selectsNotes)
    XCTAssertFalse(FeedScope.verse(authors: [], hashtags: []).selectsNotes)
    XCTAssertTrue(FeedScope.verse(authors: [], hashtags: ["swift"]).selectsNotes)
  }

  func testFollowActivityItemKeepsOnlyTheFollowerIdentity() {
    let follower = String(repeating: "b", count: 64)
    let target = String(repeating: "a", count: 64)
    let item = ActivityItem(
      followEventID: "event",
      followerPublicKey: follower,
      targetPublicKey: target,
      createdAt: Date(timeIntervalSince1970: 10)
    )

    XCTAssertEqual(item.kind, .follow)
    XCTAssertEqual(
      item.id,
      ActivityItem.followRelationshipID(
        followerPublicKey: follower,
        targetPublicKey: target
      )
    )
    XCTAssertEqual(item.context, "Follows you")
    XCTAssertEqual(item.route, .profile(publicKey: follower))
    XCTAssertFalse(item.showsTime, "A contact list's time is not when the follow happened")
  }

  func testFollowActivityCoalescesRepeatedKind3Versions() {
    let follower = String(repeating: "b", count: 64)
    let target = String(repeating: "a", count: 64)
    let older = ActivityItem(
      followEventID: "older",
      followerPublicKey: follower,
      targetPublicKey: target,
      createdAt: Date(timeIntervalSince1970: 10)
    )
    let newer = ActivityItem(
      followEventID: "newer",
      followerPublicKey: follower,
      targetPublicKey: target,
      createdAt: Date(timeIntervalSince1970: 20)
    )

    let coalesced = ActivityItem.coalescingFollowRelationships([older, newer])

    XCTAssertEqual(coalesced, [newer])
  }

  @MainActor
  func testGraphFollowListKeepsTheProtocolListWithoutMaterializingProfiles() throws {
    let schema = Schema([RUserProfile.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let owner = String(repeating: "a", count: 64)
    let followed = [String(repeating: "b", count: 64), String(repeating: "c", count: 64)]
    let list = RContactList.createEmpty(withPublicKey: owner)
    context.insert(list)
    let snapshot = NIP02FollowListSnapshot(
      eventID: String(repeating: "e", count: 64),
      publicKey: owner,
      createdAt: Date(timeIntervalSince1970: 1_000),
      tags: followed.map { EventTag(id: "p", otherInformation: $0, "", "") }
    )

    XCTAssertTrue(
      list.applyFollowingSnapshot(
        snapshot,
        refreshedAt: Date(timeIntervalSince1970: 2_000),
        in: context,
        materializesProfiles: false
      )
    )

    XCTAssertEqual(list.effectiveFollowingPublicKeys, followed)
    XCTAssertEqual(list.followingTags.count, followed.count)
    XCTAssertTrue(list.following.isEmpty)
    XCTAssertEqual(try context.fetchCount(FetchDescriptor<RUserProfile>()), 0)
  }

  func testAccountFollowingMatchesKeysWhateverTheirCase() {
    let followed = String(repeating: "b", count: 64)
    let following = AccountFollowing(ownerPublicKey: "owner", publicKeys: [followed.uppercased()])

    XCTAssertTrue(following.follows(followed))
    XCTAssertFalse(following.follows(String(repeating: "c", count: 64)))
    XCTAssertFalse(AccountFollowing(ownerPublicKey: "owner", publicKeys: nil).follows(followed))
  }

  @MainActor
  func testUnconfirmedFollowListIsStoredWithoutBeingMarkedChecked() throws {
    let schema = Schema([RUserProfile.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let owner = String(repeating: "a", count: 64)
    let followed = String(repeating: "b", count: 64)
    let list = RContactList.createEmpty(withPublicKey: owner)
    context.insert(list)
    let snapshot = NIP02FollowListSnapshot(
      eventID: String(repeating: "e", count: 64),
      publicKey: owner,
      createdAt: Date(timeIntervalSince1970: 1_000),
      tags: [EventTag(id: "p", otherInformation: followed, "", "")]
    )

    XCTAssertTrue(
      list.applyFollowingSnapshot(snapshot, refreshedAt: nil, in: context, materializesProfiles: false)
    )
    XCTAssertEqual(list.effectiveFollowingPublicKeys, [followed])
    XCTAssertNil(list.followingRefreshedAt)

    // The same version confirmed later marks it checked.
    let confirmedAt = Date(timeIntervalSince1970: 2_000)
    XCTAssertFalse(
      list.applyFollowingSnapshot(snapshot, refreshedAt: confirmedAt, in: context, materializesProfiles: false)
    )
    XCTAssertEqual(list.followingRefreshedAt, confirmedAt)
  }

  @MainActor
  func testFullScanDropsUnfollowersWhileIncrementalRefreshOnlyAdds() throws {
    let schema = Schema([RUserProfile.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let contactList = RContactList.createEmpty(withPublicKey: "owner")
    context.insert(contactList)
    let scanDate = Date(timeIntervalSince1970: 1_000)
    let laterDate = Date(timeIntervalSince1970: 2_000)

    contactList.applyFollowers(
      ["b", "a", "c"],
      replacingKnownFollowers: true,
      refreshedAt: scanDate,
      isFullScan: true,
      in: context
    )
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "b", "c"])
    XCTAssertEqual(contactList.followedByFullScanAt, scanDate)

    contactList.applyFollowers(
      ["d"],
      replacingKnownFollowers: false,
      refreshedAt: laterDate,
      isFullScan: false,
      in: context
    )
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "b", "c", "d"])
    XCTAssertEqual(contactList.followedByRefreshedAt, laterDate)
    XCTAssertEqual(contactList.followedByFullScanAt, scanDate)

    contactList.applyFollowers(
      ["c", "a", "e"],
      replacingKnownFollowers: true,
      refreshedAt: laterDate,
      isFullScan: true,
      in: context
    )
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "c", "e"])
    XCTAssertEqual(contactList.followedByCount, 3)
    XCTAssertEqual(contactList.followedBy.map(\.publicKey), ["a", "c", "e"])
  }

  func testNIP02SelectsNewestReplaceableEventAndLowestIDForTimestampTie() throws {
    let owner = String(repeating: "a", count: 64)
    let date = Date(timeIntervalSince1970: 1_000)
    let first = NIP02FollowListSnapshot(
      eventID: String(repeating: "2", count: 64),
      publicKey: owner,
      createdAt: date,
      tags: [EventTag(id: "p", otherInformation: String(repeating: "b", count: 64), "", "")]
    )
    let tieWinner = NIP02FollowListSnapshot(
      eventID: String(repeating: "1", count: 64),
      publicKey: owner,
      createdAt: date,
      tags: [EventTag(id: "p", otherInformation: String(repeating: "c", count: 64), "", "")]
    )
    let newer = NIP02FollowListSnapshot(
      eventID: String(repeating: "f", count: 64),
      publicKey: owner,
      createdAt: date.addingTimeInterval(1),
      tags: [EventTag(id: "p", otherInformation: String(repeating: "d", count: 64), "", "")]
    )

    XCTAssertEqual(NIP02FollowListSnapshot.newest(in: [first, tieWinner])?.eventID, tieWinner.eventID)
    XCTAssertEqual(NIP02FollowListSnapshot.newest(in: [newer, first, tieWinner])?.eventID, newer.eventID)
  }

  func testNIP02MutationPreservesCompleteListOrderAndMetadataBeyondProfileCache() throws {
    let existingKeys = (1...365).map { String(format: "%064x", $0) }
    var tags = existingKeys.map { EventTag(id: "p", otherInformation: $0, "", "") }
    tags[42] = EventTag(
      id: "p",
      otherInformation: existingKeys[42],
      "wss://relay.example",
      "friend"
    )
    let target = String(repeating: "f", count: 64)

    let draft = NIP02.followList(
      preserving: tags,
      targetPublicKey: target,
      shouldFollow: true
    )
    let keys = NIP02.publicKeys(from: draft.tags)

    XCTAssertEqual(keys.count, 366)
    XCTAssertEqual(Array(keys.prefix(365)), existingKeys)
    XCTAssertEqual(keys.last, target)
    XCTAssertEqual(
      draft.tags[42].otherInformation,
      [existingKeys[42], "wss://relay.example", "friend"]
    )
  }

  @MainActor
  func testOlderRelayResponseCannotOverwriteNewerFollowList() throws {
    let schema = Schema([RUserProfile.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let context = ModelContext(container)
    let owner = String(repeating: "a", count: 64)
    let list = RContactList.createEmpty(withPublicKey: owner)
    context.insert(list)
    let newerKeys = [String(repeating: "b", count: 64), String(repeating: "c", count: 64)]
    let newer = NIP02FollowListSnapshot(
      eventID: String(repeating: "2", count: 64),
      publicKey: owner,
      createdAt: Date(timeIntervalSince1970: 2_000),
      tags: newerKeys.map { EventTag(id: "p", otherInformation: $0, "", "") }
    )
    let older = NIP02FollowListSnapshot(
      eventID: String(repeating: "1", count: 64),
      publicKey: owner,
      createdAt: Date(timeIntervalSince1970: 1_000),
      tags: [EventTag(id: "p", otherInformation: String(repeating: "d", count: 64), "", "")]
    )

    XCTAssertTrue(list.applyFollowingSnapshot(newer, refreshedAt: Date(), in: context))
    XCTAssertFalse(list.applyFollowingSnapshot(older, refreshedAt: Date(), in: context))
    XCTAssertEqual(list.effectiveFollowingPublicKeys, newerKeys)
    XCTAssertEqual(list.followingCount, newerKeys.count)
  }

  func testCrewRelayQueriesChunkEveryFollowedAuthorWithoutDroppingAny() {
    let authors = Set((1...365).map { String(format: "%064x", $0) })
    let chunks = TextNoteFeedScope.authors(authors).relayAuthorChunks(maximumCount: 160)

    XCTAssertEqual(chunks.map(\.count), [160, 160, 45])
    XCTAssertEqual(Set(chunks.flatMap { $0 }), authors)
    XCTAssertEqual(
      AuthorOutboxFeed.authors(for: .crew(pubkeys: authors), allowsExternalRelayReads: false).count,
      authors.count
    )
  }

  @MainActor
  func testContactListRequestIsRetainedWhileRelayConnects() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com",
      modelContainer: container,
      persistenceActor: persistence,
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    let publicKey = String(repeating: "c", count: 64)

    XCTAssertFalse(relay.connected)
    relay.subscribeContactList(forPublicKey: publicKey)

    XCTAssertEqual(relay.contactListSubs.count, 2)
    XCTAssertEqual(Set(relay.contactListSubs.map(\.subType)), ["following", "followedBy"])

    relay.subscribeContactList(forPublicKey: publicKey)
    XCTAssertEqual(relay.contactListSubs.count, 2)
  }

  @MainActor
  func testDisconnectCompletesPendingTextNoteLookupExactlyOnce() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com",
      modelContainer: container,
      persistenceActor: persistence,
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    var completionCount = 0

    relay.subscribeTextNoteEvent(eventID: String(repeating: "a", count: 64)) { page in
      completionCount += 1
      XCTAssertTrue(page.items.isEmpty)
      // A dropped connection never claims the note does not exist.
      XCTAssertEqual(page.outcome, .failed)
    }

    relay.disconnect()
    relay.disconnect()

    XCTAssertEqual(completionCount, 1)
  }

  @MainActor
  func testStaleSocketEventsCannotReplaceCurrentConnectionState() throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com",
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    let current = RecordingRelayConnection(url: try XCTUnwrap(URL(string: "wss://current.example.com")))
    let stale = RecordingRelayConnection(url: try XCTUnwrap(URL(string: "wss://stale.example.com")))

    relay.connection = current
    relay.connected = false
    relay.isConnecting = true
    relay.shouldReconnect = true

    relay.handleSocketEvent(.opened, from: stale)
    XCTAssertFalse(relay.connected)
    XCTAssertTrue(relay.isConnecting)
    XCTAssertTrue(relay.connection === current)
    XCTAssertTrue(current.sentMessages.isEmpty)

    relay.handleSocketEvent(.closed(code: .abnormalClosure, reason: nil), from: stale)
    XCTAssertFalse(relay.connected)
    XCTAssertTrue(relay.isConnecting)
    XCTAssertTrue(relay.connection === current)

    relay.handleSocketEvent(.receiveFailed(URLError(.networkConnectionLost)), from: stale)
    XCTAssertFalse(relay.connected)
    XCTAssertTrue(relay.isConnecting)
    XCTAssertTrue(relay.connection === current)
    XCTAssertFalse(current.isClosed)
    XCTAssertFalse(relay.isAwaitingReconnect)

    relay.disconnect()
    XCTAssertTrue(current.isClosed)
    XCTAssertNil(relay.connection)
  }

  func testCapacitySaturatesOnceAndDropsHomeOnlyOverflow() {
    let admission = HomeLiveEventAdmission(capacity: 3, refreshCapacity: 2)
    _ = admission.activate()

    XCTAssertEqual(admit("a", at: 1, to: admission), .collectBacklog)
    XCTAssertEqual(admit("b", at: 2, to: admission), .collectBacklog)

    let capacityResult = admission.admit(eventID: "c", createdAt: 3, item: item("c", at: 3))
    XCTAssertEqual(capacityResult.decision, .collectBacklog)
    XCTAssertEqual(capacityResult.snapshot.state, .saturated(displayCount: 3))
    XCTAssertEqual(capacityResult.snapshot.pendingCount, 3)

    let overflowResult = admission.admit(eventID: "d", createdAt: 4, item: item("d", at: 4))
    XCTAssertEqual(overflowResult.decision, .dropSaturated)
    XCTAssertFalse(overflowResult.shouldNotifyObservers)
    XCTAssertEqual(overflowResult.snapshot.state, .saturated(displayCount: 3))
    XCTAssertEqual(overflowResult.snapshot.pendingCount, 3)
    XCTAssertEqual(overflowResult.snapshot.latestObservedCursor, 4)
  }

  func testDuplicateRelayDeliveryDoesNotConsumeCapacity() {
    let admission = HomeLiveEventAdmission(capacity: 2, refreshCapacity: 2)
    _ = admission.activate()

    XCTAssertEqual(admit("same", at: 1, to: admission), .collectBacklog)
    let duplicate = admission.admit(eventID: "same", createdAt: 1, item: item("same", at: 1))
    XCTAssertEqual(duplicate.decision, .dropDuplicate)
    XCTAssertFalse(duplicate.shouldNotifyObservers)
    XCTAssertEqual(admission.snapshot().pendingCount, 1)
    XCTAssertEqual(admit("other", at: 2, to: admission), .collectBacklog)
    XCTAssertEqual(admission.snapshot().state, .saturated(displayCount: 2))
  }

  func testInactiveHomeDropsCandidateAndRequestsBoundedRebase() {
    let admission = HomeLiveEventAdmission(capacity: 3, refreshCapacity: 2)

    let result = admission.admit(eventID: "a", createdAt: 10, item: item("a", at: 10))
    XCTAssertEqual(result.decision, .dropInactive)
    XCTAssertEqual(result.snapshot.pendingCount, 0)
    XCTAssertEqual(result.snapshot.latestObservedCursor, 10)

    let activation = admission.activate()
    XCTAssertTrue(activation.needsRebase)
    XCTAssertEqual(activation.snapshot.state, .inactive(needsRebase: true))
  }

  func testLatestRefreshMergesOnlyBoundedHandoffAndResetsBacklog() {
    let admission = HomeLiveEventAdmission(capacity: 2, refreshCapacity: 2)
    _ = admission.activate()
    XCTAssertEqual(admit("old-a", at: 1, to: admission), .collectBacklog)
    XCTAssertEqual(admit("old-b", at: 2, to: admission), .collectBacklog)

    XCTAssertEqual(admission.beginRefresh().state, .refreshing)
    XCTAssertEqual(admit("live-a", at: 12, to: admission), .collectRefreshHandoff)
    XCTAssertEqual(admit("live-b", at: 11, to: admission), .collectRefreshHandoff)
    XCTAssertEqual(admit("live-c", at: 13, to: admission), .dropSaturated)

    let completed = admission.completeRefresh(
      pageItems: [item("page", at: 10), item("live-a", at: 12)],
      newestCursor: 12
    )

    XCTAssertEqual(completed.items?.map(\.id), ["live-a", "live-b", "page"])
    XCTAssertEqual(completed.snapshot.state, .collecting)
    XCTAssertEqual(completed.snapshot.pendingCount, 0)
    XCTAssertEqual(completed.snapshot.latestObservedCursor, 13)
  }

  func testEmptyLatestPageCompletesRefreshAndKeepsLiveHandoff() {
    let admission = HomeLiveEventAdmission(capacity: 2, refreshCapacity: 2)
    _ = admission.activate()
    XCTAssertEqual(admit("pending", at: 1, to: admission), .collectBacklog)

    XCTAssertEqual(admission.beginRefresh().state, .refreshing)
    XCTAssertEqual(admit("live", at: 12, to: admission), .collectRefreshHandoff)

    let completed = admission.completeRefresh(
      pageItems: [],
      newestCursor: nil
    )

    XCTAssertEqual(completed.items?.map(\.id), ["live"])
    XCTAssertEqual(completed.snapshot.state, .collecting)
    XCTAssertEqual(completed.snapshot.pendingCount, 0)
    XCTAssertEqual(completed.snapshot.latestObservedCursor, 12)
  }

  func testEmptyLatestPageWithoutHandoffIsUpToDateNotFailed() {
    let admission = HomeLiveEventAdmission(capacity: 2, refreshCapacity: 2)
    _ = admission.activate()
    XCTAssertEqual(admission.beginRefresh().state, .refreshing)

    let completed = admission.completeRefresh(
      pageItems: [],
      newestCursor: nil
    )

    XCTAssertEqual(completed.items?.isEmpty, true)
    XCTAssertEqual(completed.snapshot.state, .collecting)
    XCTAssertEqual(completed.snapshot.pendingCount, 0)
  }

  func testEmptyLatestPageWithWaitingPostsFailsAndKeepsTheCount() {
    let admission = HomeLiveEventAdmission(capacity: 3, refreshCapacity: 2)
    _ = admission.activate()
    XCTAssertEqual(admit("waiting-a", at: 1, to: admission), .collectBacklog)
    XCTAssertEqual(admit("waiting-b", at: 2, to: admission), .collectBacklog)
    XCTAssertEqual(admission.beginRefresh().state, .refreshing)

    let completed = admission.completeRefresh(pageItems: [], newestCursor: nil)

    XCTAssertNil(completed.items)
    XCTAssertEqual(completed.snapshot.state, .refreshFailed)
    XCTAssertEqual(completed.snapshot.pendingCount, 2)

    // Trying again starts a new refresh from the failed state.
    XCTAssertEqual(admission.beginRefresh().state, .refreshing)
    let retried = admission.completeRefresh(
      pageItems: [item("waiting-b", at: 2), item("waiting-a", at: 1)],
      newestCursor: 2
    )
    XCTAssertEqual(retried.items?.map(\.id), ["waiting-b", "waiting-a"])
    XCTAssertEqual(retried.snapshot.state, .collecting)
    XCTAssertEqual(retried.snapshot.pendingCount, 0)
  }

  func testLookupByIDReturnsRepliesThatTheFeedHides() throws {
    let root = String(repeating: "f", count: 64)
    let reply = try textNoteEvent(id: "b", tags: [["e", root, "", "root"]])
    let other = try textNoteEvent(id: "c", tags: [])

    let items = NostrRelay.lookedUpItems([other, reply], eventID: reply.id)

    XCTAssertEqual(items.map(\.id), [reply.id])
    XCTAssertTrue(items.first?.isReply == true)
    XCTAssertNil(FeedItem(networkEvent: reply))
  }

  func testCounterOnlyCountsWhatTheHomeScopeShows() {
    let admission = HomeLiveEventAdmission(capacity: 5, refreshCapacity: 2)
    let scope = FeedScope.global
    admission.setDisplayRule { scope.accepts($0) }
    _ = admission.activate()

    let note = admission.admit(eventID: "note", createdAt: 1, item: item("note", at: 1))
    let reply = admission.admit(
      eventID: "reply",
      createdAt: 2,
      item: feedItem("reply", at: 2, replyTo: "note")
    )

    XCTAssertEqual(note.decision, .collectBacklog)
    XCTAssertEqual(reply.decision, .notShownInHome)
    XCTAssertFalse(reply.shouldNotifyObservers)
    XCTAssertEqual(admission.snapshot().pendingCount, 1)

    // A reply that arrives while refreshing is not merged into the page either.
    XCTAssertEqual(admission.beginRefresh().state, .refreshing)
    XCTAssertEqual(
      admission.admit(
        eventID: "late-reply",
        createdAt: 3,
        item: feedItem("late-reply", at: 3, replyTo: "note")
      ).decision,
      .notShownInHome
    )
    let completed = admission.completeRefresh(pageItems: [item("note", at: 1)], newestCursor: 1)
    XCTAssertEqual(completed.items?.map(\.id), ["note"])
  }

  func testMemoryWarningDropsBacklogButRetainsScalarCursorForRebase() {
    let admission = HomeLiveEventAdmission(capacity: 3, refreshCapacity: 2)
    _ = admission.activate()
    XCTAssertEqual(admit("a", at: 10, to: admission), .collectBacklog)
    XCTAssertEqual(admit("b", at: 12, to: admission), .collectBacklog)

    let snapshot = admission.handleMemoryWarning()

    XCTAssertEqual(snapshot.state, .inactive(needsRebase: true))
    XCTAssertEqual(snapshot.pendingCount, 0)
    XCTAssertEqual(snapshot.latestObservedCursor, 12)
    XCTAssertTrue(admission.activate().needsRebase)
  }

  func testInactiveHomeRequiresBoundedRebaseAfterStaleInterval() {
    let admission = HomeLiveEventAdmission(
      capacity: 3,
      refreshCapacity: 2,
      staleInterval: 300
    )
    let departure = Date(timeIntervalSince1970: 1_000)
    _ = admission.activate(now: departure)
    _ = admission.deactivate(now: departure)

    XCTAssertFalse(
      admission.activate(now: departure.addingTimeInterval(299)).needsRebase
    )

    _ = admission.deactivate(now: departure)
    XCTAssertTrue(
      admission.activate(now: departure.addingTimeInterval(300)).needsRebase
    )
  }

  func testIncrementalPresentationAppendsOneItemWithoutRemovingExistingItems() {
    var items = [item("newest", at: 30), item("visible", at: 20)]
    var visibleIDs = Set(items.map(\.id))
    let originalIDs = items.map(\.id)

    XCTAssertTrue(
      IncrementalTailPresentation.append(
        item("older", at: 10),
        id: \.id,
        to: &items,
        visibleIDs: &visibleIDs,
        belongsAfterTail: belongsAfterFeedTail
      )
    )
    XCTAssertEqual(Array(items.dropLast()).map(\.id), originalIDs)
    XCTAssertEqual(items.last?.id, "older")
    XCTAssertEqual(items.count, originalIDs.count + 1)
  }

  func testIncrementalPresentationAppendsSeveralItemsInOneBatch() {
    var items = [item("newest", at: 60), item("visible", at: 50)]
    var candidates = [
      item("older-1", at: 40),
      item("older-2", at: 30),
      item("older-3", at: 20),
      item("buffered", at: 10),
    ]
    var visibleIDs = Set(items.map(\.id))

    let appendedItems = IncrementalTailPresentation.appendBatch(
      from: &candidates,
      limit: 3,
      id: \.id,
      to: &items,
      visibleIDs: &visibleIDs,
      belongsAfterTail: belongsAfterFeedTail
    )

    XCTAssertEqual(appendedItems.map(\.id), ["older-1", "older-2", "older-3"])
    XCTAssertEqual(
      items.map(\.id),
      ["newest", "visible", "older-1", "older-2", "older-3"]
    )
    XCTAssertEqual(candidates.map(\.id), ["buffered"])
    XCTAssertEqual(visibleIDs, Set(items.map(\.id)))
  }

  func testIncrementalPresentationRejectsInsertionAboveVisibleTail() {
    var items = [item("newest", at: 30), item("visible", at: 20)]
    var visibleIDs = Set(items.map(\.id))
    let originalIDs = items.map(\.id)

    XCTAssertFalse(
      IncrementalTailPresentation.append(
        item("out-of-order", at: 25),
        id: \.id,
        to: &items,
        visibleIDs: &visibleIDs,
        belongsAfterTail: belongsAfterFeedTail
      )
    )
    XCTAssertEqual(items.map(\.id), originalIDs)
    XCTAssertFalse(visibleIDs.contains("out-of-order"))
  }

  func testIncrementalPresentationRejectsDuplicateWithoutMutation() {
    var items = [item("newest", at: 30), item("visible", at: 20)]
    var visibleIDs = Set(items.map(\.id))
    let originalIDs = items.map(\.id)

    XCTAssertFalse(
      IncrementalTailPresentation.append(
        item("visible", at: 10),
        id: \.id,
        to: &items,
        visibleIDs: &visibleIDs,
        belongsAfterTail: belongsAfterFeedTail
      )
    )
    XCTAssertEqual(items.map(\.id), originalIDs)
    XCTAssertEqual(visibleIDs, Set(originalIDs))
  }

  @MainActor
  func testCrewMembershipGrowthReportsOnlyAddedAuthors() {
    XCTAssertEqual(
      HomeFeedController.addedCrewAuthors(from: .crew(pubkeys: ["a", "b"]), to: .crew(pubkeys: ["b", "c"])),
      ["c"]
    )
    XCTAssertTrue(
      HomeFeedController.addedCrewAuthors(from: .crew(pubkeys: ["a", "b"]), to: .crew(pubkeys: ["a"])).isEmpty
    )
    XCTAssertTrue(HomeFeedController.addedCrewAuthors(from: .global, to: .crew(pubkeys: ["a"])).isEmpty)
  }

  @MainActor
  func testCrewGapFillMergesNewMembersInsideTheKeptWindow() {
    let visible = [item("v1", at: 1_000), item("v2", at: 800), item("v3", at: 500)]
    let floor = Date(timeIntervalSince1970: 500)
    let fetched = [item("n1", at: 900), item("n2", at: 600), item("n3", at: 400), item("v2", at: 800)]

    let merged = HomeFeedController.mergeCrewGap(
      visible: visible, fetched: fetched, floor: floor, coveredThrough: nil
    )

    // n3 is older than the window and belongs to older pagination.
    XCTAssertEqual(merged.map(\.id), ["v1", "n1", "v2", "n2", "v3"])
  }

  @MainActor
  func testIncompleteCrewGapFillRestartsTheCursorWhereCoverageEnds() {
    let visible = [item("v1", at: 1_000), item("v2", at: 800), item("v3", at: 500)]
    let floor = Date(timeIntervalSince1970: 500)
    let fetched = [item("n1", at: 900), item("n2", at: 700)]

    let merged = HomeFeedController.mergeCrewGap(
      visible: visible, fetched: fetched, floor: floor,
      coveredThrough: Date(timeIntervalSince1970: 700)
    )

    // Rows below the covered range are dropped rather than leaving a gap.
    XCTAssertEqual(merged.map(\.id), ["v1", "n1", "v2", "n2"])
  }

  @MainActor
  func testCrewGapFillTreatsOnlyAFloorOrExhaustedRelaysAsComplete() {
    let floor = Date(timeIntervalSince1970: 500)
    let cursor = FeedCursor(until: 699)

    // Reaching the floor, or relays with nothing older, covers the range.
    XCTAssertEqual(
      HomeFeedController.crewGapStep(
        after: FeedPage(items: [item("a", at: 400)], cursor: cursor, exhausted: false),
        floor: floor
      ),
      .complete
    )
    XCTAssertEqual(
      HomeFeedController.crewGapStep(
        after: FeedPage(items: [], cursor: nil, exhausted: true),
        floor: floor
      ),
      .complete
    )
    // A page above the floor with a cursor continues.
    XCTAssertEqual(
      HomeFeedController.crewGapStep(
        after: FeedPage(items: [item("b", at: 700)], cursor: cursor, exhausted: false),
        floor: floor
      ),
      .next(cursor)
    )
    // An empty page that did not reach the end (a timeout, no network) or a
    // page without a cursor proves nothing about the range below it.
    XCTAssertEqual(
      HomeFeedController.crewGapStep(
        after: FeedPage(items: [], cursor: nil, exhausted: false),
        floor: floor
      ),
      .stopped
    )
    XCTAssertEqual(
      HomeFeedController.crewGapStep(
        after: FeedPage(items: [item("c", at: 700)], cursor: nil, exhausted: false),
        floor: floor
      ),
      .stopped
    )
  }

  private func admit(
    _ eventID: String,
    at timestamp: Int64,
    to admission: HomeLiveEventAdmission
  ) -> HomeLiveAdmissionDecision {
    admission.admit(
      eventID: eventID,
      createdAt: timestamp,
      item: item(eventID, at: timestamp)
    ).decision
  }

  private func item(_ id: String, at timestamp: Int64) -> FeedItem {
    feedItem(id, at: timestamp)
  }

  func testAdmissionKnowsWhichLiveEventsWaitBehindTheCounter() {
    let admission = HomeLiveEventAdmission()
    _ = admission.reset(collecting: true)
    _ = admission.admit(eventID: "live", createdAt: 100, item: nil)

    XCTAssertTrue(admission.isPending("live"))
    XCTAssertFalse(admission.isPending("from-a-page"))

    _ = admission.beginRefresh()
    _ = admission.completeRefresh(pageItems: [feedItem("live", at: 100)], newestCursor: 100)
    XCTAssertFalse(admission.isPending("live"), "Shown by the refresh, no longer waiting")
  }

  private func feedItem(
    _ id: String,
    at timestamp: Int64,
    tags: [NostrTag] = [],
    replyTo: String? = nil,
    repost: FeedRepost? = nil
  ) -> FeedItem {
    FeedItem(
      id: id,
      pubkey: "pubkey",
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      createdAtTimestamp: timestamp,
      content: id,
      tags: tags,
      replyTo: replyTo,
      rootEventId: nil,
      hashtags: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      repost: repost
    )
  }

  private func textNoteEvent(id: Character, tags: [[String]]) throws -> Event {
    let object: [String: Any] = [
      "id": String(repeating: id, count: 64),
      "pubkey": String(repeating: "a", count: 64),
      "created_at": 1_700_000_000,
      "kind": 1,
      "tags": tags,
      "content": "Human text",
      "sig": String(repeating: "0", count: 128),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try JSONDecoder().decode(Event.self, from: data)
  }

  private func belongsAfterFeedTail(_ candidate: FeedItem, _ tail: FeedItem) -> Bool {
    candidate.createdAtTimestamp < tail.createdAtTimestamp
      || (
        candidate.createdAtTimestamp == tail.createdAtTimestamp
          && candidate.id > tail.id
      )
  }
}

final class SigningActionPolicyTests: XCTestCase {
  func testPoliciesAreStoredPerActionAndPublicKey() throws {
    let suiteName = "SigningActionPolicyTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = SigningActionPolicyStore(defaults: defaults)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)

    XCTAssertFalse(store.requiresAuthentication(for: .like, publicKey: alice))
    store.setRequiresAuthentication(true, for: .like, publicKey: alice)

    XCTAssertTrue(store.requiresAuthentication(for: .like, publicKey: alice))
    XCTAssertFalse(store.requiresAuthentication(for: .newPost, publicKey: alice))
    XCTAssertFalse(store.requiresAuthentication(for: .like, publicKey: bob))
  }

  func testSigningActionRegistryHasStableUniqueIdentifiers() {
    XCTAssertEqual(Set(SigningAction.allCases.map(\.id)).count, SigningAction.allCases.count)
    XCTAssertTrue(SigningAction.allCases.allSatisfy { !$0.title.isEmpty })
    XCTAssertTrue(SigningAction.allCases.allSatisfy { !$0.authenticationReason.isEmpty })
  }

  func testExternalRelayReadPrivacyIsOffByDefaultAndStoredPerAccount() throws {
    let suiteName = "RelayReadPrivacyPolicyTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = RelayReadPrivacyPolicyStore(defaults: defaults)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)

    XCTAssertFalse(store.requiresAuthentication(publicKey: alice))
    store.setRequiresAuthentication(true, publicKey: alice)

    XCTAssertTrue(store.requiresAuthentication(publicKey: alice))
    XCTAssertFalse(store.requiresAuthentication(publicKey: bob))
  }

  func testRelayReadPlanSeparatesConfiguredRelaysFromExternalCandidates() throws {
    let configured = try XCTUnwrap(URL(string: "wss://relay.mine"))
    let external = try XCTUnwrap(URL(string: "wss://relay.example"))

    let plan = RelayReadPlan.classify(
      trustedRelayURLs: [configured],
      candidateRelayURLs: [configured, external, external]
    )

    XCTAssertEqual(plan.trustedRelayURLs, [configured])
    XCTAssertEqual(plan.externalRelayURLs, [external])
  }
}

@MainActor
final class FeedCollectionScrollingTests: XCTestCase {
  private struct Row: Identifiable, Equatable {
    let id: String
    let height: CGFloat
  }

  private final class Model: ObservableObject {
    @Published var rows: [Row]
    @Published var scrollToTopRequest = 0
    var nearEndCount = 0

    init(rows: [Row]) {
      self.rows = rows
    }
  }

  private struct Harness: View {
    @ObservedObject var model: Model

    var body: some View {
      FeedCollectionView(
        rows: model.rows,
        footer: FeedOlderPageState.available,
        scrollToTopRequest: model.scrollToTopRequest,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in Color.blue.frame(height: row.height) },
        footerContent: { _ in Color.clear.frame(height: 44) },
        onNearEnd: { model.nearEndCount += 1 }
      )
    }
  }

  private static func rows(_ prefix: String, count: Int) -> [Row] {
    (0..<count).map { index in
      Row(id: "\(prefix)-\(index)", height: [120, 340, 180, 520, 90, 260][index % 6])
    }
  }

  private func settle() async throws {
    for _ in 0..<6 {
      try await Task.sleep(nanoseconds: 60_000_000)
    }
  }

  private func readingY(of rowID: String, in collectionView: UICollectionView, model: Model) throws -> CGFloat {
    let index = try XCTUnwrap(model.rows.firstIndex { $0.id == rowID })
    let frame = try XCTUnwrap(
      collectionView.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame
    )
    return frame.minY - collectionView.contentOffset.y
  }

  func testTrustedAccountsUsesSavedRankingAndEmptiesOnAccountChange() async throws {
    let schema = Schema([RCrewSnapshot.self, RContactList.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let context = ModelContext(container)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)
    context.insert(RUserProfile(publicKey: alice, name: "Alice"))
    for key in ["one", "two"] {
      let list = RContactList(publicKey: key)
      list.followingEventID = key
      list.followingPublicKeys = [alice, bob]
      list.followingRefreshedAt = Date()
      context.insert(list)
    }
    try context.save()
    let graph = CrewGraphCoordinator(container: container, refresh: { _, _, _, _ in
      XCTFail("Viewing trusted accounts must use saved lists")
      return []
    })
    let request = CrewRequest(owner: "owner", following: ["one", "two"], relayAddresses: [], online: true)
    graph.select(request)
    await graph.job?.value
    let saved = try XCTUnwrap(graph.snapshot)
    XCTAssertEqual(saved.entries.map(\.publicKey), [alice, bob])
    let safety = ContentSafetyStore(storageKey: UUID().uuidString)
    defer { safety.unblock(bob) }
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: NavigationStack {
      TrustedAccountsView(owner: request.owner)
    }
    .environment(graph)
    .modelContainer(container)
    .environmentObject(safety)
    .environmentObject(NostrData.shared))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    XCTAssertEqual(list.numberOfItems(inSection: 0), 2)
    safety.block(bob)
    try await settle()
    XCTAssertEqual(list.numberOfItems(inSection: 0), 1)
    XCTAssertEqual(graph.snapshot, saved)
    graph.select(nil)
    try await settle()
    XCTAssertNil(host.view.firstFeedSubview(ofType: UICollectionView.self))
  }

  func testCrewSettingsKeepsActionInPlaceThroughRefreshAndDismissal() async throws {
    let schema = Schema([RCrewSnapshot.self, RContactList.self, RUserProfile.self, VerseWatcher.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let context = ModelContext(container)
    for key in ["a", "b"] {
      let list = RContactList(publicKey: key)
      list.followingEventID = "version-\(key)"
      list.followingPublicKeys = ["shared"]
      list.followingRefreshedAt = Date()
      context.insert(list)
    }
    try context.save()
    let (gate, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let graph = CrewGraphCoordinator(container: container, refresh: { keys, _, _, _ in
      for await _ in gate { break }
      return Set(keys)
    })
    let request = CrewRequest(owner: "owner", following: ["a", "b"], relayAddresses: [], online: true)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let root = UIViewController()
    window.rootViewController = root
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    let safety = ContentSafetyStore()
    func settings(_ reach: CrewReach, _ section: FeedSettingsSection = .crew) -> some View {
      FeedSettingsView(
        ownerPublicKey: request.owner, selection: .constant(section),
        crewReach: .constant(reach), graph: graph, followingCount: 2, onVerseChange: {}
      ).modelContainer(container).environmentObject(safety)
    }
    let sheet = UIHostingController(rootView: settings(.following))
    root.present(sheet, animated: false)
    try await settle()
    graph.select(request)
    sheet.rootView = settings(.circleOfTrust)
    await graph.job?.value
    try await settle()
    let saved = try XCTUnwrap(graph.snapshot)
    XCTAssertEqual(saved.entries.count, 1)

    func actionPosition() throws -> CGFloat {
      let list = try XCTUnwrap(sheet.view.firstFeedSubview(ofType: UICollectionView.self))
      let status = list.numberOfSections - 1
      XCTAssertGreaterThanOrEqual(status, 0)
      XCTAssertEqual(list.numberOfItems(inSection: status), 5)
      let action = IndexPath(item: 4, section: status)
      return try XCTUnwrap(list.layoutAttributesForItem(at: action)).frame.minY
    }
    let restingY = try actionPosition()
    graph.recalculate()
    try await settle()
    XCTAssertEqual(try actionPosition(), restingY, accuracy: 0.5)
    sheet.rootView = settings(.circleOfTrust, .verse)
    try await settle()
    sheet.rootView = settings(.circleOfTrust)
    try await settle()
    XCTAssertEqual(graph.snapshot, saved)
    root.dismiss(animated: false)
    try await settle()
    XCTAssertNil(root.presentedViewController)
    XCTAssertNotNil(graph.progress)
    release.yield()
    await graph.job?.value
    XCTAssertNil(graph.progress)
    XCTAssertFalse(graph.failed)
    XCTAssertEqual(graph.snapshot?.entries, saved.entries)
    sheet.overrideUserInterfaceStyle = .dark
    sheet.rootView = settings(.circleOfTrust)
    root.present(sheet, animated: false)
    try await settle()
    XCTAssertEqual(try actionPosition(), restingY, accuracy: 0.5)
    root.dismiss(animated: false)
    graph.select(nil)
  }

  private struct CrewHarness: View {
    @ObservedObject var controller: HomeFeedController

    var body: some View {
      FeedCollectionView(
        rows: controller.visibleItems,
        footer: controller.olderPageState,
        contentIdentity: controller.listIdentity,
        rowSpacing: 10,
        contentInsets: .zero,
        rowContent: { _ in Color.blue.frame(height: 120) },
        footerContent: { _ in Color.clear.frame(height: 44) },
        onNearEnd: {}
      )
    }
  }

  func testCrewRefreshPreservesDeepReadingRowAndSkipsRemovedAnchor() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [config])
    let context = ModelContext(container)
    let now = Date()
    let authors = (0..<50).map { String(format: "%064x", $0 + 1) }
    for (index, author) in authors.enumerated() {
      context.insert(RTextNote(
        eventId: "row-\(index)", publicKey: author, content: "Crew post \(index)",
        createdAt: now.addingTimeInterval(-Double(index))
      ))
    }
    try context.save()

    let controller = HomeFeedController()
    controller.configure(modelContainer: container, nostrData: .shared, allowsExternalRelayReads: false)
    var crew = Set(authors.dropFirst())
    controller.setScope(.crew(pubkeys: crew), owner: "alice")
    controller.loadOlder()
    XCTAssertGreaterThan(controller.visibleItems.count, 24)
    let identity = controller.listIdentity
    let host = UIHostingController(rootView: CrewHarness(controller: controller))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let view = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    view.scrollToItem(at: IndexPath(item: 16, section: 0), at: .top, animated: false)
    try await settle()

    func position(_ id: String) throws -> CGFloat {
      let index = try XCTUnwrap(controller.visibleItems.firstIndex { $0.id == id })
      let frame = try XCTUnwrap(view.layoutAttributesForItem(at: IndexPath(item: index, section: 0)))
      return frame.frame.minY - view.contentOffset.y
    }
    let top = view.contentOffset.y + view.adjustedContentInset.top
    let first = try XCTUnwrap(view.indexPathsForVisibleItems.sorted().first {
      (view.layoutAttributesForItem(at: $0)?.frame.maxY ?? 0) > top
    })
    XCTAssertGreaterThan(first.item, controller.initialPageSize)
    let removed = controller.visibleItems[first.item]
    let retained = controller.visibleItems[first.item + 1]
    let originalY = try position(retained.id)
    crew.remove(removed.actorPublicKey)
    controller.setScope(.crew(pubkeys: crew), owner: "alice")
    try await settle()
    XCTAssertEqual(identity, controller.listIdentity)
    XCTAssertFalse(controller.visibleItems.contains { $0.id == removed.id })
    XCTAssertEqual(try position(retained.id), originalY, accuracy: 0.5)

    crew.insert(authors[0])
    controller.setScope(.crew(pubkeys: crew), owner: "alice")
    try await settle()
    XCTAssertEqual(controller.visibleItems.first?.id, "row-0")
    XCTAssertEqual(try position(retained.id), originalY, accuracy: 0.5)

    controller.resetForIdentityChange()
    controller.setScope(.crew(pubkeys: crew), owner: "bob")
    try await settle()
    XCTAssertNotEqual(identity, controller.listIdentity)
    XCTAssertEqual(view.contentOffset.y, -view.adjustedContentInset.top, accuracy: 0.5)
    XCTAssertNotEqual(controller.listIdentity, HomeFeedListIdentity(scope: .global, owner: "bob"))
  }

  func testFeedKeepsTheReadingRowAcrossPagesAndLoadsAheadOnce() async throws {
    let model = Model(rows: Self.rows("page1", count: 40))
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

    let collectionView = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    XCTAssertEqual(model.nearEndCount, 0)

    collectionView.setContentOffset(CGPoint(x: 0, y: 2_400), animated: false)
    try await settle()
    let readingRow = "page1-10"
    let readingY = try readingY(of: readingRow, in: collectionView, model: model)

    model.rows.append(contentsOf: Self.rows("page2", count: 20))
    try await settle()
    XCTAssertEqual(try self.readingY(of: readingRow, in: collectionView, model: model), readingY, accuracy: 0.5)

    model.rows = Self.rows("newer", count: 8) + model.rows
    try await settle()
    XCTAssertEqual(try self.readingY(of: readingRow, in: collectionView, model: model), readingY, accuracy: 0.5)

    let bottomY = collectionView.contentSize.height + collectionView.adjustedContentInset.bottom
      - collectionView.bounds.height
    collectionView.setContentOffset(CGPoint(x: 0, y: bottomY - 200), animated: false)
    try await settle()
    collectionView.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
    try await settle()
    XCTAssertEqual(model.nearEndCount, 1)

    model.rows.append(contentsOf: Self.rows("page3", count: 20))
    try await settle()
    let newBottomY = collectionView.contentSize.height + collectionView.adjustedContentInset.bottom
      - collectionView.bounds.height
    collectionView.setContentOffset(CGPoint(x: 0, y: newBottomY), animated: false)
    try await settle()
    XCTAssertEqual(model.nearEndCount, 2)

    model.scrollToTopRequest += 1
    try await settle()
    let deadline = Date().addingTimeInterval(3)
    while collectionView.contentOffset.y + collectionView.adjustedContentInset.top > 0.5, Date() < deadline {
      try await Task.sleep(nanoseconds: 20_000_000)
    }
    XCTAssertEqual(
      collectionView.contentOffset.y,
      -collectionView.adjustedContentInset.top,
      accuracy: 0.5
    )
  }
}

final class RelayReconnectBackoffTests: XCTestCase {
  func testDelaysGrowByTheStepAndStopAtTheRetryBudget() {
    var backoff = RelayReconnectBackoff(maximumRetries: 3, delayStep: 1.5, maximumDelay: 10)

    let first = backoff.nextDelay()
    let second = backoff.nextDelay()
    let third = backoff.nextDelay()
    let exhausted = backoff.nextDelay()

    XCTAssertEqual(first, 1.5)
    XCTAssertEqual(second, 3.0)
    XCTAssertEqual(third, 4.5)
    XCTAssertNil(exhausted)
    XCTAssertEqual(backoff.retryCount, 3)
  }

  func testDelayNeverExceedsTheMaximum() {
    var backoff = RelayReconnectBackoff(maximumRetries: 4, delayStep: 4, maximumDelay: 10)

    var delays: [TimeInterval] = []
    while let delay = backoff.nextDelay() {
      delays.append(delay)
    }

    XCTAssertEqual(delays, [4, 8, 10, 10])
  }

  /// nostr.mom and relay.orangepill.dev open the socket and then fail on the
  /// first frame. Opening is not a reset, so the cycle must end.
  func testRelayThatKeepsFailingAfterOpeningRunsOutOfRetries() {
    var backoff = RelayReconnectBackoff(maximumRetries: 5)

    var attempts = 0
    while backoff.nextDelay() != nil {
      attempts += 1
    }

    XCTAssertEqual(attempts, 5)
  }

  func testCarryingTrafficRefillsTheBudget() {
    var backoff = RelayReconnectBackoff(maximumRetries: 2)
    _ = backoff.nextDelay()
    _ = backoff.nextDelay()
    let exhausted = backoff.nextDelay()
    XCTAssertNil(exhausted)

    backoff.recordHealthyConnection()

    XCTAssertEqual(backoff.retryCount, 0)
    let afterRecovery = backoff.nextDelay()
    XCTAssertEqual(afterRecovery, 1.5)
  }

  func testExplicitDisconnectResetsTheBudget() {
    var backoff = RelayReconnectBackoff(maximumRetries: 1)
    _ = backoff.nextDelay()

    backoff.reset()

    XCTAssertEqual(backoff.retryCount, 0)
  }
}

private extension UIView {
  func firstFeedSubview<View: UIView>(ofType type: View.Type) -> View? {
    for subview in subviews {
      if let match = subview as? View ?? subview.firstFeedSubview(ofType: type) {
        return match
      }
    }
    return nil
  }
}
