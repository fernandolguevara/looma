import AVFoundation
import GRDB
import NostrKit
import SwiftData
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
  func testArticleRepostCardStartsAtTheFeedContentColumn() throws {
    let repost = try event(kind: 16, publicKey: alice, tags: [
      ["a", "30023:\(bob):article", "wss://source.example"], ["k", "30023"],
    ])
    let item = try XCTUnwrap(FeedItem(networkEvent: repost))
    XCTAssertNotNil(item.repostedArticle)
    let surface = EventCardSurface(
      event: EventViewModel(feedItem: item), layout: .standard,
      displayName: "Author", profileAvatarURL: nil, isAuthorNIP05Verified: false,
      reposterDisplayName: "Reposter", reposterAvatarURL: nil, isReposterNIP05Verified: false,
      updatesTimestampPeriodically: false, navigateToProfile: {}, navigateToReposterProfile: nil,
      headerAccessory: { EmptyView() }, actionsMenu: { EmptyView() },
      content: { Color(red: 1, green: 0, blue: 0).frame(height: 30) }
    )
    let renderer = ImageRenderer(content: surface.frame(width: 320).background(.white))
    renderer.scale = 1
    let image = try XCTUnwrap(renderer.uiImage?.cgImage)
    let inset = Int(EventCardLayoutMetrics.contentLeadingInset)
    let y = image.height - Int(EventCardLayoutMetrics.cardVerticalPadding) - 15

    func pixel(at x: Int) throws -> [UInt8] {
      let sample = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
      var rgba = [UInt8](repeating: 0, count: 4)
      try rgba.withUnsafeMutableBytes { bytes in
        let context = try XCTUnwrap(CGContext(
          data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      }
      return rgba
    }
    XCTAssertEqual(try pixel(at: inset - 1), [255, 255, 255, 255])
    XCTAssertEqual(try pixel(at: inset), [255, 0, 0, 255])
    XCTAssertEqual(try pixel(at: image.width - 1), [255, 0, 0, 255])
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

  func testTypedPostKindsSupportedByReferenceLookup() {
    XCTAssertEqual(LookupOnlyEventKind.all, [1068, 1222, 1244, 20, 9802])
    XCTAssertTrue(LookupOnlyEventKind.contains(1068))
    XCTAssertTrue(LookupOnlyEventKind.contains(20))
    XCTAssertTrue(LookupOnlyEventKind.contains(9802))
    XCTAssertFalse(LookupOnlyEventKind.contains(1))
    XCTAssertFalse(LookupOnlyEventKind.contains(1111))
  }

  func testLookupOnlyFilterSelectsOneIDOfTheseKinds() throws {
    let filter = try jsonObject(try XCTUnwrap(LookupOnlyEventKind.filterJSON(id: pollID)))
    XCTAssertEqual(filter["ids"] as? [String], [pollID])
    XCTAssertEqual(filter["kinds"] as? [Int], [1068, 1222, 1244, 20, 9802])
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

  @MainActor
  func testHighlightPreservesSourceAndIdentityThroughFeedRepostAndThread() async throws {
    let coordinate = "30023:\(alice):original-article"
    let articleID = String(repeating: "c", count: 64)
    let relay = "wss://articles.example"
    let text = "Independent relays make shared conversations possible."
    let tags = [
      EventTag(id: "a", otherInformation: coordinate, relay),
      EventTag(id: "e", otherInformation: articleID, relay),
      EventTag(id: "p", otherInformation: alice, relay, "author"),
      EventTag(id: "comment", otherInformation: "Worth reading."),
      EventTag(id: "context", otherInformation: "A longer paragraph. \(text)"),
      EventTag(id: "t", otherInformation: "nostr"),
    ]
    let highlight = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64),
      kind: .custom(9802), tags: tags, content: text,
      createdAt: Timestamp(date: Date())
    )
    let reference = NostrEventReference(id: highlight.id, kind: 9802, publicKey: highlight.publicKey)
    XCTAssertEqual(NostrEventReference(rawValue: reference.canonicalLink), reference)
    let lookup = try XCTUnwrap(LookupOnlyEvent(event: highlight))
    guard case .highlight(let parsed) = lookup.content else { return XCTFail("Expected highlight") }
    XCTAssertEqual(parsed.eventID, highlight.id)
    XCTAssertEqual(parsed.text, text)
    XCTAssertEqual(parsed.comment, "Worth reading.")
    XCTAssertEqual(parsed.context, "A longer paragraph. \(text)")
    guard case .address(let source) = parsed.source else { return XCTFail("Expected article source") }
    XCTAssertEqual(source.coordinate, coordinate)
    XCTAssertEqual(source.relayHints, [relay])
    XCTAssertEqual(source.publicKey, alice)
    XCTAssertTrue(source.isArticle)
    let item = try XCTUnwrap(lookup.post)
    XCTAssertEqual(item.kind, 9802)
    XCTAssertEqual(item.pubkey, highlight.publicKey)
    XCTAssertEqual(item.tags, tags.map(NostrTag.init(eventTag:)))
    XCTAssertNil(item.replyTo)
    let model = EventViewModel(feedItem: item)
    XCTAssertEqual(model.threadTarget.focused.eventID, highlight.id)
    XCTAssertEqual(model.threadTarget.focused.nostrKind, 9802)
    XCTAssertEqual(model.threadTarget.commentProtocol, .nip22)
    XCTAssertNil(EventRenderCache.shared.rendered(for: model).contentFormatted)

    let reply = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Thanks for sharing", target: model.threadTarget, parseProfileMentions: false
    )
    XCTAssertEqual(reply.kind.integerValue, 1111)
    XCTAssertTrue(reply.tags.contains { $0.id == "E" && $0.otherInformation.first == highlight.id })
    XCTAssertTrue(reply.tags.contains { $0.id == "e" && $0.otherInformation.first == highlight.id })
    XCTAssertTrue(reply.tags.contains { $0.id == "K" && $0.otherInformation.first == "9802" })
    XCTAssertTrue(reply.tags.contains { $0.id == "k" && $0.otherInformation.first == "9802" })

    let json = String(decoding: try JSONEncoder().encode(highlight), as: UTF8.self)
    let repost = NIP18.repost(eventID: highlight.id, publicKey: highlight.publicKey,
      eventKind: 9802, relayHint: relay, originalEventJSON: json)
    XCTAssertEqual(repost.kind.integerValue, 16)
    XCTAssertTrue(repost.tags.contains { $0.id == "k" && $0.otherInformation.first == "9802" })
    let wrapper = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: repost.kind,
      tags: repost.tags, content: repost.content, createdAt: Timestamp(date: Date())
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([highlight, wrapper])
    let cached = FeedStoreReader.items(ids: [highlight.id, wrapper.id], store: store)
    XCTAssertEqual(cached.count, 2)
    for row in cached {
      XCTAssertEqual(row.eventId, highlight.id)
      XCTAssertEqual(row.kind, 9802)
      XCTAssertEqual(row.typedContent, .highlight(parsed))
      XCTAssertEqual(row.tags, item.tags)
      XCTAssertNil(row.unresolvedRepostReference)
    }
    XCTAssertEqual(cached.first { $0.id == wrapper.id }?.repost?.publicKey, wrapper.publicKey)
    let stored = try await store.event(id: highlight.id)
    let focused = try XCTUnwrap(stored.flatMap { ThreadItem(event: $0) })
    XCTAssertEqual(focused.kind, 9802)
    XCTAssertEqual(focused.typedContent, .highlight(parsed))
    XCTAssertTrue(focused.isRoot)
    XCTAssertTrue(TextNoteFeedPolicy.homeRawEventKinds.contains(9802))
  }

  func testHighlightSupportsExternalAndEventSourcesIncludingEmptyMediaHighlights() throws {
    let media = try event(kind: 9802, publicKey: bob, tags: [
      ["r", "https://example.com/mention", "mention"],
      ["r", "https://example.com/podcast", "source"],
    ])
    let parsed = try XCTUnwrap(NostrHighlight(event: media))
    XCTAssertEqual(parsed.source, .web(URL(string: "https://example.com/podcast")!))
    XCTAssertEqual(parsed.text, "")
    XCTAssertNotNil(FeedItem(networkEvent: media))
    let eventID = String(repeating: "a", count: 64)
    let note = try event(kind: 9802, publicKey: bob, tags: [
      ["a", "broken"], ["e", eventID, "wss://source.example"],
      ["p", alice, "", "author"], ["p", carol, "", "mention"],
    ], content: "Excerpt")
    XCTAssertEqual(NostrHighlight(event: note)?.source, .event(NostrEventReference(
      id: eventID, relayHints: ["wss://source.example"], publicKey: alice
    )))
    let external = try event(kind: 9802, publicKey: bob, tags: [["i", "isbn:9781234567890"]], content: "Excerpt")
    XCTAssertEqual(NostrHighlight(event: external)?.source, .identifier("isbn:9781234567890"))
    let malformed = try event(kind: 9802, publicKey: bob, tags: [["e", "invalid"]])
    XCTAssertNil(FeedItem(networkEvent: malformed))
    XCTAssertNil(ThreadItem(event: malformed))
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
  func testRepostSupplementsKeepBothProfilesAndFollowInPlaceResolution() throws {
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
