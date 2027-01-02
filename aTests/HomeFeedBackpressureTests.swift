import Foundation
import GRDB
import NostrKit
import SwiftData
import SwiftUI
import XCTest

@testable import a

/// Cache tests keep their notes in their own in-memory event store, never in
/// the app's.
private func makeStore() throws -> NostrEventStore {
  try NostrEventStore(writer: DatabaseQueue())
}

private func makeOfflineFeedData(suiteName: String) throws -> NostrData {
  let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
  defaults.set(false, forKey: NostrData.networkEnabledDefaultsKey)
  let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
  let container = try ModelContainer(for: RelayItem.self, configurations: configuration)
  return NostrData(modelContainer: container, defaults: defaults)
}

/// A signed note for those stores; keys are small test scalars.
private func storedNote(
  by privateKey: String,
  content: String,
  at date: Date,
  tags: [EventTag] = []
) throws -> Event {
  try NostrEventFactory.signedEvent(
    privateKeyHex: privateKey,
    kind: .textNote,
    tags: tags,
    content: content,
    createdAt: Timestamp(date: date)
  )
}

final class HomeFeedBackpressureTests: XCTestCase {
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

  /// A profile whose write relays are two readable relays and one that
  /// refuses every REQ, with ten notes above its only repost.
  @MainActor
  private func outboxPage(
    filter profileFilter: ProfileFeedFilter = .all,
    until: Date? = nil,
    limit: Int = 5,
    outcomes: [String: SourceOutcome],
    deniesReads: Bool = false
  ) async throws -> (page: FeedPage<FeedItem>, events: [Event]) {
    let privateKey = String(repeating: "1", count: 64)
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let notes = try (0..<10).map {
      try storedNote(by: privateKey, content: "Note \($0)", at: now.addingTimeInterval(-Double($0) * 60))
    }
    // The original is neither embedded nor stored anywhere.
    let repost = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey, kind: .custom(6),
      tags: [EventTag(id: "e", otherInformation: String(repeating: "f", count: 64))], content: "",
      createdAt: Timestamp(date: now.addingTimeInterval(-600))
    )
    let events = notes + [repost]
    let container = try ModelContainer(
      for: RPublishedRelayObservation.self,
      configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let author = repost.publicKey
    try PublishedRelayListStore.persist(
      [
        PublishedRelayListEvent(
          eventID: String(repeating: "e", count: 64), publicKey: author,
          kind: PublishedRelayListPolicy.outboxKind, createdAt: now,
          tags: try outcomes.keys.map {
            PublishedRelayTag(url: try XCTUnwrap(URL(string: $0)), role: .write)
          }
        )
      ],
      in: ModelContext(container)
    )
    let page = await AuthorOutboxFeed.fetchPage(
      scope: profileFilter.scope(publicKey: author), until: until, limit: limit,
      allowsExternalRelayReads: true, discoveryRelayURLs: [], excludingRelayURLs: [],
      modelContainer: container,
      query: { filter, url in
        let outcome = outcomes[url.absoluteString] ?? .failed
        guard outcome == .answered else {
          return NostrOneShotResult(outcome: outcome, events: [], deniesReads: deniesReads)
        }
        let kinds = filter.eventKinds?.map(\.integerValue) ?? []
        let matching = events.filter { event in
          kinds.contains(event.kind.integerValue)
            && filter.until.map { event.createdAt.timestamp <= $0.timestamp } ?? true
        }
        return NostrOneShotResult(outcome: .answered, events: Array(matching.prefix(limit)))
      }
    )
    return (page, events)
  }

  @MainActor
  func testRefusingWriteRelayDoesNotStopProfilePagingBeforeOlderReposts() async throws {
    for outcome in [SourceOutcome.refused, .failed] {
      let outcomes = ["wss://readable.example": SourceOutcome.answered, "wss://write-only.example": outcome]
      var until: Date?
      var ids: [String] = []
      var expected: [String] = []
      for _ in 0..<3 {
        let (page, events) = try await outboxPage(until: until, outcomes: outcomes)
        expected = events.map(\.id)
        ids += page.items.map(\.id)
        XCTAssertFalse(page.exhausted)
        XCTAssertTrue(page.hasUnansweredSources)
        until = try XCTUnwrap(page.cursor, "The relay that answered must supply a cursor (\(outcome))").date
      }
      XCTAssertEqual(ids, expected, "The unresolved repost below the notes is reached")
    }
  }

  @MainActor
  func testRepostsTabAsksTheAuthorsRelaysOnlyForReposts() async throws {
    let (page, events) = try await outboxPage(filter: .reposts, outcomes: ["wss://a.example": .answered])
    XCTAssertEqual(page.items.map(\.id), [events.last?.id], "The first page reaches the repost below ten notes")
  }

  @MainActor
  func testRepostsTabAsksConfiguredRelaysOnlyForReposts() throws {
    let container = try ModelContainer(
      for: RUserProfile.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let url = try XCTUnwrap(URL(string: "wss://relay.example.com"))
    let relay = NostrRelay(
      urlString: url.absoluteString,
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      eventIngester: RelayEventIngester(store: try makeStore()),
      homeLiveAdmission: { _, _, _ in fatalError("No live events in this test") }
    )
    let socket = RecordingRelayConnection(url: url)
    relay.connection = socket
    relay.connected = true
    defer { relay.disconnect() }

    func requestedKinds(_ filter: ProfileFeedFilter) throws -> [[Int]] {
      let scope = filter.scope(publicKey: String(repeating: "a", count: 64))
      let sent = socket.sentMessages.count
      relay.subscribeLatestFeedItems(
        limit: 20, scope: scope.textNoteFeedScope, includeReplies: scope.includesReplies,
        eventKinds: scope.requestedEventKinds, completion: { _ in }
      )
      relay.subscribeOlderFeedItems(
        until: Date(), limit: 20, scope: scope.textNoteFeedScope, includeReplies: scope.includesReplies,
        eventKinds: scope.requestedEventKinds, completion: { _ in }
      )
      return try socket.sentMessages[sent...].map { message in
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [Any])
        return try XCTUnwrap((fields.last as? [String: Any])?["kinds"] as? [Int])
      }
    }

    XCTAssertEqual(try requestedKinds(.reposts), [[6, 16], [6, 16]])
    XCTAssertEqual(
      try requestedKinds(.all), [TextNoteFeedPolicy.rawEventKinds, TextNoteFeedPolicy.rawEventKinds]
    )
  }

  /// Choosing Reposts shows a repost far below the profile's notes at once,
  /// and coming back finds the other filters' posts and position as they were.
  @MainActor
  func testRepostsTabHasItsOwnRowsAndPagingPosition() async throws {
    let store = try makeStore()
    let privateKey = String(repeating: "1", count: 64)
    let now = Date()
    let notes = try (0..<60).map {
      try storedNote(by: privateKey, content: "Note \($0)", at: now.addingTimeInterval(-Double($0) * 60))
    }
    let repost = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey, kind: .custom(6),
      tags: [EventTag(id: "e", otherInformation: String(repeating: "f", count: 64))], content: "",
      createdAt: Timestamp(date: now.addingTimeInterval(-7200))
    )
    try await store.insert(notes + [repost])
    let controller = HomeFeedController(
      store: store, ingester: RelayEventIngester(store: store),
      loadOlderPage: { _, _, _, _, _, _ in FeedPage(items: [], cursor: nil, exhausted: true) }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(ProfileFeedFilter.all.scope(publicKey: repost.publicKey), bootstrapImmediately: false)
    await controller.restoreCachedPage()
    let allRows = controller.visibleItems.map(\.id)
    XCTAssertEqual(allRows, notes.prefix(12).map(\.id))

    controller.setScope(ProfileFeedFilter.reposts.scope(publicKey: repost.publicKey), bootstrapImmediately: false)
    await controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.map(\.id), [repost.id])

    controller.setScope(ProfileFeedFilter.mentions.scope(publicKey: repost.publicKey), bootstrapImmediately: false)
    XCTAssertEqual(controller.visibleItems.map(\.id), allRows)
  }

  @MainActor
  func testRelayThatDeniesReadsDoesNotKeepTheEndOfTheHistoryOpen() async throws {
    XCTAssertTrue(NostrOneShotResult.deniesReads(
      closedMessage: ["CLOSED", "id", "restricted: this relay does not accept REQs"]
    ))
    XCTAssertTrue(NostrOneShotResult.deniesReads(
      closedMessage: ["CLOSED", "id", "Denied! This relay does not accept REQs."]
    ))
    XCTAssertFalse(NostrOneShotResult.deniesReads(closedMessage: ["CLOSED", "id", "rate-limited: slow down"]))
    XCTAssertFalse(NostrOneShotResult.deniesReads(closedMessage: ["CLOSED", "id", "auth-required: authenticate first"]))
    XCTAssertFalse(NostrOneShotResult.deniesReads(closedMessage: ["CLOSED", "id"]))

    let beforeHistory = Date(timeIntervalSince1970: 1_000_000)
    let readable = ["wss://a.example": SourceOutcome.answered, "wss://b.example": .refused]
    let end = try await outboxPage(until: beforeHistory, outcomes: readable, deniesReads: true).page
    XCTAssertTrue(end.exhausted)
    // Any other refusal may be temporary, and with no answer nothing is known.
    let refused = try await outboxPage(until: beforeHistory, outcomes: readable).page
    XCTAssertFalse(refused.exhausted)
    let denied = try await outboxPage(outcomes: ["wss://b.example": .refused], deniesReads: true).page
    XCTAssertFalse(denied.exhausted)
    XCTAssertTrue(denied.hasUnansweredSources)
  }

  @MainActor
  func testBootstrapLatestPageRunsThroughJobRunnerAndResolvesEmptyFooterLoadingState() async throws {
    let store = try makeStore()
    let privateKey = String(repeating: "1", count: 64)
    let repost = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey,
      kind: .custom(6),
      tags: [EventTag(id: "e", otherInformation: String(repeating: "f", count: 64))],
      content: "",
      createdAt: Timestamp(timestamp: 1_790_000_000)
    )
    let repostItem = try XCTUnwrap(FeedItem(networkEvent: repost))
    let (hold, release) = AsyncStream.makeStream(of: Void.self)
    let readingSourcesStarted = expectation(description: "Bootstrap job entered readingSources")

    let controller = HomeFeedController(
      store: store,
      ingester: RelayEventIngester(store: store),
      loadOlderPage: { _, _, _, _, _, _ in FeedPage(items: [], cursor: nil, exhausted: true) },
      loadLatestPage: { _, _, _, _, onProgress, _ in
        onProgress(FeedPageProgress(completedSources: 1, totalSources: 2))
        readingSourcesStarted.fulfill()
        for await _ in hold { break }
        onProgress(FeedPageProgress(completedSources: 2, totalSources: 2))
        return FeedPage(items: [repostItem], cursor: nil, exhausted: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(ProfileFeedFilter.reposts.scope(publicKey: repost.publicKey), bootstrapImmediately: false)

    let bootstrapTask = Task { await controller.bootstrapLatestPage() }
    await fulfillment(of: [readingSourcesStarted], timeout: 1)

    let activity = try XCTUnwrap(controller.latestBootstrapActivity)
    XCTAssertTrue(activity.isRunning)
    XCTAssertEqual(activity.step, HomeFeedBootstrapJob.Step.readingSources.rawValue)
    XCTAssertEqual(activity.done, 1)
    XCTAssertEqual(activity.total, 2)
    XCTAssertEqual(controller.footerPageState(isEmpty: true), .loading)

    release.yield()
    release.finish()
    let count = await bootstrapTask.value
    XCTAssertEqual(count, 1)
    XCTAssertNil(controller.latestBootstrapActivity)
    XCTAssertEqual(activity.outcome, .complete)
    XCTAssertEqual(controller.footerPageState(isEmpty: false), controller.olderPageState)
  }

  @MainActor
  func testProfilePagingStaysAtTheSamePlaceWhenItsRelaysDoNotAnswer() async throws {
    let unanswered: [[String: SourceOutcome]] = [
      ["wss://a.example": .refused, "wss://b.example": .failed],
      ["wss://a.example": .timedOut],
      // A timeout is no answer: the slow relay may hold posts of this page.
      ["wss://a.example": .answered, "wss://b.example": .timedOut],
    ]
    for outcomes in unanswered {
      let (page, _) = try await outboxPage(outcomes: outcomes)
      XCTAssertNil(page.cursor)
      XCTAssertFalse(page.exhausted)
      XCTAssertTrue(page.hasUnansweredSources)
    }
  }

  @MainActor
  func testOutboxKeepsCompletedEmptyHistorySeparateFromATimedOutRelay() async throws {
    let (page, _) = try await outboxPage(
      until: Date(timeIntervalSince1970: 1_000_000),
      outcomes: ["wss://a.example": .answered, "wss://b.example": .timedOut]
    )
    XCTAssertTrue(page.hasCompletedEmptyHistory)
    XCTAssertTrue(page.hasUnansweredSources)
    XCTAssertFalse(page.exhausted)
    XCTAssertNil(page.cursor)
  }

  @MainActor
  func testFeedBootstrapAndNextPostAcceptAnEmptyAnswerFromOneRelay() async throws {
    let data = try makeOfflineFeedData(suiteName: "PartialFeedEmpty-\(UUID())")
    let key = String(repeating: "a", count: 64)
    let scopes: [FeedScope] = [.global, .crew(pubkeys: [key]), .verse(authors: [key], hashtags: []),
      .profile(pubkey: key)]
    for scope in scopes {
      let store = try makeStore()
      let controller = HomeFeedController(
        store: store, ingester: RelayEventIngester(store: store),
        loadLatestPage: { _, _, _, _, _, _ in
          FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true,
            answeredCoverage: .exhausted)
        }
      )
      controller.configure(nostrData: data, allowsExternalRelayReads: false)
      controller.setScope(scope, bootstrapImmediately: false)
      await controller.bootstrapLatestPage()
      XCTAssertTrue(controller.visibleItems.isEmpty)
      XCTAssertFalse(controller.didFailInitialLoad)
      XCTAssertEqual(controller.footerPageState(isEmpty: true), .reachedEnd)
      let outcome = await controller.loadNextPost(isVisible: { _ in true })
      XCTAssertEqual(outcome, .upToDate)
    }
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
    XCTAssertFalse(
      TextNoteFeedPolicy.isTechnicalTransportEnvelope("channel:__roster\n\(payload)\nMore context")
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

  func testProfileCategoriesReuseActivityAndLeaveArticlesOutOfAll() {
    let owner = String(repeating: "a", count: 64)
    let activity = ProfileFeedFilter.all.scope(publicKey: owner)
    XCTAssertEqual(ProfileFeedFilter.allCases, [.all, .posts, .replies, .reposts, .mentions, .articles, .polls, .media, .voice, .likes, .zaps])
    XCTAssertFalse(TextNoteFeedPolicy.rawEventKinds.contains(NostrAddressReference.articleKind))
    for filter in [ProfileFeedFilter.mentions, .polls, .media, .voice] {
      XCTAssertEqual(filter.scope(publicKey: owner), activity)
    }
    let photo = feedItem("A photo https://example.com/picture.jpg", at: 1)
    let link = feedItem("A website https://example.com/page", at: 2)
    XCTAssertTrue(ProfileFeedFilter.media.matches(photo))
    XCTAssertFalse(ProfileFeedFilter.media.matches(link))
    XCTAssertFalse(ProfileFeedFilter.articles.matches(photo))
    XCTAssertTrue(ProfileFeedFilter.all.matches(photo))
  }

  @MainActor
  func testProfilePinsOverlapDiscoveryAndStopAfterResolvingTheWinningList() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let note = try storedNote(by: key, content: "Pinned", at: now)
    let trusted = URL(string: "wss://trusted.example")!
    let external = URL(string: "wss://external.example")!
    let scope = ProfileSectionScope(author: note.publicKey, activeRelays: [trusted],
      allowsExternalRelayReads: true, canUseNetwork: true, dataEpoch: 0, viewer: nil)
    let old = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [], content: "", createdAt: Timestamp(date: now.addingTimeInterval(-60)))
    let latest = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [EventTag(id: "e", otherInformation: note.id)], content: "", createdAt: Timestamp(date: now))
    let configuredRead = expectation(description: "Configured relay queried during discovery")
    let controller = ProfilePinsController(store: store) { filter, relays in
      do {
        if filter.contains(note.id) {
          XCTAssertEqual(relays, [trusted, external])
          try await store.insert([note])
          // A redundant source never sends EOSE. The verified ID is sufficient.
          try await Task.sleep(for: .seconds(2))
          XCTFail("Waited for a redundant relay after resolving every ID")
        } else {
          XCTFail("The list comes from the profile read: \(filter)")
        }
      } catch is CancellationError {
        // Expected when the store has every requested ID.
      } catch { XCTFail(String(describing: error)) }
      return Self.pinAnswer()
    }
    let source = ProfileHeadLoader.Source(
      showStored: {},
      configured: { _, relay in
        XCTAssertEqual(relay, trusted)
        _ = try? await store.insert([old])
        configuredRead.fulfill()
        return Self.pinAnswer([old])
      },
      external: { _, relay in
        XCTAssertEqual(relay, external)
        _ = try? await store.insert([latest])
        return Self.pinAnswer([latest])
      },
      saveDetails: { _ in })
    let head = ProfileHeadLoader()
    await controller.load(scope) { scope in
      await head.load(scope, source: source) { _ in
        await self.fulfillment(of: [configuredRead], timeout: 2)
        return [trusted, external]
      }
    }
    XCTAssertEqual(controller.items.map(\.eventId), [note.id])
  }

  @MainActor
  func testProfilePinsShowEachArrivingListBeforeTheSlowestRelayFinishes() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let first = try storedNote(by: key, content: "First", at: now)
    let second = try storedNote(by: key, content: "Second", at: now)
    func list(_ note: Event, secondsAgo: TimeInterval) throws -> Event {
      try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
        tags: [EventTag(id: "e", otherInformation: note.id)], content: "",
        createdAt: Timestamp(date: now.addingTimeInterval(-secondsAgo)))
    }
    let old = try list(first, secondsAgo: 60)
    let latest = try list(second, secondsAgo: 0)
    let relay = URL(string: "wss://configured.example")!
    let scope = ProfileSectionScope(author: first.publicKey, activeRelays: [relay],
      allowsExternalRelayReads: false, canUseNetwork: true, dataEpoch: 0, viewer: nil)
    let controller = ProfilePinsController(store: store) { filter, relays in
      XCTAssertEqual(relays, [relay])
      _ = try? await store.insert([first, second].filter { filter.contains($0.id) })
      return Self.pinAnswer()
    }
    func waitForPins(_ expected: [String]) async {
      for _ in 0..<400 where controller.items.map(\.eventId) != expected {
        try? await Task.sleep(for: .milliseconds(5))
      }
      XCTAssertEqual(controller.items.map(\.eventId), expected)
    }
    await controller.load(scope, askedRelays: { [relay] }) { _ in
      _ = try? await store.insert([old])
      await waitForPins([first.id])
      _ = try? await store.insert([latest])
      await waitForPins([second.id])
      // A slow relay that only has the old list changes nothing.
      _ = try? await store.insert([old])
      return Self.listRead(from: [relay])
    }
    XCTAssertEqual(controller.items.map(\.eventId), [second.id])
  }

  @MainActor
  func testProfileHeadReadsDetailsAndPinListInOneRequestPerRelayAndReusesIt() async throws {
    let key = String(repeating: "1", count: 64)
    func details(_ name: String, by key: String, at timestamp: Int) throws -> Event {
      try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(0), tags: [],
        content: "{\"name\":\"\(name)\"}", createdAt: Timestamp(timestamp: timestamp))
    }
    let profile = try details("Alice", by: key, at: 100)
    let stranger = try details("Mallory", by: String(repeating: "2", count: 64), at: 200)
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [], content: "", createdAt: Timestamp(timestamp: 100))
    let trusted = URL(string: "wss://trusted.example")!
    let external = URL(string: "wss://external.example")!
    func scope(external: Bool = true, online: Bool = true) -> ProfileSectionScope {
      ProfileSectionScope(author: profile.publicKey, activeRelays: [trusted],
        allowsExternalRelayReads: external, canUseNetwork: online, dataEpoch: 0, viewer: nil)
    }
    var asked: [URL] = []
    var saved: [String] = []
    var outcome = SourceOutcome.answered
    var clock = Date()
    let source = ProfileHeadLoader.Source(
      showStored: {},
      configured: { _, relay in
        asked.append(relay)
        return Self.pinAnswer([profile, list, stranger], outcome)
      },
      external: { filter, relay in
        asked.append(relay)
        XCTAssertTrue(filter.contains("\"kinds\":[0,10001]"), filter)
        return Self.pinAnswer([], outcome)
      },
      saveDetails: { saved += $0.map(\.id) })
    let plan: (ProfileSectionScope) async -> [URL] = { _ in [trusted, external] }
    let head = ProfileHeadLoader(now: { clock })

    // Opening the profile and loading its pins share one run.
    let opening = head.start(scope(), source: source, relayPlan: plan)
    let first = await head.load(scope(), source: source, relayPlan: plan)
    let opened = await opening.value
    XCTAssertEqual(first, opened)
    XCTAssertEqual(first.relays, [trusted, external])
    XCTAssertTrue(first.answered)
    XCTAssertEqual(head.askedRelays, [trusted, external])
    XCTAssertEqual(Set(asked), [trusted, external])
    XCTAssertEqual(asked.count, 2)
    XCTAssertEqual(saved, [profile.id], "Only the profile's own details are saved")

    _ = await head.load(scope(), source: source, relayPlan: plan)
    XCTAssertEqual(asked.count, 2)
    clock += ProfileHeadLoader.reuseInterval
    let later = await head.load(scope(), source: source, relayPlan: plan)
    XCTAssertNotEqual(later.runID, first.runID)
    XCTAssertEqual(asked.count, 4)
    _ = await head.start(scope(), refresh: true, source: source, relayPlan: plan).value
    XCTAssertEqual(asked.count, 6)

    // Without permission or a network, nothing else is asked.
    asked = []
    _ = await head.load(scope(external: false), source: source) { _ in XCTFail("Unexpected discovery"); return [] }
    XCTAssertEqual(asked, [trusted])
    let offline = await head.load(scope(online: false), source: source, relayPlan: plan)
    XCTAssertFalse(offline.answered)
    XCTAssertEqual(asked, [trusted])

    // With no answer at all, the next visit asks again.
    outcome = .timedOut
    asked = []
    for _ in 0..<2 { _ = await head.load(scope(external: false), source: source, relayPlan: plan) }
    XCTAssertEqual(asked.count, 2)
  }

  @MainActor
  func testProfileHeadUsesOneRequestOnAConfiguredRelaysConnection() async throws {
    let key = String(repeating: "1", count: 64)
    let profile = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(0), tags: [],
      content: "{\"name\":\"Alice\"}", createdAt: Timestamp(timestamp: 100))
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [], content: "", createdAt: Timestamp(timestamp: 100))
    let schema = Schema([RUserProfile.self, RContactList.self, RFollowNotification.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com", modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      eventIngester: RelayEventIngester(store: try makeStore()),
      homeLiveAdmission: { admission.admit(eventID: $0, createdAt: $1, item: $2) })
    let query = ProfileSearchRelayQuery(
      mode: .publicKey(profile.publicKey), limit: 1, kinds: ProfileHeadLoader.kinds)
    XCTAssertEqual(query.filters, [0, 10001].map {
      .init(kinds: [$0], authors: [profile.publicKey], search: nil, limit: 1)
    })

    var answers: [(ids: [String], outcome: SourceOutcome)] = []
    func subscribe(_ id: String) {
      relay.subscribeProfileSearch(query: query, subscriptionID: id) { answers.append(($0.map(\.id), $1)) }
    }
    subscribe("head")
    relay.parse(.event("head", profile))
    relay.parse(.event("head", list))
    XCTAssertTrue(answers.isEmpty, "Only the end of the relay's answer settles the list")
    relay.parse(try RelayMessage(text: #"["EOSE","head"]"#))
    for _ in 0..<200 where answers.count < 1 { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(Set(answers.first?.ids ?? []), [profile.id, list.id])
    XCTAssertEqual(answers.first?.outcome, .answered)

    subscribe("refused")
    relay.parse(try RelayMessage(text: #"["CLOSED","refused","restricted: no"]"#))
    for _ in 0..<200 where answers.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    XCTAssertEqual(answers.last?.outcome, .refused)
    subscribe("left")
    relay.cancelProfileSearch(subscriptionID: "left")
    XCTAssertEqual(answers.last?.outcome, .cancelled)
  }

  @MainActor
  func testProfilePinsRefreshArticleEditionsAndPreserveMixedOrder() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let note = try storedNote(by: key, content: "A note", at: Date())
    let author = note.publicKey
    let first = "30023:\(author):Article:One"
    let second = "30023:\(author):Second"
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [EventTag(id: "a", otherInformation: first, ""),
             EventTag(id: "e", otherInformation: note.id),
             EventTag(id: "a", otherInformation: second),
             EventTag(id: "a", otherInformation: first),
             EventTag(id: "a", otherInformation: "30000:\(author):set")],
      content: "", createdAt: Timestamp(date: Date()))
    let old = try profileArticle(by: key, coordinate: "Article:One", title: "Old", timestamp: 100)
    let latest = try profileArticle(by: key, coordinate: "Article:One", title: "Latest", timestamp: 101)
    let other = try profileArticle(by: key, coordinate: "Second", title: "Second", timestamp: 102)
    try await store.insert([old, note])
    let relay = URL(string: "wss://configured.example")!
    let scope = ProfileSectionScope(author: author, activeRelays: [relay],
      allowsExternalRelayReads: false, canUseNetwork: true, dataEpoch: 0, viewer: nil)
    let controller = ProfilePinsController(store: store) { filter, relays in
      XCTAssertEqual(relays, [relay])
      XCTAssertTrue(filter.contains("#d") && filter.contains("Article:One") && filter.contains("Second"))
      _ = try? await store.insert([latest, other])
      return Self.pinAnswer()
    }
    await controller.load(scope) { _ in
      _ = try? await store.insert([list])
      return Self.listRead(from: [relay])
    }
    XCTAssertEqual(controller.snapshot.references.map(\.id), [first, note.id, second, "30000:\(author):set"])
    XCTAssertEqual(controller.snapshot.articles.map { $0.article.reference.id }, [latest.id, other.id])
    XCTAssertEqual(controller.items.map(\.eventId), [note.id])
  }

  private static func pinAnswer(
    _ events: [Event] = [], _ outcome: SourceOutcome = .answered
  ) -> EmbeddedEventLookup.QueryResult {
    EmbeddedEventLookup.QueryResult(events: events, sourceOutcomes: [outcome])
  }

  private static func listRead(
    _ runID: Int = 1, from relays: [URL], answered: Bool = true
  ) -> ProfileHeadLoader.Coverage {
    ProfileHeadLoader.Coverage(runID: runID, relays: relays, answered: answered)
  }

  @MainActor
  func testProfilePinsReadRelaysOncePerRunAndStayVisibleWhenTheScopeChanges() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let note = try storedNote(by: key, content: "Pinned", at: Date())
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [EventTag(id: "e", otherInformation: note.id),
             EventTag(id: "e", otherInformation: String(repeating: "f", count: 64))], content: "", createdAt: Timestamp(date: Date()))
    try await store.insert([note, list])
    func scope(online: Bool, author: String? = nil) -> ProfileSectionScope {
      ProfileSectionScope(author: author ?? note.publicKey,
        activeRelays: [URL(string: "wss://configured.example")!],
        allowsExternalRelayReads: false, canUseNetwork: online, dataEpoch: 0, viewer: nil)
    }
    // A pinned post no relay has, so each new read asks for it again.
    var queries = 0
    let relay = URL(string: "wss://configured.example")!
    let controller = ProfilePinsController(store: store) { _, _ in
      queries += 1
      return Self.pinAnswer()
    }
    await controller.load(scope(online: true)) { _ in Self.listRead(1, from: [relay], answered: false) }
    XCTAssertEqual(queries, 1)
    await controller.load(scope(online: true)) { _ in Self.listRead(2, from: [relay]) }
    XCTAssertEqual(queries, 2, "No relay answered the first time, so the next visit asks again")

    var published: [[String]] = []
    let observation = controller.$snapshot.sink { published.append($0.items.map(\.eventId)) }
    defer { observation.cancel() }
    await controller.load(scope(online: true)) { _ in Self.listRead(2, from: [relay]) }
    await controller.load(scope(online: false)) { _ in XCTFail("Offline"); return Self.listRead(2, from: []) }
    await controller.load(scope(online: true)) { _ in Self.listRead(2, from: [relay]) }
    XCTAssertEqual(queries, 2)
    XCTAssertTrue(published.allSatisfy { $0 == [note.id] }, "Pins must not blink when the scope changes")
    await controller.load(scope(online: true)) { _ in Self.listRead(3, from: [relay]) }
    XCTAssertEqual(queries, 3)

    await controller.load(scope(online: false, author: String(repeating: "a", count: 64))) { _ in Self.listRead(from: []) }
    XCTAssertTrue(controller.items.isEmpty)
  }

  @MainActor
  func testProfilePinsAskHintedRelaysOnlyForTheirOwnMissingPostsWhenAllowed() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let other = String(repeating: "2", count: 64)
    let note = try storedNote(by: key, content: "Found", at: Date())
    let hinted = try storedNote(by: other, content: "Hinted", at: Date())
    let article = try profileArticle(by: other, coordinate: "essay", title: "Essay", timestamp: 100)
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [EventTag(id: "e", otherInformation: note.id, "wss://unused.example"),
             EventTag(id: "e", otherInformation: hinted.id, "wss://hint.example"),
             EventTag(id: "a", otherInformation: "30023:\(article.publicKey):essay", "wss://articles.example")],
      content: "", createdAt: Timestamp(date: Date()))
    try await store.insert([list])
    let relay = URL(string: "wss://configured.example")!
    let scope = ProfileSectionScope(author: note.publicKey, activeRelays: [relay],
      allowsExternalRelayReads: true, canUseNetwork: true, dataEpoch: 0, viewer: nil)
    var asked: [(filter: String, relays: [String])] = []
    let controller = ProfilePinsController(store: store) { filter, relays in
      asked.append((filter, relays.map(\.absoluteString)))
      let hosts = relays.compactMap(\.host)
      if filter.contains(note.id), hosts.contains("configured.example") { _ = try? await store.insert([note]) }
      if hosts.contains("hint.example") { _ = try? await store.insert([hinted]) }
      if hosts.contains("articles.example") { _ = try? await store.insert([article]) }
      return Self.pinAnswer()
    }
    await controller.load(scope) { _ in Self.listRead(from: [relay]) }
    XCTAssertEqual(Set(asked.flatMap(\.relays)), [relay.absoluteString])
    XCTAssertEqual(controller.items.map(\.eventId), [note.id])

    asked = []
    await controller.load(scope, readsRelayHints: true) { _ in Self.listRead(from: [relay]) }
    XCTAssertEqual(controller.items.map(\.eventId), [note.id, hinted.id])
    XCTAssertEqual(controller.snapshot.articles.map { $0.article.reference.id }, [article.id])
    let hintQueries = asked.filter { $0.relays == ["wss://hint.example"] }
    XCTAssertEqual(hintQueries.count, 1)
    XCTAssertFalse(try XCTUnwrap(hintQueries.first).filter.contains(note.id))
    XCTAssertFalse(asked.contains { $0.relays.contains("wss://unused.example") })
  }

  @MainActor
  func testProfilePinOfAReplacedArticleEditionShowsTheCurrentArticle() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let old = try profileArticle(by: key, coordinate: "essay", title: "Old", timestamp: 100)
    let latest = try profileArticle(by: key, coordinate: "essay", title: "Latest", timestamp: 101)
    let list = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(10001),
      tags: [EventTag(id: "e", otherInformation: old.id)], content: "", createdAt: Timestamp(date: Date()))
    try await store.insert([latest, list])
    let relay = URL(string: "wss://configured.example")!
    let scope = ProfileSectionScope(author: old.publicKey, activeRelays: [relay],
      allowsExternalRelayReads: false, canUseNetwork: true, dataEpoch: 0, viewer: nil)
    let controller = ProfilePinsController(store: store) { filter, _ in
      Self.pinAnswer(filter.contains(old.id) ? [old] : [])
    }
    for run in 1...2 {
      await controller.load(scope) { _ in Self.listRead(run, from: [relay]) }
      XCTAssertEqual(controller.snapshot.currentEditions.mapValues { $0.article.reference.id }, [old.id: latest.id])
    }
    let deletion = try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(5),
      tags: [EventTag(id: "e", otherInformation: old.id)], content: "", createdAt: Timestamp(date: Date()))
    try await store.insert([deletion])
    await controller.load(scope) { _ in Self.listRead(3, from: [relay]) }
    XCTAssertTrue(controller.snapshot.currentEditions.isEmpty)
  }

  func testProfilePinsPreserveKindsFromSampledLists() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let note = try storedNote(by: key, content: "Original", at: now)
    let author = note.publicKey
    func event(_ kind: Int, _ tags: [EventTag], _ body: String = "") throws -> Event {
      try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(kind),
        tags: tags, content: body, createdAt: Timestamp(date: now))
    }
    let repost = try event(6, [EventTag(id: "e", otherInformation: note.id),
                               EventTag(id: "p", otherInformation: author)])
    let comment = try event(1111, [
      EventTag(id: "E", otherInformation: note.id), EventTag(id: "K", otherInformation: "1"),
      EventTag(id: "P", otherInformation: author), EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "k", otherInformation: "1"), EventTag(id: "p", otherInformation: author)
    ], "Comment")
    let article = try profileArticle(by: key, coordinate: "edition", title: "Pinned", timestamp: 100)
    let other = try [30000, 33863, 37516].map { try event($0, [EventTag(id: "d", otherInformation: "sample")]) }
    let targets = [repost, comment, article] + other
    let coordinates = [34236, 34235, 30040, 30818, 39701].map { "\($0):\(author):id" }
    let list = try event(10001, targets.map { EventTag(id: "e", otherInformation: $0.id) }
      + coordinates.map { EventTag(id: "a", otherInformation: $0, "wss://hint.example") }
      + [EventTag(id: "a", otherInformation: "1:\(author):invalid")])
    try await store.insert([list, note] + targets)
    let pins = try await ProfilePins.read(author: author, store: store)
    XCTAssertEqual(pins.references.map(\.id), targets.map(\.id) + coordinates)
    XCTAssertEqual(pins.items.map(\.id), [repost.id, comment.id])
    XCTAssertEqual(pins.items.last?.kind, 1111)
    XCTAssertEqual(pins.events.previews.compactMap(\.kind), [30023, 30000, 33863, 37516])
    XCTAssertEqual(pins.otherAddresses.map(\.coordinate), coordinates)
    XCTAssertEqual(pins.otherAddresses.first?.relayHints, ["wss://hint.example"])
    XCTAssertTrue(pins.articleBatches.isEmpty)

    let defaults = try XCTUnwrap(UserDefaults(suiteName: "pin-pages-\(UUID().uuidString)"))
    let (all, posts) = await MainActor.run {
      let safety = ContentSafetyStore(defaults: defaults)
      let rows = pins.items.map { ProfileFeedRow(item: $0, supplement: nil) }
      return (ProfilePinPage.pages(of: pins, posts: rows, contentSafety: safety),
              ProfilePinPage.pages(of: pins, posts: rows, postsOnly: true, contentSafety: safety))
    }
    XCTAssertEqual(all.map(\.id), pins.references.map(\.id))
    XCTAssertEqual(posts.map(\.id), [repost.id, comment.id])
  }

  func testPinnedPostsSaysWhyItShowsNothing() {
    func status(
      blocked: Bool = false, pages: Bool = false, pins: Bool = false, loading: Bool = false,
      answered: Bool = false
    ) -> PinnedPostsView.Status {
      .current(isBlocked: blocked, hasPages: pages, hasPins: pins, isLoading: loading, wasAnswered: answered)
    }
    XCTAssertEqual(status(loading: true), .loading)
    XCTAssertEqual(status(pages: true, loading: true), .hidden)
    XCTAssertEqual(status(answered: true), .none)
    XCTAssertEqual(status(), .failed)
    XCTAssertEqual(status(pins: true, answered: true), .unavailable)
    XCTAssertEqual(status(blocked: true, pages: true), .blocked)
  }

  func testProfilePins() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let other = String(repeating: "2", count: 64)
    let now = Date()
    let note = try storedNote(by: key, content: "Quoted note", at: now)
    let photo = try NostrEventFactory.signedEvent(
      privateKeyHex: other, kind: .custom(20),
      tags: [EventTag(id: "imeta", otherInformation: "url https://example.com/photo.jpg", "m image/jpeg")],
      content: "Picture", createdAt: Timestamp(date: now.addingTimeInterval(-60)))
    func list(_ ids: [String], at offset: TimeInterval, by signer: String) throws -> Event {
      try NostrEventFactory.signedEvent(
        privateKeyHex: signer, kind: .custom(10001),
        tags: [EventTag(id: "alt", otherInformation: "Pinned Notes")]
          + ids.map { EventTag(id: "e", otherInformation: $0) },
        content: "", createdAt: Timestamp(date: now.addingTimeInterval(offset)))
    }
    let missing = String(repeating: "f", count: 64)
    let current = try list([photo.id, "bad", missing, note.id, photo.id], at: -2, by: key)
    try await store.insert([note, photo, current, try list([], at: -3, by: key),
                            try list([], at: -1, by: other)])
    let pins = try await ProfilePins.read(author: note.publicKey, store: store)
    XCTAssertEqual(pins.ids, [photo.id, missing, note.id])
    XCTAssertEqual(pins.items.map(\.kind), [20, 1])
    XCTAssertEqual(ProfilePins.promoting(pins.items, in: pins.items.reversed()).map(\.eventId),
                   [photo.id, note.id])

    try await store.insert([try list([], at: 0, by: key)])
    let cleared = try await ProfilePins.read(author: note.publicKey, store: store)
    XCTAssertTrue(cleared.items.isEmpty)
    XCTAssertTrue(cleared.ids.isEmpty)
  }

  @MainActor
  func testProfileArticlesReadNewestEditionForTheViewedAuthorFromStore() async throws {
    let authorKey = String(repeating: "1", count: 64)
    let anotherKey = String(repeating: "2", count: 64)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: authorKey))
    let store = try makeStore()
    let data = try makeOfflineFeedData(suiteName: "ProfileArticles-\(UUID())")
    let old = try profileArticle(by: authorKey, coordinate: "guide", title: "Old", timestamp: 100)
    let current = try profileArticle(by: authorKey, coordinate: "guide", title: "Current", timestamp: 102)
    let other = try profileArticle(by: anotherKey, coordinate: "guide", title: "Other", timestamp: 103)
    try await store.insert([old, current, other])

    let controller = ProfileArticlesController(store: store)
    let scope = ProfileSectionScope(author: owner, activeRelays: [], allowsExternalRelayReads: false,
      canUseNetwork: false, dataEpoch: 0, viewer: nil)
    await controller.load(scope, modelContainer: data.modelContainer)
    XCTAssertEqual(controller.rows.map(\.article.reference.id), [current.id])
    XCTAssertEqual(controller.rows.first?.article.article.title, "Current")
    XCTAssertEqual(controller.rows.first?.id, "30023:\(owner):guide")
    XCTAssertTrue(controller.rows.first?.address.isArticle == true)
    XCTAssertFalse(controller.hasReadHistory)
  }

  func testProfileArticleCursorKeepsSameSecondAndIgnoresIncompletePages() throws {
    let key = String(repeating: "1", count: 64)
    let one = try profileArticle(by: key, coordinate: "one", title: "One", timestamp: 123)
    let two = try profileArticle(by: key, coordinate: "two", title: "Two", timestamp: 123)
    var cursor = ProfileArticleRelayCursor()
    cursor.record(NostrOneShotResult(outcome: .timedOut, events: [one, two]), pageSize: 2)
    XCTAssertNil(cursor.until)
    XCTAssertFalse(cursor.finished)

    cursor.record(NostrOneShotResult(outcome: .answered, events: [one, two]), pageSize: 2)
    XCTAssertEqual(cursor.until, 123)
    XCTAssertEqual(cursor.boundaryIDs, Set([one.id, two.id]))
    let filter = try XCTUnwrap(cursor.filter(author: one.publicKey, pageSize: 2))
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(filter.utf8)) as? [String: Any])
    XCTAssertEqual(fields["kinds"] as? [Int], [30023])
    XCTAssertEqual(fields["authors"] as? [String], [one.publicKey])
    XCTAssertEqual(fields["until"] as? Int, 123)
    XCTAssertEqual(fields["limit"] as? Int, 4)
  }

  @MainActor
  func testProfileArticlesShowsCompletedEmptyHistoryWhenAnotherRelayTimesOut() async throws {
    let data = try makeOfflineFeedData(suiteName: "ProfileArticlesPartial-\(UUID())")
    let healthy = try XCTUnwrap(URL(string: "wss://answer.example"))
    let slow = try XCTUnwrap(URL(string: "wss://timeout.example"))
    let controller = ProfileArticlesController(store: try makeStore()) { _, relay in
      NostrOneShotResult(outcome: relay == healthy ? .answered : .timedOut, events: [])
    }
    let scope = ProfileSectionScope(author: String(repeating: "a", count: 64),
      activeRelays: [healthy, slow], allowsExternalRelayReads: false, canUseNetwork: true,
      dataEpoch: 0, viewer: nil)

    await controller.load(scope, modelContainer: data.modelContainer)
    XCTAssertTrue(controller.rows.isEmpty)
    XCTAssertTrue(controller.hasReadHistory)
    XCTAssertFalse(controller.shouldRetry)
    XCTAssertFalse(controller.canLoadOlder)
  }

  @MainActor
  func testProfileArticlesOffersRetryWhenNoRelayCompletes() async throws {
    let data = try makeOfflineFeedData(suiteName: "ProfileArticlesUnavailable-\(UUID())")
    let slow = try XCTUnwrap(URL(string: "wss://timeout.example"))
    let offline = try XCTUnwrap(URL(string: "wss://offline.example"))
    let controller = ProfileArticlesController(store: try makeStore()) { _, relay in
      NostrOneShotResult(outcome: relay == slow ? .timedOut : .failed, events: [])
    }
    let scope = ProfileSectionScope(author: String(repeating: "a", count: 64),
      activeRelays: [slow, offline], allowsExternalRelayReads: false, canUseNetwork: true,
      dataEpoch: 0, viewer: nil)

    await controller.load(scope, modelContainer: data.modelContainer)
    XCTAssertFalse(controller.hasReadHistory)
    XCTAssertTrue(controller.shouldRetry)
    XCTAssertTrue(controller.canLoadOlder)
  }

  @MainActor
  func testProfileArticlesKeepsHistoryWhenAnEarlierPageNeedsRetry() async throws {
    let data = try makeOfflineFeedData(suiteName: "ProfileArticlesEarlier-\(UUID())")
    let relay = try XCTUnwrap(URL(string: "wss://answer.example"))
    let authorKey = String(repeating: "1", count: 64)
    let page = try (1...24).map {
      try profileArticle(by: authorKey, coordinate: "article-\($0)", title: "Article \($0)", timestamp: $0)
    }
    let controller = ProfileArticlesController(store: try makeStore()) { filter, _ in
      if filter.contains("\"until\"") {
        return NostrOneShotResult(outcome: .timedOut, events: [])
      }
      return NostrOneShotResult(outcome: .answered, events: page)
    }
    let owner = try XCTUnwrap(page.first?.publicKey)
    let scope = ProfileSectionScope(author: owner, activeRelays: [relay], allowsExternalRelayReads: false,
      canUseNetwork: true, dataEpoch: 0, viewer: nil)

    await controller.load(scope, modelContainer: data.modelContainer)
    XCTAssertTrue(controller.canLoadOlder)
    XCTAssertFalse(controller.shouldRetry)

    await controller.loadOlder()
    XCTAssertEqual(controller.rows.count, 24)
    XCTAssertTrue(controller.hasReadHistory)
    XCTAssertTrue(controller.shouldRetry)
  }

  private func profileArticle(by key: String, coordinate: String, title: String, timestamp: Int) throws -> Event {
    try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(NostrAddressReference.articleKind),
      tags: [EventTag(id: "d", otherInformation: coordinate), EventTag(id: "title", otherInformation: title)],
      content: "Article body", createdAt: Timestamp(date: Date(timeIntervalSince1970: TimeInterval(timestamp))))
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

  func testStoredReplyIsNotEligibleForFeed() throws {
    let reply = try storedNote(
      by: String(repeating: "1", count: 64),
      content: "A reply",
      at: Date(),
      tags: [EventTag(id: "e", otherInformation: String(repeating: "b", count: 64), "", "reply")]
    )

    let item = try XCTUnwrap(FeedItem(networkEvent: reply, includeReplies: true))
    XCTAssertTrue(item.isReply)
    XCTAssertFalse(item.isEligibleForFeed)
  }

  func testStoredNotesKeepTheReplyContextOfTheirParent() throws {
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

    let context = ThreadReplyContext(
      feedItem: try XCTUnwrap(FeedItem(networkEvent: event, includeReplies: true))
    )
    XCTAssertEqual(context?.parentEventReference?.id, parent)
    XCTAssertEqual(context?.parentEventReference?.publicKey, parentAuthor)
    XCTAssertEqual(context?.parentEventReference?.relayHints, [hint])
    XCTAssertEqual(context?.parentAuthorPublicKey, parentAuthor)
  }

  @MainActor
  func testCachedFeedKeepsReplyStoredButOmitsItFromTimeline() async throws {
    let store = try makeStore()
    let now = Date()
    let rootID = String(repeating: "b", count: 64)
    let reply = try storedNote(
      by: String(repeating: "1", count: 64),
      content: "A reply",
      at: now,
      tags: [EventTag(id: "e", otherInformation: rootID, "", "reply")]
    )
    let root = try storedNote(
      by: String(repeating: "2", count: 64), content: "A root post", at: now.addingTimeInterval(-1)
    )
    try await store.insert([reply, root])

    let items = HomeFeedController.cachedItems(
      scope: .global,
      through: now,
      limit: 12,
      fetchLimit: 96,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [root.id])
    let storedCount = try await store.count(matching: StoreFilter(kinds: [1]))
    XCTAssertEqual(storedCount, 2)
  }

  @MainActor
  func testWaitingPostsFromTheStoreUseTheScopeRules() async throws {
    let store = try makeStore()
    let now = Date()
    let rootID = String(repeating: "b", count: 64)
    let waiting = try storedNote(by: String(repeating: "1", count: 64), content: "New post", at: now)
    let waitingReply = try storedNote(
      by: String(repeating: "1", count: 64),
      content: "A reply",
      at: now,
      tags: [EventTag(id: "e", otherInformation: rootID, "", "reply")]
    )
    let other = try storedNote(by: String(repeating: "2", count: 64), content: "Not waiting", at: now)
    try await store.insert([waiting, waitingReply, other])

    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.stagePendingNewerItems(
      FeedStoreReader.items(ids: [waiting.id, waitingReply.id, "missing"], store: store)
    )

    XCTAssertEqual(controller.pendingNewerItems.map(\.id), [waiting.id])
  }

  func testRelaySocketsNeverNegotiateCompression() throws {
    let url = try XCTUnwrap(URL(string: "wss://relay.example.com"))
    let request = URLRequest.nostrRelayWebSocket(url)

    XCTAssertEqual(request.url, url)
    XCTAssertEqual(request.value(forHTTPHeaderField: "Sec-WebSocket-Extensions"), "")
  }

  @MainActor
  func testProfileCacheIncludesAuthoredReplies() async throws {
    let store = try makeStore()
    let privateKey = String(repeating: "1", count: 64)
    let publicKey = try XCTUnwrap(privkey_to_pubkey(privkey: privateKey))
    let rootID = String(repeating: "b", count: 64)
    let reply = try storedNote(
      by: privateKey,
      content: "An authored reply",
      at: Date(),
      tags: [EventTag(id: "e", otherInformation: rootID, "", "reply")]
    )
    try await store.insert([reply])

    let profileItems = HomeFeedController.cachedItems(
      scope: .profile(pubkey: publicKey),
      through: Date().addingTimeInterval(1),
      limit: 12,
      fetchLimit: 96,
      store: store
    )
    let globalItems = HomeFeedController.cachedItems(
      scope: .global,
      through: Date().addingTimeInterval(1),
      limit: 12,
      fetchLimit: 96,
      store: store
    )

    XCTAssertEqual(profileItems.map(\.id), [reply.id])
    XCTAssertTrue(globalItems.isEmpty)
  }

  @MainActor
  func testProfileCacheFiltersByAuthorBeforeApplyingFetchLimit() async throws {
    let store = try makeStore()
    let targetKey = String(repeating: "1", count: 64)
    let targetPublicKey = try XCTUnwrap(privkey_to_pubkey(privkey: targetKey))
    let now = Date()
    let targetNote = try storedNote(
      by: targetKey, content: "profile note", at: now.addingTimeInterval(-1_000)
    )
    let globalNotes = try (0..<320).map { index in
      try storedNote(
        by: String(repeating: "2", count: 64),
        content: "global note \(index)",
        at: now.addingTimeInterval(TimeInterval(-index))
      )
    }
    try await store.insert([targetNote] + globalNotes)

    let items = HomeFeedController.cachedItems(
      scope: .profile(pubkey: targetPublicKey),
      through: now,
      limit: 12,
      fetchLimit: 288,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [targetNote.id])
  }

  @MainActor
  func testCachedFeedOmitsTechnicalRosterEnvelopes() async throws {
    let store = try makeStore()
    let now = Date()
    let payload = String(repeating: "ef", count: 96)
    let technical = try storedNote(
      by: String(repeating: "1", count: 64), content: "channel:__roster\n\(payload)", at: now
    )
    let human = try storedNote(
      by: String(repeating: "2", count: 64), content: "hello", at: now.addingTimeInterval(-1)
    )
    try await store.insert([technical, human])

    let items = HomeFeedController.cachedItems(
      scope: .global,
      through: now,
      limit: 12,
      fetchLimit: 96,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [human.id])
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
      RUserProfile.self, RContactList.self, RFollowNotification.self,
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
    var reports: [(count: Int, state: FollowerRelayPageState)] = []
    relay.onFollowersPage = { owner, _, publicKeys, state in
      XCTAssertEqual(owner, target)
      reports.append((publicKeys.count, state))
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
    XCTAssertEqual(reports.map(\.state), [.morePages, .morePages, .exhausted])
  }

  @MainActor
  func testFollowedByScanDoesNotSubmitKind3ToEventStoreOrFollowNotifications() async throws {
    let schema = Schema([
      RUserProfile.self, RContactList.self, RFollowNotification.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let eventStore = try makeStore()
    let ingester = RelayEventIngester(store: eventStore)
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: "wss://relay.example.com",
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      eventIngester: ingester,
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )

    let target = String(repeating: "c", count: 64)
    let follower = String(repeating: "d", count: 64)
    let contactEventID = String(repeating: "e", count: 64)
    var reportedCount = 0
    var finishedScan = false
    relay.onFollowersPage = { owner, _, publicKeys, state in
      XCTAssertEqual(owner, target)
      reportedCount = publicKeys.count
      finishedScan = state == .exhausted
    }

    relay.subscribeContactList(
      forPublicKey: target,
      followers: NostrRelay.FollowersRequest(since: nil)
    )
    let subID = try XCTUnwrap(relay.contactListSubs.first { $0.subType == "followedBy" }?.subscription.id)
    let contactJSON = """
      ["EVENT","\(subID)",{"id":"\(contactEventID)","pubkey":"\(follower)","created_at":1700000000,"kind":3,"tags":[["p","\(target)"],["p","\(String(repeating: "f", count: 64))"]],"content":"","sig":"\(String(repeating: "0", count: 128))"}]
      """
    relay.parse(try RelayMessage(text: contactJSON))
    relay.parse(try RelayMessage(text: #"["EOSE","\#(subID)"]"#))
    let nextSubID = try XCTUnwrap(relay.contactListSubs.first { $0.subType == "followedBy" }?.subscription.id)
    relay.parse(try RelayMessage(text: #"["EOSE","\#(nextSubID)"]"#))

    await ingester.flushNow()
    try await Task.sleep(for: .milliseconds(450))

    XCTAssertEqual(reportedCount, 1)
    XCTAssertTrue(finishedScan)
    XCTAssertNil(eventStore.eventNow(id: contactEventID))
    let followNotifications = try ModelContext(container).fetch(FetchDescriptor<RFollowNotification>())
    XCTAssertTrue(followNotifications.isEmpty)
  }

  @MainActor
  func testFollowedByScanBoundsConcurrentRelaysAndStopsAtGlobalCap() throws {
    NostrRelay.resetIngestionGate()
    let schema = Schema([
      RUserProfile.self, RContactList.self, RFollowNotification.self,
    ])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)
    let zapValidator = ZapReceiptValidator(modelContainer: container)
    let admission = HomeLiveEventAdmission()

    var relays: [NostrRelay] = []
    var sockets: [RecordingRelayConnection] = []
    var stateByRelay: [Int: FollowerRelayPageState] = [:]

    for index in 0..<5 {
      let urlString = "wss://relay\(index).example.com"
      let relay = NostrRelay(
        urlString: urlString,
        modelContainer: container,
        persistenceActor: persistence,
        zapReceiptValidator: zapValidator,
        homeLiveAdmission: { eventID, createdAt, item in
          admission.admit(eventID: eventID, createdAt: createdAt, item: item)
        }
      )
      let socket = RecordingRelayConnection(url: try XCTUnwrap(URL(string: urlString)))
      relay.connection = socket
      relay.connected = true
      relay.onFollowersPage = { _, _, _, state in
        stateByRelay[index] = state
      }
      relays.append(relay)
      sockets.append(socket)
    }

    let target = String(repeating: "a", count: 64)
    let sharedRequest = NostrRelay.FollowersRequest(since: nil)
    for relay in relays {
      relay.subscribeContactList(
        forPublicKey: target,
        followers: sharedRequest,
        includeFollowing: false
      )
    }

    // Only the concurrency cap (3) relays should transmit followedBy REQs initially.
    let activeSentCounts = sockets.map { $0.sentMessages.count }
    XCTAssertEqual(activeSentCounts, [1, 1, 1, 0, 0])

    // Finishing relay 0 promotes queued relay 3 into its slot.
    let sub0 = try XCTUnwrap(relays[0].contactListSubs.first?.subscription.id)
    relays[0].parse(try RelayMessage(text: #"["EOSE","\#(sub0)"]"#))
    XCTAssertEqual(stateByRelay[0], .exhausted)
    XCTAssertEqual(sockets[3].sentMessages.count, 1)
    XCTAssertEqual(sockets[4].sentMessages.count, 0)

    // Reaching the global follower cap on relay 1 stops pagination on relay 1
    // and completes queued relay 4 without ever sending its REQ.
    let sub1 = try XCTUnwrap(relays[1].contactListSubs.first?.subscription.id)
    let sig = String(repeating: "0", count: 128)
    for followerIndex in 1...10_000 {
      let follower = String(format: "%064x", followerIndex)
      let eventID = String(format: "%064x", followerIndex + 100_000)
      let json = """
        ["EVENT","\(sub1)",{"id":"\(eventID)","pubkey":"\(follower)","created_at":\(2_000_000 - followerIndex),"kind":3,"tags":[["p","\(target)"]],"content":"","sig":"\(sig)"}]
        """
      relays[1].parse(try RelayMessage(text: json))
    }
    relays[1].parse(try RelayMessage(text: #"["EOSE","\#(sub1)"]"#))

    XCTAssertEqual(stateByRelay[1], .incomplete)
    XCTAssertEqual(stateByRelay[4], .incomplete)
    let relay1REQs = sockets[1].sentMessages.filter { $0.hasPrefix(#"["REQ","#) }
    XCTAssertEqual(relay1REQs.count, 1, "Global cap must prevent a second page REQ")
    XCTAssertEqual(sockets[4].sentMessages.count, 0, "Queued relay must finish without sending REQ")

    relays[2].handleSocketEvent(.receiveFailed(URLError(.networkConnectionLost)), from: sockets[2])
    XCTAssertEqual(stateByRelay[2], .incomplete)
  }

  @MainActor
  func testPullRefreshArmsOnlyUnderAFingerAndRefreshesOncePerRelease() async {
    let pullRefresh = FeedPullRefresh()

    pullRefresh.updatePull(distance: 36, isTracking: true)
    XCTAssertEqual(pullRefresh.progress, 0.5)
    XCTAssertNil(pullRefresh.dragEnded())

    pullRefresh.updatePull(distance: 90, isTracking: false)
    XCTAssertEqual(pullRefresh.progress, 1)
    XCTAssertNil(pullRefresh.armedAction, "Bouncing past the trigger does not arm it")

    pullRefresh.updatePull(distance: 90, isTracking: true)
    XCTAssertEqual(pullRefresh.dragEnded(), .refresh)

    var refreshCount = 0
    let finished = expectation(description: "refresh finished")
    pullRefresh.refresh {
      refreshCount += 1
      finished.fulfill()
    }
    pullRefresh.refresh { refreshCount += 1 }
    XCTAssertTrue(pullRefresh.isRefreshing)
    XCTAssertNil(pullRefresh.armedAction)

    await fulfillment(of: [finished], timeout: 1)
    await Task.yield()
    XCTAssertEqual(refreshCount, 1)
    XCTAssertFalse(pullRefresh.isRefreshing)
  }

  @MainActor
  func testHomePullReleasesOnlyTheStageAtTheCurrentDistance() {
    let pull = FeedPullRefresh()
    pull.updatePull(distance: 42, isTracking: false, offersNextPost: true)
    XCTAssertNil(pull.dragEnded())

    pull.updatePull(distance: 64, isTracking: false, offersNextPost: true)
    XCTAssertFalse(pull.showsRefreshHint)

    pull.updatePull(distance: 42, isTracking: true, offersNextPost: true)
    XCTAssertTrue(pull.showsNextPostHint)
    XCTAssertEqual(pull.logoDrawProgress, 0)
    XCTAssertEqual(pull.dragEnded(), .nextPost)
    XCTAssertNil(pull.dragEnded())

    pull.updatePull(distance: 55, isTracking: true, offersNextPost: true)
    let partialLogo = pull.logoDrawProgress
    XCTAssertFalse(pull.showsNextPostHint)
    XCTAssertFalse(pull.showsRefreshHint)
    XCTAssertGreaterThan(partialLogo, 0)
    XCTAssertLessThan(partialLogo, 1)
    XCTAssertEqual(pull.armedAction, .nextPost)
    pull.updatePull(distance: 64, isTracking: true, offersNextPost: true)
    XCTAssertGreaterThan(pull.logoDrawProgress, partialLogo)
    XCTAssertTrue(pull.showsRefreshHint)
    let partialHint = pull.refreshHintOpacity
    XCTAssertGreaterThan(partialHint, 0)
    XCTAssertLessThan(partialHint, 1)
    pull.updatePull(distance: 60, isTracking: true, offersNextPost: true)
    XCTAssertLessThan(pull.refreshHintOpacity, partialHint)

    pull.updatePull(distance: 90, isTracking: true, offersNextPost: true)
    XCTAssertFalse(pull.showsNextPostHint)
    XCTAssertEqual(pull.logoDrawProgress, 1)
    XCTAssertEqual(pull.armedAction, .refresh)
    XCTAssertEqual(pull.refreshHintOpacity, 1)
    pull.updatePull(distance: 42, isTracking: true, offersNextPost: true)
    XCTAssertTrue(pull.showsNextPostHint)
    XCTAssertFalse(pull.showsRefreshHint)
    XCTAssertEqual(pull.logoDrawProgress, 0)
    XCTAssertEqual(pull.refreshHintOpacity, 0)
    XCTAssertEqual(pull.armedAction, .nextPost)
    pull.updatePull(distance: 12, isTracking: true, offersNextPost: true)
    XCTAssertNil(pull.dragEnded())

    pull.updatePull(distance: 90, isTracking: true, offersNextPost: true)
    XCTAssertEqual(pull.dragEnded(), .refresh)
    XCTAssertFalse(pull.showsRefreshHint)

    pull.updatePull(distance: 90, isTracking: true, offersNextPost: true, offersFullRefresh: false)
    XCTAssertTrue(pull.showsNextPostHint)
    XCTAssertFalse(pull.showsRefreshHint)
    XCTAssertEqual(pull.dragEnded(), .nextPost)
  }

  @MainActor
  func testHomePullHapticsBuildTwiceAndTickOncePerStage() {
    var feedback = FeedPullHapticState()
    XCTAssertEqual(feedback.update(distance: 5, action: nil).intensity, 0)
    let firstRamp = feedback.update(distance: 12, action: nil)
    let nearNextPost = feedback.update(distance: 29, action: nil)
    XCTAssertGreaterThan(firstRamp.intensity, 0)
    XCTAssertGreaterThan(nearNextPost.intensity, firstRamp.intensity)
    XCTAssertNil(nearNextPost.tick)

    let nextPost = feedback.update(distance: 30, action: .nextPost)
    XCTAssertEqual(nextPost.tick, .nextPost)
    XCTAssertEqual(nextPost.intensity, 0)
    let secondRamp = feedback.update(distance: 45, action: .nextPost)
    let nearRefresh = feedback.update(distance: 71, action: .nextPost)
    XCTAssertNil(secondRamp.tick)
    XCTAssertGreaterThan(nearRefresh.intensity, secondRamp.intensity)
    XCTAssertGreaterThan(nearRefresh.intensity, nearNextPost.intensity)
    XCTAssertLessThan(feedback.update(distance: 62, action: .nextPost).intensity, nearRefresh.intensity)

    let refresh = feedback.update(distance: 72, action: .refresh)
    XCTAssertEqual(refresh.tick, .refresh)
    XCTAssertEqual(refresh.intensity, 0)
    XCTAssertNil(feedback.update(distance: 42, action: .nextPost).tick)
    XCTAssertNil(feedback.update(distance: 75, action: .refresh).tick)

    feedback = FeedPullHapticState()
    XCTAssertEqual(feedback.update(distance: 32, action: .nextPost).tick, .nextPost)
  }

  @MainActor
  func testNextPostAppearsWhileTheRelayPageIsStillInFlight() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Initial", at: now.addingTimeInterval(-60))
    let hidden = try storedNote(by: key, content: "Hidden", at: now.addingTimeInterval(-50))
    let next = try storedNote(by: key, content: "Next", at: now.addingTimeInterval(-40))
    let later = try storedNote(by: key, content: "Later", at: now.addingTimeInterval(-20))
    try await store.insert([initial])
    let started = expectation(description: "Latest relay page requested")
    let (hold, release) = AsyncStream.makeStream(of: Void.self)
    defer { release.finish() }
    let controller = HomeFeedController(
      store: store, ingester: RelayEventIngester(store: store),
      loadLatestPage: { _, _, _, _, progress, _ in
        progress(FeedPageProgress(completedSources: 0, totalSources: 2))
        started.fulfill()
        for await _ in hold { break }
        return FeedPage(items: [], cursor: nil, exhausted: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    await controller.restoreCachedPage()
    let load = Task { await controller.loadNextPost { $0.id != hidden.id } }
    await fulfillment(of: [started], timeout: 3)
    XCTAssertTrue(controller.isLoadingNextPost)
    XCTAssertEqual(controller.nextPostProgress?.totalSources, 2)

    try await store.insert([hidden, next, later])
    controller.receiveStoredEvents([hidden, next, later])
    XCTAssertEqual(controller.visibleItems.map(\.id), [next.id, initial.id])
    XCTAssertEqual(controller.nextPostInsertionID, next.id)
    XCTAssertFalse(controller.isLoadingNextPost)
    XCTAssertTrue(controller.isLoadingNewer)
    XCTAssertEqual(controller.nextQueuedPost { $0.id != hidden.id }?.id, later.id)
    XCTAssertTrue(controller.revealNextQueuedPost { $0.id != hidden.id })
    XCTAssertEqual(controller.visibleItems.map(\.id), [later.id, next.id, initial.id])
    XCTAssertEqual(controller.nextPostInsertionID, later.id)
    XCTAssertTrue(controller.isLoadingNewer)
    release.yield()
    let outcome = await load.value
    XCTAssertEqual(outcome, .updated(newerCount: 1))
  }

  @MainActor
  func testPrepareNextPostFromCacheKeepsItReadyUntilPulled() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Initial", at: now.addingTimeInterval(-60))
    let next = try storedNote(by: key, content: "Next", at: now.addingTimeInterval(-40))
    let later = try storedNote(by: key, content: "Later", at: now.addingTimeInterval(-20))
    let controller = HomeFeedController(
      store: store, ingester: RelayEventIngester(store: store),
      loadLatestPage: { _, _, _, _, _, _ in
        XCTFail("Preparing and revealing cached posts should reuse the device's store")
        return FeedPage(items: [], cursor: nil, exhausted: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    try await store.insert([initial])
    await controller.restoreCachedPage()
    try await store.insert([next, later])
    await controller.prepareNextPostFromCache { _ in true }
    XCTAssertEqual(controller.visibleItems.map(\.id), [initial.id])
    XCTAssertFalse(controller.isLoadingNewer)
    XCTAssertEqual(controller.nextQueuedPost { _ in true }?.id, next.id)
    XCTAssertTrue(controller.revealNextQueuedPost { _ in true })
    XCTAssertEqual(controller.nextQueuedPost { _ in true }?.id, later.id)
    let outcome = await controller.loadNextPost { _ in true }
    XCTAssertEqual(outcome, .updated(newerCount: 1))
    XCTAssertEqual(controller.visibleItems.map(\.id), [later.id, next.id, initial.id])
    XCTAssertNil(controller.nextQueuedPost { _ in true })
  }

  @MainActor
  func testPullRefreshCanFinishPresentationWithoutStartingAnotherRequest() async {
    let pull = FeedPullRefresh()
    let (stream, release) = AsyncStream.makeStream(of: Void.self)
    let started = expectation(description: "refresh started")
    let finished = expectation(description: "refresh finished")
    pull.refresh {
      started.fulfill()
      for await _ in stream { break }
      finished.fulfill()
    }
    await fulfillment(of: [started], timeout: 1)
    XCTAssertTrue(pull.isRefreshing)
    pull.finishPresentation()
    XCTAssertFalse(pull.isRefreshing)
    pull.refresh { XCTFail("The background refresh is still running") }
    release.yield()
    release.finish()
    await fulfillment(of: [finished], timeout: 1)
  }

  @MainActor
  func testMyVerseOlderPagesPauseAfterFilteredPagesAndRetryFromTheSameCursor() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Current #swift note", at: now)
    let older = try storedNote(
      by: key, content: "Earlier #swift note", at: now.addingTimeInterval(-100)
    )
    let olderItem = try XCTUnwrap(FeedItem(networkEvent: older))
    try await store.insert([initial])
    var requests: [Int64] = []
    let controller = HomeFeedController(
      store: store, ingester: RelayEventIngester(store: store),
      loadOlderPage: { _, _, cursor, _, _, _ in
        let time = cursor?.until ?? 0
        requests.append(time)
        switch requests.count {
        case 1, 2:
          // The relays covered the range, but its events were filtered out.
          return FeedPage(items: [], cursor: FeedCursor(until: time - 20), exhausted: false)
        case 3:
          return FeedPage(items: [], cursor: cursor, exhausted: false, hasUnansweredSources: true)
        case 4:
          return FeedPage(items: [olderItem], cursor: FeedCursor(until: time - 100), exhausted: false)
        default:
          XCTFail("Unexpected automatic request")
          return FeedPage(items: [], cursor: nil, exhausted: true)
        }
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(
      .verse(authors: [initial.publicKey], hashtags: ["swift"]), owner: "test", bootstrapImmediately: false
    )
    await controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.map(\.id), [initial.id])

    func load(automatically: Bool, until state: FeedOlderPageState) async {
      let finished = expectation(description: "Older page became \(state)")
      var didFulfill = false
      let observation = controller.$isLoadingOlder.dropFirst().sink { isLoading in
        guard !isLoading else { return }
        Task { @MainActor in
          guard controller.olderPageState == state, !didFulfill else { return }
          didFulfill = true
          finished.fulfill()
        }
      }
      controller.loadOlder(automatically: automatically)
      XCTAssertEqual(controller.olderPageState, .loading)
      await fulfillment(of: [finished], timeout: 1)
      observation.cancel()
    }

    await load(automatically: true, until: .continueManually)
    let first = Int64(initial.createdAt.timestamp) - 1
    XCTAssertEqual(requests, [first, first - 20])
    controller.loadOlder(automatically: true)
    XCTAssertEqual(controller.olderPageState, .continueManually)

    await load(automatically: false, until: .retry)
    XCTAssertEqual(requests, [first, first - 20, first - 40])
    controller.loadOlder(automatically: true)
    XCTAssertEqual(controller.olderPageState, .retry)
    XCTAssertFalse(controller.hasReachedOlderEnd)

    await load(automatically: false, until: .available)
    XCTAssertEqual(requests, [first, first - 20, first - 40, first - 40])
    XCTAssertEqual(controller.visibleItems.map(\.id), [initial.id, older.id])
  }

  @MainActor
  func testOlderLoadPresentsNextPostImmediatelyWhileRelayPageIsStillInFlight() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Visible tail", at: now)
    let intermediate = try storedNote(by: key, content: "Intermediate slower", at: now.addingTimeInterval(-20))
    let firstOlder = try storedNote(by: key, content: "First arrived older", at: now.addingTimeInterval(-40))
    let tailOlder = try storedNote(by: key, content: "Further older", at: now.addingTimeInterval(-80))
    let lateOlder = try storedNote(by: key, content: "Late slow relay older", at: now.addingTimeInterval(-120))
    let intermediateItem = try XCTUnwrap(FeedItem(networkEvent: intermediate))
    let firstItem = try XCTUnwrap(FeedItem(networkEvent: firstOlder))
    let tailItem = try XCTUnwrap(FeedItem(networkEvent: tailOlder))
    let lateItem = try XCTUnwrap(FeedItem(networkEvent: lateOlder))
    try await store.insert([initial])

    var emitItems: (@MainActor @Sendable ([FeedItem]) -> Void)?
    var emitSettled: (@MainActor @Sendable () -> Void)?
    let (hold, release) = AsyncStream.makeStream(of: FeedPage<FeedItem>.self)
    let started = expectation(description: "Streaming older relay page requested")
    let controller = HomeFeedController(
      store: store,
      ingester: RelayEventIngester(store: store),
      streamingOlderPageLoader: { _, _, _, _, _, _, onItems, onSettled in
        emitItems = onItems
        emitSettled = onSettled
        started.fulfill()
        for await page in hold { return page }
        return FeedPage(items: [], cursor: nil, exhausted: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(.profile(pubkey: initial.publicKey), bootstrapImmediately: false)
    await controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.map(\.id), [initial.id])

    controller.loadOlder()
    await fulfillment(of: [started], timeout: 1)
    XCTAssertTrue(controller.isLoadingOlder)

    emitItems?([firstItem])
    XCTAssertEqual(controller.visibleItems.map(\.id), [initial.id, firstOlder.id])
    XCTAssertTrue(controller.isLoadingOlder)

    emitItems?([intermediateItem, tailItem])
    XCTAssertEqual(
      controller.visibleItems.map(\.id),
      [initial.id, intermediate.id, firstOlder.id]
    )
    XCTAssertTrue(controller.isLoadingOlder)

    emitSettled?()
    XCTAssertFalse(controller.isLoadingOlder)
    XCTAssertEqual(
      controller.visibleItems.map(\.id),
      [initial.id, intermediate.id, firstOlder.id, tailOlder.id]
    )

    let pageFinished = expectation(description: "Late background relay finished")
    release.yield(
      FeedPage(
        items: [intermediateItem, firstItem, tailItem, lateItem],
        cursor: FeedCursor(until: Int64(lateOlder.createdAt.timestamp) - 1),
        exhausted: false
      )
    )
    release.finish()
    Task { @MainActor in
      while controller.isOlderNetworkRequestInFlight {
        await Task.yield()
      }
      pageFinished.fulfill()
    }
    await fulfillment(of: [pageFinished], timeout: 1)

    controller.loadOlder()
    XCTAssertEqual(
      controller.visibleItems.map(\.id),
      [initial.id, intermediate.id, firstOlder.id, tailOlder.id, lateOlder.id]
    )
  }

  /// Posts of one author, newest first, one minute apart.
  private func history(_ count: Int) throws -> [FeedItem] {
    let now = Date()
    return try (0..<count).map { index in
      let event = try storedNote(
        by: String(repeating: "1", count: 64), content: "Post \(index)",
        at: now.addingTimeInterval(TimeInterval(-60 * index)))
      return try XCTUnwrap(FeedItem(networkEvent: event))
    }
  }

  /// Pages through 61 posts while a relay that holds only post 50 answers the
  /// first older request together with the relay that holds them all.
  @MainActor
  private func postsShownWithSparseRelay(settlesEarly: Bool) async throws -> (shown: [String], all: [String]) {
    let posts = try history(61)
    let sparse = posts[50]
    let store = try makeStore()
    let controller = HomeFeedController(
      store: store,
      ingester: RelayEventIngester(store: store),
      streamingOlderPageLoader: { _, _, cursor, limit, _, _, onItems, onSettled in
        let until = cursor?.until ?? .max
        let rest = posts.filter { $0.createdAtTimestamp <= until }
        if rest.contains(where: { $0.id == sparse.id }) { onItems([sparse]) }
        let items = Array(rest.prefix(limit))
        onItems(items)
        if settlesEarly { onSettled() }
        return FeedPage(
          items: items, cursor: items.last.map { FeedCursor(until: $0.createdAtTimestamp - 1) },
          exhausted: items.isEmpty)
      },
      loadLatestPage: { _, _, _, _, _, _ in
        FeedPage(
          items: Array(posts.prefix(12)),
          cursor: FeedCursor(until: posts[11].createdAtTimestamp - 1), exhausted: false)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(.profile(pubkey: posts[0].pubkey), bootstrapImmediately: false)
    _ = await controller.bootstrapLatestPage()
    XCTAssertEqual(controller.visibleItems.count, 12)

    for _ in 0..<20 where !controller.hasReachedOlderEnd {
      controller.loadOlder()
      while controller.isLoadingOlder || controller.isOlderNetworkRequestInFlight { await Task.yield() }
    }
    return (controller.visibleItems.map(\.id), posts.map(\.id))
  }

  @MainActor
  func testRelayWithFewPostsDoesNotMakePagingSkipTheOnesInBetween() async throws {
    let result = try await postsShownWithSparseRelay(settlesEarly: false)
    XCTAssertEqual(result.shown, result.all)
  }

  @MainActor
  func testRowsSettledFromARelayWithFewPostsDoNotMakePagingSkip() async throws {
    let result = try await postsShownWithSparseRelay(settlesEarly: true)
    XCTAssertEqual(result.shown, result.all)
  }

  @MainActor
  func testOlderPageKeepsTheRowsTheFirstPageLeftWaiting() async throws {
    let posts = try history(40)
    let store = try makeStore()
    let (hold, release) = AsyncStream.makeStream(of: Void.self)
    let started = expectation(description: "Older page requested")
    var olderCalls = 0
    let controller = HomeFeedController(
      store: store,
      ingester: RelayEventIngester(store: store),
      streamingOlderPageLoader: { _, _, cursor, limit, _, _, _, _ in
        olderCalls += 1
        if olderCalls == 1 {
          started.fulfill()
          for await _ in hold { break }
        }
        let until = cursor?.until ?? .max
        let items = Array(posts.filter { $0.createdAtTimestamp <= until }.prefix(limit))
        return FeedPage(
          items: items, cursor: items.last.map { FeedCursor(until: $0.createdAtTimestamp - 1) },
          exhausted: items.isEmpty)
      },
      loadLatestPage: { _, _, limit, _, _, _ in
        FeedPage(
          items: Array(posts.prefix(limit)),
          cursor: FeedCursor(until: posts[limit - 1].createdAtTimestamp - 1), exhausted: false)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(.profile(pubkey: posts[0].pubkey), bootstrapImmediately: false)

    // The list asks for older posts before the first page has finished.
    controller.loadOlder()
    await fulfillment(of: [started], timeout: 1)
    _ = await controller.bootstrapLatestPage()
    XCTAssertEqual(controller.visibleItems.count, 12)
    release.yield()
    release.finish()
    while controller.isLoadingOlder || controller.isOlderNetworkRequestInFlight { await Task.yield() }

    for _ in 0..<20 where !controller.hasReachedOlderEnd {
      controller.loadOlder()
      while controller.isLoadingOlder || controller.isOlderNetworkRequestInFlight { await Task.yield() }
    }
    XCTAssertEqual(controller.visibleItems.map(\.id), posts.map(\.id))
  }

  @MainActor
  func testOlderBoundaryAdvanceDoesNotDropLoadingStateBetweenRequests() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Current #swift", at: now)
    try await store.insert([initial])

    var loadingHistory: [Bool] = []
    var calls = 0
    let controller = HomeFeedController(
      store: store,
      ingester: RelayEventIngester(store: store),
      loadOlderPage: { _, _, cursor, _, _, _ in
        calls += 1
        let time = cursor?.until ?? 0
        return FeedPage(items: [], cursor: FeedCursor(until: time - 10), exhausted: false)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(
      .verse(authors: [initial.publicKey], hashtags: ["swift"]),
      owner: "test",
      bootstrapImmediately: false
    )
    await controller.restoreCachedPage()

    let finished = expectation(description: "Boundary advance finished")
    let observation = controller.$isLoadingOlder.dropFirst().sink { isLoading in
      loadingHistory.append(isLoading)
      if !isLoading { finished.fulfill() }
    }
    controller.loadOlder(automatically: true)
    await fulfillment(of: [finished], timeout: 1)
    observation.cancel()

    XCTAssertEqual(calls, 2)
    XCTAssertEqual(loadingHistory, [true, false])
    XCTAssertEqual(controller.olderPageState, .continueManually)
  }

  @MainActor
  func testProfileRefreshFillsMissingPostsWithinTheLoadedRange() async throws {
    let store = try makeStore()
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let first = try storedNote(by: key, content: "First visible", at: now.addingTimeInterval(-20))
    let last = try storedNote(by: key, content: "Last visible", at: now.addingTimeInterval(-60))
    let recent = try storedNote(by: key, content: "New post", at: now)
    let late = try storedNote(by: key, content: "Late relay delivery", at: now.addingTimeInterval(-30))
    let cached = try storedNote(by: key, content: "Cached but not displayed", at: now.addingTimeInterval(-40))
    let historical = try storedNote(by: key, content: "For older pagination", at: now.addingTimeInterval(-80))
    try await store.insert([first, last])
    let scope = FeedScope.profile(pubkey: first.publicKey)
    let remote = try [recent, first, late, late, historical].map { try XCTUnwrap(FeedItem(networkEvent: $0)) }
    let controller = HomeFeedController(
      store: store, ingester: RelayEventIngester(store: store),
      loadLatestPage: { _, requestedScope, _, _, _, _ in
        XCTAssertEqual(requestedScope, scope)
        return FeedPage(items: remote, cursor: nil, exhausted: false, hasUnansweredSources: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(scope, bootstrapImmediately: false)
    await controller.restoreCachedPage()
    try await store.insert([cached])

    let count = await controller.refreshProfilePosts()
    XCTAssertEqual(count, 3)
    XCTAssertEqual(controller.visibleItems.map(\.id), [recent.id, first.id, late.id, cached.id, last.id])
    let repeatedCount = await controller.refreshProfilePosts()
    XCTAssertEqual(repeatedCount, 0)
  }

  @MainActor
  func testCrewRefreshPresentsVerifiedRowsWhileAnotherSourceIsStillPending() async throws {
    let suite = UUID().uuidString
    let data = try makeOfflineFeedData(suiteName: suite)
    defer {
      withExtendedLifetime(data) {}
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
    let store = try makeStore()
    let ingester = RelayEventIngester(store: store)
    let key = String(repeating: "1", count: 64)
    let now = Date()
    let initial = try storedNote(by: key, content: "Crew before the pull", at: now.addingTimeInterval(-30))
    let cached = try storedNote(by: key, content: "Crew already cached", at: now.addingTimeInterval(-20))
    let fast = try storedNote(by: key, content: "Crew from the fast relay", at: now.addingTimeInterval(-10))
    let late = try storedNote(by: key, content: "Crew from the slow relay", at: now)
    let lateItem = try XCTUnwrap(FeedItem(networkEvent: late))
    let (pendingPages, release) = AsyncStream.makeStream(of: FeedPage<FeedItem>.self)
    let started = expectation(description: "fetching the remote page")
    let controller = HomeFeedController(
      store: store, ingester: ingester,
      loadLatestPage: { _, _, _, _, onProgress, _ in
        onProgress(FeedPageProgress(completedSources: 1, totalSources: 2))
        onProgress(FeedPageProgress(completedSources: 0, totalSources: 2))
        started.fulfill()
        for await page in pendingPages { return page }
        return FeedPage(items: [], cursor: nil, exhausted: false)
      }
    )
    controller.configure(nostrData: data, allowsExternalRelayReads: false)
    let older = try (1..<controller.initialPageSize).map { offset in
      try storedNote(by: key, content: "Older Crew note \(offset)", at: now.addingTimeInterval(-30 - Double(offset)))
    }
    let initialItems = [initial] + older
    let initialIDs = initialItems.map(\.id)
    try await store.insert(initialItems)
    controller.setScope(.crew(pubkeys: [initial.publicKey]), owner: "test", bootstrapImmediately: false)
    await controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.map(\.id), initialIDs)
    try await store.insert([cached])

    var foregroundResults: [Bool] = []
    var foregroundStep: String?
    let refresh = Task {
      await controller.refreshToLatest {
        foregroundResults.append($0)
        foregroundStep = controller.latestRefreshActivity?.step
      }
    }
    await fulfillment(of: [started], timeout: 1)
    XCTAssertEqual(controller.visibleItems.map(\.id), [cached.id] + initialIDs)
    XCTAssertEqual(foregroundResults, [true])
    XCTAssertEqual(foregroundStep, HomeFeedRefreshJob.Step.readingCache.rawValue)
    XCTAssertTrue(controller.isLoadingNewer)
    let activity = try XCTUnwrap(controller.latestRefreshActivity)
    XCTAssertEqual(activity.step, HomeFeedRefreshJob.Step.readingSources.rawValue)
    XCTAssertEqual(activity.done, 1)
    XCTAssertEqual(activity.total, 2)
    XCTAssertNil(controller.loadingProgress)

    ingester.submit(fast)
    await ingester.flushNow()
    XCTAssertEqual(controller.visibleItems.map(\.id), [fast.id, cached.id] + initialIDs)
    XCTAssertEqual(foregroundResults, [true])
    XCTAssertTrue(controller.isLoadingNewer)

    release.yield(FeedPage(items: [lateItem], cursor: nil, exhausted: false, hasUnansweredSources: true))
    release.finish()
    let outcome = await refresh.value
    XCTAssertEqual(outcome, .updated(newerCount: 3))
    XCTAssertEqual(controller.visibleItems.map(\.id), [late.id, fast.id, cached.id] + initialIDs)
    XCTAssertFalse(controller.isLoadingNewer)
    XCTAssertNil(controller.latestRefreshActivity)
    XCTAssertEqual(activity.step, HomeFeedRefreshJob.Step.updatingFeed.rawValue)
    XCTAssertEqual(activity.outcome, .incomplete)
  }

  func testCrewRelayCooldownIsTemporaryAndScopedToTheQueryType() throws {
    let cooldown = CrewRelayCooldown()
    let relay = try XCTUnwrap(URL(string: "wss://relay.example"))
    let other = try XCTUnwrap(URL(string: "wss://relay.example/other"))
    let now = Date(timeIntervalSince1970: 100)
    cooldown.record(.failed, from: relay, for: .followLists, now: now)
    XCTAssertFalse(cooldown.canQuery(relay, for: .followLists, now: now.addingTimeInterval(59)))
    XCTAssertTrue(cooldown.canQuery(relay, for: .posts, now: now))
    XCTAssertTrue(cooldown.canQuery(other, for: .followLists, now: now))
    XCTAssertTrue(cooldown.canQuery(relay, for: .followLists, now: now.addingTimeInterval(60)))
    cooldown.record(.timedOut, from: relay, for: .followLists, now: now)
    cooldown.reset()
    XCTAssertTrue(cooldown.canQuery(relay, for: .followLists, now: now))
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

    session.record(["a", "b"], from: "wss://one", state: .morePages)
    session.record(["b", "c"], from: "wss://two", state: .exhausted)
    XCTAssertFalse(session.isComplete)
    XCTAssertEqual(session.completion, .incomplete)
    XCTAssertEqual(session.unpublishedPublicKeys, ["a", "b", "c"])
    session.markCandidatesPublished()

    var incompleteSession = session
    incompleteSession.record([], from: "wss://one", state: .incomplete)
    XCTAssertTrue(incompleteSession.isComplete)
    XCTAssertEqual(incompleteSession.completion, .incomplete)
    XCTAssertEqual(incompleteSession.publicKeys, ["a", "b", "c"])

    session.record(["a", "b", "d"], from: "wss://one", state: .exhausted)
    XCTAssertTrue(session.isComplete)
    XCTAssertEqual(session.completion, .full)
    XCTAssertEqual(session.publicKeys, ["a", "b", "c", "d"])
    XCTAssertEqual(session.unpublishedPublicKeys, ["d"])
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
      RUserProfile.self, RContactList.self,
      RFollowNotification.self, RZapReceipt.self,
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
        threadActivityEvents: []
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
        threadActivityEvents: []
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
      RUserProfile.self, RContactList.self,
      RFollowNotification.self, RZapReceipt.self,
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
        threadActivityEvents: []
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

  func testSectionSwipeResistsPastTheEnds() {
    XCTAssertEqual(FeedSectionPaging.shownTranslation(100, hasPrevious: false, hasNext: true), 25)
    XCTAssertEqual(FeedSectionPaging.shownTranslation(-100, hasPrevious: false, hasNext: true), -100)
  }

  func testIncomingSectionStaysExactlyBesideTheSelectedPage() {
    let width: CGFloat = 400
    let next = FeedSectionPaging.Side.next
    let previous = FeedSectionPaging.Side.previous
    XCTAssertEqual(next.incomingOffset(translation: -200, width: width), 200)
    XCTAssertEqual(next.incomingOffset(translation: -width, width: width), 0)
    XCTAssertEqual(previous.incomingOffset(translation: 200, width: width), -200)
    XCTAssertEqual(previous.incomingOffset(translation: width, width: width), 0)
    XCTAssertEqual(next.incomingOffset(translation: 0, width: width), width)
    XCTAssertEqual(previous.incomingOffset(translation: 0, width: width), -width)
  }

  func testIncomingSectionBlurClearsAsItsOffsetReachesZero() {
    XCTAssertEqual(FeedSectionPaging.blur(offset: 400, width: 400), FeedSectionPaging.maximumBlur)
    XCTAssertEqual(FeedSectionPaging.blur(offset: -200, width: 400), FeedSectionPaging.maximumBlur / 2)
    XCTAssertEqual(FeedSectionPaging.blur(offset: 0, width: 400), 0)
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

  @MainActor
  func testHomeSectionReadingPositionExpiresAndBelongsToTheAccount() {
    let controller = HomeFeedController()
    let began = ContinuousClock().now
    let crew = FeedScope.crew(pubkeys: ["friend"])
    let verse = FeedScope.verse(authors: [], hashtags: ["design"])
    let position = FeedReadingPosition(rowID: "global-post", offsetFromViewportTop: -41)
    controller.setScope(.global, owner: "alice", bootstrapImmediately: false, now: began)
    controller.recordReadingPosition(position, for: controller.listIdentity)
    controller.setScope(crew, owner: "alice", bootstrapImmediately: false, now: began)
    let crewPosition = FeedReadingPosition(rowID: "crew-post", offsetFromViewportTop: -23)
    controller.recordReadingPosition(crewPosition, for: controller.listIdentity)
    controller.setScope(verse, owner: "alice", bootstrapImmediately: false, now: began)
    let resume = began.advanced(by: .seconds(60))

    XCTAssertEqual(controller.recentReadingPosition(for: .global, owner: "alice", now: resume), position)
    XCTAssertEqual(controller.recentReadingPosition(for: crew, owner: "alice", now: resume), crewPosition)
    XCTAssertNil(controller.recentReadingPosition(for: .global, owner: "bob", now: resume))
    controller.setScope(.global, owner: "alice", bootstrapImmediately: false, now: resume)
    XCTAssertEqual(controller.readingPosition, position)

    let expired = began.advanced(by: HomeFeedController.readingPositionLifetime)
    XCTAssertNil(controller.recentReadingPosition(for: crew, owner: "alice", now: expired))
    controller.setScope(crew, owner: "alice", bootstrapImmediately: false, now: expired)
    XCTAssertNil(controller.readingPosition)

    controller.resetForIdentityChange()
    XCTAssertNil(controller.recentReadingPosition(for: .global, owner: "alice", now: resume))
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

  func testNotificationFiltersExcludeRelationshipScans() {
    let key = String(repeating: "a", count: 64)
    let notifications = ActivityScope(publicKey: key, kinds: ActivityKind.notificationKinds)
    let relationships = ActivityScope(publicKey: key, kinds: [.follow])
    let item = ActivityItem(
      followEventID: "List", followerPublicKey: String(repeating: "b", count: 64),
      targetPublicKey: key, createdAt: .now
    )
    XCTAssertFalse(notifications.matches(item))
    XCTAssertTrue(relationships.matches(item))

    XCTAssertEqual(ActivityNotificationFilter.allCases, [.all, .reactions, .zaps, .conversations, .given])
    for filter in ActivityNotificationFilter.allCases {
      let scope = ActivityScope(publicKey: key, kinds: filter.activityKinds)
      XCTAssertFalse(scope.matches(item))
      let pageFilters = NostrRelay.activityFilters(
        scope: scope, until: Timestamp(date: .now), limit: 20, followLimit: 10
      )
      XCTAssertFalse(pageFilters.flatMap { $0.eventKinds ?? [] }.contains(.custom(3)))
    }

    let liveFilters = NostrRelay.activityFilters(scope: notifications, limit: 20, followLimit: 10)
    let followerFilters = NostrRelay.activityFilters(scope: relationships, limit: 20, followLimit: 10)
    XCTAssertFalse(liveFilters.flatMap { $0.eventKinds ?? [] }.contains(.custom(3)))
    XCTAssertEqual(followerFilters.flatMap { $0.eventKinds ?? [] }, [.custom(3)])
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

  func testAvatarFollowMenuIsOfferedOnlyInGlobalAndMyVerse() {
    XCTAssertTrue(HomeView.TextNotesFilter.global.showsAvatarFollowMenu)
    XCTAssertTrue(HomeView.TextNotesFilter.verse.showsAvatarFollowMenu)
    XCTAssertFalse(HomeView.TextNotesFilter.crew.showsAvatarFollowMenu)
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

    contactList.applyFollowers([], completion: .incomplete, refreshedAt: scanDate, in: context)
    XCTAssertFalse(contactList.hasResolvedFollowers, "A failed first scan does not establish zero")
    contactList.applyFollowers(["a"], completion: .incomplete, refreshedAt: scanDate, in: context)
    XCTAssertEqual(contactList.visibleFollowedByCount, 1)
    XCTAssertTrue(contactList.isFollowersCountPartial)
    XCTAssertNil(contactList.followedByFullScanAt)

    contactList.applyFollowers(
      ["b", "a", "c"],
      completion: .full,
      refreshedAt: scanDate,
      in: context
    )
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "b", "c"])
    XCTAssertEqual(contactList.followedByFullScanAt, scanDate)

    contactList.applyFollowers(
      ["d"],
      completion: .incremental,
      refreshedAt: laterDate,
      in: context
    )
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "b", "c", "d"])
    XCTAssertEqual(contactList.followedByRefreshedAt, laterDate)
    XCTAssertEqual(contactList.followedByFullScanAt, scanDate)

    contactList.applyFollowers(["e"], completion: .incomplete, refreshedAt: laterDate + 60, in: context)
    XCTAssertEqual(contactList.followedByPublicKeys, ["a", "b", "c", "d", "e"])
    XCTAssertEqual(contactList.followedByRefreshedAt, laterDate)
    XCTAssertEqual(contactList.followedByFullScanAt, scanDate)

    contactList.applyFollowers(
      ["c", "a", "e"],
      completion: .full,
      refreshedAt: laterDate,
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

  func testQueuedFollowChangesMergeOntoTheNewestList() {
    let key = { (n: Int) in String(format: "%064x", n) }
    // The newest list on the relays, written by another app: it dropped key 2
    // and added key 5 since this device last saw the list.
    let remote = [
      EventTag(id: "p", otherInformation: key(1), "wss://relay.example", "alice"),
      EventTag(id: "p", otherInformation: key(3), "", ""),
      EventTag(id: "p", otherInformation: key(4), "", ""),
      EventTag(id: "p", otherInformation: key(5), "", ""),
    ]
    // Changes made here meanwhile: follow 6, unfollow 4, follow 7 then
    // unfollow it again, follow 1 (already followed), and a key that is not one.
    let draft = NIP02.followList(
      preserving: remote,
      applying: [
        (key(6), true),
        (key(4), false),
        (key(7), true),
        (key(7), false),
        (key(1), true),
        ("not-a-key", true),
      ]
    )

    XCTAssertEqual(NIP02.publicKeys(from: draft.tags), [key(1), key(3), key(5), key(6)])
    XCTAssertEqual(
      draft.tags.first?.otherInformation,
      [key(1), "wss://relay.example", "alice"],
      "A contact the changes keep has its relay hint and petname"
    )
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
    let schema = Schema([RUserProfile.self])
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
    let schema = Schema([RUserProfile.self])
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
  func testConnectingRelayReplaysTextNoteLookupOnOpen() async throws {
    let schema = Schema([RUserProfile.self])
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
    let socket = RecordingRelayConnection(url: try XCTUnwrap(URL(string: "wss://relay.example.com")))
    let targetEventID = String(repeating: "f", count: 64)

    relay.connection = socket
    relay.connected = false
    relay.isConnecting = true
    relay.shouldReconnect = true

    let firstSubscriptionID = UUID().uuidString
    let secondSubscriptionID = UUID().uuidString
    var firstOutcomes: [SourceOutcome] = []
    var secondOutcomes: [SourceOutcome] = []
    relay.subscribeTextNoteEvent(eventID: targetEventID, subscriptionID: firstSubscriptionID) {
      firstOutcomes.append($0.outcome)
    }
    relay.subscribeTextNoteEvent(eventID: targetEventID, subscriptionID: secondSubscriptionID) {
      secondOutcomes.append($0.outcome)
    }

    XCTAssertTrue(socket.sentMessages.isEmpty)

    relay.handleSocketEvent(.opened, from: socket)
    await Task.yield()

    XCTAssertTrue(
      socket.sentMessages.contains { $0.contains(targetEventID) },
      "A lookup started while connecting must replay its REQ once the socket opens"
    )

    relay.cancelTextNoteLookup(subscriptionID: firstSubscriptionID)
    relay.parse(.other(["EOSE", firstSubscriptionID]))
    relay.parse(.other(["EOSE", secondSubscriptionID]))

    XCTAssertEqual(firstOutcomes, [.cancelled])
    XCTAssertEqual(secondOutcomes, [.answered])
    relay.disconnect()
  }

  @MainActor
  func testRefusedOlderFeedPageKeepsItemsWithoutAdvancingItsCursor() throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let admission = HomeLiveEventAdmission()
    let url = try XCTUnwrap(URL(string: "wss://relay.example.com"))
    let socket = RecordingRelayConnection(url: url)
    let relay = NostrRelay(
      urlString: url.absoluteString,
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      eventIngester: RelayEventIngester(store: try makeStore()),
      homeLiveAdmission: { eventID, createdAt, item in
        admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    relay.connection = socket
    relay.connected = true
    defer { relay.disconnect() }

    let note = try storedNote(
      by: String(repeating: "1", count: 64),
      content: "A note from a partial page",
      at: Date()
    )
    var completedPage: FeedPage<FeedItem>?
    relay.subscribeOlderFeedItems(until: Date(), limit: 10) { completedPage = $0 }
    let request = try XCTUnwrap(socket.sentMessages.first)
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any])
    let subscriptionID = try XCTUnwrap(fields.dropFirst().first as? String)
    relay.parse(.event(subscriptionID, note))
    relay.parse(.other(["CLOSED", subscriptionID, "restricted"]))

    let page = try XCTUnwrap(completedPage)
    XCTAssertEqual(page.items.map(\.eventId), [note.id])
    XCTAssertNil(page.cursor)
    XCTAssertFalse(page.exhausted)
  }

  @MainActor
  func testStaleSocketEventsCannotReplaceCurrentConnectionState() throws {
    let schema = Schema([RUserProfile.self])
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

  func testLookupByIDReturnsAnEmptyNoteThatTheFeedHides() throws {
    let blank = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .textNote,
      tags: [], content: "", createdAt: Timestamp(date: Date())
    )

    XCTAssertEqual(NostrRelay.lookedUpItems([blank], eventID: blank.id).map(\.id), [blank.id])
    XCTAssertNil(FeedItem(networkEvent: blank))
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
  func testOpeningMessagesHasItsOwnOptInPolicyForEachAccount() throws {
    let suiteName = "MessagingAccessPolicyTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let store = SigningActionPolicyStore(defaults: defaults)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)
    XCTAssertFalse(store.requiresAuthentication(for: .openMessages, publicKey: alice))

    store.setRequiresAuthentication(true, for: .openMessages, publicKey: alice)

    XCTAssertTrue(store.requiresAuthentication(for: .openMessages, publicKey: alice))
    XCTAssertFalse(store.requiresAuthentication(for: .newMessage, publicKey: alice))
    XCTAssertFalse(store.requiresAuthentication(for: .openMessages, publicKey: bob))
  }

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
  func testCollapsingPastTheReadingPointKeepsTheCurrentPostVisible() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let model = Model(rows: [Row(id: "before", height: 300), Row(id: "reading", height: 1500)]
      + Self.rows("after", count: 20))
    let contentHeight = ContentHeight(1500)
    let host = UIHostingController(rootView: Harness(model: model, contentHeight: contentHeight))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    let index = IndexPath(item: 1, section: 0)
    let frame = try XCTUnwrap(list.layoutAttributesForItem(at: index)).frame
    list.setContentOffset(
      CGPoint(x: 0, y: frame.minY + 1200 - list.adjustedContentInset.top), animated: false
    )
    try await settle()
    contentHeight.height = 200
    try await settle()
    XCTAssertEqual(try XCTUnwrap(list.layoutAttributesForItem(at: index)).frame.height, 200, accuracy: 1)
    let collapsed = try XCTUnwrap(list.layoutAttributesForItem(at: index)).frame
    let viewportTop = list.contentOffset.y + list.adjustedContentInset.top
    let viewportBottom = list.contentOffset.y + list.bounds.height - list.adjustedContentInset.bottom
    XCTAssertGreaterThan(collapsed.maxY, viewportTop)
    XCTAssertLessThan(collapsed.minY, viewportBottom)
  }

  func testRowContentStaysAtTheTopWhileItsCellIsStillTooShort() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let contentHeight = ContentHeight(200)
    var tops: [CGFloat] = []
    let host = UIHostingController(rootView: FeedCollectionView(
      rows: [Row(id: "growing", height: 0)], footer: 0, rowSpacing: 20, contentInsets: .zero,
      registersAsContentScrollView: false,
      rowContent: { _ in
        ResizingContent(model: contentHeight)
          .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { tops.append($0) }
      },
      footerContent: { _ in Color.clear.frame(height: 44) },
      onNearEnd: {}
    ))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    let cell = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 0, section: 0)))
    XCTAssertEqual(cell.bounds.height, 200, accuracy: 1)
    let top = try XCTUnwrap(tops.last)
    tops = []
    // The state between the content's growth and the cell's.
    cell.bounds.size.height = 120
    cell.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(20))
    for height in stride(from: CGFloat(230), through: 500, by: 30) {
      contentHeight.height = height
      try await Task.sleep(for: .milliseconds(16))
    }
    try await settle()
    XCTAssertEqual(cell.bounds.height, 500, accuracy: 1)
    for value in tops { XCTAssertGreaterThanOrEqual(value, top - 1) }
  }

  private struct PinPage: Identifiable {
    let id: String
    let height: CGFloat
  }

  private final class FrameSampler: NSObject {
    private let sample: () -> Void
    init(_ sample: @escaping () -> Void) { self.sample = sample }
    @objc func tick() { sample() }
  }

  func testPostBelowThePinsFollowsTheSwipeWithoutTrailing() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let pages = [PinPage(id: "short", height: 100), PinPage(id: "tall", height: 400)]
    let selection = ProfilePinSelection()
    let host = UIHostingController(rootView: FeedCollectionView(
      rows: [Row(id: "pins", height: 0), Row(id: "next", height: 200)], footer: 0, rowSpacing: 20,
      contentInsets: .zero, registersAsContentScrollView: false,
      rowContent: { row in
        if row.id == "pins" {
          ProfilePinCarousel(pages: pages, selection: selection) { Color.blue.frame(height: $0.height) }
        } else {
          Color.red.frame(height: row.height)
        }
      },
      footerContent: { _ in Color.clear.frame(height: 44) },
      onNearEnd: {}
    ))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    let next = try XCTUnwrap(list.cellForItem(at: IndexPath(item: 1, section: 0)))
    let start = next.frame.minY
    var moving = 0
    var animatedByTheList = 0
    let sampler = FrameSampler {
      if next.frame.minY > start + 20, next.frame.minY < start + 280 {
        moving += 1
        if next.layer.animationKeys()?.isEmpty == false { animatedByTheList += 1 }
      }
    }
    let link = CADisplayLink(target: sampler, selector: #selector(FrameSampler.tick))
    link.add(to: .main, forMode: .common)
    defer { link.invalidate() }
    withAnimation(.linear(duration: 0.6)) { selection.move(by: 1, in: pages.map(\.id)) }
    for _ in 0..<4 { try await settle() }
    XCTAssertEqual(next.frame.minY, start + 300, accuracy: 2)
    XCTAssertGreaterThan(moving, 3)
    XCTAssertEqual(animatedByTheList, 0)
  }

  func testHydratedPostResizesWithoutOverlappingFollowingRows() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let model = Model(rows: [Row(id: "before", height: 300), Row(id: "reading", height: 900)]
      + Self.rows("after", count: 20))
    let contentHeight = ContentHeight(900)
    let host = UIHostingController(rootView: Harness(model: model, contentHeight: contentHeight))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    let index = IndexPath(item: 1, section: 0)
    let frame = try XCTUnwrap(list.layoutAttributesForItem(at: index)).frame
    list.setContentOffset(
      CGPoint(x: 0, y: frame.minY + 100 - list.adjustedContentInset.top), animated: false
    )
    try await settle()

    // Update the hosted content itself, without changing the feed row or
    // reconfiguring its cell, as an asynchronous attachment does.
    let initialReadingY = try readingY(of: "reading", in: list, model: model)
    for height: CGFloat in [1500, 900, 1800, 900] {
      contentHeight.height = height
      try await settle()
      let resizedFrame = try XCTUnwrap(list.layoutAttributesForItem(at: index)).frame
      XCTAssertEqual(resizedFrame.height, height, accuracy: 1)
      let followingFrame = try XCTUnwrap(list.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))).frame
      XCTAssertGreaterThanOrEqual(followingFrame.minY, resizedFrame.maxY, "Hydrated content must push subsequent rows down instead of overlapping them.")
      XCTAssertEqual(try readingY(of: "reading", in: list, model: model), initialReadingY, accuracy: 1)
      let viewportTop = list.contentOffset.y + list.adjustedContentInset.top
      let viewportBottom = list.contentOffset.y + list.bounds.height - list.adjustedContentInset.bottom
      XCTAssertGreaterThan(resizedFrame.maxY, viewportTop, "Hydration must retain the post being read.")
      XCTAssertLessThan(resizedFrame.minY, viewportBottom)
    }
  }

  func testLinkPreviewExpandsWithItsHostedPost() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let url = try XCTUnwrap(URL(string: "https://preview.example/article"))
    let descriptor = try XCTUnwrap(LinkPreviewDescriptor.detect(url: url))
    let response = AsyncStream.makeStream(of: ResolvedLinkPreview.self)
    let rows = [Row(id: "before", height: 150), Row(id: "preview", height: 0)] + Self.rows("after", count: 14)
    var previewHeight: CGFloat = 0
    var actionsBottom: CGFloat = 0
    let host = UIHostingController(rootView: FeedCollectionView(
      rows: rows,
      footer: FeedOlderPageState.available,
      scrollToTopRequest: 0,
      rowSpacing: 12,
      contentInsets: .zero,
      rowContent: { row in
        if row.id == "preview" {
          VStack(spacing: 8) {
            Color.blue.frame(height: 80)
            LinkPreviewCard(descriptor: descriptor) { _ in
              var iterator = response.stream.makeAsyncIterator()
              guard let preview = await iterator.next() else { throw CancellationError() }
              return preview
            }
            .frame(width: 280)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { previewHeight = $0 }
            Color.blue.frame(height: 28)
              .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .named("preview test post")).maxY }) {
                actionsBottom = $0
              }
          }
          .coordinateSpace(name: "preview test post")
        } else {
          Color.blue.frame(height: row.height)
        }
      },
      footerContent: { _ in Color.clear.frame(height: 44) },
      onNearEnd: {}
    ))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      response.continuation.finish()
      window.isHidden = true
    }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    let previewIndex = IndexPath(item: 1, section: 0)
    let followingIndex = IndexPath(item: 2, section: 0)
    let initialCell = try XCTUnwrap(list.cellForItem(at: previewIndex))
    let initial = initialCell.frame
    let originalClipping = initialCell.clipsToBounds
    let initialPreviewHeight = previewHeight
    XCTAssertGreaterThan(initialPreviewHeight, 0)
    list.setContentOffset(CGPoint(x: 0, y: initial.minY + 40 - list.adjustedContentInset.top), animated: false)
    try await settle()
    let readingY = initial.minY - list.contentOffset.y

    let artwork = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 90)).image { context in
      UIColor.systemOrange.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 160, height: 90))
    }
    response.continuation.yield(ResolvedLinkPreview(
      title: "Preview with a picture", displayURL: url.absoluteString, destinationURL: url, artwork: artwork, icon: nil
    ))

    var sampledHeights = Set<Int>()
    var sampledPreviewHeights = Set<Int>()
    for _ in 0..<28 {
      try await Task.sleep(for: .milliseconds(16))
      let cell = try XCTUnwrap(list.cellForItem(at: previewIndex))
      let following = try XCTUnwrap(list.cellForItem(at: followingIndex))
      let visibleLayer = cell.layer.presentation()
      let visibleFrame = visibleLayer?.frame ?? cell.frame
      let followingFrame = following.layer.presentation()?.frame ?? following.frame
      sampledHeights.insert(Int(visibleFrame.height.rounded()))
      sampledPreviewHeights.insert(Int(previewHeight.rounded()))
      XCTAssertLessThanOrEqual(visibleFrame.maxY, followingFrame.minY + 1)
      if actionsBottom > visibleFrame.height + 2 {
        XCTAssertTrue(visibleLayer?.masksToBounds ?? cell.clipsToBounds, "The row must contain its actions during the resize.")
      }
      XCTAssertEqual(cell.frame.minY - list.contentOffset.y, readingY, accuracy: 2)
    }
    // The spring can still be installed after it looks settled. The host
    // releases its temporary drawing boundary when SwiftUI removes it.
    for _ in 0..<20 {
      if list.cellForItem(at: previewIndex)?.clipsToBounds == originalClipping { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    let finalCell = try XCTUnwrap(list.cellForItem(at: previewIndex))
    let final = finalCell.frame
    XCTAssertEqual(finalCell.clipsToBounds, originalClipping)
    XCTAssertLessThanOrEqual(actionsBottom, final.height + 1)
    XCTAssertGreaterThan(final.height, initial.height + 120)
    XCTAssertTrue(sampledHeights.contains { CGFloat($0) > initial.height + 5 && CGFloat($0) < final.height - 5 })
    let finalPreviewHeight = previewHeight
    XCTAssertTrue(sampledPreviewHeights.contains {
      CGFloat($0) > initialPreviewHeight + 5 && CGFloat($0) < finalPreviewHeight - 5
    })
  }

  private struct Row: Identifiable, Equatable {
    let id: String
    let height: CGFloat
  }

  private final class ContentHeight: ObservableObject {
    @Published var height: CGFloat
    init(_ height: CGFloat) { self.height = height }
  }

  private struct ResizingContent: View {
    @ObservedObject var model: ContentHeight
    var body: some View { Color.blue.frame(height: model.height) }
  }

  private final class Model: ObservableObject {
    @Published var rows: [Row]
    @Published var scrollToTopRequest = 0
    @Published var isLoadingNextPost = false
    var nearEndCount = 0
    var releasedPullCount = 0

    init(rows: [Row]) {
      self.rows = rows
    }
  }

  private struct PullLayoutHarness: View {
    @ObservedObject var model: Model
    @ObservedObject var pullRefresh: FeedPullRefresh

    var body: some View {
      FeedRefreshContainer(
        pullRefresh: pullRefresh,
        refreshStatus: Text("Reading sources…"),
        nextPostStatus: model.isLoadingNextPost ? Text("Loading next post…") : nil
      ) {
        Harness(
          model: model,
          onPull: { distance, _ in pullRefresh.recordPullDistance(distance) },
          onDragEnded: { model.releasedPullCount += 1 }
        )
      }
    }
  }

  private struct Harness: View {
    @ObservedObject var model: Model
    var contentHeight: ContentHeight? = nil
    var onPull: (CGFloat, Bool) -> Void = { _, _ in }
    var onDragEnded: () -> Void = {}

    var body: some View {
      FeedCollectionView(
        rows: model.rows,
        footer: FeedOlderPageState.available,
        scrollToTopRequest: model.scrollToTopRequest,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in
          if row.id == "reading", let contentHeight {
            ResizingContent(model: contentHeight)
          } else {
            Color.blue.frame(height: row.height)
          }
        },
        footerContent: { _ in Color.clear.frame(height: 44) },
        onNearEnd: { model.nearEndCount += 1 },
        onPull: onPull,
        onDragEnded: onDragEnded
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

  private struct SectionReadingHarness: View {
    let section: String
    let rows: [Row]
    let position: FeedReadingPosition?
    let onPosition: (FeedReadingPosition?) -> Void

    var body: some View {
      FeedCollectionView(
        rows: rows, footer: 0, contentIdentity: section, initialReadingPosition: position,
        rowSpacing: 20, contentInsets: .zero, registersAsContentScrollView: false,
        rowContent: { row in Color.blue.frame(height: row.height) },
        footerContent: { _ in Color.clear.frame(height: 44) },
        onNearEnd: {}, onReadingPositionChange: onPosition
      )
    }
  }

  func testSectionOpeningRestoresTheSamePartOfThePostInPreviewAndLiveList() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let global = Self.rows("global", count: 32)
    var lastPosition: FeedReadingPosition?
    func section(_ name: String, rows: [Row], position: FeedReadingPosition? = nil) -> SectionReadingHarness {
      SectionReadingHarness(section: name, rows: rows, position: position) { lastPosition = $0 }
    }
    let host = UIHostingController(rootView: section("global", rows: global))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let live = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    live.scrollToItem(at: IndexPath(item: 15, section: 0), at: .top, animated: false)
    try await settle()
    live.contentOffset.y += 36
    try await settle()
    let saved = try XCTUnwrap(lastPosition)
    XCTAssertEqual(saved.rowID, "global-15")
    XCTAssertEqual(saved.offsetFromViewportTop, -36, accuracy: 1)

    host.rootView = section("crew", rows: Self.rows("crew", count: 20))
    try await settle()
    XCTAssertEqual(live.contentOffset.y, -live.adjustedContentInset.top, accuracy: 1)
    lastPosition = nil
    host.rootView = section("global", rows: global, position: saved)
    try await settle()
    try assertPosition(lastPosition, equals: saved)

    lastPosition = nil
    let preview = UIHostingController(rootView: section("global", rows: global, position: saved))
    window.rootViewController = preview
    try await settle()
    try assertPosition(lastPosition, equals: saved)
  }

  private struct HeaderHarness: View {
    let rows: [Row]
    var request: FeedHeaderScrollRequest?
    var headerHeight: CGFloat = 400

    var body: some View {
      FeedCollectionView(
        header: headerHeight, rows: rows, footer: 0, headerScrollRequest: request,
        rowSpacing: 16, contentInsets: .zero, registersAsContentScrollView: false,
        headerContent: { Color.red.frame(height: $0) },
        rowContent: { row in Color.blue.frame(height: row.height) },
        footerContent: { _ in Color.clear.frame(height: 44) },
        onNearEnd: {}
      )
    }
  }

  func testHeaderScrollRequestHoldsItsPlaceWhileASectionIsShortAndThenLoads() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: HeaderHarness(rows: Self.rows("notes", count: 30)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
    func offset() -> CGFloat { list.contentOffset.y + list.adjustedContentInset.top }
    list.scrollToItem(at: IndexPath(item: 15, section: 0), at: .top, animated: false)
    try await settle()
    XCTAssertGreaterThan(offset(), 1_000)

    let request = FeedHeaderScrollRequest(id: 1, headerOffset: 356)
    host.rootView = HeaderHarness(rows: [], request: request)
    try await settle()
    XCTAssertEqual(offset(), 356, accuracy: 1)
    XCTAssertGreaterThan(list.contentInset.bottom, 0)

    host.rootView = HeaderHarness(rows: Self.rows("media", count: 1), request: request)
    try await settle()
    XCTAssertEqual(offset(), 356, accuracy: 1)

    host.rootView = HeaderHarness(rows: Self.rows("media", count: 30), request: request)
    try await settle()
    XCTAssertEqual(offset(), 356, accuracy: 1)
    XCTAssertEqual(list.contentInset.bottom, 0, accuracy: 1)

    // Newer rows that arrive while the section is still at its start show first.
    let newer = Self.rows("newer", count: 3) + Self.rows("media", count: 30)
    host.rootView = HeaderHarness(rows: newer, request: request)
    try await settle()
    XCTAssertEqual(offset(), 356, accuracy: 1)

    // The header grows by a line of text, and the section stays under its tabs.
    let grown = FeedHeaderScrollRequest(id: 1, headerOffset: 382)
    host.rootView = HeaderHarness(rows: newer, request: grown, headerHeight: 426)
    try await settle()
    XCTAssertEqual(offset(), 382, accuracy: 1)

    // A list that gets shorter than that place keeps it too.
    host.rootView = HeaderHarness(rows: [], request: grown, headerHeight: 426)
    try await settle()
    XCTAssertEqual(offset(), 382, accuracy: 1)
    host.rootView = HeaderHarness(rows: newer, request: grown, headerHeight: 426)
    try await settle()
    XCTAssertEqual(offset(), 382, accuracy: 1)

    // The same request does not pull a reader back.
    list.scrollToItem(at: IndexPath(item: 10, section: 0), at: .top, animated: false)
    try await settle()
    host.rootView = HeaderHarness(rows: newer + Self.rows("older", count: 1), request: request)
    try await settle()
    XCTAssertGreaterThan(offset(), 1_000)
  }

  func testProfilePinSelectionTracksIdentityAndStopsAtBothEnds() {
    let selection = ProfilePinSelection()
    let ids = ["note", "article", "photo"]
    selection.move(by: -1, in: ids)
    XCTAssertEqual(selection.index(in: ids), 0)
    selection.move(by: 1, in: ids)
    XCTAssertEqual(selection.id, "article")
    XCTAssertEqual(selection.index(in: ["photo", "note", "article"]), 2)
    XCTAssertEqual(selection.index(in: ["photo", "note"]), 0)
    selection.move(by: 1, in: ids)
    selection.move(by: 1, in: ids)
    XCTAssertEqual(selection.id, "photo")
  }

  func testProfilePinPagerHeightFollowsTheSwipe() {
    let heights = ProfilePinHeights()
    let ids = ["short", "tall", "unmeasured"]
    XCTAssertNil(heights.height(ids: ids, index: 0))
    heights.measured = ["short": 100, "tall": 300]
    let steps: [(progress: CGFloat, height: CGFloat)] = [
      (-0.2, 100), (0, 100), (0.25, 150), (0.5, 200), (1, 300), (1.5, 300),
    ]
    for step in steps {
      heights.progress = step.progress
      XCTAssertEqual(
        heights.height(ids: ids, index: step.progress < 0.5 ? 0 : 1) ?? 0, step.height, accuracy: 0.01)
    }
  }

  func testProfilePinCarouselKeepsThePageOnScreenWhenPinsArriveBeforeIt() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let selection = ProfilePinSelection()
    let pages = Self.rows("pin", count: 3)
    func carousel(_ rows: [Row]) -> some View {
      ProfilePinCarousel(pages: rows, selection: selection) { Color.blue.frame(height: $0.height) }
        .frame(width: 300)
    }
    let host = UIHostingController(rootView: carousel([pages[1]]))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    XCTAssertEqual(selection.id, pages[1].id)
    host.rootView = carousel(pages)
    try await settle()
    let pager = try XCTUnwrap(host.view.firstFeedSubview(ofType: UIScrollView.self))
    XCTAssertEqual(selection.id, pages[1].id)
    XCTAssertEqual(pager.contentOffset.x, 300, accuracy: 1)
    XCTAssertEqual(pager.bounds.height, pages[1].height, accuracy: 1)

    // Halfway to the next page the height is halfway too, with no jump.
    pager.contentOffset.x = 450
    try await settle()
    XCTAssertEqual(pager.bounds.height, (pages[1].height + pages[2].height) / 2, accuracy: 1)
  }

  func testProfilePinCarouselPagesAtFullWidthAndFitsEachPost() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let selection = ProfilePinSelection()
    let pages = Self.rows("pin", count: 2)
    func carousel(_ rows: [Row]) -> some View {
      ProfilePinCarousel(pages: rows, selection: selection) { page in
        Color.blue.frame(height: page.height)
      }
      .frame(width: 300)
    }
    let host = UIHostingController(rootView: carousel(pages))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()
    let pager = try XCTUnwrap(host.view.firstFeedSubview(ofType: UIScrollView.self))
    XCTAssertEqual(pager.bounds.width, 300, accuracy: 1)
    XCTAssertEqual(pager.contentSize.width, 600, accuracy: 1)
    XCTAssertEqual(pager.bounds.height, pages[0].height, accuracy: 1)
    selection.move(by: 1, in: pages.map(\.id))
    try await settle()
    XCTAssertEqual(pager.contentOffset.x, 300, accuracy: 1)
    XCTAssertEqual(pager.bounds.height, pages[1].height, accuracy: 1)
    selection.move(by: -1, in: pages.map(\.id))
    try await settle()
    XCTAssertEqual(pager.contentOffset.x, 0, accuracy: 1)
    XCTAssertEqual(selection.index(in: pages.map(\.id)), 0)
    XCTAssertEqual(pager.bounds.height, pages[0].height, accuracy: 1)
    host.rootView = carousel(Array(pages.reversed()))
    try await settle()
    XCTAssertEqual(selection.id, pages[0].id)
    XCTAssertEqual(pager.contentOffset.x, 300, accuracy: 1)
    XCTAssertEqual(pager.bounds.height, pages[0].height, accuracy: 1)
    host.rootView = carousel([pages[0]])
    try await settle()
    XCTAssertNil(host.view.firstFeedSubview(ofType: UIScrollView.self))
  }

  func testProfileSectionsFloatOnlyWhileScrollingBackPastTheHeaderTabs() {
    let selection = ProfileActivitySelection()
    selection.updateScrollDirection(.towardStart)
    selection.updateScrollOffset(900)
    XCTAssertFalse(selection.isFloating, "The header has not been laid out yet")
    selection.updateTabsOffset(356)
    XCTAssertTrue(selection.isFloating)
    selection.updateScrollDirection(.towardEnd)
    XCTAssertFalse(selection.isFloating)
    selection.updateScrollOffset(1_200)
    XCTAssertFalse(selection.isFloating)
    selection.updateScrollDirection(.towardStart)
    XCTAssertTrue(selection.isFloating)
    selection.updateScrollOffset(200)
    XCTAssertFalse(selection.isFloating, "The header's tabs are back in view")

    selection.select(.replies)
    XCTAssertNil(selection.scrollRequest, "Tabs in the header leave the profile where it is")

    selection.updateScrollOffset(900)
    selection.select(.media)
    XCTAssertEqual(selection.scrollRequest, FeedHeaderScrollRequest(id: 1, headerOffset: 356))
    selection.updateScrollOffset(356)
    XCTAssertTrue(selection.isFloating, "The pills stay after opening a section")
    selection.select(.media)
    XCTAssertEqual(selection.scrollRequest?.id, 1)
    selection.select(.voice)
    XCTAssertEqual(selection.scrollRequest?.id, 2)

    selection.updateTabsOffset(382)
    XCTAssertEqual(selection.scrollRequest, FeedHeaderScrollRequest(id: 2, headerOffset: 382))

    selection.updateScrollOffset(0)
    XCTAssertFalse(selection.isFloating)
  }

  func testDragDirectionIgnoresSmallMovementsAndFollowsTurns() {
    var drag = FeedDragDirection()
    XCTAssertNil(drag.update(translation: -8))
    XCTAssertEqual(drag.update(translation: -20), .towardEnd)
    XCTAssertNil(drag.update(translation: -200))
    XCTAssertNil(drag.update(translation: -192), "A finger trembles without turning")
    XCTAssertEqual(drag.update(translation: -188), .towardStart)
    XCTAssertNil(drag.update(translation: -100))
    XCTAssertEqual(drag.update(translation: -112), .towardEnd)
    drag.begin()
    XCTAssertEqual(drag.update(translation: 12), .towardStart)
  }

  private func assertPosition(_ actual: FeedReadingPosition?, equals expected: FeedReadingPosition) throws {
    let actual = try XCTUnwrap(actual)
    XCTAssertEqual(actual.rowID, expected.rowID)
    XCTAssertEqual(actual.offsetFromViewportTop, expected.offsetFromViewportTop, accuracy: 1)
  }

  private struct MountedSectionHarness: View {
    let selected: String
    let incoming: String?
    let rows: [Row]
    let pullRefresh: FeedPullRefresh

    var body: some View {
      FeedSectionPages(
        selection: selected, incoming: incoming, translation: incoming == nil ? 0 : 390,
        incomingOffset: 0, width: 390, safeAreaInsets: EdgeInsets()
      ) { section, isActive in
        FeedRefreshContainer(pullRefresh: pullRefresh, isActive: isActive) {
          FeedCollectionView(
            rows: rows, footer: 0, contentIdentity: section,
            initialReadingPosition: section == "global"
              ? FeedReadingPosition(rowID: "post-15", offsetFromViewportTop: -36) : nil,
            rowSpacing: 20, contentInsets: .zero, isInteractive: isActive, registersAsContentScrollView: isActive,
            rowContent: { row in Color.blue.frame(height: row.height) },
            footerContent: { _ in Color.clear.frame(height: 44) },
            onNearEnd: {}
          )
        }
      }
    }
  }

  func testPromotingAnIncomingSectionKeepsItsCollectionAndReadingPosition() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    let rows = Self.rows("post", count: 32)
    let pullRefresh = FeedPullRefresh()
    let host = UIHostingController(rootView: MountedSectionHarness(
      selected: "crew", incoming: "global", rows: rows, pullRefresh: pullRefresh
    ))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await settle()

    func collections(in view: UIView) -> [UICollectionView] {
      if let list = view as? UICollectionView { return [list] }
      return view.subviews.flatMap(collections(in:))
    }

    let before = collections(in: host.view)
    XCTAssertEqual(before.count, 2)
    let destination = try XCTUnwrap(before.first { !$0.isScrollEnabled })
    let index = IndexPath(item: 15, section: 0)
    func postOffset() throws -> CGFloat {
      let frame = try XCTUnwrap(destination.layoutAttributesForItem(at: index)).frame
      return frame.minY - destination.contentOffset.y - destination.adjustedContentInset.top
    }
    let initialOffset = try postOffset()
    XCTAssertEqual(initialOffset, -36, accuracy: 1)
    let originalSize = destination.bounds.size

    host.rootView = MountedSectionHarness(selected: "global", incoming: nil, rows: rows, pullRefresh: pullRefresh)
    try await settle()

    let after = collections(in: host.view)
    XCTAssertEqual(after.count, 1)
    XCTAssertTrue(after.first === destination)
    XCTAssertTrue(destination.isScrollEnabled)
    XCTAssertEqual(destination.bounds.size, originalSize)
    XCTAssertEqual(try postOffset(), initialOffset, accuracy: 1)

    host.rootView = MountedSectionHarness(selected: "global", incoming: "crew", rows: rows, pullRefresh: pullRefresh)
    try await settle()
    XCTAssertEqual(collections(in: host.view).count, 2)

    host.rootView = MountedSectionHarness(selected: "global", incoming: nil, rows: rows, pullRefresh: pullRefresh)
    try await settle()
    XCTAssertEqual(collections(in: host.view).count, 1)
    XCTAssertTrue(collections(in: host.view).first === destination)
    XCTAssertEqual(try postOffset(), initialOffset, accuracy: 1)
  }

  func testPullIndicatorsKeepTheFirstRowAtTheDraggedPosition() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }

    for (section, rowCount) in [("Global", 16), ("Crew", 12), ("My Verse", 5)] {
      let model = Model(rows: Self.rows(section, count: rowCount))
      let pullRefresh = FeedPullRefresh()
      let host = UIHostingController(rootView: PullLayoutHarness(model: model, pullRefresh: pullRefresh))
      window.rootViewController = host
      window.makeKeyAndVisible()
      try await settle()
      let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))
      let item = IndexPath(item: 0, section: 0)

      func firstRowY() throws -> CGFloat {
        let frame = try XCTUnwrap(list.layoutAttributesForItem(at: item)?.frame)
        return list.convert(frame.origin, to: window).y
      }

      func setPull(_ distance: CGFloat, tracking: Bool = true) {
        list.contentOffset.y = -list.adjustedContentInset.top - distance
        if tracking {
          let actualDistance = max(0, -list.contentOffset.y - list.adjustedContentInset.top)
          pullRefresh.updatePull(distance: actualDistance, isTracking: true, offersNextPost: true)
        }
      }

      func verifyRepeatPullWhileLoading() async throws {
        let top = -list.adjustedContentInset.top
        let loadingY = try firstRowY()
        list.delegate?.scrollViewWillBeginDragging?(list)
        setPull(40, tracking: false)
        try await settle()
        XCTAssertEqual(list.contentOffset.y, top, accuracy: 0.5, section)
        XCTAssertEqual(try firstRowY(), loadingY, accuracy: 0.5, section)

        list.contentOffset.y = top + 36
        try await settle()
        XCTAssertEqual(try firstRowY(), loadingY - 36, accuracy: 0.5, section)
        setPull(40, tracking: false)
        try await settle()
        XCTAssertEqual(try firstRowY(), loadingY, accuracy: 0.5, section)

        var target = CGPoint(x: 0, y: top - 40)
        list.delegate?.scrollViewWillEndDragging?(list, withVelocity: .zero, targetContentOffset: &target)
        XCTAssertEqual(target.y, top, accuracy: 0.5, section)
        XCTAssertEqual(model.releasedPullCount, 0, section)
        list.delegate?.scrollViewDidEndDragging?(list, willDecelerate: false)
      }

      let restingY = try firstRowY()
      let itemCount = list.numberOfItems(inSection: 0)
      setPull(40)
      try await settle()
      let shortReleaseY = try firstRowY()
      XCTAssertEqual(shortReleaseY, restingY + 40, accuracy: 0.5, section)
      XCTAssertEqual(pullRefresh.dragEnded(), .nextPost, section)
      pullRefresh.clearGesturePreview()
      model.isLoadingNextPost = true
      try await settle()
      XCTAssertEqual(try firstRowY(), shortReleaseY, accuracy: 0.5, section)
      XCTAssertEqual(list.numberOfItems(inSection: 0), itemCount, section)
      setPull(18, tracking: false)
      try await settle()
      let shortLoadingY = try firstRowY()
      setPull(0, tracking: false)
      try await settle()
      XCTAssertEqual(try firstRowY(), shortLoadingY, accuracy: 0.5, section)
      try await verifyRepeatPullWhileLoading()
      model.isLoadingNextPost = false
      try await settle()
      XCTAssertEqual(try firstRowY(), restingY, accuracy: 0.5, section)

      for distance: CGFloat in [55, 64, 90] {
        setPull(distance)
        try await settle()
        XCTAssertEqual(try firstRowY(), restingY + distance, accuracy: 0.5, section)
      }
      let longReleaseY = try firstRowY()
      XCTAssertEqual(pullRefresh.dragEnded(), .refresh, section)
      let (hold, finish) = AsyncStream<Void>.makeStream()
      pullRefresh.refresh { for await _ in hold { break } }
      try await settle()
      XCTAssertEqual(try firstRowY(), longReleaseY, accuracy: 0.5, section)
      setPull(38, tracking: false)
      try await settle()
      let longLoadingY = try firstRowY()
      setPull(0, tracking: false)
      try await settle()
      XCTAssertEqual(try firstRowY(), longLoadingY, accuracy: 0.5, section)
      XCTAssertEqual(list.numberOfItems(inSection: 0), itemCount, section)
      try await verifyRepeatPullWhileLoading()
      finish.finish()
      try await settle()
      XCTAssertEqual(try firstRowY(), restingY, accuracy: 0.5, section)
    }
  }

  func testEmptyFeedAcceptsAnotherPullWhenTheRefreshStatusDisappears() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }

    let model = Model(rows: [])
    let pullRefresh = FeedPullRefresh()
    let host = UIHostingController(rootView: PullLayoutHarness(model: model, pullRefresh: pullRefresh))
    window.rootViewController = host
    window.makeKeyAndVisible()
    try await settle()
    let list = try XCTUnwrap(host.view.firstFeedSubview(ofType: UICollectionView.self))

    let (hold, finish) = AsyncStream<Void>.makeStream()
    defer { finish.finish() }
    pullRefresh.refresh { for await _ in hold { break } }
    try await settle()
    list.delegate?.scrollViewWillBeginDragging?(list)
    let top = -list.adjustedContentInset.top
    list.contentOffset.y = top - 80
    XCTAssertEqual(list.contentOffset.y, top, accuracy: 0.5)

    finish.finish()
    try await settle()
    XCTAssertFalse(pullRefresh.isRefreshing)

    list.contentOffset.y = top - 80
    var target = CGPoint(x: 0, y: top)
    list.delegate?.scrollViewWillEndDragging?(list, withVelocity: .zero, targetContentOffset: &target)
    XCTAssertEqual(pullRefresh.pullDistance, 80, accuracy: 0.5)
    XCTAssertEqual(model.releasedPullCount, 1)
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
    let suite = UUID().uuidString
    let data = try makeOfflineFeedData(suiteName: suite)
    defer {
      withExtendedLifetime(data) {}
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
    let store = try makeStore()
    let now = Date()
    let keys = (0..<50).map { String(format: "%064x", $0 + 1) }
    let authors = try keys.map { try XCTUnwrap(privkey_to_pubkey(privkey: $0)) }
    let rows = try keys.enumerated().map { index, key in
      try storedNote(by: key, content: "Crew post \(index)", at: now.addingTimeInterval(-Double(index)))
    }
    try await store.insert(rows)

    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.configure(nostrData: data, allowsExternalRelayReads: false)
    var crew = Set(authors.dropFirst())
    controller.setScope(.crew(pubkeys: crew), owner: "alice", bootstrapImmediately: false)
    await controller.restoreCachedPage()
    let olderLoaded = expectation(description: "Older Crew rows loaded")
    let observer = controller.$isLoadingOlder.dropFirst().filter { !$0 }.first()
      .sink { _ in olderLoaded.fulfill() }
    controller.loadOlder()
    await fulfillment(of: [olderLoaded], timeout: 3)
    withExtendedLifetime(observer) {}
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

    let newMemberLoaded = expectation(description: "Cached post from the added Crew member arrives")
    let newMemberObserver = controller.$visibleItems.filter { $0.first?.id == rows[0].id }.first()
      .sink { _ in newMemberLoaded.fulfill() }
    crew.insert(authors[0])
    controller.setScope(.crew(pubkeys: crew), owner: "alice")
    await fulfillment(of: [newMemberLoaded], timeout: 3)
    withExtendedLifetime(newMemberObserver) {}
    try await settle()
    XCTAssertEqual(controller.visibleItems.first?.id, rows[0].id)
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

  func testCrewWaitsForFollowListOnlyWhenSelectedAccountIsUnresolved() {
    XCTAssertTrue(
      CrewFeedReadiness.isWaitingForFollowList(
        isCrewSection: true,
        hasSelectedAccount: true,
        isFollowListResolved: false
      )
    )
    XCTAssertFalse(
      CrewFeedReadiness.isWaitingForFollowList(
        isCrewSection: true,
        hasSelectedAccount: true,
        isFollowListResolved: true
      )
    )
    XCTAssertFalse(
      CrewFeedReadiness.isWaitingForFollowList(
        isCrewSection: false,
        hasSelectedAccount: true,
        isFollowListResolved: false
      )
    )
    XCTAssertFalse(
      CrewFeedReadiness.isWaitingForFollowList(
        isCrewSection: true,
        hasSelectedAccount: false,
        isFollowListResolved: false
      )
    )
  }

  @MainActor
  func testFollowListActivityTracksLoadingFailureAndReset() {
    let activity = FollowListActivity()
    let key = String(repeating: "a", count: 64)

    XCTAssertEqual(activity.state(for: key), .idle)

    activity.began(key.uppercased())
    XCTAssertEqual(activity.state(for: key), .loading)

    activity.finished(key, resolved: false)
    XCTAssertEqual(activity.state(for: key), .failed)

    activity.finished(key, resolved: true)
    XCTAssertEqual(activity.state(for: key), .idle)

    activity.finished(key, resolved: false)
    activity.resetAll()
    XCTAssertEqual(activity.state(for: key), .idle)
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

final class BlankNoteFeedTests: XCTestCase {
  private func item(content: String, tags: [EventTag] = []) throws -> FeedItem {
    FeedItem(textNoteEvent: try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .textNote,
      tags: tags, content: content, createdAt: Timestamp(date: Date())
    ))
  }

  func testEmptyAnnouncementsStayOutOfFeeds() throws {
    let tags = [EventTag(id: "t", otherInformation: "miasma-peer")]
    for content in ["", " \n\u{200B}"] {
      let blank = try item(content: content, tags: tags)
      XCTAssertFalse(blank.isEligibleForFeed)
      XCTAssertFalse(FeedScope.global.accepts(blank))
    }
  }

  func testTextAndQuotesAreNotBlank() throws {
    XCTAssertFalse(try item(content: "hola").isBlankNote)
    let quote = [EventTag(id: "q", otherInformation: String(repeating: "f", count: 64))]
    XCTAssertFalse(try item(content: "", tags: quote).isBlankNote)
  }
}
