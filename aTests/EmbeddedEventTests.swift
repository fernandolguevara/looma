import AVFoundation
import GRDB
import NostrKit
import SwiftData
import SwiftUI
import UIKit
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

  @MainActor
  func testRepostAttributionFitsOneLineBeforeAndAfterProfileHydration() throws {
    let placeholder = EventRepostAttribution(displayName: "npub1afs…cqwpz9p7", isVerified: false)
    let hydrated = EventRepostAttribution(displayName: "dfualan", isVerified: true)

    for dynamicTypeSize in [DynamicTypeSize.large, .accessibility2] {
      let availableWidth: CGFloat = 180
      let proposal = CGSize(width: availableWidth, height: 500)
      let before = UIHostingController(rootView: placeholder.dynamicTypeSize(dynamicTypeSize))
        .sizeThatFits(in: proposal)
      let after = UIHostingController(rootView: hydrated.dynamicTypeSize(dynamicTypeSize))
        .sizeThatFits(in: proposal)
      XCTAssertLessThanOrEqual(before.width, availableWidth)
      XCTAssertLessThanOrEqual(after.width, availableWidth)
      XCTAssertEqual(before.height, after.height, accuracy: 1)
    }

    let renderer = ImageRenderer(content: VStack(alignment: .leading, spacing: 8) {
      placeholder
      hydrated
    }
    .frame(width: 180, alignment: .leading)
    .padding(12)
    .background(.black)
    .environment(\.colorScheme, .dark))
    renderer.scale = 3
    let attachment = XCTAttachment(image: try XCTUnwrap(renderer.uiImage))
    attachment.name = "Repost attribution before and after profile hydration"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  func testRepostErrorKeepsRetryBelowItsMessageAtNarrowAndWideWidths() throws {
    let title = "Couldn’t load the reposted note."
    let symbol = "exclamationmark.arrow.triangle.2.circlepath"
    let unavailable = EventReferenceStatus(title: title, systemImage: symbol, alignsWithPost: true)
    let retryable = EventReferenceStatus(
      title: title, systemImage: symbol, alignsWithPost: true, onRetry: {}
    )

    for (width, textSize) in [(375.0, DynamicTypeSize.large), (220.0, .accessibility2)] {
      let proposal = CGSize(width: width, height: 500)
      let messageSize = UIHostingController(rootView: unavailable.dynamicTypeSize(textSize))
        .sizeThatFits(in: proposal)
      let retrySize = UIHostingController(rootView: retryable.dynamicTypeSize(textSize))
        .sizeThatFits(in: proposal)
      XCTAssertLessThanOrEqual(retrySize.width, width)
      XCTAssertGreaterThan(retrySize.height, messageSize.height + 12)
    }

    let renderer = ImageRenderer(content: VStack(alignment: .leading, spacing: 8) {
      EventRepostAttribution(displayName: "dfralan", isVerified: true)
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
      retryable
    }
    .frame(width: 320, alignment: .leading)
    .padding(12)
    .background(.black)
    .environment(\.colorScheme, .dark))
    renderer.scale = 3
    let attachment = XCTAttachment(image: try XCTUnwrap(renderer.uiImage))
    attachment.name = "Inline repost error and retry"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  @MainActor
  func testRepostMenuTargetsStaySeparateBeforeAndAfterTheOriginalLoads() throws {
    let original = try event(
      id: pollID, kind: 1068, publicKey: alice,
      tags: [["option", "a", "Yes"], ["option", "b", "No"]], content: "Ship it?"
    )
    let originalRelay = "wss://original.example"
    let wrapperID = String(repeating: "6", count: 64)
    let repost = try event(
      id: wrapperID, kind: 16, publicKey: bob,
      tags: [["e", original.id, originalRelay], ["p", alice], ["k", "1068"]]
    )
    let pending = try XCTUnwrap(FeedItem(networkEvent: repost))
    let standalone = try XCTUnwrap(FeedItem(networkEvent: original))
    let resolved = try XCTUnwrap(pending.resolvingRepost(with: standalone))
    for row in [pending, resolved] {
      let model = EventViewModel(feedItem: row)
      let wrapper = try XCTUnwrap(model.repost?.reference)
      XCTAssertEqual(wrapper.id, wrapperID)
      XCTAssertEqual(wrapper.kind, 16)
      XCTAssertEqual(wrapper.publicKey, bob)
      XCTAssertEqual(model.originalReference.id, original.id)
      XCTAssertEqual(model.originalReference.kind, 1068)
      XCTAssertEqual(model.originalReference.publicKey, alice)
      XCTAssertEqual(model.originalReference.relayHints, [originalRelay])
    }

    let suite = "repost-visibility-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let safety = ContentSafetyStore(defaults: defaults)
    XCTAssertFalse(safety.shouldHide(feedItem: pending))
    XCTAssertTrue(safety.hideEvent(wrapperID))
    XCTAssertTrue(safety.shouldHide(feedItem: pending))
    XCTAssertTrue(safety.shouldHide(feedItem: resolved))
    XCTAssertFalse(safety.shouldHide(feedItem: standalone))
    XCTAssertTrue(safety.unhideEvent(wrapperID))
    XCTAssertTrue(safety.hideEvent(original.id))
    XCTAssertTrue(safety.shouldHide(feedItem: standalone))
    XCTAssertTrue(safety.shouldHide(feedItem: resolved))
  }

  @MainActor
  func testRepostedSelfReplyDoesNotRequireRootParticipantToHaveWrittenParent() throws {
    let parent = try event(id: "40d7f0e5964e6900cd05fe341f3a28fcf172be8fa1e4a2c887714e4a5cfd02cf",
      kind: 1, publicKey: bob)
    let reply = try XCTUnwrap(FeedItem(networkEvent: try event(
      id: "cd7a831d0c7375fa81ac062d895e124bcacaf654dc79dbf964a383cf101d32f0",
      kind: 1, publicKey: bob,
      tags: [
        ["p", alice],
        ["e", "000029d012b250f393fc7d0bbe733dbcc3da9cf92bbc5ef5d02b17cd77d16a9b", "", "root"],
        ["e", parent.id, "", "reply"],
      ]
    ), includeReplies: true))
    let wrapper = try XCTUnwrap(FeedItem(networkEvent: try event(
      id: "322ff707d40fca3be8ce3f66b1dd25dcbe244d47a11a534351d752140d6cb818",
      kind: 6, publicKey: bob, tags: [["e", reply.eventId], ["p", bob]]
    )))
    let resolved = try XCTUnwrap(wrapper.resolvingRepost(with: reply))
    let model = EventViewModel(feedItem: resolved)
    let reference = try XCTUnwrap(model.replyParentReference)
    XCTAssertEqual(reference.id, parent.id)
    XCTAssertNil(model.replyContext?.parentAuthorPublicKey)
    XCTAssertNil(reference.publicKey)
    XCTAssertTrue(EmbeddedEventLookup.matches(parent, reference))
  }

  @MainActor
  func testRepostedReplyKeepsParentAndExplicitQuoteInBothFeedResolutionPaths() throws {
    func uniqueID() -> String {
      UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + alice.prefix(32)
    }

    let parentEvent = try event(
      id: uniqueID(), kind: 1, publicKey: alice,
      content: "The original conversation.\nA second line for the parent."
    )
    let parent = try XCTUnwrap(FeedItem(networkEvent: parentEvent))
    let quotedReference = NostrEventReference(id: parent.eventId)
    let parentLink = try XCTUnwrap(quotedReference.encodedIdentifier)
    let reply = try XCTUnwrap(FeedItem(networkEvent: try event(
      id: uniqueID(), kind: 1, publicKey: bob,
      tags: [["e", parent.eventId, "wss://parent.example", "root", alice]],
      content: "A reply to this conversation.\nnostr:\(parentLink)"
    ), includeReplies: true))
    let repostEvent = try event(
      id: uniqueID(), kind: 6, publicKey: carol,
      tags: [["e", reply.eventId], ["p", bob]]
    )
    let pending = try XCTUnwrap(FeedItem(networkEvent: repostEvent))
    let resolved = try XCTUnwrap(pending.resolvingRepost(with: reply))
    let resolvedModel = EventViewModel(feedItem: resolved)
    let presentation = EventRenderCache.shared.rendered(for: resolvedModel)

    XCTAssertFalse(resolved.isReply)
    XCTAssertNil(ThreadReplyContext(feedItem: pending))
    XCTAssertEqual(resolvedModel.replyContext, ThreadReplyContext(feedItem: reply))
    XCTAssertEqual(resolvedModel.replyParentReference?.id, parent.eventId)
    XCTAssertEqual(resolvedModel.replyParentReference?.relayHints, ["wss://parent.example"])
    XCTAssertEqual(presentation.referenceEmbeds, [.event(quotedReference)])

    let data = NostrData.shared
    data.rememberTextNote(parent)
    defer {
      data.forgetTextNote(eventID: parent.eventId)
      data.forgetTextNote(eventID: reply.eventId)
    }

    let suite = "repost-reply-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let keyManager = KeyManager()
    let coordinator = Coordinator(defaults: defaults)
    let safety = ContentSafetyStore(defaults: defaults)

    func height(of item: FeedItem) -> CGFloat {
      let view = FeedEventView(feedItem: item)
        .environmentObject(data)
        .environmentObject(keyManager)
        .environmentObject(coordinator)
        .environmentObject(safety)
        .environmentObject(AppNavigation())
        .environmentObject(EventMediaPresenter())
        .environmentObject(FeedEventPresenter())
        .modelContainer(data.modelContainer)
      return UIHostingController(rootView: view)
        .sizeThatFits(in: CGSize(width: 340, height: 2000)).height
    }

    let placeholder = height(of: pending)
    data.rememberTextNote(reply)
    let cachedLookup = height(of: pending)
    let feedRow = height(of: resolved)
    XCTAssertGreaterThan(cachedLookup, placeholder + 60)
    XCTAssertGreaterThan(feedRow, placeholder + 60)
    XCTAssertEqual(cachedLookup, feedRow, accuracy: 4)
  }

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
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: pollEventID, kind: LookupOnlyEventKind.picture)))
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: pollEventID, publicKey: alice)))
    XCTAssertNil(data.cachedQuote(for: NostrEventReference(id: noteID, kind: 999)))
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

  func testArticleExcerptIsTheSummaryOrTheStartOfTheText() {
    let body = """
      # Heading

      ![cover](https://example.com/a.png)

      A **bold** start with a [link](https://example.com).

      - and a list
      """
    XCTAssertEqual(NostrArticle.excerpt(summary: "Short", body: body), "Short")
    XCTAssertEqual(
      NostrArticle.excerpt(summary: "", body: body), "A bold start with a link. and a list")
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

  func testReferencedArticleKeepsEditionAndWarningForPreviewPermissions() throws {
    let entry = try event(
      kind: 30023, publicKey: alice,
      tags: [["d", "shared"], ["content-warning", "Spoilers"], ["expiration", "1700000100"]]
    )
    let article = try XCTUnwrap(ReferencedArticle(event: entry, relayHints: []))

    XCTAssertEqual(article.reference.id, entry.id)
    XCTAssertEqual(article.expiresAt, Date(timeIntervalSince1970: 1_700_000_100))
    XCTAssertEqual(article.contentPresentation(hideGeneralWarnings: true), .sensitiveUnavailable)
    XCTAssertEqual(article.contentPresentation(hideGeneralWarnings: false), .display)
  }

  // MARK: Other addressable events

  func testOnlyAddressableKindsOtherThanArticlesAreUnsupported() throws {
    func reference(kind: Int) throws -> NostrAddressReference {
      try XCTUnwrap(
        NostrAddressReference(rawValue: try naddr(kind: kind, publicKey: alice, identifier: "x"))
      )
    }

    XCTAssertTrue(try reference(kind: 35129).isUnsupported)
    XCTAssertTrue(try reference(kind: 31990).isUnsupported)
    XCTAssertTrue(try reference(kind: 30024).isUnsupported)
    XCTAssertTrue(try reference(kind: 10002).isUnsupported, "Replaceable kinds are addressable")
    // Articles have their own card; the other kinds cannot be named by an naddr.
    XCTAssertFalse(try reference(kind: 30023).isUnsupported)
    XCTAssertFalse(try reference(kind: 1).isUnsupported)
    XCTAssertFalse(try reference(kind: 9_999).isUnsupported)
    XCTAssertFalse(try reference(kind: 40_000).isUnsupported)
  }

  func testUnsupportedLinksSkipArticlesAndRepeatsAndAreOrderedAndLimited() throws {
    let app = try naddr(kind: 35129, publicKey: alice, identifier: "app")
    let article = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    let live = try naddr(kind: 30311, publicKey: bob, identifier: "stream")
    let listing = try naddr(kind: 30402, publicKey: carol, identifier: "thing")
    let note = try naddr(kind: 1, publicKey: alice, identifier: "x")
    let content = "nostr:\(app) \(article) nostr:\(live) \(app) \(note) \(listing)"

    XCTAssertEqual(
      NostrAddressLinks.unsupportedReferences(in: content, limit: 10).map(\.identifier),
      ["app", "stream", "thing"]
    )
    XCTAssertEqual(
      NostrAddressLinks.unsupportedReferences(in: content, limit: 2).map(\.identifier),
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

  // MARK: Lookup-only events

  func testTypedPostKindsSupportedByReferenceLookup() {
    XCTAssertEqual(LookupOnlyEventKind.all, [1068, 1222, 1244, 20, 21, 22, 34235, 34236, 1063, 9802])
    XCTAssertTrue(LookupOnlyEventKind.contains(1068))
    XCTAssertTrue(LookupOnlyEventKind.contains(20))
    XCTAssertTrue(LookupOnlyEventKind.contains(21))
    XCTAssertTrue(LookupOnlyEventKind.contains(22))
    XCTAssertTrue(LookupOnlyEventKind.contains(34235))
    XCTAssertTrue(LookupOnlyEventKind.contains(34236))
    XCTAssertTrue(LookupOnlyEventKind.contains(1063))
    XCTAssertTrue(LookupOnlyEventKind.contains(9802))
    XCTAssertFalse(LookupOnlyEventKind.contains(1))
    XCTAssertFalse(LookupOnlyEventKind.contains(1111))
  }

  func testLookupOnlyFilterSelectsOneIDOfTheseKinds() throws {
    let filter = try jsonObject(try XCTUnwrap(LookupOnlyEventKind.filterJSON(id: pollID)))
    XCTAssertEqual(filter["ids"] as? [String], [pollID])
    XCTAssertEqual(filter["kinds"] as? [Int], [1068, 1222, 1244, 20, 21, 22, 34235, 34236, 1063, 9802])
    XCTAssertEqual(filter["limit"] as? Int, 1)
  }

  func testPollReferenceKeepsKindAuthorAndTagsAndNeverBecomesATextNote() throws {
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
    let item = try XCTUnwrap(FeedItem(networkEvent: poll))
    XCTAssertEqual(item.kind, NostrPoll.kind)
    XCTAssertEqual(item.poll, parsed)
    XCTAssertNil(item.standaloneNoteItem)
  }

  func testPublishedPollSurvivesFeedStorageAndUsesNIP22ForComments() async throws {
    var draft = NIP88.PollDraft()
    draft.choices[0].text = "First"
    XCTAssertFalse(draft.canPublish(question: "Pick #swift"))
    draft.choices[1].text = "Second"
    draft.allowsMultipleAnswers = true
    draft.endsAt = Date(timeIntervalSinceNow: 3_600)
    let relay = try XCTUnwrap(URL(string: "wss://poll.example"))
    let publication = try XCTUnwrap(draft.publication(
      question: "Pick #swift", relayURLs: [relay], contentWarning: .none
    ))
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: publication.kind, tags: publication.tags, content: publication.content,
      createdAt: Timestamp(date: Date())
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([event])
    let items = FeedStoreReader.items(
      scope: .verse(authors: [], hashtags: ["swift"]), through: Date(), limit: 10, store: store
    )
    let item = try XCTUnwrap(items.first)
    let poll = try XCTUnwrap(item.poll)
    XCTAssertEqual(item.id, event.id)
    XCTAssertEqual(item.pubkey, event.publicKey)
    XCTAssertEqual(item.tags, event.tags.map(NostrTag.init(eventTag:)))
    XCTAssertEqual(poll.options.map(\.label), ["First", "Second"])
    XCTAssertEqual(poll.relayHints, [relay.absoluteString])
    XCTAssertTrue(poll.isMultipleChoice)
    XCTAssertFalse(item.isReply)
    XCTAssertEqual(FeedStoreReader.items(ids: [event.id], store: store), [item])
    let presentation = EventViewModel(feedItem: item)
    XCTAssertEqual(presentation.kind, 1068)
    XCTAssertEqual(presentation.poll, poll)
    XCTAssertEqual(presentation.threadTarget.commentProtocol, .nip22)

    let focused = try XCTUnwrap(ThreadItem(event: event))
    XCTAssertEqual(focused.poll, poll)
    let reply = try NIP22ThreadStrategy().makeReplyDraft(
      content: "My comment", target: focused.target, parseProfileMentions: false
    )
    XCTAssertEqual(reply.kind.integerValue, 1111)
    XCTAssertTrue(reply.tags.contains { $0.id == "K" && $0.otherInformation.first == "1068" })

    let malformed = try self.event(
      kind: 1068, publicKey: alice, tags: [["option", "a", "Only"]], content: "Pick?"
    )
    XCTAssertNil(FeedItem(networkEvent: malformed))
    XCTAssertNil(ThreadItem(event: malformed))
  }

  func testPublishedPicturePostSurvivesFeedStorageAndUsesNIP22ForComments() async throws {
    XCTAssertNil(NIP68.picturePost(title: "Empty", description: "No pics", mediaMetadata: []))
    XCTAssertTrue(MediaUploadPolicy.canAdd(.image, to: Array(repeating: .image, count: 19), maximumImageCount: NostrPicturePost.maximumPictures))
    XCTAssertFalse(MediaUploadPolicy.canAdd(.image, to: Array(repeating: .image, count: 20), maximumImageCount: NostrPicturePost.maximumPictures))

    let pic1 = "https://cdn.example.com/1.jpg"
    let pic2 = "https://cdn.example.com/2.jpg"
    let draft = try XCTUnwrap(NIP68.picturePost(
      title: " Sunset Walk ",
      description: "Golden hour #photography",
      mediaMetadata: [
        [["url", pic1], ["m", "image/jpeg"], ["dim", "1200x800"]],
        [["url", pic2], ["m", "image/jpeg"], ["dim", "800x1000"]],
      ],
      isSensitive: true,
      sensitiveReason: "flash"
    ))
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: draft.kind, tags: draft.tags, content: draft.content,
      createdAt: Timestamp(date: Date())
    )
    XCTAssertEqual(event.kind.integerValue, 20)

    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([event])
    let items = FeedStoreReader.items(
      scope: .verse(authors: [], hashtags: ["photography"]), through: Date(), limit: 10, store: store
    )
    let item = try XCTUnwrap(items.first)
    XCTAssertEqual(item.id, event.id)
    XCTAssertEqual(item.kind, 20)
    XCTAssertTrue(item.isSensitiveContent)
    XCTAssertEqual(item.sensitiveContentReason, "flash")
    guard case .picture(let picturePost) = item.typedContent else {
      return XCTFail("Expected picture post typed content")
    }
    XCTAssertEqual(picturePost.title, "Sunset Walk")
    XCTAssertEqual(picturePost.description, "Golden hour #photography")
    XCTAssertEqual(picturePost.pictures.map(\.url.absoluteString), [pic1, pic2])

    let model = EventViewModel(feedItem: item)
    XCTAssertEqual(model.kind, 20)
    XCTAssertEqual(model.threadTarget.commentProtocol, .nip22)

    let focused = try XCTUnwrap(ThreadItem(event: event))
    let reply = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Great light", target: focused.target, parseProfileMentions: false
    )
    XCTAssertEqual(reply.kind.integerValue, 1111)
    XCTAssertTrue(reply.tags.contains { $0.id == "K" && $0.otherInformation.first == "20" })
  }

  func testPublishedReelSurvivesStorageAndJoinsVideosFromOrdinaryNotes() async throws {
    let reelURL = try XCTUnwrap(URL(string: "https://media.example/reel"))
    let upload = FileCloudUploadResult(
      url: reelURL,
      metadataTags: [["m", "video/mp4"], ["dim", "1080x1920"], ["duration", "14.5"]]
    )
    XCTAssertNil(NIP71.shortVideo(title: " ", description: "Missing title", upload: upload))
    XCTAssertNil(NIP71.shortVideo(
      title: "Audio", description: "",
      upload: FileCloudUploadResult(url: reelURL, metadataTags: [["m", "audio/mp4"]])
    ))

    let draft = try XCTUnwrap(NIP71.shortVideo(
      title: " Quick tour ", description: "Here we go #travel", upload: upload,
      coverURL: URL(string: "https://media.example/cover.jpg"),
      isSensitive: true, sensitiveReason: "Spoilers"
    ))
    let timestamp = Timestamp(date: Date().addingTimeInterval(-1))
    let signedReel = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: draft.kind, tags: draft.tags, content: draft.content, createdAt: timestamp
    )
    let note = NIP01.textNote(content: "From a normal note https://media.example/clip.mp4 #travel")
    let signedNote = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: note.kind, tags: note.tags, content: note.content, createdAt: timestamp
    )
    XCTAssertEqual(signedReel.kind.integerValue, 22)
    XCTAssertEqual(signedNote.kind.integerValue, 1)
    XCTAssertTrue(TextNoteFeedPolicy.homeRawEventKinds.contains(22))
    XCTAssertTrue(draft.nips.contains(.nip71))

    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([signedReel, signedNote])
    let items = FeedStoreReader.items(
      scope: .verse(authors: [], hashtags: ["travel"]), through: Date(), limit: 10, store: store
    )
    let reel = try XCTUnwrap(items.first { $0.eventId == signedReel.id })
    guard case .video(let video) = reel.typedContent else {
      return XCTFail("Expected a typed video post")
    }
    XCTAssertTrue(video.isShort)
    XCTAssertEqual(video.title, "Quick tour")
    XCTAssertEqual(video.description, "Here we go #travel")
    XCTAssertEqual(video.url, reelURL)
    XCTAssertEqual(video.previewImageURL?.absoluteString, "https://media.example/cover.jpg")
    XCTAssertEqual(video.width, 1080)
    XCTAssertEqual(video.height, 1920)
    XCTAssertEqual(video.duration, 14.5)
    XCTAssertEqual(reel.sensitiveContentReason, "Spoilers")
    let thread = try XCTUnwrap(ThreadItem(event: signedReel))
    XCTAssertEqual(thread.target.commentProtocol, .nip22)
    XCTAssertEqual(
      Set(VideoNoteDetection.videoItems(in: items).map(\.id)),
      Set([signedReel.id, signedNote.id])
    )
  }

  func testPublishedVoiceMessageSurvivesFeedStorageAndPreservesWaveformAndNIP22() async throws {
    XCTAssertNil(NIPA0.voiceMessage(audioURL: URL(string: "file:///tmp/local.m4a")!, metadataTags: []))

    let audioURL = try XCTUnwrap(URL(string: "https://cdn.example.com/voice.m4a"))
    let waveformTags = NIPA0.imetaMetadataTags(samples: [0.2, 0.8, 0.5], duration: 12.5)
    let metadata = [["url", audioURL.absoluteString], ["m", "audio/mp4"]] + waveformTags
    let draft = try XCTUnwrap(NIPA0.voiceMessage(
      audioURL: audioURL,
      metadataTags: metadata,
      isSensitive: false
    ))
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64),
      kind: draft.kind, tags: draft.tags, content: draft.content,
      createdAt: Timestamp(date: Date())
    )
    XCTAssertEqual(event.kind.integerValue, 1222)
    XCTAssertEqual(event.content, audioURL.absoluteString)

    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([event])
    let storedItem = try XCTUnwrap(FeedStoreReader.items(ids: [event.id], store: store).first)
    XCTAssertEqual(storedItem.kind, 1222)
    guard case .voiceMessage(let voice) = storedItem.typedContent else {
      return XCTFail("Expected voice message typed content")
    }
    XCTAssertEqual(voice.url, audioURL)
    XCTAssertEqual(voice.duration, 12.5, accuracy: 0.01)
    XCTAssertEqual(voice.samples.count, NostrVoiceMessage.maximumBars)
    XCTAssertFalse(voice.isReply)

    let model = EventViewModel(feedItem: storedItem)
    XCTAssertEqual(model.kind, 1222)
    XCTAssertEqual(model.threadTarget.commentProtocol, .nip22)

    let focused = try XCTUnwrap(ThreadItem(event: event))
    let reply = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Nice note", target: focused.target, parseProfileMentions: false
    )
    XCTAssertEqual(reply.kind.integerValue, 1111)
    XCTAssertTrue(reply.tags.contains { $0.id == "K" && $0.otherInformation.first == "1222" })
  }

  @MainActor
  func testNativeVoiceURLIsRenderedOnlyByThePlayer() throws {
    let audio = "https://cdn.example.com/r.ogg"
    let voice = try event(kind: 1222, publicKey: alice, content: audio)
    let lookup = try XCTUnwrap(LookupOnlyEvent(event: voice))
    let direct = EventViewModel(feedItem: try XCTUnwrap(lookup.post))
    let presentation = EventRenderCache.shared.rendered(for: direct)
    guard case .voiceMessage(let message) = direct.typedContent else { return XCTFail("Missing voice player") }
    XCTAssertEqual(direct.id, voice.id)
    XCTAssertEqual(direct.threadTarget.focused.nostrKind, 1222)
    XCTAssertEqual(message.url.absoluteString, audio)
    XCTAssertNil(presentation.contentFormatted)
    XCTAssertTrue(presentation.embeds.isEmpty)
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

  func testArticleDocumentReadsBlocksAddressAndConversationReference() throws {
    let author = String(repeating: "a", count: 64)
    let markdown = """
      # Heading

      First line
      continues here.

      > quoted
      > text

      - one
      - two
        more

      1. first
      2. second

      ```
      let x = 1
      ```

      ![Cover](https://cdn.example.com/p.png)
      ![Local](file:///etc/passwd)

      ---
      Tail
      """
    let document = try XCTUnwrap(NostrArticleDocument(
      id: String(repeating: "b", count: 64), publicKey: author, kind: 30023,
      createdAt: Date(timeIntervalSince1970: 100),
      tags: [
        NostrTag(id: "d", values: ["on-relays"]),
        NostrTag(id: "title", values: ["On relays"]),
        NostrTag(id: "image", values: ["https://cdn.example.com/cover.jpg"]),
        NostrTag(id: "published_at", values: ["50"]),
      ],
      content: markdown
    ))
    XCTAssertEqual(document.title, "On relays")
    XCTAssertEqual(document.imageURL?.absoluteString, "https://cdn.example.com/cover.jpg")
    XCTAssertEqual(document.publishedAt, Date(timeIntervalSince1970: 50))
    XCTAssertEqual(document.address?.coordinate, "30023:\(author):on-relays")
    XCTAssertEqual(
      document.blocks,
      [
        .heading(level: 1, text: "Heading"),
        .paragraph("First line continues here."),
        .quote("quoted text"),
        .list(ordered: false, items: ["one", "two more"]),
        .list(ordered: true, items: ["first", "second"]),
        .code("let x = 1"),
        .image(url: URL(string: "https://cdn.example.com/p.png")!, alt: "Cover"),
        .paragraph("![Local](file:///etc/passwd)"),
        .rule,
        .paragraph("Tail"),
      ]
    )
    // The conversation of the article is its address, not one edition.
    guard case .address(let coordinate, let eventID, let kind, _, _) = document.threadReference
    else { return XCTFail("Expected an address thread") }
    XCTAssertEqual(coordinate, "30023:\(author):on-relays")
    XCTAssertEqual(eventID, document.eventID)
    XCTAssertEqual(kind, 30023)
    XCTAssertNil(NostrArticleDocument(
      id: "x", publicKey: author, kind: 1, createdAt: Date(), tags: [], content: "note"))
  }

  func testArticleThreadItemUsesTheArticleAddressAsRoot() throws {
    let article = try event(
      id: pollID, kind: 30023, publicKey: alice, createdAt: 1_700_000_000,
      tags: [["d", "slug"], ["title", "T"]], content: "Body"
    )
    let item = try XCTUnwrap(ThreadItem(event: article))
    XCTAssertEqual(item.reference.canonicalKey, "a:30023:\(alice):slug")
    XCTAssertEqual(item.reference.eventID, pollID)
    XCTAssertEqual(item.target.commentProtocol, .nip22)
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
    // A video post without a video URL or with an image MIME type.
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 21, publicKey: alice, content: "no video")))
    XCTAssertNil(
      LookupOnlyEvent(
        event: try event(
          kind: 22,
          publicKey: alice,
          tags: [["imeta", "url https://cdn.example.com/a.jpg", "m image/jpeg"]],
          content: "not a video"
        )
      )
    )
    // File metadata without an http(s) URL, or an empty highlight.
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 1063, publicKey: alice, content: "no url")))
    XCTAssertNil(LookupOnlyEvent(event: try event(kind: 9802, publicKey: alice, content: "   ")))
  }

  func testVideoFileMetadataAndHighlightEventsParseAndRoundTrip() async throws {
    let videoEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(22),
      tags: [
        EventTag(id: "title", otherInformation: "Short clip"),
        EventTag(
          id: "imeta",
          otherInformation: "url https://cdn.example.com/clip.mp4",
          "m video/mp4",
          "dim 1080x1920",
          "duration 18.5"
        ),
      ],
      content: "Vertical demo",
      createdAt: Timestamp(timestamp: 1_700_000_010)
    )
    let parsedVideo = try XCTUnwrap(LookupOnlyEvent(event: videoEvent))
    XCTAssertEqual(parsedVideo.kind, 22)
    guard case .video(let videoPost) = parsedVideo.content else {
      return XCTFail("Expected a NIP-71 short video")
    }
    XCTAssertTrue(videoPost.isShort)
    XCTAssertEqual(videoPost.title, "Short clip")
    XCTAssertEqual(videoPost.width, 1080)
    XCTAssertEqual(videoPost.height, 1920)
    let videoPresentation = EventPresentationModel(videoPost: videoPost, tags: parsedVideo.tags)
    XCTAssertEqual(videoPresentation.videoUrl, URL(string: "https://cdn.example.com/clip.mp4"))
    XCTAssertEqual(videoPresentation.mediaDimensions[videoPost.url], EventMediaDimensions(width: 1080, height: 1920))

    let fileEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(1063),
      tags: [
        EventTag(id: "url", otherInformation: "https://files.example.com/whitepaper.pdf"),
        EventTag(id: "m", otherInformation: "application/pdf"),
        EventTag(id: "size", otherInformation: "512000"),
      ],
      content: "Protocol whitepaper",
      createdAt: Timestamp(timestamp: 1_700_000_020)
    )
    let parsedFile = try XCTUnwrap(LookupOnlyEvent(event: fileEvent))
    guard case .fileMetadata(let file) = parsedFile.content else {
      return XCTFail("Expected NIP-94 file metadata")
    }
    XCTAssertEqual(file.mediaKind, .file)
    XCTAssertEqual(file.displayName, "whitepaper.pdf")
    XCTAssertEqual(file.byteCount, 512_000)

    // NIP-84 highlight wrapped in a kind 16 generic repost (exact Amethyst/bignot.es shape).
    let authorKey = try XCTUnwrap(privkey_to_pubkey(privkey: String(repeating: "3", count: 64)))
    let articleCoord = "30023:\(authorKey):wtf-is-nostrocket-anyway-40a124"
    let articleVersionID = String(repeating: "d", count: 64)
    let highlightEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(9802),
      tags: [
        EventTag(id: "a", otherInformation: articleCoord, "wss://bignot.es"),
        EventTag(id: "e", otherInformation: articleVersionID, "wss://bignot.es"),
        EventTag(id: "p", otherInformation: authorKey, "wss://bignot.es", "author"),
        EventTag(id: "comment", otherInformation: "Worth reading twice"),
      ],
      content: "Psychopath-proof, so nobody has to defend against parasites.",
      createdAt: Timestamp(timestamp: 1_700_000_030)
    )
    let highlightJSON = String(decoding: try JSONEncoder().encode(highlightEvent), as: UTF8.self)
    let repostWrapper = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: .custom(16),
      tags: [
        EventTag(id: "k", otherInformation: "9802"),
        EventTag(id: "p", otherInformation: highlightEvent.publicKey),
        EventTag(id: "e", otherInformation: highlightEvent.id, "wss://bignot.es/", highlightEvent.publicKey),
      ],
      content: highlightJSON,
      createdAt: Timestamp(timestamp: 1_700_000_040)
    )

    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([videoEvent, fileEvent, repostWrapper])
    let pastedRepost = NostrEventReference(id: repostWrapper.id, kind: 16, publicKey: repostWrapper.publicKey)
    let resolved = await JobRunner().run(EventReferenceLookupJob(
      reference: pastedRepost, allowsExternalRelayReads: false, nostrData: .shared, store: store
    ))
    guard case .note(let item) = resolved else {
      return XCTFail("Expected resolved repost of highlight")
    }
    XCTAssertEqual(item.kind, 9802)
    XCTAssertEqual(item.eventId, highlightEvent.id)
    XCTAssertNil(item.unresolvedRepostReference)
    guard case .highlight(let highlight)? = item.typedContent else {
      return XCTFail("Expected typed highlight content")
    }
    XCTAssertEqual(highlight.quote, "Psychopath-proof, so nobody has to defend against parasites.")
    XCTAssertEqual(highlight.comment, "Worth reading twice")
    XCTAssertEqual(highlight.sourceAuthorPublicKey, authorKey.lowercased())
    guard case .address(let sourceAddress)? = highlight.source else {
      return XCTFail("Expected article coordinate to take precedence over version e tag")
    }
    XCTAssertEqual(sourceAddress.coordinate, articleCoord.lowercased())
    XCTAssertEqual(sourceAddress.relayHints, ["wss://bignot.es"])
  }

  /// Tags of a published quote highlight (a0985a44…5202): the marker follows the
  /// id with no relay between, and both people are mentions from the comment.
  func testHighlightMarkerWithoutRelayIsNotReadAsRelayOrAuthor() throws {
    let noteID = "cb32e942b35ac0ed0ee41a6f61c8774f82ebde831c05a00d6ece31f8f84002b8"
    let highlight = try XCTUnwrap(NostrHighlight(event: try event(
      kind: 9802,
      publicKey: alice,
      tags: [
        ["e", noteID, "source"],
        ["p", "3efdaebb1d8923ebd99c9e7ace3b4194ab45512e2be79c1b7d68d9243e0d2681", "mention"],
        ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", "mention"],
        ["comment", "Highlighted on nostr:npub18m76awca3y37hkvuneavuw6pjj4525fw90necxmadrvjg0sdy6qsngq955"],
      ],
      content: "What’s everyone using to highlight stuff"
    )))
    guard case .event(let reference)? = highlight.source else {
      return XCTFail("Expected the highlighted note as the source")
    }
    XCTAssertEqual(reference.id, noteID)
    XCTAssertEqual(reference.relayHints, [])
    XCTAssertNil(reference.publicKey)
    XCTAssertNil(highlight.sourceAuthorPublicKey)
  }

  /// Tags of a published quote highlight (febbedf3…0b4d) of a kind 30817 event.
  func testHighlightOfUnsupportedAddressKeepsItsSourceAndAuthor() throws {
    let author = "fd208ee8c8f283780a9552896e4823cc9dc6bfd442063889577106940fd927c1"
    let highlight = try XCTUnwrap(NostrHighlight(event: try event(
      kind: 9802,
      publicKey: author,
      tags: [
        ["a", "30817:\(author):nip-84"],
        ["e", "d04fd73bdb8c85fb9fbd1a49fb7f3f79a4fd9e6054d61733ecadbaf7861707ba"],
        ["k", "30817"],
        ["p", author],
      ],
      content: "Quote Highlights"
    )))
    guard case .address(let address)? = highlight.source else {
      return XCTFail("Expected the address as the source")
    }
    XCTAssertEqual(address.coordinate, "30817:\(author):nip-84")
    XCTAssertTrue(address.isUnsupported)
    XCTAssertEqual(highlight.sourceAuthorPublicKey, author)
  }

  func testHighlightCommentMentionsNeverBecomeTheSource() throws {
    let single = try XCTUnwrap(NostrHighlight(event: try event(
      kind: 9802,
      publicKey: alice,
      tags: [
        ["r", "https://example.com/mentioned", "mention"],
        ["r", "https://example.com/unmarked"],
        ["r", "https://example.com/source", "source"],
        ["p", carol, "", "mention"],
      ],
      content: "Quoted"
    )))
    XCTAssertEqual(single.source, .web(try XCTUnwrap(URL(string: "https://example.com/source"))))
    XCTAssertNil(single.sourceAuthorPublicKey)

    let onlyMention = try XCTUnwrap(NostrHighlight(event: try event(
      kind: 9802,
      publicKey: alice,
      tags: [
        ["r", "https://example.com/mentioned", "mention"],
        ["p", alice, "wss://relay.example.com"],
        ["p", carol, "mention"],
      ],
      content: "Quoted"
    )))
    XCTAssertNil(onlyMention.source)
    XCTAssertEqual(onlyMention.sourceAuthorPublicKey, alice)
  }

  func testHighlightCommentTextShowsNamesAndKeepsMediaAddresses() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let text = NostrInlineText.resolvingProfileMentions(
      in: EventRenderCache.shared.inlineText(
        id: UUID().uuidString,
        content: "nostr:\(npub) here is https://example.com/a.jpg"
      ),
      displayNamesByPublicKey: [alice: "Alice"]
    )
    XCTAssertEqual(String(text.characters), "@Alice here is example.com/a.jpg")
    let links = text.runs.compactMap(\.link)
    XCTAssertEqual(links.first.flatMap(NostrInlineText.profilePublicKey), alice)
    XCTAssertEqual(links.last, URL(string: "https://example.com/a.jpg"))
  }

  /// Tags of a published kind 22 (9933088e…e567): the video is a YouTube page and
  /// the type describes its thumbnail.
  func testShortVideoOnYouTubePlaysAsYouTube() throws {
    let posted = try event(
      kind: 22,
      publicKey: alice,
      tags: [
        ["title", "Frankfurt wird sich ärgern"],
        [
          "imeta", "url https://www.youtube.com/watch?v=Q88iYSU4FN8",
          "image https://i.ytimg.com/vi/Q88iYSU4FN8/hqdefault.jpg", "m image/jpeg",
        ],
      ],
      content: "#zdfsportstudio https://www.youtube.com/watch?v=Q88iYSU4FN8"
    )
    let video = try XCTUnwrap(NostrVideoPost(event: posted))
    XCTAssertTrue(video.isShort)
    let presentation = EventPresentationModel(videoPost: video, tags: [])
    XCTAssertEqual(presentation.youTube?.videoID, "Q88iYSU4FN8")
    XCTAssertNil(presentation.videoUrl)
    // The reel plays files only.
    XCTAssertNil(VideoNoteDetection.videoURL(for: try XCTUnwrap(FeedItem(networkEvent: posted))))
  }

  func testShortVideoCaptionKeepsItsLinksAndNames() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let video = try XCTUnwrap(NostrVideoPost(event: try event(
      kind: 22,
      publicKey: bob,
      tags: [
        ["title", "Morning ride"],
        ["imeta", "url https://example.com/ride.mp4", "m video/mp4"],
      ],
      content: "With nostr:\(npub) https://example.com/watch/ride #cycling"
    )))
    let text = NostrInlineText.resolvingProfileMentions(
      in: EventRenderCache.shared.videoCaption(id: UUID().uuidString, video: video),
      displayNamesByPublicKey: [alice: "Alice"]
    )
    XCTAssertEqual(
      String(text.characters), "Morning ride\nWith @Alice example.com/watch… #cycling")
    let links = text.runs.compactMap(\.link)
    XCTAssertEqual(links.count, 3)
    XCTAssertEqual(links.first.flatMap(NostrInlineText.profilePublicKey), alice)
    XCTAssertTrue(links.contains(try XCTUnwrap(URL(string: "https://example.com/watch/ride"))))
    XCTAssertEqual(links.last.flatMap(NostrInlineText.hashtag), "cycling")
  }

  @MainActor
  func testUnsupportedEventKindsResolveExplicitlyInsteadOfNotFound() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let torrentEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(2003),
      tags: [EventTag(id: "title", otherInformation: "Linux ISO")],
      content: "NIP-35 torrent",
      createdAt: Timestamp(timestamp: 1_700_000_050)
    )
    let torrentJSON = String(decoding: try JSONEncoder().encode(torrentEvent), as: UTF8.self)
    let repostOfTorrent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: .custom(16),
      tags: [
        EventTag(id: "e", otherInformation: torrentEvent.id),
        EventTag(id: "p", otherInformation: torrentEvent.publicKey),
        EventTag(id: "k", otherInformation: "2003"),
      ],
      content: torrentJSON,
      createdAt: Timestamp(timestamp: 1_700_000_060)
    )
    try await store.insert([torrentEvent, repostOfTorrent])

    // 1. Explicit unsupported kind in nevent TLV resolves immediately without external relay prompts.
    let explicitRef = NostrEventReference(
      id: torrentEvent.id,
      relayHints: ["wss://external.example"],
      kind: 2003,
      publicKey: torrentEvent.publicKey
    )
    let explicitResult = await JobRunner().run(EventReferenceLookupJob(
      reference: explicitRef, allowsExternalRelayReads: false, nostrData: .shared, store: store
    ))
    guard case .unsupportedKind(2003) = explicitResult else {
      return XCTFail("Expected .unsupportedKind(2003), got \(explicitResult)")
    }

    // 2. Kindless note/nevent resolved by ID inspects the verified event's kind.
    let kindlessRef = NostrEventReference(id: torrentEvent.id)
    let kindlessResult = await JobRunner().run(EventReferenceLookupJob(
      reference: kindlessRef, allowsExternalRelayReads: false, nostrData: .shared, store: store
    ))
    guard case .unsupportedKind(2003) = kindlessResult else {
      return XCTFail("Expected .unsupportedKind(2003), got \(kindlessResult)")
    }

    // 3. Repost wrapper embedding an unsupported original reports the embedded event's kind.
    let repostRow = try XCTUnwrap(FeedItem(networkEvent: repostOfTorrent))
    let originalRef = try XCTUnwrap(repostRow.unresolvedRepostReference)
    let storeWithoutStandalone = try NostrEventStore(writer: DatabaseQueue())
    try await storeWithoutStandalone.insert([repostOfTorrent])
    let embeddedResult = await JobRunner().run(EventReferenceLookupJob(
      reference: originalRef,
      allowsExternalRelayReads: false,
      nostrData: .shared,
      repostEventID: repostOfTorrent.id,
      store: storeWithoutStandalone
    ))
    guard case .unsupportedKind(2003) = embeddedResult else {
      return XCTFail("Expected .unsupportedKind(2003) from embedded repost payload, got \(embeddedResult)")
    }
  }

  @MainActor
  func testAnArticleNamedByIDResolvesToItsCard() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let article = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(30023),
      tags: [EventTag(id: "d", otherInformation: "post"), EventTag(id: "title", otherInformation: "By ID")],
      content: "Body",
      createdAt: Timestamp(timestamp: 1_700_000_050)
    )
    try await store.insert([article])

    for kind in [30023, nil] {
      let result = await JobRunner().run(EventReferenceLookupJob(
        reference: NostrEventReference(id: article.id, kind: kind, publicKey: article.publicKey),
        allowsExternalRelayReads: false, nostrData: .shared, store: store
      ))
      guard case .article(let found) = result else {
        return XCTFail("Expected an article, got \(result)")
      }
      XCTAssertEqual(found.article.title, "By ID")
      XCTAssertEqual(found.reference.id, article.id)
    }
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

  @MainActor
  func testLookedUpNIP22CommentPreservesKindThreadTargetAndStaysOutOfFeeds() throws {
    let rootID = String(repeating: "7", count: 64)
    let comment = try event(
      id: String(repeating: "8", count: 64),
      kind: 1111,
      publicKey: alice,
      createdAt: 1_700_000_500,
      tags: [
        ["E", rootID, "", bob],
        ["K", "1068"],
        ["P", bob],
        ["e", rootID, "", bob],
        ["k", "1068"],
        ["p", bob],
      ],
      content: "Quoted NIP-22 comment"
    )

    XCTAssertNil(FeedItem(networkEvent: comment, includeReplies: true))

    let lookedUp = try XCTUnwrap(NostrRelay.lookedUpItems([comment], eventID: comment.id).first)
    XCTAssertEqual(lookedUp.kind, 1111)
    XCTAssertTrue(lookedUp.isReply)
    XCTAssertEqual(lookedUp.nativeThreadTarget?.commentProtocol, .nip22)
    XCTAssertEqual(lookedUp.nativeThreadTarget?.root.eventID, rootID)

    let model = EventViewModel(feedItem: lookedUp)
    XCTAssertEqual(model.kind, 1111)
    XCTAssertEqual(model.threadTarget.commentProtocol, .nip22)

    let typedReference = NostrEventReference(id: comment.id, kind: 1111, publicKey: alice)
    let untypedReference = NostrEventReference(id: comment.id, publicKey: alice)
    let noteOnlyReference = NostrEventReference(id: comment.id, kind: 1, publicKey: alice)
    XCTAssertEqual(typedReference.lookupTextNoteKinds, [.custom(1111)])
    XCTAssertEqual(untypedReference.lookupTextNoteKinds, [.textNote, .custom(1111)])
    XCTAssertEqual(noteOnlyReference.lookupTextNoteKinds, [.textNote])

    NostrData.shared.rememberTextNote(lookedUp)
    if case .note(let cachedTyped)? = NostrData.shared.cachedQuote(for: typedReference) {
      XCTAssertEqual(cachedTyped.kind, 1111)
    } else {
      XCTFail("Expected kind 1111 reference to resolve from session cache")
    }
    if case .note(let cachedUntyped)? = NostrData.shared.cachedQuote(for: untypedReference) {
      XCTAssertEqual(cachedUntyped.kind, 1111)
    } else {
      XCTFail("Expected untyped reference to resolve remembered kind 1111 comment")
    }
    XCTAssertNil(NostrData.shared.cachedQuote(for: noteOnlyReference))
  }

  /// A comment without `K` used to be dropped after a relay returned it, so
  /// its quotes and both kinds of repost never loaded.
  @MainActor
  func testCommentWithoutRootKindResolvesAsAQuoteAndInReposts() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let comment = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .custom(1111), tags: [
        EventTag(id: "E", otherInformation: String(repeating: "7", count: 64), "wss://relay.example"),
        EventTag(id: "P", otherInformation: bob),
        EventTag(id: "e", otherInformation: String(repeating: "8", count: 64), "", alice),
        EventTag(id: "k", otherInformation: "1111"),
        EventTag(id: "p", otherInformation: alice),
      ], content: "A comment that names no root kind", createdAt: Timestamp(timestamp: 1_700_000_000)
    )
    try await store.insert([comment])

    func resolve(_ reference: NostrEventReference, repostedBy repostID: String? = nil) async -> FeedItem? {
      let result = await JobRunner().run(EventReferenceLookupJob(
        reference: reference, allowsExternalRelayReads: false, nostrData: .shared,
        repostEventID: repostID, store: store
      ))
      guard case .note(let item) = result else { return nil }
      return item
    }

    let quote = await resolve(NostrEventReference(id: comment.id, publicKey: comment.publicKey))
    XCTAssertEqual(quote?.content, comment.content)
    XCTAssertEqual(quote?.kind, 1111)

    for (kind, kindTags) in [(6, []), (16, [EventTag(id: "k", otherInformation: "1111")])] {
      let wrapper = try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: .custom(kind),
        tags: [
          EventTag(id: "e", otherInformation: comment.id, "wss://relay.example"),
          EventTag(id: "p", otherInformation: comment.publicKey),
        ] + kindTags,
        content: "", createdAt: Timestamp(timestamp: 1_700_000_001)
      )
      let row = try XCTUnwrap(FeedItem(networkEvent: wrapper, includeReplies: true))
      let reference = try XCTUnwrap(row.unresolvedRepostReference)
      let found = await resolve(reference, repostedBy: wrapper.id)
      let original = try XCTUnwrap(found, "kind \(kind)")
      let resolved = try XCTUnwrap(row.resolvingRepost(with: original), "kind \(kind)")
      XCTAssertEqual(resolved.content, comment.content)
      XCTAssertEqual(resolved.kind, 1111)
      XCTAssertEqual(resolved.repost?.eventId, wrapper.id)
    }
  }

  @MainActor
  func testPastedNEventAndNestedNIP22CommentDecodeForPublicCacheLookup() throws {
    let outerToken = "nevent1qqsps5497q4yy57cn9evlutwvjnjru4vtzvzp2u3dy2adv2r0fvn0zszyruct5cfr97gqhshr8rnrpd4wn7raeq86lqmv9taa6vudt8ztxdmkqcyqqqqqqg8re55y"
    guard case .event(let outer)? = NostrPastedIdentifier(outerToken) else {
      return XCTFail("Expected pasted nevent to parse")
    }
    XCTAssertEqual(outer.id, "1852a5f02a4253d89972cff16e64a721f2ac589820ab916915d6b1437a59378a")
    XCTAssertEqual(outer.publicKey, "f985d309197c805e1719c73185b574fc3ee407d7c1b6157dee99c6ace2599bbb")
    XCTAssertEqual(outer.kind, 1)
    XCTAssertTrue(EmbeddedEventLookup.canUsePublicCache(for: outer))

    let innerToken = "nevent1qqsdp23zmqfcfzs26q069gjsr5rlthk2pzlxa2vx9apwlntdvqejseszyrv3ry0rpcqygju59s8g9jk5wzej4ut3wexzyad7uz7ejdm7l4q82qcyqqqqg4c7hta6e"
    guard case .event(let inner)? = NostrPastedIdentifier(innerToken) else {
      return XCTFail("Expected nested kind 1111 nevent to parse")
    }
    XCTAssertEqual(inner.id, "d0aa22d813848a0ad01fa2a2501d07f5deca08be6ea9862f42efcd6d60332866")
    XCTAssertEqual(inner.publicKey, "d91191e30e00444b942c0e82cad470b32af171764c2275bee0bd99377efd4075")
    XCTAssertEqual(inner.kind, 1111)
    XCTAssertTrue(EmbeddedEventLookup.canUsePublicCache(for: inner))
  }

  @MainActor
  func testPastedRepostLooksUpItsOwnIDAndKeepsTheOriginalReference() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let original = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .textNote, tags: [],
      content: "A note that was reposted", createdAt: Timestamp(timestamp: 1_700_000_000)
    )
    let signedCopy = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)

    for content in ["", signedCopy] {
      let draft = NIP18.repost(
        eventID: original.id, publicKey: original.publicKey, eventKind: 1,
        relayHint: "wss://relay.example", originalEventJSON: content
      )
      let wrapper = try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: draft.kind, tags: draft.tags,
        content: draft.content, createdAt: Timestamp(timestamp: 1_700_000_001)
      )
      try await store.insert([wrapper])
      let typed = NostrEventReference(id: wrapper.id, kind: 6, publicKey: wrapper.publicKey)
      for link in [typed.canonicalLink, try XCTUnwrap(typed.noteIdentifier)] {
        guard case .event(let reference)? = NostrPastedIdentifier(link) else {
          return XCTFail("Expected a pasted event reference")
        }
        XCTAssertTrue(EmbeddedEventLookup.canUsePublicCache(for: reference))
        let result = await JobRunner().run(EventReferenceLookupJob(
          reference: reference, allowsExternalRelayReads: false, nostrData: .shared, store: store
        ))
        guard case .note(let item) = result else { return XCTFail("Expected the cached repost") }
        XCTAssertEqual(item.id, wrapper.id)
        XCTAssertEqual(item.repost?.reference.kind, 6)
        XCTAssertEqual(item.repost?.publicKey, wrapper.publicKey)
        XCTAssertEqual(item.repost?.originalReference?.id, original.id)
        XCTAssertEqual(item.unresolvedRepostReference != nil, content.isEmpty)
      }
    }
  }

  @MainActor
  func testPastedArticleRepostsResolveToArticlePreviewsAndKeepTheWrapperDestination() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let article = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .custom(30023), tags: [
        EventTag(id: "d", otherInformation: "search-article"),
        EventTag(id: "title", otherInformation: "Search article"),
        EventTag(id: "summary", otherInformation: "A preview with an excerpt"),
      ], content: "Full article", createdAt: Timestamp(timestamp: 1_700_000_000)
    )
    let coordinate = "30023:\(article.publicKey):search-article"
    let fixedTags = [EventTag(id: "e", otherInformation: article.id)]
    let addressTags = [EventTag(id: "a", otherInformation: coordinate)]
    let signedCopy = String(decoding: try JSONEncoder().encode(article), as: UTF8.self)

    for (tags, content) in [(fixedTags, signedCopy), (addressTags, "")] {
      let wrapper = try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: .custom(16), tags: tags,
        content: content, createdAt: Timestamp(timestamp: 1_700_000_001)
      )
      try await store.insert([wrapper])
      let wrapperReference = NostrEventReference(id: wrapper.id, kind: 16, publicKey: wrapper.publicKey)
      for link in [wrapperReference.canonicalLink, try XCTUnwrap(wrapperReference.noteIdentifier)] {
        guard case .event(let pasted)? = NostrPastedIdentifier(link) else {
          return XCTFail("Expected a pasted event reference")
        }
        let result = await JobRunner().run(EventReferenceLookupJob(
          reference: pasted, allowsExternalRelayReads: false, nostrData: .shared, store: store
        ))
        guard case .note(let item) = result else { return XCTFail("Expected the repost row") }
        XCTAssertEqual(item.repost?.reference, wrapperReference)
        XCTAssertNil(item.unresolvedRepostReference)
        switch item.repostedArticle {
        case .address(let address):
          XCTAssertEqual(address.coordinate, coordinate)
          XCTAssertTrue(content.isEmpty)
        case .version(let reference, let preview):
          XCTAssertEqual(reference.id, article.id)
          XCTAssertEqual(preview.title, "Search article")
          XCTAssertEqual(preview.summary, "A preview with an excerpt")
          XCTAssertFalse(content.isEmpty)
        case nil:
          XCTFail("Search needs a typed article preview")
        }
      }
    }
  }

  @MainActor
  func testBareRepostUsesItsHintAndPublicCacheOnlyAfterExternalApproval() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: NostrData.networkEnabledDefaultsKey)
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: RelayItem.self, RPublishedRelayObservation.self, configurations: config)
    let data = NostrData(modelContainer: container, defaults: defaults)
    let store = try NostrEventStore(writer: DatabaseQueue())
    let original = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .textNote, tags: [],
      content: "Found by ID", createdAt: Timestamp(timestamp: 1_700_000_000)
    )
    let hint = URL(string: "wss://original.example")!
    let source = URL(string: "wss://source.example")!
    let wrapper = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .custom(16), tags: [
        EventTag(id: "e", otherInformation: original.id, hint.absoluteString),
        EventTag(id: "p", otherInformation: original.publicKey),
        EventTag(id: "k", otherInformation: "20"),
      ], content: "", createdAt: Timestamp(timestamp: 1_700_000_001)
    )
    try await store.insertDeliveries([.init(event: wrapper, relayURL: source)])
    let row = try XCTUnwrap(FeedItem(networkEvent: wrapper))
    let reference = try XCTUnwrap(row.unresolvedRepostReference)
    let expectedRelays = Set([hint, source, EmbeddedEventLookup.publicCacheRelay])
    let blocked = await JobRunner().run(EventReferenceLookupJob(
      reference: reference, allowsExternalRelayReads: false, nostrData: data,
      repostEventID: wrapper.id, store: store, exactLookup: { _, _ in
        XCTFail("External relays require approval")
        return .couldNotLoad
      }
    ))
    guard case .needsExternalRelayApproval(let relays) = blocked else {
      return XCTFail("Expected external relay approval")
    }
    XCTAssertEqual(Set(relays), expectedRelays)
    let permitted = await JobRunner().run(EventReferenceLookupJob(
      reference: reference, allowsExternalRelayReads: true, nostrData: data,
      repostEventID: wrapper.id, store: store, exactLookup: { target, urls in
        XCTAssertNil(target.kind, "The wrapper's provisional kind cannot exclude its original")
        XCTAssertEqual(target.id, original.id)
        XCTAssertEqual(target.publicKey, original.publicKey)
        XCTAssertEqual(Set(urls), expectedRelays)
        return .found(original)
      }
    ))
    guard case .note(let note) = permitted else { return XCTFail("Expected the original") }
    XCTAssertEqual(row.resolvingRepost(with: note)?.repost?.originalReference?.kind, 1)
  }

  func testPendingRepostDoesNotCacheBlankContentForTheOriginal() throws {
    let originalID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + alice.prefix(32)
    let original = try XCTUnwrap(FeedItem(networkEvent: event(
      id: originalID, kind: 1, publicKey: alice, content: "The original has text."
    )))
    let wrapper = try event(id: bob, kind: 6, publicKey: bob, tags: [["e", originalID], ["p", alice]])
    let pending = try XCTUnwrap(FeedItem(networkEvent: wrapper))
    let resolved = try XCTUnwrap(pending.resolvingRepost(with: original))
    let pendingModel = EventViewModel(feedItem: pending)
    XCTAssertEqual(pendingModel.id, original.id)
    XCTAssertNil(EventRenderCache.shared.rendered(for: pendingModel).contentFormatted)
    for item in [resolved, original] {
      let presentation = EventRenderCache.shared.rendered(for: EventViewModel(feedItem: item))
      let text = try XCTUnwrap(presentation.contentWithoutImageLinks)
      XCTAssertEqual(String(text.characters), original.content)
    }
    XCTAssertNil(EventRenderCache.shared.rendered(for: pendingModel).contentFormatted)
  }

  @MainActor
  func testRepostSupplementsKeepBothProfilesAndFollowInPlaceResolution() async throws {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: RUserProfile.self, RZapReceipt.self, RelayItem.self, configurations: config)
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: NostrData.networkEnabledDefaultsKey)
    let data = NostrData(modelContainer: container, defaults: defaults)
    let context = ModelContext(container)
    context.insert(RUserProfile(publicKey: alice, name: "Original author", picture: "https://example.com/author.png"))
    context.insert(RUserProfile(publicKey: bob, name: "Reposter", picture: "https://example.com/reposter.png"))
    context.insert(RUserProfile(publicKey: carol, name: "Mentioned person"))
    try context.save()

    let mention = try XCTUnwrap(bech32_pubkey(carol))
    let original = try XCTUnwrap(FeedItem(networkEvent: event(
      kind: 1, publicKey: alice, content: "Hello nostr:\(mention)"
    )))
    let wrapper = try event(id: bob, kind: 6, publicKey: bob, tags: [["e", original.id], ["p", alice]])
    let pending = try XCTUnwrap(FeedItem(networkEvent: wrapper))
    let resolved = try XCTUnwrap(pending.resolvingRepost(with: original))
    let supplements = FeedEventSupplementStore(managesVisibleZapReceiptTargets: false)
    supplements.configure(modelContainer: container, nostrData: data)
    supplements.update(items: [pending], selectedPublicKeyHex: nil)
    let before = try XCTUnwrap(supplements.supplement(for: pending))
    XCTAssertEqual(before.authorProfile?.name, "Original author")
    XCTAssertEqual(before.authorProfile?.avatarURL?.absoluteString, "https://example.com/author.png")
    XCTAssertEqual(before.reposterProfile?.name, "Reposter")
    XCTAssertEqual(before.reposterProfile?.avatarURL?.absoluteString, "https://example.com/reposter.png")
    XCTAssertTrue(before.mentionProfileNames.isEmpty)

    supplements.update(items: [resolved], selectedPublicKeyHex: nil)
    XCTAssertEqual(supplements.supplement(for: resolved)?.mentionProfileNames[carol], "Mentioned person")

    // What is stored later is read in the background, and still arrives.
    for name in ["First name", "Last name"] {
      data.applyProfileMetadata([
        try event(
          id: String(repeating: name == "First name" ? "1" : "2", count: 64), kind: 0, publicKey: alice,
          createdAt: Int(Date().timeIntervalSince1970) + (name == "First name" ? 60 : 120),
          content: "{\"name\":\"\(name)\"}")
      ])
    }
    for _ in 0..<200 where supplements.supplement(for: resolved)?.authorProfile?.name != "Last name" {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(supplements.supplement(for: resolved)?.authorProfile?.name, "Last name")
    XCTAssertEqual(supplements.supplement(for: resolved)?.reposterProfile?.name, "Reposter")
  }

  @MainActor
  func testBioNamesThePeopleItMentionsAndKeepsItsLinks() throws {
    let first = try XCTUnwrap(bech32_pubkey(alice))
    let second = try XCTUnwrap(bech32_pubkey(bob))
    // The first reference has no space before it.
    let bio = ProfileBioText.formatted(
      "I made zaps\n\n💍nostr:\(first)\n\nOld key nostr:\(second) was burned. #bitcoin https://example.com/a")
    let shown = NostrInlineText.resolvingProfileMentions(in: bio, displayNamesByPublicKey: [alice: "Alice"])

    let text = String(shown.characters)
    XCTAssertTrue(text.hasPrefix("I made zaps\n\n💍@Alice\n\nOld key @npub1"), text)
    XCTAssertFalse(text.contains("nostr:"), text)
    XCTAssertFalse(text.contains(second), "Without a name the key is shortened")
    XCTAssertEqual(
      shown.runs.compactMap(\.link),
      [
        NostrInlineText.profileURL(for: alice), NostrInlineText.profileURL(for: bob),
        NostrInlineText.hashtagURL(for: "#bitcoin"), URL(string: "https://example.com/a"),
      ].compactMap { $0 })
  }

  @MainActor
  func testPublicCacheRequiresApprovalUnlessItsExactURLIsConfigured() async throws {
    let reference = NostrEventReference(id: pollID, kind: 1111)
    let cache = EmbeddedEventLookup.publicCacheRelay
    let sameHostDifferentPath = try XCTUnwrap(URL(string: "wss://cache2.primal.net/other"))
    XCTAssertEqual(EmbeddedEventLookup.externalCacheRelayURLs(for: reference, activeRelayURLs: []), [cache])
    XCTAssertEqual(EmbeddedEventLookup.externalCacheRelayURLs(for: reference, activeRelayURLs: [sameHostDifferentPath]), [cache])
    XCTAssertTrue(EmbeddedEventLookup.externalCacheRelayURLs(for: reference, activeRelayURLs: [cache]).isEmpty)

    let gated = await EmbeddedEventLookup.lookupOnPublicCache(
      reference, activeRelayURLs: [], allowsExternalRelayReads: false
    )
    XCTAssertNil(gated.value)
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

  func testChatSharedReferencesKeepFeedOrderAndTheMessageCaption() throws {
    let repost = NostrEventReference(id: pollID, kind: 16, publicKey: alice)
    let poll = NostrEventReference(id: bob, kind: 1068, publicKey: carol)
    let articleToken = try naddr(kind: 30023, publicKey: alice, identifier: "post")
    let otherToken = try naddr(kind: 30311, publicKey: bob, identifier: "stream")
    let article = try XCTUnwrap(NostrAddressReference(rawValue: articleToken))
    let other = try XCTUnwrap(NostrAddressReference(rawValue: otherToken))
    let body = "Take a look\n\(repost.canonicalLink)\nnostr:\(articleToken)\n\(poll.canonicalLink)\nnostr:\(otherToken)"
    let message = ChatMessage(id: UUID().uuidString, authorPublicKey: alice, content: body, createdAt: .now)
    let text = ChatMessageTextCache.shared.text(for: message, isFromCurrentUser: false)

    XCTAssertEqual(text.presentation.referenceEmbeds, [.event(repost), .event(poll), .article(article), .address(other)])
    XCTAssertEqual(String(text.attributedContent.characters), "Take a look")
    XCTAssertTrue(text.hasVisibleText)
    XCTAssertNil(text.presentation.linkPreview)

    let linkOnly = ChatMessage(
      id: UUID().uuidString, authorPublicKey: alice, content: "nostr:\(articleToken)", createdAt: .now
    )
    let articleOnly = ChatMessageTextCache.shared.text(for: linkOnly, isFromCurrentUser: false)
    XCTAssertEqual(articleOnly.presentation.referenceEmbeds, [.article(article)])
    XCTAssertFalse(articleOnly.hasVisibleText)
  }

  func testEventPublicationTimeShowsYearOnlyForPastYears() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    calendar.locale = Locale(identifier: "en_US_POSIX")

    let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12)))
    let recentSameYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 12, hour: 12)))
    let pastYear = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 9, day: 7, hour: 12)))
    let threeDaysAgo = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 12)))

    XCTAssertEqual(EventDateFormatting.publicationLabel(for: threeDaysAgo, now: now, calendar: calendar), "3d")

    let sameYearLabel = EventDateFormatting.publicationLabel(for: recentSameYear, now: now, calendar: calendar)
    XCTAssertFalse(sameYearLabel.contains("2026"), sameYearLabel)

    let pastYearLabel = EventDateFormatting.publicationLabel(for: pastYear, now: now, calendar: calendar)
    XCTAssertTrue(pastYearLabel.contains("2025"), pastYearLabel)

    let sameYearCalendar = EventDateFormatting.calendarDate(for: recentSameYear, relativeTo: now, calendar: calendar)
    XCTAssertEqual(sameYearCalendar, sameYearLabel)

    let pastYearCalendar = EventDateFormatting.calendarDate(for: pastYear, relativeTo: now, calendar: calendar)
    XCTAssertEqual(pastYearCalendar, pastYearLabel)

    let january = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 1)))
    let december = january.addingTimeInterval(-2 * 3_600)
    let newYearLabel = EventDateFormatting.publicationLabel(for: december, now: january, calendar: calendar)
    XCTAssertTrue(newYearLabel.contains("2025"), newYearLabel)
  }
}

/// The Search video grid: which notes are videos, how far a load reads, how
/// likes are counted and which sources exist. See
/// `docs/implementation-plans/search-video-grid.md`.
final class VideoFeedTests: XCTestCase {
  private let alice = String(repeating: "a1", count: 32)
  private let bob = String(repeating: "b2", count: 32)

  func testReelTailHandsOffToTheFirstNewVideoAndStaysOnEmptyResults() {
    let previous = ["first", "last"]
    XCTAssertEqual(VideoReelPage.tail.fillingTail(previousIDs: previous, updatedIDs: previous), .tail)
    XCTAssertEqual(VideoReelPage.tail.fillingTail(previousIDs: previous, updatedIDs: ["last"]), .tail)
    let updated = ["first", "last", "next", "later"]
    XCTAssertEqual(VideoReelPage.tail.fillingTail(previousIDs: previous, updatedIDs: updated), .video("next"))
    XCTAssertEqual(VideoReelPage.video("last").fillingTail(previousIDs: previous, updatedIDs: updated), .video("last"))
  }

  func testReelMediaFillsWidthAndCentersInTheFullViewport() {
    let viewport = CGSize(width: 400, height: 866)
    let landscape = VideoReelMediaLayout.frame(in: viewport, aspectRatio: 16.0 / 9.0)
    let tall = VideoReelMediaLayout.frame(in: viewport, aspectRatio: 1.0 / 3.0)
    let skeleton = VideoReelMediaLayout.frame(in: viewport, aspectRatio: VideoReelMediaLayout.fallbackAspectRatio)

    for frame in [landscape, tall, skeleton] {
      XCTAssertEqual(frame.minX, 0)
      XCTAssertEqual(frame.maxX, viewport.width)
      XCTAssertEqual(frame.midY, viewport.height / 2, accuracy: 0.01)
    }
    XCTAssertEqual(landscape.height, 225, accuracy: 0.01)
    XCTAssertEqual(-tall.minY, tall.maxY - viewport.height, accuracy: 0.01)
    XCTAssertGreaterThan(skeleton.minY, 0)
  }

  @MainActor
  func testReelFooterKeepsAvatarAnchorWithOrWithoutCaptionContent() {
    func footerHeight(caption: String, typeSize: DynamicTypeSize) -> CGFloat {
      let footer = VideoReelFooter(insets: EdgeInsets(top: 44, leading: 0, bottom: 34, trailing: 0)) {
        Circle().frame(width: VideoReelFooterMetrics.avatarSize, height: VideoReelFooterMetrics.avatarSize)
      } caption: {
        Text(caption).font(.subheadline).lineLimit(2)
      } actions: {
        Color.clear.frame(height: 0)
      }
      return UIHostingController(rootView: footer.dynamicTypeSize(typeSize))
        .sizeThatFits(in: CGSize(width: 320, height: 300)).height
    }

    for size in [DynamicTypeSize.large, .accessibility2] {
      let placeholder = footerHeight(caption: "", typeSize: size)
      XCTAssertGreaterThan(placeholder, VideoReelFooterMetrics.avatarSize + 46)
      XCTAssertEqual(footerHeight(caption: "One line", typeSize: size), placeholder, accuracy: 0.5)
      XCTAssertEqual(footerHeight(caption: "A caption\nwith a second line", typeSize: size), placeholder, accuracy: 0.5)
    }
  }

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
    budget.recordPage()
    budget.recordVideos(2)
    XCTAssertTrue(budget.shouldContinue(hasMoreHistory: true))
    XCTAssertFalse(budget.shouldContinue(hasMoreHistory: false))

    budget.recordVideos(3)
    XCTAssertFalse(budget.shouldContinue(hasMoreHistory: true), "target reached")

    var empty = VideoFeedLoadBudget(pagesPerLoad: 2, targetPerLoad: 5)
    empty.recordPage()
    XCTAssertTrue(empty.shouldContinue(hasMoreHistory: true))
    empty.recordPage()
    XCTAssertFalse(empty.shouldContinue(hasMoreHistory: true), "page budget")
    XCTAssertEqual(empty.videosAdded, 0)
  }

  func testGridKeepsUnconsumedVideosWhenABatchFills() {
    let videos = videoTiles("one", "two", "three", "four", "five")
    var backlog = VideoGridBacklog()
    backlog.enqueue(videos)
    let firstBatch = backlog.next(limit: 3)
    XCTAssertEqual(firstBatch.map(\.id), ["one", "two", "three"])

    // An interrupted check can peek again before committing the group.
    XCTAssertEqual(backlog.next(limit: 3), firstBatch)
    backlog.consume(firstBatch.count)
    backlog.enqueue([videos[3]])
    XCTAssertEqual(backlog.next(limit: 3).map(\.id), ["four", "five"])
  }

  @MainActor
  func testGridPlaceholdersCompletePartialRowsWhileLoading() {
    for count in [0, 2, 3, 14, 15] {
      let placeholders = VideoGridView.placeholderCount(after: count, target: 15)
      XCTAssertEqual(count + placeholders, 15)
    }
    // Twelve more videos after a sparse batch of fourteen means the loader
    // needs one extra slot to keep the last row whole until completion.
    XCTAssertEqual(VideoGridView.placeholderCount(after: 14, target: 26), 13)
  }

  func testReelWalksItsSnapshotAndOnlyExtendsPastTheOriginalGrid() {
    let grid = videoTiles("before", "tapped", "hidden", "next", "last")
    var queue = VideoReelSeedQueue(grid: grid, startingAt: 1)
    let eligible: (VideoFeedItem) -> Bool = { !["hidden", "already-played"].contains($0.id) }
    XCTAssertEqual(queue.popNext(where: eligible)?.id, "next")
    XCTAssertEqual(queue.popNext(where: eligible)?.id, "last")
    XCTAssertFalse(queue.hasNext(where: eligible))

    let updatedGrid = videoTiles("refreshed") + grid + videoTiles("already-played", "older")
    XCTAssertEqual(queue.additionalSeeds(in: updatedGrid).map(\.id), ["already-played", "older"])
    XCTAssertNil(queue.popNext(where: eligible))
    queue.extend(from: updatedGrid)
    XCTAssertEqual(queue.popNext(where: eligible)?.id, "older")
    XCTAssertTrue(queue.additionalSeeds(in: updatedGrid).isEmpty)
  }

  private func videoTiles(_ ids: String...) -> [VideoFeedItem] {
    VideoNoteDetection.videoItems(in: ids.enumerated().map { offset, id in
      note(id, at: Int64(ids.count - offset), content: "https://cdn.example.com/\(id).mp4")
    })
  }

  func testVideoHistorySearchesFartherOnHealthyRelaysAndRetriesAStallInPlace() {
    let now = FeedCursor(until: 1_000)
    let older = FeedCursor(until: 950)
    var history = VideoFeedHistory(through: now.date)
    let relays: Set<String> = ["busy", "quiet", "timed-out"]
    XCTAssertEqual(history.pending(relays), ["busy": now, "quiet": now, "timed-out": now])

    XCTAssertTrue(history.record(FeedPage(items: [], cursor: older, exhausted: false), from: "busy"))
    XCTAssertTrue(history.record(FeedPage(items: [], cursor: nil, exhausted: true), from: "quiet"))
    XCTAssertFalse(history.record(FeedPage(
      items: [], cursor: older, exhausted: false, hasUnansweredSources: true
    ), from: "timed-out"))
    XCTAssertEqual(history.pending(relays, excluding: ["timed-out"]), ["busy": older])
    XCTAssertEqual(history.pending(relays), ["busy": older, "timed-out": now])

    XCTAssertFalse(history.record(FeedPage(items: [], cursor: older, exhausted: false), from: "busy"))
    XCTAssertFalse(history.record(FeedPage(items: [], cursor: nil, exhausted: false), from: "busy"))
    XCTAssertEqual(history.pending(relays), ["busy": older, "timed-out": now])
  }

  func testVideoDiscoveryUsesTheResolvedCopyWhenItAlsoSeesAnEmptyRepost() {
    let video = note("video-with-imeta", at: 80, content: "https://cdn.example.com/video.mp4")
    let wrapper = FeedRepost(
      eventId: "wrapper", publicKey: bob, createdAt: Date(), createdAtTimestamp: 100
    )
    let empty = note("wrapper", eventId: video.id, at: 100, content: "", repost: wrapper)
    XCTAssertEqual(VideoNoteDetection.videoItems(in: [video, empty]).map(\.id), [video.id])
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

  @MainActor
  func testMixedVideoPostOnlyReplacesPermanentlyUnplayableFilePreview() throws {
    let url = try XCTUnwrap(URL(string: "https://media.example/video.mp4"))
    let presentation = EventRenderCache.shared.rendered(
      id: "youtube-with-video-file",
      content: "\(url.absoluteString)\n\nYT\nhttps://youtu.be/6Knw_GxXPHg"
    )
    XCTAssertEqual(presentation.videoUrl, url)
    XCTAssertEqual(presentation.youTube?.videoID, "6Knw_GxXPHg")

    let suite = "MixedVideoPost.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let playability = VideoPlayabilityStore(defaults: defaults)
    func previewHeight() -> CGFloat {
      let view = EventVideoWithYouTubeAlternative(url: url, playability: playability) {
        Color.clear.frame(height: 160)
      }
      return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 300, height: 300)).height
    }

    XCTAssertEqual(previewHeight(), 160)
    playability.recordFailure(URLError(.timedOut), for: url)
    XCTAssertEqual(previewHeight(), 160)
    playability.recordFailure(VideoPictureUnavailableError(), for: url)
    XCTAssertLessThan(previewHeight(), 60)
    playability.recordPlayable(url)
    XCTAssertEqual(previewHeight(), 160)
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

final class HighlightPassageTests: XCTestCase {
  func testFragmentIsSplitOutOfItsContext() {
    let passage = HighlightPassage(quote: "hard to fork", context: "Avoid what is hard\nto fork: domains.")
    XCTAssertEqual(passage.before, "Avoid what is ")
    XCTAssertEqual(passage.fragment, "hard\nto fork")
    XCTAssertEqual(passage.after, ": domains.")
  }

  func testMissingOrUnrelatedContextLeavesOnlyTheQuote() {
    for context in [nil, "Something else entirely."] {
      let passage = HighlightPassage(quote: "Avoid shared assets.", context: context)
      XCTAssertEqual(passage.before, "")
      XCTAssertEqual(passage.fragment, "Avoid shared assets.")
      XCTAssertEqual(passage.after, "")
    }
  }
}

final class QuoteExcerptTests: XCTestCase {
  @MainActor
  func testReadMoreProbeOnlyDetectsOverflowBeyondEightLines() {
    let proposal = CGSize(width: 320, height: 2000)
    func size(_ lineCount: Int) -> CGSize {
      let content = AttributedString(Array(repeating: "One line", count: lineCount).joined(separator: "\n"))
      return UIHostingController(
        rootView: EventTextOverflowProbe(content: content, collapsedLineLimit: 8)
      ).sizeThatFits(in: proposal)
    }

    let eightLines = size(8).height
    XCTAssertFalse(EventTextExpansionPolicy.isTruncated(fullHeight: size(7).height, collapsedHeight: eightLines))
    XCTAssertFalse(EventTextExpansionPolicy.isTruncated(fullHeight: eightLines, collapsedHeight: eightLines))
    XCTAssertTrue(EventTextExpansionPolicy.isTruncated(fullHeight: size(9).height, collapsedHeight: eightLines))
  }

  @MainActor
  func testReadMoreProbeHeightIsBoundedForVeryLongNotesAndDynamicType() {
    let nineLines = Array(repeating: "#NOTE https://example.com", count: 9).joined(separator: "\n")
    let longNote = Array(repeating: "#NOTE https://example.com", count: 5000).joined(separator: "\n")

    for width: CGFloat in [180, 340] {
      for typeSize in [DynamicTypeSize.large, .accessibility3] {
        func height(_ text: String) -> CGFloat {
          UIHostingController(rootView:
            EventTextOverflowProbe(content: AttributedString(text), collapsedLineLimit: 8)
              .dynamicTypeSize(typeSize)
          ).sizeThatFits(in: CGSize(width: width, height: 100_000)).height
        }

        XCTAssertEqual(height(nineLines), height(longNote), accuracy: 0.5)
      }
    }
  }

  @MainActor
  func testReadMoreProbeAlsoBoundsWrappedAttributedParagraphs() throws {
    func height(repetitions: Int) throws -> CGFloat {
      var content = AttributedString(String(repeating: "#NOTE 👩🏽‍💻 https://example.com/search ", count: repetitions))
      content.link = try XCTUnwrap(URL(string: "https://example.com/search"))
      return UIHostingController(rootView:
        EventTextOverflowProbe(content: content, collapsedLineLimit: 8)
      ).sizeThatFits(in: CGSize(width: 240, height: 100_000)).height
    }

    XCTAssertEqual(try height(repetitions: 40), try height(repetitions: 4000), accuracy: 0.5)
  }

  func testCollapsedBlankLineCheckIgnoresTheRestOfALongNote() {
    let excerpt = "One\nTwo\n\n"
    let longTail = String(repeating: "More content\n", count: 5000)
    let limit = EventTextExpansionPolicy.collapsedLineLimit(
      for: excerpt + longTail, width: 1000,
      font: .preferredFont(forTextStyle: .body), maximum: 3
    )

    XCTAssertEqual(limit, 2)
  }

  func testBlankLinesDoNotUseUpTheExcerpt() {
    let excerpt = EventReferenceExcerpt.collapsingBlankLines(AttributedString("One\n\n\nTwo\nThree"))
    XCTAssertEqual(String(excerpt.characters), "One\nTwo\nThree")
  }
  func testCollapsedPostDoesNotEndOnABlankLine() {
    let font = UIFont.preferredFont(forTextStyle: .body)
    func limit(_ text: String) -> Int {
      EventTextExpansionPolicy.collapsedLineLimit(for: text, width: 1000, font: font, maximum: 3)
    }
    XCTAssertEqual(limit("One\nTwo\n\nThree"), 2)
    XCTAssertEqual(limit("One\n\nTwo\nThree"), 3)
  }

  func testAddressableShortVideoKind34236ParsesAndPreservesEventKind() throws {
    let videoEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(34236),
      tags: [
        EventTag(id: "d", otherInformation: "short-1"),
        EventTag(id: "title", otherInformation: "Short clip"),
        EventTag(
          id: "imeta",
          otherInformation: "url https://cdn.example.com/clip.mp4",
          "m video/mp4"
        ),
      ],
      content: "Clip caption",
      createdAt: .init(timestamp: 1_735_000_000)
    )
    let parsed = try XCTUnwrap(LookupOnlyEvent.parseContent(videoEvent))
    XCTAssertEqual(parsed.eventKind, 34236)
    guard case .video(let video) = parsed else {
      return XCTFail("Expected .video content for kind 34236")
    }
    XCTAssertTrue(video.isShort)
    XCTAssertTrue(video.isAddressable)
    XCTAssertEqual(video.url.absoluteString, "https://cdn.example.com/clip.mp4")
  }
}
