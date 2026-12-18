import AVFoundation
import NostrKit
import SwiftUI
import XCTest

@testable import a

/// The embeds that are not notes: articles (NIP-23 `naddr`), polls (NIP-88) and
/// voice messages (NIP-A0). Parsing is pure, so each rule is tested without
/// relays or SwiftUI. See `docs/architecture/event-content.md`.
final class EmbeddedEventTests: XCTestCase {
  private let alice = String(repeating: "a1", count: 32)
  private let bob = String(repeating: "b2", count: 32)
  private let carol = String(repeating: "c3", count: 32)
  private let pollID = String(repeating: "5", count: 64)

  /// Measure unattached hosts so no appearance task can resolve the quote
  /// before its first sizing pass. Recreating the host simulates cell reuse.
  @MainActor
  func testRecreatedQuoteMeasuresCachedMediaBeforeAppearance() throws {
    let suite = "quote-sizing-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let safety = ContentSafetyStore(defaults: defaults)
    let coordinator = Coordinator(defaults: defaults)
    let keyManager = KeyManager()
    let data = NostrData.shared
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + alice.prefix(32)
    let url = "https://example.invalid/chart.png"
    let item = FeedItem(
      id: id, pubkey: alice, createdAt: .now, createdAtTimestamp: 123,
      content: "One chart\nTwo lines\nThree lines\n\(url)",
      tags: [NostrTag(id: "imeta", values: ["url \(url)", "dim 600x400"])],
      replyTo: nil, rootEventId: nil, hashtags: [], isSensitiveContent: false,
      sensitiveContentReason: ""
    )

    func height(_ eventID: String, source: String = "") -> CGFloat {
      let card = EventReferencePreview(
        reference: NostrEventReference(id: eventID), sourceEventID: source
      )
      .environmentObject(data)
      .environmentObject(keyManager)
      .environmentObject(safety)
      .environmentObject(coordinator)
      .environmentObject(AppNavigation())
      .environmentObject(EventMediaPresenter())
      return UIHostingController(rootView: card)
        .sizeThatFits(in: CGSize(width: 340, height: 2000)).height
    }

    let placeholder = height(id)
    data.rememberTextNote(item)
    let resolved = height(id)
    XCTAssertGreaterThan(resolved, placeholder + 100)
    XCTAssertEqual(height(id), resolved, accuracy: 0.5)
    XCTAssertEqual(height(bob), placeholder, accuracy: 0.5)
    XCTAssertEqual(height(id, source: id), placeholder, accuracy: 0.5)
    XCTAssertTrue(safety.hideEvent(id))
    XCTAssertLessThan(height(id), resolved)

    // A `note` link (no kind) to a remembered poll measures the poll too.
    let pollEventID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      + alice.prefix(32)
    let poll = try XCTUnwrap(LookupOnlyEvent(event: try event(
      id: pollEventID, kind: LookupOnlyEventKind.poll, publicKey: alice,
      tags: [["option", "a", "Yes"], ["option", "b", "No"], ["option", "c", "Later"]],
      content: "Ship it?"
    )))
    EmbeddedEventLookup.remember(poll)
    XCTAssertGreaterThan(height(pollEventID), placeholder + 40)
  }

  /// A card that stays alive across disappear and reappear (a retained cell)
  /// keeps its resolved quote even after the session cache evicted it, so it
  /// never collapses to the placeholder and grows again.
  @MainActor
  func testRetainedQuoteKeepsItsHeightAcrossReappearance() throws {
    let suite = "quote-retained-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let data = NostrData.shared
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + alice.prefix(32)
    let url = "https://example.invalid/retained.png"
    let item = FeedItem(
      id: id, pubkey: alice, createdAt: .now, createdAtTimestamp: 123,
      content: "Retained\n\(url)",
      tags: [NostrTag(id: "imeta", values: ["url \(url)", "dim 600x400"])],
      replyTo: nil, rootEventId: nil, hashtags: [], isSensitiveContent: false,
      sensitiveContentReason: ""
    )
    data.rememberTextNote(item)
    defer { data.forgetTextNote(eventID: id) }

    let host = UIHostingController(rootView: AnyView(
      EventReferencePreview(reference: NostrEventReference(id: id), sourceEventID: "")
        .environmentObject(data)
        .environmentObject(KeyManager())
        .environmentObject(ContentSafetyStore(defaults: defaults))
        .environmentObject(Coordinator(defaults: defaults))
        .environmentObject(AppNavigation())
        .environmentObject(EventMediaPresenter())
    ))
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 340, height: 2000)
    func height() -> CGFloat {
      host.sizeThatFits(in: CGSize(width: 340, height: 2000)).height
    }
    func settle() {
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    window.rootViewController = host
    window.isHidden = false
    settle()
    let resolved = height()
    XCTAssertGreaterThan(resolved, 200, "The quote and its image, not the placeholder")

    // Disappear, lose the cache entry, then appear again with the same state.
    window.rootViewController = nil
    settle()
    data.forgetTextNote(eventID: id)
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: id)))
    window.rootViewController = host
    XCTAssertEqual(height(), resolved, accuracy: 0.5)
    settle()
    XCTAssertEqual(height(), resolved, accuracy: 0.5)
    window.isHidden = true
  }

  /// The first layout pass and the lookup agree on what a reference names.
  @MainActor
  func testCachedQuoteRoutesLikeTheLookup() throws {
    let data = NostrData.shared
    let noteID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      + bob.prefix(32)
    let pollEventID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      + carol.prefix(32)
    let note = FeedItem(
      id: noteID, pubkey: bob, createdAt: .now, createdAtTimestamp: 1,
      content: "hi", tags: [], replyTo: nil, rootEventId: nil, hashtags: [],
      isSensitiveContent: false, sensitiveContentReason: ""
    )
    let poll = try XCTUnwrap(LookupOnlyEvent(event: try event(
      id: pollEventID, kind: LookupOnlyEventKind.poll, publicKey: carol,
      tags: [["option", "a", "Yes"], ["option", "b", "No"]], content: "?"
    )))

    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: noteID)))
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: pollEventID)))
    data.rememberTextNote(note)
    EmbeddedEventLookup.remember(poll)

    // A kindless reference is a note first, then a lookup-only event.
    XCTAssertEqual(data.cachedQuote(for: NostrEventReference(id: noteID)), .note(note))
    XCTAssertEqual(data.cachedQuote(for: NostrEventReference(id: pollEventID)), .lookupOnly(poll))
    // A named kind is only ever that role: never a note in place of a poll.
    XCTAssertEqual(
      data.cachedQuote(for: NostrEventReference(id: pollEventID, kind: LookupOnlyEventKind.poll)),
      .lookupOnly(poll)
    )
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: pollEventID, kind: 1)))
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: noteID, kind: LookupOnlyEventKind.poll)))
  }

  // MARK: naddr

  func testAddressReferenceDecodesKindAuthorIdentifierAndRelayHints() throws {
    let token = try naddr(
      kind: 30023,
      publicKey: alice,
      identifier: "my-post",
      relays: ["wss://relay.example.com", "wss://other.example.com"]
    )

    let reference = try XCTUnwrap(NostrAddressReference(rawValue: "nostr:\(token)"))
    XCTAssertEqual(reference.kind, 30023)
    XCTAssertEqual(reference.publicKey, alice)
    XCTAssertEqual(reference.identifier, "my-post")
    XCTAssertEqual(reference.relayHints, ["wss://relay.example.com", "wss://other.example.com"])
    XCTAssertEqual(reference.coordinate, "30023:\(alice):my-post")
    XCTAssertTrue(reference.isArticle)
    XCTAssertEqual(reference.webURL?.absoluteString, "https://njump.me/\(token)")
  }

  func testAddressReferenceKeepsAnEmptyIdentifier() throws {
    let token = try naddr(kind: 30023, publicKey: alice, identifier: "")
    let reference = try XCTUnwrap(NostrAddressReference(rawValue: token))
    XCTAssertEqual(reference.identifier, "")
    XCTAssertEqual(reference.coordinate, "30023:\(alice):")
  }

  func testOnlyPublishedArticlesAreArticles() throws {
    let live = try XCTUnwrap(
      NostrAddressReference(rawValue: try naddr(kind: 30311, publicKey: alice, identifier: "x"))
    )
    let draft = try XCTUnwrap(
      NostrAddressReference(rawValue: try naddr(kind: 30024, publicKey: alice, identifier: "x"))
    )
    XCTAssertFalse(live.isArticle)
    XCTAssertFalse(draft.isArticle)
  }

  func testEventIdentifiersCarryHintsOnlyInNevent() throws {
    let id = String(repeating: "7", count: 64)
    let author = String(repeating: "a", count: 64)
    let bare = NostrEventReference(id: id)
    let hinted = NostrEventReference(
      id: id,
      relayHints: ["wss://relay.example.com"],
      kind: 1,
      publicKey: author
    )

    let note = try XCTUnwrap(bare.encodedIdentifier)
    XCTAssertTrue(note.hasPrefix("note1"))
    XCTAssertEqual(bare.noteIdentifier, note)
    XCTAssertEqual(hinted.noteIdentifier, note)
    XCTAssertEqual(bare.canonicalLink, "nostr:\(note)")

    let nevent = try XCTUnwrap(hinted.encodedIdentifier)
    XCTAssertTrue(nevent.hasPrefix("nevent1"))
    let decoded = try XCTUnwrap(NostrEventReference(rawValue: nevent))
    XCTAssertEqual(decoded.id, id)
    XCTAssertEqual(decoded.relayHints, ["wss://relay.example.com"])
    XCTAssertEqual(decoded.publicKey, author)
    XCTAssertEqual(decoded.kind, 1)

    XCTAssertNil(NostrEventReference(id: "abc").encodedIdentifier)
    XCTAssertEqual(NostrEventReference(id: "abc").canonicalLink, "nostr:abc")
  }

  func testAddressReferenceRejectsOtherEntitiesAndIncompleteRecords() throws {
    let event = NostrEventReference(id: String(repeating: "7", count: 64)).canonicalLink
    XCTAssertNil(NostrAddressReference(rawValue: event))

    // Author and kind are required; an identifier alone is not an address.
    let identifierOnly = try NIP19Codec.encode(.address, bytes: [0, 3] + Array("abc".utf8))
    XCTAssertNil(NostrAddressReference(rawValue: identifierOnly))
    XCTAssertNil(NostrAddressReference(rawValue: "naddr1notbech32"))
  }

  func testAddressFilterSelectsOneAddressableEvent() throws {
    let reference = try XCTUnwrap(
      NostrAddressReference(rawValue: try naddr(kind: 30023, publicKey: alice, identifier: "post"))
    )
    let filter = try jsonObject(try XCTUnwrap(reference.filterJSON))
    XCTAssertEqual(filter["kinds"] as? [Int], [30023])
    XCTAssertEqual(filter["authors"] as? [String], [alice])
    XCTAssertEqual(filter["#d"] as? [String], ["post"])
    XCTAssertEqual(filter["limit"] as? Int, 1)
  }

  func testAddressReferenceMatchesOnlyItsOwnVersions() throws {
    let reference = try XCTUnwrap(
      NostrAddressReference(rawValue: try naddr(kind: 30023, publicKey: alice, identifier: "post"))
    )
    XCTAssertTrue(
      reference.matches(try event(kind: 30023, publicKey: alice, tags: [["d", "post"]]))
    )
    XCTAssertFalse(
      reference.matches(try event(kind: 30023, publicKey: bob, tags: [["d", "post"]]))
    )
    XCTAssertFalse(
      reference.matches(try event(kind: 30023, publicKey: alice, tags: [["d", "other"]]))
    )
    XCTAssertFalse(
      reference.matches(try event(kind: 30024, publicKey: alice, tags: [["d", "post"]]))
    )
  }

  func testArticleLinksAreDistinctOrderedAndLimited() throws {
    let first = try naddr(kind: 30023, publicKey: alice, identifier: "one")
    let second = try naddr(kind: 30023, publicKey: bob, identifier: "two")
    let third = try naddr(kind: 30023, publicKey: carol, identifier: "three")
    let live = try naddr(kind: 30311, publicKey: alice, identifier: "stream")
    let content = "read nostr:\(first) and \(live) then nostr:\(second) again \(first) \(third)"

    let articles = NostrAddressLinks.articleReferences(in: content, limit: 2)
    XCTAssertEqual(articles.map(\.identifier), ["one", "two"])

    let all = NostrAddressLinks.articleReferences(in: content, limit: 10)
    XCTAssertEqual(all.map(\.identifier), ["one", "two", "three"])
  }

  func testRemovingArticleLinksKeepsOtherText() throws {
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "one")
    let live = try naddr(kind: 30311, publicKey: alice, identifier: "stream")
    let content = "before nostr:\(article) after \(live)"

    let references = NostrAddressLinks.articleReferences(in: content, limit: 3)
    let remaining = NostrAddressLinks.removing(references, from: content)
    XCTAssertFalse(remaining.contains(article))
    XCTAssertTrue(remaining.contains("before"))
    XCTAssertTrue(remaining.contains(live), "A non-article address stays visible text")
  }

  func testAddressInsideAWebLinkBelongsToTheLink() throws {
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "one")
    let content = "https://example.com/read/\(article) and https://example.com?x=nostr:\(article)"
    XCTAssertTrue(NostrAddressLinks.articleReferences(in: content, limit: 3).isEmpty)
  }

  func testParserMakesEventCardsThenArticleCardsAndRemovesOnlyThoseTokens() throws {
    let note = NostrEventReference(id: String(repeating: "9", count: 64))
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "one")
    let content = "look \(note.canonicalLink) and nostr:\(article) end"

    let parsed = EventContentParser.references(in: content)
    XCTAssertEqual(parsed.embeds.count, 2)
    guard case .event(let eventReference) = parsed.embeds[0] else {
      return XCTFail("The note comes first")
    }
    XCTAssertEqual(eventReference.id, note.id)
    guard case .article(let articleReference) = parsed.embeds[1] else {
      return XCTFail("The article follows")
    }
    XCTAssertEqual(articleReference.identifier, "one")
    XCTAssertFalse(parsed.displayContent.contains("naddr1"))
    XCTAssertFalse(parsed.displayContent.contains("note1"))
    XCTAssertTrue(parsed.displayContent.contains("look"))
    XCTAssertTrue(parsed.displayContent.contains("end"))
  }

  // MARK: Article

  func testArticleReadsTitleSummaryDateAndLength() throws {
    let words = Array(repeating: "word", count: 476).joined(separator: " ")
    let article = try XCTUnwrap(
      NostrArticle(
        event: try event(
          kind: 30023,
          publicKey: alice,
          createdAt: 1_700_000_000,
          tags: [
            ["d", "post"], ["title", "  A title  "], ["summary", "Short"],
            ["published_at", "1600000000"],
          ],
          content: words
        )
      )
    )
    XCTAssertEqual(article.title, "A title")
    XCTAssertEqual(article.summary, "Short")
    XCTAssertEqual(article.publishedAt, Date(timeIntervalSince1970: 1_600_000_000))
    XCTAssertEqual(article.wordCount, 476)
    XCTAssertEqual(article.readingMinutes, 2)
    XCTAssertEqual(article.publicKey, alice)
  }

  func testArticleFallsBackWhenTagsAreMissingAndRejectsOtherKinds() throws {
    let bare = try XCTUnwrap(
      NostrArticle(event: try event(kind: 30023, publicKey: alice, createdAt: 1_700_000_000))
    )
    XCTAssertEqual(bare.title, "Untitled article")
    XCTAssertEqual(bare.publishedAt, Date(timeIntervalSince1970: 1_700_000_000))
    XCTAssertEqual(bare.readingMinutes, 1)

    XCTAssertNil(NostrArticle(event: try event(kind: 1, publicKey: alice)))
    XCTAssertNil(NostrArticle(event: try event(kind: 30024, publicKey: alice)))
  }

  // MARK: Other addressable events

  func testOnlyAddressableKindsGetASummaryCard() throws {
    func reference(kind: Int) throws -> NostrAddressReference {
      try XCTUnwrap(
        NostrAddressReference(rawValue: try naddr(kind: kind, publicKey: alice, identifier: "x"))
      )
    }

    XCTAssertTrue(try reference(kind: 35129).usesSummaryCard)
    XCTAssertTrue(try reference(kind: 31990).usesSummaryCard)
    XCTAssertTrue(try reference(kind: 30024).usesSummaryCard)
    XCTAssertTrue(try reference(kind: 10002).usesSummaryCard, "Replaceable kinds are addressable")
    // Articles have their own card; the other kinds cannot be named by an naddr.
    XCTAssertFalse(try reference(kind: 30023).usesSummaryCard)
    XCTAssertFalse(try reference(kind: 1).usesSummaryCard)
    XCTAssertFalse(try reference(kind: 9_999).usesSummaryCard)
    XCTAssertFalse(try reference(kind: 40_000).usesSummaryCard)
  }

  func testSummaryLinksSkipArticlesAndRepeatsAndAreOrderedAndLimited() throws {
    let app = try naddr(kind: 35129, publicKey: alice, identifier: "app")
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    let live = try naddr(kind: 30311, publicKey: bob, identifier: "stream")
    let listing = try naddr(kind: 30402, publicKey: carol, identifier: "thing")
    let note = try naddr(kind: 1, publicKey: alice, identifier: "x")
    let content = "nostr:\(app) \(article) nostr:\(live) \(app) \(note) \(listing)"

    XCTAssertEqual(
      NostrAddressLinks.summaryReferences(in: content, limit: 10).map(\.identifier),
      ["app", "stream", "thing"]
    )
    XCTAssertEqual(
      NostrAddressLinks.summaryReferences(in: content, limit: 2).map(\.identifier),
      ["app", "stream"]
    )
  }

  func testParserMakesAddressCardsAfterArticlesAndRemovesOnlyThoseTokens() throws {
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    let app = try naddr(kind: 35129, publicKey: bob, identifier: "letter-forge")
    let malformed = try naddr(kind: 1, publicKey: alice, identifier: "x")
    let content = "Built a tool nostr:\(app) from \(article) not \(malformed)"

    let parsed = EventContentParser.references(in: content)
    XCTAssertEqual(parsed.embeds.count, 2)
    guard case .article = parsed.embeds[0], case .address(let reference) = parsed.embeds[1] else {
      return XCTFail("The article comes first, then the address card")
    }
    XCTAssertEqual(reference.kind, 35129)
    XCTAssertEqual(reference.identifier, "letter-forge")
    XCTAssertFalse(parsed.displayContent.contains(app))
    XCTAssertFalse(parsed.displayContent.contains(article))
    XCTAssertTrue(parsed.displayContent.contains(malformed), "A malformed address stays text")
    XCTAssertTrue(parsed.displayContent.contains("Built a tool"))
  }

  func testSummaryReadsAnAppListingWithABlossomIcon() throws {
    let hash = "623b11a62c3ccc837925a9c7a187dfd3d1b987e5715d92beb44d77e85830092c"
    let summary = NostrAddressableSummary(
      event: try event(
        kind: 35129,
        publicKey: alice,
        createdAt: 1_700_000_000,
        tags: [
          ["d", "letter-forge"], ["title", "Letter Forge"], ["icon", hash, "image/png"],
          ["server", "https://cdn.example.com"],
        ],
        content: "Write and design self-folding letters, then print them"
      )
    )
    XCTAssertEqual(summary.kindLabel, "App")
    XCTAssertEqual(summary.systemImage, "app.badge")
    XCTAssertEqual(summary.title, "Letter Forge")
    XCTAssertEqual(summary.summary, "Write and design self-folding letters, then print them")
    XCTAssertEqual(summary.imageURL?.absoluteString, "https://cdn.example.com/\(hash)")
    XCTAssertEqual(summary.publicKey, alice)
    XCTAssertEqual(summary.updatedAt, Date(timeIntervalSince1970: 1_700_000_000))
  }

  func testSummaryReadsKindZeroStyleJSONOfAHandler() throws {
    let summary = NostrAddressableSummary(
      event: try event(
        kind: 31990,
        publicKey: alice,
        tags: [["d", "app"]],
        content:
          #"{"name":"Cool App","about":"Does things","picture":"https://example.com/p.png"}"#
      )
    )
    XCTAssertEqual(summary.title, "Cool App")
    XCTAssertEqual(summary.summary, "Does things")
    XCTAssertEqual(summary.imageURL?.absoluteString, "https://example.com/p.png")
  }

  func testSummaryFallsBackToAltIdentifierAndAGenericLabel() throws {
    let withAlt = NostrAddressableSummary(
      event: try event(kind: 37777, publicKey: alice, tags: [["d", "x"], ["alt", "A custom thing"]])
    )
    XCTAssertEqual(withAlt.kindLabel, "Event")
    XCTAssertEqual(withAlt.title, "A custom thing")

    let identifierOnly = NostrAddressableSummary(
      event: try event(kind: 37777, publicKey: alice, tags: [["d", "just-an-id"]])
    )
    XCTAssertEqual(identifierOnly.title, "just-an-id")

    let bare = NostrAddressableSummary(event: try event(kind: 10002, publicKey: alice))
    XCTAssertEqual(bare.title, "Untitled")
    XCTAssertEqual(bare.summary, "")
    XCTAssertNil(bare.imageURL)
  }

  func testSummaryNeverShowsOpaqueContentOrNonWebPictures() throws {
    let ciphertext = String(repeating: "Zm9vYmFy", count: 20)
    let summary = NostrAddressableSummary(
      event: try event(
        kind: 30000,
        publicKey: alice,
        tags: [["d", "list"], ["image", "javascript:alert(1)"], ["thumb", "file:///etc/passwd"]],
        content: ciphertext
      )
    )
    XCTAssertEqual(summary.summary, "")
    XCTAssertNil(summary.imageURL)
  }

  func testSummaryBoundsLongText() throws {
    let long = String(repeating: "word ", count: 200)
    let summary = NostrAddressableSummary(
      event: try event(
        kind: 30402,
        publicKey: alice,
        tags: [["d", "x"], ["title", String(repeating: "t", count: 500)], ["summary", long]]
      )
    )
    XCTAssertEqual(summary.title.count, NostrAddressableSummary.maximumTitleLength)
    XCTAssertEqual(summary.summary.count, NostrAddressableSummary.maximumSummaryLength)
  }

  // MARK: Lookup-only events

  func testOnlyPollsVoiceMessagesAndPicturePostsAreLookupOnly() {
    XCTAssertEqual(LookupOnlyEventKind.all, [1068, 1222, 1244, 20])
    XCTAssertTrue(LookupOnlyEventKind.contains(1068))
    XCTAssertTrue(LookupOnlyEventKind.contains(20))
    XCTAssertFalse(LookupOnlyEventKind.contains(1))
    XCTAssertFalse(LookupOnlyEventKind.contains(1111))
  }

  func testLookupOnlyFilterSelectsOneIDOfTheseKinds() throws {
    let filter = try jsonObject(try XCTUnwrap(LookupOnlyEventKind.filterJSON(id: pollID)))
    XCTAssertEqual(filter["ids"] as? [String], [pollID])
    XCTAssertEqual(filter["kinds"] as? [Int], [1068, 1222, 1244, 20])
    XCTAssertEqual(filter["limit"] as? Int, 1)
  }

  func testLookupOnlyEventKeepsKindAuthorAndTagsAndNeverBecomesANote() throws {
    let poll = try event(
      id: pollID,
      kind: 1068,
      publicKey: alice,
      createdAt: 1_700_000_000,
      tags: [["option", "a", "Yes"], ["option", "b", "No"], ["content-warning", "spoilers"]],
      content: "Ship it?"
    )
    let lookup = try XCTUnwrap(LookupOnlyEvent(event: poll))
    XCTAssertEqual(lookup.id, pollID)
    XCTAssertEqual(lookup.kind, 1068)
    XCTAssertEqual(lookup.publicKey, alice)
    XCTAssertEqual(lookup.createdAt, Date(timeIntervalSince1970: 1_700_000_000))
    XCTAssertTrue(lookup.contentWarning.isSensitive)
    guard case .poll(let parsed) = lookup.content else { return XCTFail("A poll") }
    XCTAssertEqual(parsed.question, "Ship it?")

    // A kind the app cannot preserve is rejected, never read as a note.
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 1, publicKey: alice, content: "hi")))
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 1111, publicKey: alice, content: "hi")))
    XCTAssertNil(FeedItem(networkEvent: poll), "Feeds still take notes and reposts only")
  }

  func testPicturePostReadsItsPicturesTitleAndDescription() throws {
    let lookup = try XCTUnwrap(
      LookupOnlyEvent(
        event: try event(
          kind: 20,
          publicKey: alice,
          tags: [
            ["title", " Storm passage "],
            ["imeta", "url https://cdn.example.com/a.jpg", "m image/jpeg", "dim 1200x800", "alt A boat"],
            // No stated type still counts; the same address twice counts once.
            ["imeta", "url https://cdn.example.com/b"],
            ["imeta", "url https://cdn.example.com/a.jpg", "m image/jpeg"],
            // Not a picture, and not a web address.
            ["imeta", "url https://cdn.example.com/c.mp4", "m video/mp4"],
            ["imeta", "url ftp://cdn.example.com/d.jpg", "m image/jpeg"],
            ["content-warning", "storm"],
          ],
          content: "  Fully playable\n"
        )
      )
    )
    XCTAssertEqual(lookup.kind, 20)
    XCTAssertTrue(lookup.contentWarning.isSensitive)
    guard case .picture(let post) = lookup.content else { return XCTFail("A picture post") }
    XCTAssertEqual(post.title, "Storm passage")
    XCTAssertEqual(post.description, "Fully playable")
    XCTAssertEqual(
      post.pictures.map(\.url.absoluteString),
      ["https://cdn.example.com/a.jpg", "https://cdn.example.com/b"]
    )
    XCTAssertEqual(post.pictures.first?.altText, "A boat")
    XCTAssertNil(post.pictures.last?.altText)

    let media = EventPresentationModel(picturePost: post, tags: lookup.tags)
    XCTAssertEqual(media.imageUrls, post.pictures.map(\.url))
    XCTAssertEqual(
      media.aspectRatio(for: try XCTUnwrap(URL(string: "https://cdn.example.com/a.jpg"))),
      1.5
    )
    XCTAssertNil(FeedItem(networkEvent: try event(kind: 20, publicKey: alice, content: "x")))
  }

  func testPicturePostWithoutAPictureIsUnsupported() throws {
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 20, publicKey: alice, content: "Just text")))
    XCTAssertNil(
      LookupOnlyEvent(
        event: try event(
          kind: 20,
          publicKey: alice,
          tags: [["imeta", "url https://cdn.example.com/v.mp4", "m video/mp4"]],
          content: "A video is not a picture post"
        )
      )
    )
  }

  func testMalformedLookupOnlyEventsAreUnsupported() throws {
    // One option is not a poll.
    XCTAssertNil(
      LookupOnlyEvent(
        event: try event(kind: 1068, publicKey: alice, tags: [["option", "a", "Only"]], content: "?")
      )
    )
    // A voice message whose content is not an address.
    XCTAssertNil(
      LookupOnlyEvent(event: try event(kind: 1222, publicKey: alice, content: "not a url"))
    )
  }

  // MARK: Polls

  func testPollReadsQuestionOptionsTypeEndAndRelays() throws {
    let poll = try XCTUnwrap(
      NostrPoll(
        event: try event(
          id: pollID,
          kind: 1068,
          publicKey: alice,
          tags: [
            ["option", "a", " First "], ["option", "b", "Second"], ["option", "a", "Duplicate id"],
            ["option", "c", "  "], ["option", "", "No id"],
            ["polltype", "multiplechoice"], ["endsAt", "1800000000"],
            ["relay", "wss://relay.example.com"],
          ],
          content: " Pick some "
        )
      )
    )
    XCTAssertEqual(poll.id, pollID)
    XCTAssertEqual(poll.question, "Pick some")
    XCTAssertEqual(poll.options.map(\.id), ["a", "b"])
    XCTAssertEqual(poll.options.map(\.label), ["First", "Second"])
    XCTAssertTrue(poll.isMultipleChoice)
    XCTAssertEqual(poll.endsAt, Date(timeIntervalSince1970: 1_800_000_000))
    XCTAssertEqual(poll.relayHints, ["wss://relay.example.com"])
    XCTAssertFalse(poll.isEnded(at: Date(timeIntervalSince1970: 1_700_000_000)))
    XCTAssertTrue(poll.isEnded(at: Date(timeIntervalSince1970: 1_800_000_000)))
  }

  func testPollDefaultsToSingleChoiceAndNeverEnds() throws {
    let poll = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    XCTAssertFalse(poll.isMultipleChoice)
    XCTAssertNil(poll.endsAt)
    XCTAssertFalse(poll.isEnded(at: .distantFuture))
  }

  func testPollResponsesFilterAsksForKind1018ByPoll() throws {
    let poll = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    let filter = try jsonObject(try XCTUnwrap(poll.responsesFilterJSON))
    XCTAssertEqual(filter["kinds"] as? [Int], [1018])
    XCTAssertEqual(filter["#e"] as? [String], [pollID])
    XCTAssertEqual(filter["limit"] as? Int, NostrPoll.maximumResponses)
  }

  func testTallyCountsEachPersonsLatestResponseOnce() throws {
    let poll = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    let tally = NostrPollTally(
      poll: poll,
      responses: [
        response(alice, at: 10, ["a"]),
        response(alice, at: 20, ["b"]),
        response(bob, at: 15, ["a", "b"]),
        response(carol, at: 12, ["zzz"]),
      ],
      viewerPublicKey: alice
    )
    // Alice's later answer replaces her first; Bob's single-choice vote keeps
    // only the first option; Carol answered nothing the poll offers.
    XCTAssertEqual(tally.votesByOption, ["a": 1, "b": 1])
    XCTAssertEqual(tally.voterCount, 2)
    XCTAssertEqual(tally.viewerChoices, ["b"])
    XCTAssertEqual(tally.share(of: "a"), 0.5)
    XCTAssertEqual(tally.share(of: "missing"), 0)
  }

  func testTallyIgnoresResponsesAfterThePollEnded() throws {
    let poll = try XCTUnwrap(
      NostrPoll(event: try pollEvent(extraTags: [["endsAt", "100"]]))
    )
    let tally = NostrPollTally(
      poll: poll,
      responses: [response(alice, at: 99, ["a"]), response(bob, at: 101, ["b"])],
      viewerPublicKey: nil
    )
    XCTAssertEqual(tally.votesByOption, ["a": 1])
    XCTAssertEqual(tally.voterCount, 1)
  }

  func testMultipleChoiceTallyCountsEveryDistinctChoice() throws {
    let poll = try XCTUnwrap(
      NostrPoll(event: try pollEvent(extraTags: [["polltype", "multiplechoice"]]))
    )
    let tally = NostrPollTally(
      poll: poll,
      responses: [response(alice, at: 1, ["a", "b", "a"]), response(bob, at: 1, ["b"])],
      viewerPublicKey: nil
    )
    XCTAssertEqual(tally.votesByOption, ["a": 1, "b": 2])
    XCTAssertEqual(tally.voterCount, 2)
    XCTAssertEqual(tally.share(of: "b"), 1)
  }

  func testTallyReadsResponseEventsOfThisPollOnly() throws {
    let poll = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    let mine = try event(
      kind: 1018,
      publicKey: alice,
      tags: [["e", pollID], ["response", "a"]]
    )
    let other = try event(
      kind: 1018,
      publicKey: bob,
      tags: [["e", String(repeating: "6", count: 64)], ["response", "a"]]
    )
    let wrongKind = try event(
      kind: 7,
      publicKey: carol,
      tags: [["e", pollID], ["response", "a"]]
    )

    let tally = NostrPollTally(poll: poll, events: [mine, other, wrongKind], viewerPublicKey: alice)
    XCTAssertEqual(tally.voterCount, 1)
    XCTAssertEqual(tally.viewerChoices, ["a"])
  }

  func testMergingTheViewersVoteCountsItImmediately() throws {
    let poll = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    let before = NostrPollTally(votesByOption: ["a": 2], voterCount: 2, viewerChoices: [])
    let after = NostrPollTally(
      merging: before,
      viewerResponse: response(alice, at: 5, ["a", "b"]),
      poll: poll
    )
    XCTAssertEqual(after.votesByOption, ["a": 3])
    XCTAssertEqual(after.voterCount, 3)
    XCTAssertEqual(after.viewerChoices, ["a"])

    let fromNothing = NostrPollTally(
      merging: nil,
      viewerResponse: response(alice, at: 5, ["nope"]),
      poll: poll
    )
    XCTAssertEqual(fromNothing.voterCount, 0)
  }

  func testVoteDraftIsAKind1018ResponseToThePoll() throws {
    let single = try XCTUnwrap(NostrPoll(event: try pollEvent()))
    let draft = NIP88.response(to: single, optionIDs: ["b", "a"], relayHint: "wss://r.example.com")
    XCTAssertEqual(draft.kind.integerValue, 1018)
    XCTAssertEqual(draft.content, "")
    XCTAssertEqual(
      draft.tags.first { $0.id == "e" }?.otherInformation,
      [pollID, "wss://r.example.com", alice]
    )
    XCTAssertEqual(draft.tags.first { $0.id == "p" }?.otherInformation.first, alice)
    XCTAssertEqual(
      draft.tags.filter { $0.id == "response" }.compactMap(\.otherInformation.first),
      ["b"],
      "A single-choice poll counts one answer"
    )

    let multiple = try XCTUnwrap(
      NostrPoll(event: try pollEvent(extraTags: [["polltype", "multiplechoice"]]))
    )
    let multipleDraft = NIP88.response(to: multiple, optionIDs: ["b", "a"])
    XCTAssertEqual(
      multipleDraft.tags.filter { $0.id == "response" }.compactMap(\.otherInformation.first),
      ["b", "a"]
    )
  }

  // MARK: Voice messages

  func testVoiceMessageReadsAddressWaveformAndDuration() throws {
    let url = "https://cdn.example.com/voice.m4a"
    let message = try XCTUnwrap(
      NostrVoiceMessage(
        event: try event(
          kind: 1222,
          publicKey: alice,
          tags: [["imeta", "url \(url)", "m audio/mp4", "waveform 0 50 100", "duration 7.5"]],
          content: "  \(url)\n"
        )
      )
    )
    XCTAssertEqual(message.url.absoluteString, url)
    XCTAssertEqual(message.duration, 7.5)
    // Three points become as many bars as a direct message has, rising evenly.
    XCTAssertEqual(message.samples.count, NostrVoiceMessage.maximumBars)
    XCTAssertEqual(try XCTUnwrap(message.samples.first), 0.15, accuracy: 0.0001)
    XCTAssertEqual(try XCTUnwrap(message.samples.last), 1, accuracy: 0.0001)
    XCTAssertEqual(message.samples, message.samples.sorted())
    XCTAssertFalse(message.isReply)
  }

  func testVoiceReplyIsAVoiceMessageToo() throws {
    let message = try XCTUnwrap(
      NostrVoiceMessage(
        event: try event(kind: 1244, publicKey: alice, content: "https://cdn.example.com/r.ogg")
      )
    )
    XCTAssertTrue(message.isReply)
    XCTAssertTrue(message.samples.isEmpty)
    XCTAssertEqual(message.duration, 0)
  }

  func testVoiceMessageUsesTheOnlyMetadataTagWhenNoneNamesTheAddress() throws {
    let message = try XCTUnwrap(
      NostrVoiceMessage(
        event: try event(
          kind: 1222,
          publicKey: alice,
          tags: [["imeta", "url https://cdn.example.com/other.m4a", "duration 3"]],
          content: "https://cdn.example.com/voice.m4a"
        )
      )
    )
    XCTAssertEqual(message.duration, 3)
  }

  func testVoiceMessageRejectsContentThatIsNotOneWebAddress() throws {
    for content in [
      "", "hello", "ftp://cdn.example.com/a.m4a", "file:///tmp/a.m4a",
      "https://cdn.example.com/a.m4a and more", "https:///nohost",
    ] {
      XCTAssertNil(
        NostrVoiceMessage(event: try event(kind: 1222, publicKey: alice, content: content)),
        content
      )
    }
    XCTAssertNil(
      NostrVoiceMessage(
        event: try event(kind: 1, publicKey: alice, content: "https://cdn.example.com/a.m4a")
      )
    )
  }

  func testWaveformBarsAreBoundedAndScaled() {
    let many = (0..<500).map { Double($0 % 100) }
    let bars = NostrVoiceMessage.bars(from: many)
    XCTAssertEqual(bars.count, NostrVoiceMessage.maximumBars)
    XCTAssertTrue(bars.allSatisfy { $0 >= 0.15 && $0 <= 1 })

    XCTAssertEqual(
      NostrVoiceMessage.bars(from: [40, 40, 40]),
      Array(repeating: 0.6, count: NostrVoiceMessage.maximumBars)
    )
    XCTAssertEqual(NostrVoiceMessage.bars(from: [7]).count, NostrVoiceMessage.maximumBars)
    XCTAssertTrue(NostrVoiceMessage.bars(from: []).isEmpty)
  }

  // MARK: Playback failures

  func testPlaybackFailuresAreClassifiedFromTheUnderlyingError() {
    XCTAssertEqual(
      VoiceMessagePlaybackFailure(
        error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
      ),
      .offline
    )
    XCTAssertEqual(
      VoiceMessagePlaybackFailure(
        error: NSError(domain: "CoreMediaErrorDomain", code: -12938)
      ),
      .unavailable
    )

    let format = VoiceMessagePlaybackFailure(
      error: NSError(
        domain: AVFoundationErrorDomain,
        code: AVError.Code.fileFormatNotRecognized.rawValue
      )
    )
    XCTAssertEqual(format, .unsupportedFormat)
    XCTAssertFalse(format.canRetry, "A format the device cannot decode never plays on retry")

    let wrapped = NSError(
      domain: "Wrapper",
      code: 1,
      userInfo: [
        NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)
      ]
    )
    XCTAssertEqual(VoiceMessagePlaybackFailure(error: wrapped), .unavailable)

    XCTAssertEqual(VoiceMessagePlaybackFailure(error: nil), .failed)
    XCTAssertTrue(VoiceMessagePlaybackFailure.failed.canRetry)
  }

  // MARK: Helpers

  private func pollEvent(extraTags: [[String]] = []) throws -> Event {
    try event(
      id: pollID,
      kind: 1068,
      publicKey: alice,
      tags: [["option", "a", "Yes"], ["option", "b", "No"]] + extraTags,
      content: "Ship it?"
    )
  }

  private func response(
    _ publicKey: String,
    at seconds: TimeInterval,
    _ options: [String]
  ) -> NostrPollTally.Response {
    NostrPollTally.Response(
      publicKey: publicKey,
      createdAt: Date(timeIntervalSince1970: seconds),
      optionIDs: options
    )
  }

  private func event(
    id: String = String(repeating: "e", count: 64),
    kind: Int,
    publicKey: String,
    createdAt: Int = 1_700_000_000,
    tags: [[String]] = [],
    content: String = ""
  ) throws -> Event {
    let object: [String: Any] = [
      "id": id,
      "pubkey": publicKey,
      "created_at": createdAt,
      "kind": kind,
      "tags": tags,
      "content": content,
      "sig": String(repeating: "0", count: 128),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try JSONDecoder().decode(Event.self, from: data)
  }

  func testPastedNoteAndAddressBecomeQuoteTagsOnceEach() throws {
    let eventID = String(repeating: "e", count: 64)
    let link = NostrEventReference(
      id: eventID,
      relayHints: ["wss://relay.example"],
      kind: 1,
      publicKey: alice
    ).canonicalLink
    let address = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    let draft = NIP01.textNote(content: "Look \(link) and nostr:\(address) and again \(link)")

    let quoteTags = draft.tags.filter { $0.id == "q" }.map(\.otherInformation)
    XCTAssertEqual(quoteTags, [
      [eventID, "wss://relay.example", alice],
      ["30023:\(alice):post", ""],
    ])

    let quoted = NIP01.textNote(
      content: "Quoting \(link)",
      quoteTarget: NIP18.QuoteTarget(eventID: eventID, publicKey: alice)
    )
    XCTAssertEqual(quoted.tags.filter { $0.id == "q" }.count, 1, "An explicit quote is not tagged twice")
  }

  func testPastedIdentifierIsAProfileANoteOrAnAddress() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    XCTAssertEqual(NostrPastedIdentifier("nostr:\(npub)"), .profile(publicKey: alice))
    XCTAssertEqual(NostrPastedIdentifier(alice.uppercased()), .profile(publicKey: alice))

    let eventID = String(repeating: "e", count: 64)
    let link = NostrEventReference(id: eventID).canonicalLink
    guard case .event(let reference)? = NostrPastedIdentifier(" \(link) ") else {
      return XCTFail("A note link is an event")
    }
    XCTAssertEqual(reference.id, eventID)

    let address = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    guard case .address(let addressReference)? = NostrPastedIdentifier(address) else {
      return XCTFail("An naddr is an address")
    }
    XCTAssertTrue(addressReference.isArticle)

    XCTAssertNil(NostrPastedIdentifier("alice"))
    XCTAssertNil(NostrPastedIdentifier("\(link) and more"))
  }

  private func naddr(
    kind: Int,
    publicKey: String,
    identifier: String,
    relays: [String] = []
  ) throws -> String {
    var tlv: [UInt8] = [0, UInt8(identifier.utf8.count)] + Array(identifier.utf8)
    for relay in relays {
      tlv += [1, UInt8(relay.utf8.count)] + Array(relay.utf8)
    }
    tlv += [2, 32] + Array(try XCTUnwrap(hex_decode(publicKey)))
    let value = UInt32(kind)
    tlv += [
      3, 4,
      UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
      UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
    ]
    return try NIP19Codec.encode(.address, bytes: tlv)
  }

  private func jsonObject(_ json: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return try XCTUnwrap(object as? [String: Any])
  }

  @MainActor
  func testRememberFeedNotesStoresStandaloneOriginalFromResolvedRepost() {
    let data = NostrData.shared
    let originalID = String(repeating: "7", count: 64)
    let repostID = String(repeating: "8", count: 64)
    let reposted = FeedItem(
      id: repostID,
      eventId: originalID,
      pubkey: alice,
      createdAt: Date(timeIntervalSince1970: 200),
      createdAtTimestamp: 200,
      content: "Original body",
      tags: [],
      replyTo: nil,
      rootEventId: nil,
      hashtags: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      repost: FeedRepost(
        eventId: repostID,
        publicKey: bob,
        createdAt: Date(timeIntervalSince1970: 200),
        createdAtTimestamp: 200
      )
    )

    data.rememberFeedNotes([reposted])
    defer { data.forgetTextNote(eventID: originalID) }

    let remembered = data.rememberedTextNote(eventID: originalID)
    XCTAssertEqual(remembered?.id, originalID)
    XCTAssertEqual(remembered?.eventId, originalID)
    XCTAssertEqual(remembered?.content, "Original body")
    XCTAssertNil(remembered?.repost)
  }

  func testQuotedExcerptResolvesProfileMentionToDisplayName() throws {
    let mentioned = alice
    let npub = try XCTUnwrap(bech32_pubkey(mentioned))
    let raw = "Yesterday, nostr:\(npub) asked for ideas."
    let model = EventViewModel(
      feedItem: FeedItem(
        id: String(repeating: "9", count: 64),
        pubkey: bob,
        createdAt: .now,
        createdAtTimestamp: 300,
        content: raw,
        tags: [],
        replyTo: nil,
        rootEventId: nil,
        hashtags: [],
        isSensitiveContent: false,
        sensitiveContentReason: ""
      )
    )
    let presentation = EventRenderCache.shared.rendered(for: model)

    let unresolved = try XCTUnwrap(
      EventReferenceExcerpt.attributedString(from: presentation, mentionNames: [:])
    )
    XCTAssertFalse(String(unresolved.characters).contains("nostr:"))
    XCTAssertTrue(String(unresolved.characters).contains("@\(npub.accordionString(index: 8))"))

    let resolved = try XCTUnwrap(
      EventReferenceExcerpt.attributedString(
        from: presentation,
        mentionNames: [mentioned: "Kieran"]
      )
    )
    XCTAssertEqual(String(resolved.characters), "Yesterday, @Kieran asked for ideas.")
    XCTAssertTrue(resolved.runs.contains { $0.link == NostrInlineText.profileURL(for: mentioned) })
  }

  func testPreviewPlainTextAndChatBubbleResolveProfileMentionsAndCacheInvalidation() throws {
    let mentioned = alice
    let npub = try XCTUnwrap(bech32_pubkey(mentioned))
    let raw = "Ping nostr:\(npub) now"

    XCTAssertEqual(
      EventReferenceExcerpt.plainText(id: "activity:1", content: raw, mentionNames: [:]),
      "Ping @\(npub.accordionString(index: 8)) now"
    )
    XCTAssertEqual(
      EventReferenceExcerpt.plainText(
        id: "activity:1",
        content: raw,
        mentionNames: [mentioned: "Kieran"]
      ),
      "Ping @Kieran now"
    )

    let message = ChatMessage(
      id: "chat-mention-\(UUID().uuidString)",
      authorPublicKey: bob,
      content: raw,
      createdAt: .now
    )
    let first = ChatMessageTextCache.shared.text(
      for: message,
      isFromCurrentUser: false,
      mentionProfileNames: [:]
    )
    XCTAssertEqual(
      String(first.attributedContent.characters),
      "Ping @\(npub.accordionString(index: 8)) now"
    )

    let second = ChatMessageTextCache.shared.text(
      for: message,
      isFromCurrentUser: false,
      mentionProfileNames: [mentioned: "Kieran"]
    )
    XCTAssertEqual(String(second.attributedContent.characters), "Ping @Kieran now")
    XCTAssertTrue(
      second.attributedContent.runs.contains { $0.link == NostrInlineText.profileURL(for: mentioned) }
    )
  }
}

/// The Search video grid: which notes are videos, how far a load reads, how
/// likes are counted and which sources exist. See
/// `docs/implementation-plans/search-video-grid.md`.
final class VideoFeedTests: XCTestCase {
  private let alice = String(repeating: "a1", count: 32)
  private let bob = String(repeating: "b2", count: 32)

  func testVideoLinksAndDeclaredVideosAreCandidates() {
    XCTAssertTrue(
      VideoNoteDetection.mayContainVideo(content: "watch https://cdn.example.com/clip.mp4", tags: [])
    )
    XCTAssertTrue(
      VideoNoteDetection.mayContainVideo(
        content: "https://blossom.example.com/3f9a",
        tags: [NostrTag(id: "imeta", values: ["url https://blossom.example.com/3f9a", "m video/mp4"])]
      )
    )
    XCTAssertFalse(
      VideoNoteDetection.mayContainVideo(content: "https://cdn.example.com/photo.jpg", tags: [])
    )
    XCTAssertFalse(VideoNoteDetection.mayContainVideo(content: "just words", tags: []))
  }

  func testVideoItemsKeepOnePlayableVideoPerNoteNewestFirst() throws {
    let video = note("video", at: 10, content: "look https://cdn.example.com/a.mp4")
    let repostOfVideo = note(
      "repost",
      eventId: "video",
      at: 20,
      content: "look https://cdn.example.com/a.mp4",
      repost: FeedRepost(eventId: "repost", publicKey: bob, createdAt: Date(), createdAtTimestamp: 20)
    )
    let newer = note("newer", at: 30, content: "https://cdn.example.com/b.mov")
    let image = note("image", at: 40, content: "https://cdn.example.com/c.jpg")
    let text = note("text", at: 50, content: "no media")

    let items = VideoNoteDetection.videoItems(in: [video, repostOfVideo, newer, image, text])

    XCTAssertEqual(items.map(\.id), ["newer", "video"])
    XCTAssertEqual(items.first?.videoURL.absoluteString, "https://cdn.example.com/b.mov")
  }

  func testMergingKeepsOneEntryPerNoteNewestFirst() throws {
    let a = try XCTUnwrap(VideoNoteDetection.videoItems(in: [note("a", at: 1, content: "https://x.example.com/a.mp4")]).first)
    let b = try XCTUnwrap(VideoNoteDetection.videoItems(in: [note("b", at: 2, content: "https://x.example.com/b.mp4")]).first)

    let merged = VideoNoteDetection.merged([a], adding: [b, a])

    XCTAssertEqual(merged.map(\.id), ["b", "a"])
  }

  func testLoadStopsAtItsTargetItsPageBudgetOrTheRelaysEnd() {
    var budget = VideoFeedLoadBudget(pagesPerLoad: 3, targetPerLoad: 5)
    budget.record(videosAdded: 2)
    XCTAssertTrue(budget.shouldContinue(relaysExhausted: false, hasCursor: true))
    XCTAssertFalse(budget.shouldContinue(relaysExhausted: true, hasCursor: true))
    XCTAssertFalse(budget.shouldContinue(relaysExhausted: false, hasCursor: false))

    budget.record(videosAdded: 3)
    XCTAssertFalse(budget.shouldContinue(relaysExhausted: false, hasCursor: true), "target reached")

    var empty = VideoFeedLoadBudget(pagesPerLoad: 2, targetPerLoad: 5)
    empty.record(videosAdded: 0)
    XCTAssertTrue(empty.shouldContinue(relaysExhausted: false, hasCursor: true))
    empty.record(videosAdded: 0)
    XCTAssertFalse(empty.shouldContinue(relaysExhausted: false, hasCursor: true), "page budget")
    XCTAssertEqual(empty.videosAdded, 0)
  }

  func testLikesCountDistinctPeopleForTheNoteOfTheLastETag() throws {
    let target = String(repeating: "c", count: 64)
    let other = String(repeating: "d", count: 64)
    var tally = VideoLikeTally()
    let ids: Set<String> = [target]

    tally.record(try reaction(id: "1", by: alice, content: "+", eTags: [target]), among: ids)
    tally.record(try reaction(id: "2", by: alice, content: "❤️", eTags: [target]), among: ids)
    tally.record(try reaction(id: "3", by: bob, content: "-", eTags: [target]), among: ids)
    tally.record(try reaction(id: "4", by: bob, content: "+", eTags: [target, other]), among: ids)
    tally.record(try reaction(id: "5", by: bob, content: "+", eTags: [other, target]), among: ids)

    XCTAssertEqual(tally.count(for: target), 2)
    XCTAssertEqual(tally.count(for: other), 0)

    tally.recordLike(eventID: target, reactorPublicKey: alice.uppercased())
    XCTAssertEqual(tally.count(for: target), 2, "a stored like of the same person is not counted twice")
  }

  func testLikeQueryAsksReactionsOfTheGivenNotes() throws {
    let json = try XCTUnwrap(VideoLikeCounter.filterJSON(eventIDs: ["x", "y"]))
    let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])

    XCTAssertEqual(object["kinds"] as? [Int], [7])
    XCTAssertEqual(object["#e"] as? [String], ["x", "y"])
    XCTAssertEqual(object["limit"] as? Int, VideoLikeCounter.reactionLimitPerQuery)
  }

  func testSourcesAreForYouThenEachEnabledWatcherWithTerms() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let music = VerseWatcher(ownerPublicKey: bob, title: "Music", termsText: "#music \(npub)")
    let off = VerseWatcher(ownerPublicKey: bob, title: "Off", termsText: "#news", isEnabled: false)
    let empty = VerseWatcher(ownerPublicKey: bob, title: "Empty", termsText: "")
    let untitled = VerseWatcher(ownerPublicKey: bob, title: "  ", termsText: "#art")

    let sources = VideoFeedSource.sources(for: [music, off, empty, untitled])

    XCTAssertEqual(sources.map(\.title), ["For you", "Music", "My Verse"])
    XCTAssertEqual(sources.first?.scope, .global)
    XCTAssertEqual(sources[1].scope, .verse(authors: [alice], hashtags: ["music"]))
    XCTAssertNotEqual(
      sources[1].id,
      VideoFeedSource.sources(for: [VerseWatcher(id: music.id, ownerPublicKey: bob, title: "Music", termsText: "#jazz")])[1].id,
      "changing a watcher's terms makes it another source"
    )
  }

  func testOnlyFailuresThatWillRecurHideAVideo() {
    let deadHost = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
    let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
    let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
    let notFound = NSError(
      domain: AVFoundationErrorDomain,
      code: -11800,
      userInfo: [
        NSUnderlyingErrorKey: NSError(
          domain: VideoFailureClassifier.coreMediaErrorDomain,
          code: VideoFailureClassifier.coreMediaHTTPNotFound
        )
      ]
    )
    let unreadable = NSError(
      domain: AVFoundationErrorDomain,
      code: AVError.Code.fileFormatNotRecognized.rawValue
    )
    let unknown = NSError(domain: "Somewhere", code: 1)

    XCTAssertEqual(VideoFailureClassifier.kind(of: deadHost), .permanent)
    XCTAssertEqual(VideoFailureClassifier.kind(of: notFound), .permanent, "found under the outer error")
    XCTAssertEqual(VideoFailureClassifier.kind(of: unreadable), .permanent)
    XCTAssertEqual(VideoFailureClassifier.kind(of: offline), .transient)
    XCTAssertEqual(VideoFailureClassifier.kind(of: timeout), .transient)
    XCTAssertEqual(VideoFailureClassifier.kind(of: unknown), .transient, "unknown causes never hide a video")
  }

  @MainActor
  func testPermanentFailuresAreRememberedUntilTheyExpire() throws {
    let suiteName = "VideoPlayabilityTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let dead = try XCTUnwrap(URL(string: "https://gone.example.com/a.mp4"))
    let flaky = try XCTUnwrap(URL(string: "https://slow.example.com/b.mp4"))
    let now = Date(timeIntervalSince1970: 1_000_000)

    let store = VideoPlayabilityStore(defaults: defaults, now: now)
    store.recordFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost), for: dead, now: now)
    store.recordFailure(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), for: flaky, now: now)

    XCTAssertTrue(store.isUnplayable(dead, now: now))
    XCTAssertFalse(store.isUnplayable(flaky, now: now))

    let later = now.addingTimeInterval(60)
    let reopened = VideoPlayabilityStore(defaults: defaults, now: later)
    XCTAssertTrue(reopened.isUnplayable(dead, now: later), "remembered across launches")

    let expired = now.addingTimeInterval(VideoPlayabilityStore.permanentFailureLifetime + 1)
    XCTAssertFalse(reopened.isUnplayable(dead, now: expired))
    XCTAssertFalse(VideoPlayabilityStore(defaults: defaults, now: expired).isUnplayable(dead, now: expired))

    reopened.recordPlayable(dead)
    XCTAssertFalse(reopened.isUnplayable(dead, now: later), "a video that played is listed again")
  }

  func testVideoWithoutAShowablePictureIsAPermanentFailure() {
    XCTAssertEqual(VideoFailureClassifier.kind(of: VideoPictureUnavailableError()), .permanent)
  }

  func testYouTubeLinkAloneIsNotAReelVideo() {
    let item = note("yt-only", at: 100, content: "Listen https://www.youtube.com/watch?v=dQw4w9WgXcQ")
    XCTAssertTrue(VideoNoteDetection.videoItems(in: [item]).isEmpty)
  }

  func testWatcherSummaryShowsHashtagsAndPeopleInOrderAndHowManyMore() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let watcher = VerseWatcher(ownerPublicKey: bob, termsText: "#music jazz \(npub), #art #film #news")
    let summary = watcher.summary
    XCTAssertEqual(summary.shownItems, [.hashtag("music"), .person(publicKey: alice), .hashtag("art")])
    XCTAssertEqual(summary.moreCount, 2)
    XCTAssertEqual(
      summary.plainText(name: { $0 == self.alice ? "fer" : nil }),
      "#music @fer #art +2 more"
    )
    XCTAssertEqual(
      VerseWatcher(ownerPublicKey: bob, termsText: npub).summary.plainText(),
      npub.accordionString(index: 8)
    )
    XCTAssertEqual(VerseWatcher(ownerPublicKey: bob, termsText: "jazz").summary.plainText(), "No filters")
  }

  func testTermQueryIsTheNameOrHashtagAtTheCaret() throws {
    let text = "#music fe"
    let person = try XCTUnwrap(VerseWatcher.termQuery(in: text, caret: text.endIndex))
    XCTAssertEqual(person.kind, .person)
    XCTAssertEqual(person.text, "fe")

    let withAt = "#music, @fer"
    XCTAssertEqual(VerseWatcher.termQuery(in: withAt, caret: withAt.endIndex)?.text, "fer")

    let hashtag = try XCTUnwrap(VerseWatcher.termQuery(in: "#Mus", caret: "#Mus".endIndex))
    XCTAssertEqual(hashtag.kind, .hashtag)
    XCTAssertEqual(hashtag.text, "mus")

    XCTAssertEqual(VerseWatcher.termQuery(in: "#", caret: "#".endIndex)?.kind, .hashtag)
    XCTAssertEqual(VerseWatcher.termQuery(in: "#", caret: "#".endIndex)?.text, "")
    XCTAssertNil(VerseWatcher.termQuery(in: "f", caret: "f".endIndex))
    XCTAssertNil(VerseWatcher.termQuery(in: "npub1ab", caret: "npub1ab".endIndex))
    let middle = "fernando"
    XCTAssertNil(VerseWatcher.termQuery(in: middle, caret: middle.index(middle.startIndex, offsetBy: 3)))
  }

  func testChoosingASuggestionReplacesTheTypedWord() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let text = "#music @fe"
    let query = try XCTUnwrap(VerseWatcher.termQuery(in: text, caret: text.endIndex))
    let result = VerseWatcher.replacing(query, in: text, with: npub)
    XCTAssertEqual(result.text, "#music \(npub) ")
    XCTAssertEqual(result.caretOffset, result.text.count)

    let inMiddle = "fe #art"
    let middleQuery = try XCTUnwrap(
      VerseWatcher.termQuery(in: inMiddle, caret: inMiddle.index(inMiddle.startIndex, offsetBy: 2))
    )
    let middleResult = VerseWatcher.replacing(middleQuery, in: inMiddle, with: npub)
    XCTAssertEqual(middleResult.text, "\(npub) #art")
    XCTAssertEqual(middleResult.caretOffset, npub.count + 1)
    XCTAssertEqual(VerseWatcher(ownerPublicKey: bob, termsText: middleResult.text).publicKeys, [alice])

    let tagText = "#bit"
    let tagQuery = try XCTUnwrap(VerseWatcher.termQuery(in: tagText, caret: tagText.endIndex))
    XCTAssertEqual(VerseWatcher.replacing(tagQuery, in: tagText, with: "#bitcoin").text, "#bitcoin ")
  }

  func testRelatedVideosShareMoreHashtagsFirstThenNewest() throws {
    let url = try XCTUnwrap(URL(string: "https://example.com/v.mp4"))
    func video(_ id: String, at timestamp: Int64, tags: [String]) -> VideoFeedItem {
      VideoFeedItem(item: note(id, at: timestamp, content: "", hashtags: tags), videoURL: url)
    }
    let both = video("both", at: 10, tags: ["BTC", "#luxury"])
    let newerOne = video("one-new", at: 30, tags: ["btc"])
    let olderOne = video("one-old", at: 20, tags: ["luxury"])

    let related = VideoNoteDetection.related([olderOne, newerOne, both], sharingHashtags: ["btc", "luxury"])
    XCTAssertEqual(related.map(\.id), ["both", "one-new", "one-old"])

    let seed = video("seed", at: 40, tags: ["btc", "luxury"])
    let byAuthor = video("author", at: 50, tags: [])
    let stages = ["author": 1, "one-old": 0, "both": 0, "one-new": 0]
    func rank(_ video: VideoFeedItem) -> VideoReelRank {
      VideoReelRank(video: video, stage: stages[video.id] ?? 0, seedHashtags: ["btc", "luxury"])
    }
    // The author's video came first, from the cache; better matches that
    // arrive later go ahead of it, but the seed and the next page stay put.
    let first = VideoReelRank.ordered([seed], adding: [byAuthor], fixedCount: 1, limit: 10, rank: rank)
    XCTAssertEqual(first.map(\.id), ["seed", "author"])
    let later = VideoReelRank.ordered(first, adding: [olderOne, both, newerOne], fixedCount: 1, limit: 10, rank: rank)
    XCTAssertEqual(later.map(\.id), ["seed", "both", "one-new", "one-old", "author"])
    let seenNext = VideoReelRank.ordered(first, adding: [both], fixedCount: 2, limit: 10, rank: rank)
    XCTAssertEqual(seenNext.map(\.id), ["seed", "author", "both"], "Seen pages and the next one never move")
    XCTAssertEqual(
      VideoReelRank.ordered(later, adding: [both], fixedCount: 1, limit: 10, rank: rank).count,
      5,
      "Each video once"
    )
  }

  func testWatcherFieldPillsPeopleAndTintsHashtags() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let text = "#music, \(npub) jazz #"
    let length = (npub as NSString).length
    XCTAssertEqual(VerseWatcher.termTokens(in: text).map(\.token), ["#music", npub, "jazz", "#"])
    XCTAssertEqual(VerseWatcher.personRanges(in: text), [NSRange(location: 8, length: length)])
    XCTAssertEqual(VerseWatcher.hashtagRanges(in: text), [NSRange(location: 0, length: 6)])
    XCTAssertTrue(VerseWatcher.personRanges(in: String(npub.dropLast())).isEmpty)
  }

  func testHashtagSuggestionsWithoutQueryAreMostUsedThenStarters() {
    let suggestions = HashtagCompletion.suggestions(
      for: "",
      counts: ["nostr": 4, "art": 9],
      starters: ["music", "art"]
    )
    XCTAssertEqual(suggestions.map(\.hashtag), ["art", "nostr", "music"])
  }

  func testHashtagSuggestionsPreferPrefixThenUseThenStarters() {
    let suggestions = HashtagCompletion.suggestions(
      for: "bit",
      counts: ["bitcoin": 9, "bitdevs": 2, "orbit": 30, "art": 5],
      starters: ["bitart", "music"],
      excluding: ["bitdevs"]
    )
    XCTAssertEqual(suggestions.map(\.hashtag), ["bitcoin", "bitart", "orbit"])
    XCTAssertEqual(suggestions.map(\.count), [9, 0, 30])
  }

  private func note(
    _ id: String,
    eventId: String? = nil,
    at timestamp: Int64,
    content: String,
    hashtags: [String] = [],
    repost: FeedRepost? = nil
  ) -> FeedItem {
    FeedItem(
      id: id,
      eventId: eventId,
      pubkey: alice,
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      createdAtTimestamp: timestamp,
      content: content,
      tags: [],
      replyTo: nil,
      rootEventId: nil,
      hashtags: hashtags,
      isSensitiveContent: false,
      sensitiveContentReason: "",
      repost: repost
    )
  }

  private func reaction(id: String, by publicKey: String, content: String, eTags: [String]) throws -> Event {
    let object: [String: Any] = [
      "id": String(repeating: id, count: 64),
      "pubkey": publicKey,
      "created_at": 1_700_000_000,
      "kind": 7,
      "tags": eTags.map { ["e", $0] },
      "content": content,
      "sig": String(repeating: "0", count: 128),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try JSONDecoder().decode(Event.self, from: data)
  }
}
