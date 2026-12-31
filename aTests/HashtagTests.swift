import Combine
import GRDB
import NostrKit
import SwiftData
import SwiftUI
import UIKit
import XCTest

@testable import a

/// The tappable #hashtags in a post and the My Verse watcher toggle rules —
/// the two pure pieces the hashtag feed's "Add to My Verse" path relies on.
final class HashtagTests: XCTestCase {
  @MainActor
  func testLongSinglePageEmojiNoteCanExpandAndCollapse() throws {
    let event = EventViewModel(
      id: UUID().uuidString, pubkey: String(repeating: "1", count: 64), createdAt: Date(),
      content: String(repeating: "👨‍👩‍👧‍👦", count: 400), tags: [],
      isSensitiveContent: false, sensitiveContentReason: ""
    )
    XCTAssertTrue(event.usesPagedText)
    var pages = PostTextPages(event: event)
    XCTAssertEqual(pages.pages.count, 1)
    XCTAssertTrue(try XCTUnwrap(pages.pages.first).remainder.isEmpty)
    XCTAssertFalse(pages.isExpanded)

    func height(_ state: PostTextPages) -> CGFloat {
      UIHostingController(rootView:
        PagedPostText(event: event, names: [:], state: .constant(state))
      ).sizeThatFits(in: CGSize(width: 340, height: 100_000)).height
    }
    let collapsed = height(pages)
    let first = try XCTUnwrap(pages.pages.first?.presentation.contentFormatted)
    let reference = UIHostingController(rootView:
      EventTextOverflowProbe(content: first, collapsedLineLimit: 8)
    ).sizeThatFits(in: CGSize(width: 340, height: 100_000)).height
    XCTAssertLessThanOrEqual(collapsed, reference + 44)

    pages.expand()
    XCTAssertTrue(pages.isExpanded)
    XCTAssertGreaterThan(height(pages), collapsed + 100)
    pages.collapse()
    XCTAssertFalse(pages.isExpanded)
    XCTAssertEqual(height(pages), collapsed, accuracy: 0.5)
  }

  @MainActor
  func testColdAndPrefetchedLongNotesHaveTheSameFirstLayout() async throws {
    let event = EventViewModel(
      id: UUID().uuidString, pubkey: String(repeating: "1", count: 64), createdAt: Date(),
      content: String(repeating: "#TOPIC https://example.com/search\n", count: 1000), tags: [],
      isSensitiveContent: false, sensitiveContentReason: ""
    )
    await PostTextRenderer.shared.removeAll()
    let cold = PostTextPages(event: event)
    XCTAssertEqual(cold.pages.count, 1)
    XCTAssertNotNil(cold.presentation(for: event.id))
    XCTAssertFalse(try XCTUnwrap(cold.pages.first).remainder.isEmpty)

    _ = await PostTextRenderer.shared.preview(for: event)
    let warm = PostTextPages(event: event)
    XCTAssertEqual(warm.pages.count, 1)
    XCTAssertEqual(cold.pages.first?.presentation.contentFormatted, warm.pages.first?.presentation.contentFormatted)

    for typeSize in [DynamicTypeSize.large, .accessibility3] {
      func height(_ state: PostTextPages) -> CGFloat {
        UIHostingController(rootView:
          PagedPostText(event: event, names: [:], state: .constant(state))
            .dynamicTypeSize(typeSize)
        ).sizeThatFits(in: CGSize(width: 340, height: 100_000)).height
      }
      XCTAssertGreaterThan(height(cold), 100)
      XCTAssertEqual(height(cold), height(warm), accuracy: 0.5)
    }
  }

  func testLargePostPreviewAndExpansionPreserveTextAndTags() async throws {
    let content = (0..<500).map { index in
      "#topic\(index) https://example.org/\(index)#fragment #other\(index) "
        + String(repeating: "content ", count: 94)
    }.joined(separator: "\n") + " #日本語"
    XCTAssertGreaterThan(content.utf8.count, 400_000)
    let hashtags = NIP24.hashtagNames(in: content)
    XCTAssertEqual(hashtags.count, 1_001)
    XCTAssertFalse(hashtags.contains("fragment"))
    let event = EventViewModel(
      id: "large-note", pubkey: String(repeating: "1", count: 64), createdAt: Date(),
      content: content, tags: hashtags.map { NostrTag(id: "t", values: [$0]) },
      isSensitiveContent: false, sensitiveContentReason: ""
    )
    XCTAssertTrue(event.usesPagedText)
    let renderer = PostTextRenderer()
    let first = await renderer.preview(for: event)
    let text = try XCTUnwrap(first.presentation.contentFormatted)
    XCTAssertLessThanOrEqual(text.characters.count, 1_500)
    XCTAssertTrue(text.runs.compactMap(\.link).compactMap(NostrInlineText.hashtag(from:)).contains("topic0"))
    let next = await renderer.next(first.remainder, tags: event.tags)
    XCTAssertLessThan(next.remainder.utf8.count, first.remainder.utf8.count)
    XCTAssertTrue(next.remainder.hasSuffix("#日本語"))
    var state = PostTextPages()
    state.append(first, for: event.id)
    state.append(next, for: event.id)
    XCTAssertEqual(state.pages.count, 2)
    state.collapse()
    XCTAssertEqual(state.pages.count, 1)
    XCTAssertEqual(state.pages.first?.remainder, first.remainder)
    XCTAssertNil(state.presentation(for: "another-note"))
    state.append(next, for: "another-note")
    XCTAssertEqual(state.pages.count, 1)
    XCTAssertNil(state.presentation(for: event.id))
    var remaining = content[...]
    var reconstructed = ""
    while !remaining.isEmpty {
      let page = PostTextPage.split(remaining, limit: reconstructed.isEmpty ? 1_500 : 6_000)
      XCTAssertFalse(page.text.isEmpty)
      reconstructed += page.text
      remaining = page.remainder
    }
    XCTAssertEqual(reconstructed, content)
  }

  func testPageBreakKeepsLinksAndHashtagsWhole() {
    let content = "First 👨‍👩‍👧‍👦 https://example.com/#fragment #café"
    let first = PostTextPage.split(content[...], limit: 18)
    XCTAssertEqual(first.text, "First 👨‍👩‍👧‍👦 ")
    XCTAssertEqual(first.remainder, "https://example.com/#fragment #café")
    let longWord = String(repeating: "字", count: 2_000)
    let page = PostTextPage.split(longWord[...], limit: 1_500)
    XCTAssertEqual(page.text.count, 1_500)
    XCTAssertEqual(page.remainder.count, 500)
  }

  func testNormalizedHashtagNameTrimsMarkerAndCase() {
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("#Swift"), "swift")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("swift"), "swift")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("  #BatIcon  "), "baticon")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("#"), "")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("$swift"), "")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName("#swift$"), "")
    XCTAssertEqual(NostrInlineText.normalizedHashtagName(""), "")
  }

  func testHashtagURLRoundTrip() throws {
    let url = try XCTUnwrap(NostrInlineText.hashtagURL(for: "#Swift"))
    XCTAssertEqual(url.scheme, "land-hashtag")
    XCTAssertEqual(url.host, "swift")

    XCTAssertEqual(NostrInlineText.hashtag(from: url), "swift")
    XCTAssertNil(NostrInlineText.hashtagURL(for: "$swift"))
    XCTAssertNil(NostrInlineText.hashtagURL(for: "#"))
    XCTAssertNil(NostrInlineText.hashtag(from: URL(string: "https://example.com")!))
    XCTAssertNil(NostrInlineText.hashtag(from: NostrInlineText.profileURL(for: String(repeating: "a1", count: 32))!))
  }

  func testTappableHashtagRunsCarryTheHashtagLink() throws {
    let presentation = EventRenderCache.shared.rendered(
      id: "test-hashtag-link",
      content: "hello #Swift world"
    )
    let formatted = try XCTUnwrap(presentation.contentFormatted)

    let hashtagRun = formatted.runs.first { run in
      String(formatted[run.range].characters) == "#Swift"
    }
    let url = try XCTUnwrap(hashtagRun?.link)
    XCTAssertEqual(url.scheme, "land-hashtag")
    XCTAssertEqual(url.host, "swift")
  }

  func testDollarSignTagsDoNotLink() throws {
    let presentation = EventRenderCache.shared.rendered(
      id: "test-dollar-tag",
      content: "hello $swift world"
    )
    let formatted = try XCTUnwrap(presentation.contentFormatted)

    XCTAssertFalse(formatted.runs.contains { $0.link != nil })
  }

  func testHashtagsOfAnyScriptAreWholeAndRoundTrip() throws {
    XCTAssertEqual(
      NIP24.hashtagNames(in: "#Café #ñandú #日本語 #bit_coin a#no"),
      ["café", "ñandú", "日本語", "bit_coin"]
    )
    // A decomposed "é" is the same tag.
    XCTAssertEqual(NIP24.hashtagNames(in: "#cafe\u{301}"), ["café"])

    for tag in ["café", "ñandú", "日本語", "bit_coin", "2140"] {
      let url = try XCTUnwrap(NostrInlineText.hashtagURL(for: "#\(tag)"))
      XCTAssertEqual(NostrInlineText.hashtag(from: url), tag)
    }
  }

  func testAnAmpersandJoinsAHashtag() throws {
    let content = "Foggy Morning\n#nature #photography #B&W #Lakeside"
    XCTAssertEqual(
      NIP24.hashtagNames(in: content), ["nature", "photography", "b&w", "lakeside"]
    )

    let formatted = try XCTUnwrap(EventRenderCache.shared.rendered(
      id: "test-ampersand-hashtag", content: content
    ).contentFormatted)
    let run = try XCTUnwrap(formatted.runs.first {
      String(formatted[$0.range].characters) == "#B&W"
    })
    XCTAssertEqual(run.link.flatMap(NostrInlineText.hashtag(from:)), "b&w")

    let scope = TextNoteFeedScope.verse(authors: [], hashtags: ["b&w"])
    XCTAssertTrue(scope.matches(publicKey: "alice", content: content))
    XCTAssertFalse(scope.matches(publicKey: "alice", content: "plan #b & w"))
  }

  func testAnAmpersandThatJoinsNothingEndsTheHashtag() {
    XCTAssertEqual(
      NIP24.hashtagNames(in: "#art& #music&#film #food&nbsp;now #R&B; $btc&eth"),
      ["art", "music", "film", "food", "r&b", "btc"]
    )
  }

  func testWebAddressFragmentIsNotAHashtag() throws {
    let address = "https://example.com/#pricing"
    XCTAssertEqual(NIP24.hashtagNames(in: "\(address) #swift"), ["swift"])

    let formatted = try XCTUnwrap(EventRenderCache.shared.rendered(
      id: "test-fragment-link", content: "see \(address) #swift"
    ).contentFormatted)
    let links = formatted.runs.compactMap(\.link)
    XCTAssertEqual(links.first, URL(string: address))
    XCTAssertEqual(links.compactMap(NostrInlineText.hashtag(from:)), ["swift"])
  }

  func testHashtagScopeMatchesWholeTagsOnly() {
    let scope = TextNoteFeedScope.verse(authors: [], hashtags: ["ai"])
    XCTAssertTrue(scope.matches(publicKey: "alice", content: "news about #AI."))
    XCTAssertFalse(scope.matches(publicKey: "alice", content: "said it again"))
    XCTAssertFalse(scope.matches(publicKey: "alice", content: "#aid is here"))
    XCTAssertFalse(scope.matches(publicKey: "alice", content: "https://example.com/#ai"))
  }

  func testAddingATagKeepsAPausedWatcherPaused() {
    let watcher = VerseWatcher(ownerPublicKey: "bob", termsText: "#art, #swift", isEnabled: false)

    XCTAssertFalse(watcher.setHashtag("swift", isOn: true))
    XCTAssertTrue(watcher.setHashtag("ios", isOn: true))
    XCTAssertFalse(watcher.isEnabled)
    XCTAssertEqual(watcher.hashtags, ["art", "swift", "ios"])
  }

  func testTermsWithHashtagAppendsNormalizedWithoutDuplicates() {
    XCTAssertEqual(
      VerseWatcher.terms(withHashtag: "#swift", in: ["#art"]),
      ["#art", "#swift"]
    )
    XCTAssertEqual(
      VerseWatcher.terms(withHashtag: "#swift", in: ["#art", "#swift"]),
      ["#art", "#swift"]
    )
    // Case-insensitive: "#Swift" still counts as "#swift".
    XCTAssertEqual(
      VerseWatcher.terms(withHashtag: "#swift", in: ["#art", "#Swift"]),
      ["#art", "#Swift"]
    )
    // Marker-free normalized forms match too.
    XCTAssertEqual(
      VerseWatcher.terms(withHashtag: "swift", in: ["#art"]),
      ["#art", "#swift"]
    )
    XCTAssertEqual(
      VerseWatcher.terms(withHashtag: "#swift", in: ["npub1person"]),
      ["npub1person", "#swift"]
    )
  }

  func testTermsWithoutHashtagDropsMatchingTagsOnly() {
    XCTAssertEqual(
      VerseWatcher.terms(withoutHashtag: "#swift", in: ["#art", "#swift", "npub1person"]),
      ["#art", "npub1person"]
    )
    // A bare person term never matches, even if its normalized form looks
    // identical to the tag.
    XCTAssertEqual(
      VerseWatcher.terms(withoutHashtag: "npub1person", in: ["npub1person", "#swift"]),
      ["npub1person", "#swift"]
    )
    XCTAssertEqual(
      VerseWatcher.terms(withoutHashtag: "#swift", in: ["#art"]),
      ["#art"]
    )
  }

  // MARK: - The hashtag feed's own counter

  private func note(_ content: String, tag: String? = nil, secondsAgo: Int) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .textNote,
      tags: tag.map { [EventTag(id: "t", otherInformation: $0)] } ?? [],
      content: content,
      createdAt: Timestamp(timestamp: Int(Date().timeIntervalSince1970) - secondsAgo)
    )
  }

  @MainActor
  private func makeNostrData() throws -> NostrData {
    let container = try ModelContainer(
      for: RUserProfile.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let suite = "hashtag-tests-\(UUID().uuidString)"
    return NostrData(
      modelContainer: container, defaults: try XCTUnwrap(UserDefaults(suiteName: suite))
    )
  }

  @MainActor
  func testAnOpenHashtagFeedCountsItsPostsAndLeavesHomesAlone() throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let data = try makeNostrData()
    let home = HomeFeedController(store: store, ingester: ingester)
    let tagFeed = HomeFeedController(
      ownsHomeLiveCollection: false, store: store, ingester: ingester
    )
    home.configure(nostrData: data, allowsExternalRelayReads: false)

    let top = try note("top #swift", tag: "swift", secondsAgo: 100)
    let other = try note("no tag here", secondsAgo: 20)
    let tagged = try note("new #swift", tag: "swift", secondsAgo: 10)
    home.receiveStoredEvents([top])
    XCTAssertEqual(home.visibleItems.map(\.id), [top.id])

    let waiting = try XCTUnwrap(FeedItem(networkEvent: other))
    data.admitHomeLiveEvent(
      eventID: other.id, createdAt: waiting.createdAtTimestamp, item: waiting
    )

    // Opening the hashtag feed keeps Home's waiting post.
    tagFeed.configure(nostrData: data, allowsExternalRelayReads: false)
    tagFeed.setScope(.verse(authors: [], hashtags: ["swift"]), bootstrapImmediately: false)
    tagFeed.receiveStoredEvents([top])
    XCTAssertTrue(data.isLiveFeedEvent(other.id))

    // The hashtag feed hears first about a post it does not show, and counts a
    // tagged post that Home's live queue never held.
    tagFeed.receiveStoredEvents([other, tagged])
    XCTAssertEqual(tagFeed.pendingNewerItems.map(\.id), [tagged.id])
    XCTAssertTrue(data.isLiveFeedEvent(other.id))

    home.receiveStoredEvents([other, tagged])
    XCTAssertEqual(home.pendingNewerItems.map(\.id), [other.id])
  }

  @MainActor
  func testAHashtagFeedIsLiveOnlyWhileOnScreen() throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let data = try makeNostrData()
    let (relay, socket) = try makeRelay(store: store) { _ in }
    data.nostrRelays = [relay]
    defer { data.nostrRelays = [] }

    let tagFeed = HomeFeedController(
      ownsHomeLiveCollection: false, store: store, ingester: RelayEventIngester(store: store)
    )
    tagFeed.configure(nostrData: data, allowsExternalRelayReads: false)
    XCTAssertTrue(socket.sentMessages.isEmpty)

    tagFeed.setScope(.verse(authors: [], hashtags: ["café"]), bootstrapImmediately: false)
    let request = try fields(socket.sentMessages.last)
    XCTAssertEqual(request.first as? String, "REQ")
    XCTAssertEqual((request.last as? [String: Any])?["#t"] as? [String], ["café"])

    tagFeed.setViewportActive(false)
    let close = try fields(socket.sentMessages.last)
    XCTAssertEqual(close.first as? String, "CLOSE")
    XCTAssertEqual(close[1] as? String, request[1] as? String)

    tagFeed.setViewportActive(true)
    XCTAssertEqual(try fields(socket.sentMessages.last).first as? String, "REQ")
    XCTAssertEqual(socket.sentMessages.count, 3)
  }

  @MainActor
  func testAHashtagSubscriptionOffersOnlyNewPostsToHome() throws {
    NostrRelay.resetIngestionGate()
    let store = try NostrEventStore(writer: DatabaseQueue())
    var offered: [String] = []
    let (relay, _) = try makeRelay(store: store) { offered.append($0) }
    relay.bootstrapedTextNotes = true
    relay.openLiveHashtagFeed(id: "tag-feed", hashtags: ["swift"])

    let saved = try note("saved #swift", tag: "swift", secondsAgo: 100)
    let new = try note("new #swift", tag: "swift", secondsAgo: 5)
    relay.parse(.event("tag-feed", saved))
    XCTAssertEqual(offered, [])
    relay.parse(try RelayMessage(text: #"["EOSE","tag-feed"]"#))
    relay.parse(.event("tag-feed", new))
    XCTAssertEqual(offered, [new.id])
    XCTAssertNil(relay.homeLiveCursor, "Only Home's subscription moves its cursor")

    relay.closeLiveHashtagFeed(id: "tag-feed")
    relay.parse(.event("tag-feed", try note("late #swift", tag: "swift", secondsAgo: 1)))
    XCTAssertEqual(offered, [new.id])
  }

  @MainActor
  func testHomeCounterCountsAnEventThatTheHashtagBacklogStoredFirst() async throws {
    NostrRelay.resetIngestionGate()
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let data = try makeNostrData()
    let home = HomeFeedController(store: store, ingester: ingester)
    home.configure(nostrData: data, allowsExternalRelayReads: false)
    let top = try note("old #swift", tag: "swift", secondsAgo: 100)
    let incoming = try note("fresh #swift", tag: "swift", secondsAgo: 5)
    home.receiveStoredEvents([top])
    let item = try XCTUnwrap(FeedItem(networkEvent: incoming))
    let (relay, socket) = try makeRelay(store: store, ingester: ingester) { id in
      if id == incoming.id {
        data.admitHomeLiveEvent(eventID: id, createdAt: item.createdAtTimestamp, item: item)
      }
    }
    relay.subscribeTextNotes()
    let homeID = try XCTUnwrap(try fields(socket.sentMessages.last)[1] as? String)
    relay.bootstrapedTextNotes = true
    relay.openLiveHashtagFeed(id: "tag-feed", hashtags: ["swift"])
    relay.parse(.event("tag-feed", incoming))
    await ingester.flushNow()
    XCTAssertTrue(home.pendingNewerItems.isEmpty)
    let counted = expectation(description: "Home presents the newly admitted event")
    let observation = home.$pendingNewerItems.filter { $0.map(\.id) == [incoming.id] }
      .first().sink { _ in counted.fulfill() }
    relay.parse(.event(homeID, incoming))
    await ingester.flushNow()
    await fulfillment(of: [counted], timeout: 3)
    withExtendedLifetime(observation) {}

    XCTAssertTrue(data.isLiveFeedEvent(incoming.id))
    XCTAssertEqual(home.pendingNewerItems.map(\.id), [incoming.id])
  }

  func testTextOnlyHashtagMatchesTheColdFeedCache() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let event = try note("cold #swift", secondsAgo: 30)
    let scope = FeedScope.verse(authors: [], hashtags: ["swift"])
    XCTAssertTrue(scope.textNoteFeedScope.matches(event))
    _ = try await store.insert([event])
    XCTAssertEqual(FeedStoreReader.items(scope: scope, through: .now, limit: 20, store: store).map(\.id), [event.id])
  }

  func testStoredPostsAreIndexedAgainForAmpersandHashtags() async throws {
    let queue = try DatabaseQueue()
    let event = try note("fog #B&W", secondsAgo: 30)
    _ = try await NostrEventStore(writer: queue).insert([event])
    // The index as earlier versions wrote it.
    try await queue.write { db in
      try db.execute(sql: """
        UPDATE tags SET value = 'b' WHERE name = 'feed-hashtag';
        DELETE FROM grdb_migrations WHERE identifier = 'feed-text-hashtags-ampersand';
        """)
    }

    let store = try NostrEventStore(writer: queue)
    let feed = { (tag: String) in
      FeedStoreReader.items(
        scope: .verse(authors: [], hashtags: [tag]), through: .now, limit: 20, store: store
      ).map(\.id)
    }
    XCTAssertEqual(feed("b&w"), [event.id])
    XCTAssertEqual(feed("b"), [])
  }

  @MainActor
  private func makeRelay(
    store: NostrEventStore, ingester: RelayEventIngester? = nil, onOffer: @escaping (String) -> Void
  ) throws -> (NostrRelay, RecordingRelayConnection) {
    let container = try ModelContainer(
      for: RUserProfile.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let url = try XCTUnwrap(URL(string: "wss://relay.example.com"))
    let admission = HomeLiveEventAdmission()
    let relay = NostrRelay(
      urlString: url.absoluteString,
      modelContainer: container,
      persistenceActor: RelayPersistenceActor(modelContainer: container),
      zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
      eventIngester: ingester ?? RelayEventIngester(store: store),
      homeLiveAdmission: { eventID, createdAt, item in
        onOffer(eventID)
        return admission.admit(eventID: eventID, createdAt: createdAt, item: item)
      }
    )
    let socket = RecordingRelayConnection(url: url)
    relay.connection = socket
    relay.connected = true
    return (relay, socket)
  }

  private func fields(_ message: String?) throws -> [Any] {
    let data = Data(try XCTUnwrap(message).utf8)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [Any])
  }
}
