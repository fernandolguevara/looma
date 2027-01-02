import XCTest
import NostrKit
import GRDB
import SwiftData
import SwiftUI
@testable import a

final class ThreadProtocolTests: XCTestCase {
  private let rootID = String(repeating: "a", count: 64)
  private let parentID = String(repeating: "b", count: 64)
  private let rootAuthor = String(repeating: "c", count: 64)
  private let parentAuthor = String(repeating: "d", count: 64)

  func testNIP10DirectReplyUsesOnlyRootMarker() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: ["wss://relay.example"]
    )
    let draft = try NIP10ThreadStrategy().makeReplyDraft(
      content: "Direct reply",
      target: ThreadTarget(focused: root),
      parseProfileMentions: false
    )

    XCTAssertEqual(draft.kind.integerValue, 1)
    XCTAssertEqual(eventTags(in: draft).count, 1)
    XCTAssertEqual(eventTags(in: draft).first?.otherInformation[safe: 2], "root")
    XCTAssertEqual(eventTags(in: draft).first?.otherInformation[safe: 3], rootAuthor)
  }

  func testReplyRelayResolverCombinesLocalRelaysAndTargetHintsWithoutDuplicates() {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: ["wss://relay.root.example/", "https://not-a-relay.example"]
    )
    let parent = ThreadReference.event(
      id: parentID,
      kind: 1,
      publicKey: parentAuthor,
      relayHints: ["wss://relay.parent.example", "wss://relay.local.example/"]
    )
    let target = ThreadTarget(focused: parent, root: root, commentProtocol: .nip10)

    let resolved = ThreadPublishRelayResolver.resolve(
      localRelayAddresses: ["wss://relay.local.example", "not a url"],
      target: target
    )

    XCTAssertEqual(
      resolved.map(\.absoluteString),
      [
        "wss://relay.local.example",
        "wss://relay.parent.example",
        "wss://relay.root.example",
      ]
    )
  }

  func testNIP10NestedReplyKeepsRootAndImmediateParent() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: []
    )
    let parent = ThreadReference.event(
      id: parentID,
      kind: 1,
      publicKey: parentAuthor,
      relayHints: []
    )
    let target = ThreadTarget(
      focused: parent,
      root: root,
      commentProtocol: .nip10,
      participantPublicKeys: [rootAuthor, parentAuthor]
    )
    let draft = try NIP10ThreadStrategy().makeReplyDraft(
      content: "Nested reply",
      target: target,
      parseProfileMentions: false
    )

    let references = eventTags(in: draft)
    XCTAssertEqual(references.count, 2)
    XCTAssertEqual(references[0].otherInformation[safe: 0], rootID)
    XCTAssertEqual(references[0].otherInformation[safe: 2], "root")
    XCTAssertEqual(references[1].otherInformation[safe: 0], parentID)
    XCTAssertEqual(references[1].otherInformation[safe: 2], "reply")
    XCTAssertEqual(Set(publicKeyTags(in: draft)), [rootAuthor, parentAuthor])
  }

  func testTextThreadReadsNIP22CommentsAndVoiceRepliesWithoutChangingPublicationKind() async throws {
    let relay = "wss://relay.example"
    let root = ThreadReference.event(id: rootID, kind: 1, publicKey: rootAuthor, relayHints: [relay])
    let target = ThreadTarget(focused: root)
    let strategy = NIP10ThreadStrategy()
    let query = try strategy.replyQuery(for: target, cursor: nil, limit: 40)
    XCTAssertEqual(query.eventKinds, [1, 1111, 1244])
    XCTAssertEqual(query.indexedTag, "e")
    XCTAssertEqual(query.indexedValue, rootID)
    let standardDraft = try strategy.makeReplyDraft(content: "NIP-10 reply", target: target, parseProfileMentions: false)
    XCTAssertEqual(standardDraft.kind.integerValue, 1)
    let standard = try signedEvent(from: standardDraft)
    let tags = [
      EventTag(id: "E", otherInformation: rootID, relay, rootAuthor),
      EventTag(id: "K", otherInformation: "1"),
      EventTag(id: "P", otherInformation: rootAuthor, relay),
      EventTag(id: "e", otherInformation: rootID, relay, rootAuthor),
      EventTag(id: "k", otherInformation: "1"),
      EventTag(id: "p", otherInformation: rootAuthor, relay),
    ]
    let comment = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .custom(1111),
      tags: tags, content: "Comment from another client", createdAt: Timestamp(timestamp: 100)
    )
    let voice = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: .custom(1244),
      tags: tags, content: "https://cdn.example.com/reply.ogg", createdAt: Timestamp(timestamp: 101)
    )
    let commentItem = try XCTUnwrap(ThreadItem(event: comment))
    XCTAssertEqual(commentItem.kind, 1111)
    XCTAssertEqual(commentItem.tags, tags.map(NostrTag.init(eventTag:)))
    XCTAssertEqual(commentItem.target.commentProtocol, .nip22)
    XCTAssertEqual(commentItem.parentTarget?.commentProtocol, .nip10)
    XCTAssertNil(FeedItem(networkEvent: comment))
    let reply = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Reply to the comment", target: commentItem.target, parseProfileMentions: false
    )
    XCTAssertEqual(reply.kind.integerValue, 1111)
    XCTAssertEqual(tagValue("E", in: reply), rootID)
    XCTAssertEqual(tagValue("K", in: reply), "1")
    XCTAssertEqual(tagValue("e", in: reply), comment.id)
    XCTAssertEqual(tagValue("k", in: reply), "1111")
    let nested = try signedEvent(from: reply)
    let nestedItem = try XCTUnwrap(ThreadItem(event: nested))
    XCTAssertEqual(nestedItem.parentTarget?.focused.eventID, comment.id)
    XCTAssertEqual(nestedItem.parentTarget?.commentProtocol, .nip22)
    XCTAssertTrue(NIP22ThreadStrategy().isDirectChild(nestedItem, of: commentItem.target))
    XCTAssertThrowsError(try NIP22.comment(content: "Direct", root: root, parent: root))

    let mention = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "4", count: 64), kind: .textNote,
      tags: [EventTag(id: "e", otherInformation: rootID, "", "mention")],
      content: "Mention", createdAt: Timestamp(timestamp: 102)
    )
    let unrelated = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "5", count: 64), kind: .custom(1111),
      tags: [EventTag(id: "E", otherInformation: parentID), EventTag(id: "K", otherInformation: "1")]
        + Array(tags.dropFirst(3)),
      content: "Different root scope", createdAt: Timestamp(timestamp: 103)
    )
    let events = [standard, comment, voice, nested, mention, unrelated]
    let directIDs = Set([standard.id, comment.id, voice.id])
    let processed = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: events, outcome: .answered),
                   ThreadRelayPage(events: [comment], outcome: .answered)],
      target: target, cursor: nil, limit: 10, rawPageSize: 40
    )
    XCTAssertEqual(Set(processed.directItems.map(\.id)), directIDs)
    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert(events)
    let cached = try await store.events(matching: StoreFilter(
      kinds: query.eventKinds, tags: [query.indexedTag: [query.indexedValue]], limit: query.limit
    ))
    let cachedChildren = cached.compactMap { ThreadItem(event: $0, context: target) }
      .filter { strategy.isDirectChild($0, of: target) }
    XCTAssertEqual(Set(cachedChildren.map(\.id)), directIDs)
  }

  func testNIP22CommentOnNestedTextNoteUsesFocusedParentProtocol() throws {
    let root = ThreadReference.event(id: rootID, kind: 1, publicKey: rootAuthor, relayHints: [])
    let parent = ThreadReference.event(id: parentID, kind: 1, publicKey: parentAuthor, relayHints: [])
    let target = ThreadTarget(focused: parent, root: root)
    for scope in [root, parent] {
      let event = try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: .custom(1111),
        tags: [
          EventTag(id: "E", otherInformation: scope.eventID!), EventTag(id: "K", otherInformation: "1"),
          EventTag(id: "e", otherInformation: parentID), EventTag(id: "k", otherInformation: "1"),
        ], content: "Comment on nested note", createdAt: Timestamp(timestamp: 100)
      )
      let item = try XCTUnwrap(ThreadItem(event: event))
      XCTAssertTrue(NIP10ThreadStrategy().isDirectChild(item, of: target))
      XCTAssertEqual(item.parentTarget?.focused.eventID, parentID)
      XCTAssertEqual(item.parentTarget?.commentProtocol, .nip10)
      XCTAssertEqual(ThreadTarget(focused: item.reference, root: item.root).commentProtocol, .nip22)
    }
  }

  func testNIP22DirectEventCommentUsesUppercaseRootAndLowercaseParent() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1063,
      publicKey: rootAuthor,
      relayHints: ["wss://relay.example"]
    )
    let draft = try NIP22ThreadStrategy().makeReplyDraft(
      content: "File comment",
      target: ThreadTarget(focused: root),
      parseProfileMentions: false
    )

    XCTAssertEqual(draft.kind.integerValue, 1111)
    XCTAssertEqual(tagValue("E", in: draft), rootID)
    XCTAssertEqual(tagValue("K", in: draft), "1063")
    XCTAssertEqual(tagValue("P", in: draft), rootAuthor)
    XCTAssertEqual(tagValue("e", in: draft), rootID)
    XCTAssertEqual(tagValue("k", in: draft), "1063")
    XCTAssertEqual(tagValue("p", in: draft), rootAuthor)
    XCTAssertTrue(draft.nips.contains(.nip22))
    XCTAssertFalse(draft.nips.contains(.nip10))
  }

  func testVoiceReplyKeepsItsNIP22TargetInTheThreadAndProfile() async throws {
    let root = ThreadReference.event(id: rootID, kind: 1222, publicKey: rootAuthor, relayHints: [])
    let target = ThreadTarget(focused: root)
    let strategy = NIP22ThreadStrategy()
    let draft = try strategy.makeReplyDraft(
      content: "https://cdn.example.com/reply.ogg", target: target, parseProfileMentions: false
    )
    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(1244), tags: draft.tags, content: draft.content,
      createdAt: Timestamp(timestamp: 100)
    )
    let query = try strategy.replyQuery(for: target, cursor: nil, limit: 10)
    XCTAssertEqual(query.eventKinds, [1111, 1244, 1])
    let item = try XCTUnwrap(ThreadItem(event: event))
    XCTAssertTrue(strategy.isDirectChild(item, of: target))
    XCTAssertEqual(item.kind, 1244)
    XCTAssertEqual(item.parent?.eventID, rootID)
    XCTAssertNil(FeedItem(networkEvent: event))
    let profilePost = try XCTUnwrap(FeedItem(networkEvent: event, includeReplies: true))
    XCTAssertEqual(profilePost.nativeThreadTarget, item.target)
    XCTAssertEqual(ThreadReplyContext(feedItem: profilePost)?.target.focused.eventID, rootID)
    XCTAssertEqual(LookupOnlyEvent(event: event)?.post, profilePost)

    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert([event])
    let cutoff = Date(timeIntervalSince1970: 1_000)
    XCTAssertTrue(FeedStoreReader.items(scope: .global, through: cutoff, limit: 10, store: store).isEmpty)
    XCTAssertEqual(
      FeedStoreReader.items(scope: .profile(pubkey: event.publicKey), through: cutoff, limit: 10, store: store),
      [profilePost]
    )
    let engagement = await EventEngagementReader.engagement(for: [rootID], store: store)
    XCTAssertEqual(engagement.replyIDs(to: rootID), [event.id])
  }

  func testNIP22NestedReplyPreservesRootAndTargetsCommentParent() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1063,
      publicKey: rootAuthor,
      relayHints: []
    )
    let parent = ThreadReference.event(
      id: parentID,
      kind: 1111,
      publicKey: parentAuthor,
      relayHints: []
    )
    let target = ThreadTarget(
      focused: parent,
      root: root,
      commentProtocol: .nip22,
      participantPublicKeys: [rootAuthor, parentAuthor]
    )
    let draft = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Nested comment",
      target: target,
      parseProfileMentions: false
    )

    XCTAssertEqual(draft.kind.integerValue, 1111)
    XCTAssertEqual(tagValue("E", in: draft), rootID)
    XCTAssertEqual(tagValue("K", in: draft), "1063")
    XCTAssertEqual(tagValue("e", in: draft), parentID)
    XCTAssertEqual(tagValue("k", in: draft), "1111")
    XCTAssertEqual(tagValue("p", in: draft), parentAuthor)
  }

  func testNIP22AddressAndExternalTargetsUseTheirNativeReferences() throws {
    let coordinate = "30023:\(rootAuthor):article"
    let address = ThreadReference.address(
      coordinate: coordinate,
      eventID: rootID,
      kind: 30023,
      publicKey: rootAuthor,
      relayHints: []
    )
    let addressDraft = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Article comment",
      target: ThreadTarget(focused: address),
      parseProfileMentions: false
    )

    XCTAssertEqual(tagValue("A", in: addressDraft), coordinate)
    XCTAssertEqual(tagValue("a", in: addressDraft), coordinate)
    XCTAssertEqual(tagValue("e", in: addressDraft), rootID)
    XCTAssertEqual(tagValue("K", in: addressDraft), "30023")

    let external = ThreadReference.external(
      identifier: "https://example.com/article",
      kind: "web",
      hints: []
    )
    let externalDraft = try NIP22ThreadStrategy().makeReplyDraft(
      content: "Web comment",
      target: ThreadTarget(focused: external),
      parseProfileMentions: false
    )

    XCTAssertEqual(tagValue("I", in: externalDraft), "https://example.com/article")
    XCTAssertEqual(tagValue("i", in: externalDraft), "https://example.com/article")
    XCTAssertEqual(tagValue("K", in: externalDraft), "web")
    XCTAssertEqual(tagValue("k", in: externalDraft), "web")
  }

  func testProtocolSelectionIsDeterministic() {
    let textNote = ThreadTarget(
      focused: .event(id: rootID, kind: 1, publicKey: nil, relayHints: [])
    )
    let file = ThreadTarget(
      focused: .event(id: rootID, kind: 1063, publicKey: nil, relayHints: [])
    )

    XCTAssertEqual(ThreadProtocolStrategies.strategy(for: textNote).protocolKind, .nip10)
    XCTAssertEqual(ThreadProtocolStrategies.strategy(for: file).protocolKind, .nip22)
  }

  func testActivityClassifiesNIP10DirectReply() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: []
    )
    let event = try signedEvent(
      from: NIP10ThreadStrategy().makeReplyDraft(
        content: "Direct reply",
        target: ThreadTarget(focused: root),
        parseProfileMentions: false
      )
    )
    let item = try XCTUnwrap(
      ActivityItem(event: event, targetPublicKey: rootAuthor)
    )

    XCTAssertEqual(item.kind, .reply)
    XCTAssertEqual(item.relatedEventID, event.id)
    guard case .event(let reference) = item.route else {
      return XCTFail("Reply activity should navigate to its event")
    }
    XCTAssertEqual(reference.id, event.id)
    XCTAssertEqual(reference.kind, 1)
  }

  func testExplicitMentionWinsOverReplyForNIP22Comment() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1063,
      publicKey: rootAuthor,
      relayHints: []
    )
    let mention = try XCTUnwrap(bech32_pubkey(rootAuthor))
    let event = try signedEvent(
      from: NIP22ThreadStrategy().makeReplyDraft(
        content: "Hey @\(mention)",
        target: ThreadTarget(focused: root),
        parseProfileMentions: true
      )
    )
    let item = try XCTUnwrap(
      ActivityItem(event: event, targetPublicKey: rootAuthor)
    )

    XCTAssertEqual(item.kind, .mention)
    XCTAssertEqual(item.relatedEventKind, 1111)
  }

  func testInheritedParticipantTagIsNotMisclassifiedAsMentionOrReply() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: []
    )
    let parent = ThreadReference.event(
      id: parentID,
      kind: 1,
      publicKey: parentAuthor,
      relayHints: []
    )
    let event = try signedEvent(
      from: NIP10ThreadStrategy().makeReplyDraft(
        content: "Replying only to the parent",
        target: ThreadTarget(
          focused: parent,
          root: root,
          commentProtocol: .nip10,
          participantPublicKeys: [rootAuthor, parentAuthor]
        ),
        parseProfileMentions: false
      )
    )

    XCTAssertNil(ActivityItem(event: event, targetPublicKey: rootAuthor))
    XCTAssertEqual(
      ActivityItem(event: event, targetPublicKey: parentAuthor)?.kind,
      .reply
    )
  }

  func testRepositoryPageDeduplicatesRelaysAndKeepsOnlyDirectChildren() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1,
      publicKey: rootAuthor,
      relayHints: []
    )
    let target = ThreadTarget(focused: root)
    let directEvent = try signedEvent(
      from: NIP10ThreadStrategy().makeReplyDraft(
        content: "Direct",
        target: target,
        parseProfileMentions: false
      )
    )
    let directItem = try XCTUnwrap(ThreadItem(event: directEvent))
    let nestedTarget = ThreadTarget(item: directItem)
    let nestedEvent = try signedEvent(
      from: NIP10ThreadStrategy().makeReplyDraft(
        content: "Nested",
        target: nestedTarget,
        parseProfileMentions: false
      )
    )

    let processed = NostrThreadRepository.processRelayPage(
      relayPages: [
        ThreadRelayPage(events: [directEvent, nestedEvent], outcome: .answered),
        ThreadRelayPage(events: [directEvent], outcome: .answered),
      ],
      target: target,
      cursor: nil,
      limit: 10,
      rawPageSize: 40
    )

    XCTAssertEqual(Set(processed.parsedItems.map(\.id)), [directEvent.id, nestedEvent.id])
    XCTAssertEqual(processed.directItems.map(\.id), [directEvent.id])
    XCTAssertTrue(processed.rawExhausted)
  }

  func testRepositoryDescendantOnlyPageAdvancesWithoutFalseExhaustion() throws {
    let root = ThreadReference.event(
      id: rootID,
      kind: 1063,
      publicKey: rootAuthor,
      relayHints: []
    )
    let directEvent = try signedEvent(
      from: NIP22ThreadStrategy().makeReplyDraft(
        content: "Direct",
        target: ThreadTarget(focused: root),
        parseProfileMentions: false
      )
    )
    let directItem = try XCTUnwrap(ThreadItem(event: directEvent))
    let nestedEvent = try signedEvent(
      from: NIP22ThreadStrategy().makeReplyDraft(
        content: "Nested",
        target: ThreadTarget(item: directItem),
        parseProfileMentions: false
      )
    )

    let processed = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: [nestedEvent], outcome: .answered)],
      target: ThreadTarget(focused: root),
      cursor: nil,
      limit: 10,
      rawPageSize: 1
    )

    XCTAssertTrue(processed.directItems.isEmpty)
    XCTAssertNotNil(processed.nextCursor)
    XCTAssertFalse(processed.rawExhausted)
  }

  func testPollThreadReadsLegacyTextRepliesAndKeepsTheirActualKindsAndContext() async throws {
    let root = ThreadReference.event(id: rootID, kind: 1068, publicKey: rootAuthor,
      relayHints: ["wss://poll.example"])
    let target = ThreadTarget(focused: root)
    let strategy = NIP22ThreadStrategy()
    let query = try strategy.replyQuery(for: target, cursor: nil, limit: 40)
    XCTAssertEqual(query.eventKinds, [1111, 1244, 1])
    XCTAssertEqual(query.indexedTag, "e")
    XCTAssertEqual(query.indexedValue, rootID)

    let legacy = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .textNote,
      tags: [EventTag(id: "e", otherInformation: rootID, "wss://reply.example", "root"),
        EventTag(id: "p", otherInformation: rootAuthor)],
      content: "Legacy poll reply", createdAt: Timestamp(timestamp: 100)
    )
    let standard = try signedEvent(from: strategy.makeReplyDraft(
      content: "Standard comment", target: target, parseProfileMentions: false))
    let legacyItem = try XCTUnwrap(ThreadItem(event: legacy, context: target))
    let nestedDraft = try NIP10ThreadStrategy().makeReplyDraft(
      content: "Reply to legacy note", target: legacyItem.target, parseProfileMentions: false)
    XCTAssertEqual(nestedDraft.kind.integerValue, 1)
    XCTAssertEqual(eventTags(in: nestedDraft).map { $0.otherInformation.first }, [rootID, legacy.id])
    let nested = try signedEvent(from: nestedDraft)
    let mention = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: .textNote,
      tags: [EventTag(id: "e", otherInformation: rootID, "", "mention")],
      content: "Only a reference", createdAt: Timestamp(timestamp: 110)
    )

    let events = [legacy, standard, legacy, nested, mention]
    let relayPages = [
      ThreadRelayPage(events: [legacy, standard, nested, mention], outcome: .answered),
      ThreadRelayPage(events: [legacy], outcome: .answered),
    ]
    let processed = NostrThreadRepository.processRelayPage(
      relayPages: relayPages, target: target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertEqual(Set(processed.directItems.map(\.id)), [legacy.id, standard.id])
    let store = try NostrEventStore(writer: DatabaseQueue())
    try await store.insert(events)
    let cached = try await store.events(matching: StoreFilter(
      kinds: query.eventKinds, tags: [query.indexedTag: [query.indexedValue]], limit: query.limit))
    let cachedChildren = cached.compactMap { ThreadItem(event: $0, context: target) }
      .filter { strategy.isDirectChild($0, of: target) }
    XCTAssertEqual(Set(cachedChildren.map(\.id)), [legacy.id, standard.id])
    let visibleLegacy = try XCTUnwrap(processed.directItems.first(where: { $0.id == legacy.id }))
    XCTAssertEqual(visibleLegacy.kind, 1)
    XCTAssertEqual(visibleLegacy.commentProtocol, .nip10)
    XCTAssertEqual(visibleLegacy.tags, legacy.tags.map(NostrTag.init(eventTag:)))
    XCTAssertEqual(visibleLegacy.root.nostrKind, 1068)
    XCTAssertEqual(visibleLegacy.parent?.nostrKind, 1068)
    XCTAssertEqual(visibleLegacy.parentTarget?.focused.eventID, rootID)
    XCTAssertEqual(visibleLegacy.parentTarget?.focused.nostrKind, 1068)
    XCTAssertEqual(visibleLegacy.root.relayHints, ["wss://reply.example", "wss://poll.example"])
    let reopened = try XCTUnwrap(ThreadItem(event: legacy, context: visibleLegacy.target))
    XCTAssertEqual(reopened.target, visibleLegacy.target)
    XCTAssertEqual(ThreadItem(event: standard)?.kind, 1111)
    XCTAssertEqual(strategy.publishedEventKind, 1111)

    let nestedPage = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: [nested], outcome: .answered)],
      target: visibleLegacy.target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertEqual(nestedPage.directItems.first?.root.nostrKind, 1068)
    XCTAssertEqual(nestedPage.directItems.first?.parent?.eventID, legacy.id)
    let firstPage = NostrThreadRepository.processRelayPage(
      relayPages: relayPages, target: target, cursor: nil, limit: 1, rawPageSize: 40)
    XCTAssertFalse(firstPage.rawExhausted)
  }

  func testArticleThreadReadsAndAnswersCommentsOfEveryKindWithTheirOwnKind() throws {
    let coordinate = "30023:\(rootAuthor):on-relays"
    let root = ThreadReference.address(
      coordinate: coordinate, eventID: nil, kind: 30023, publicKey: rootAuthor,
      relayHints: ["wss://article.example"])
    let target = ThreadTarget(focused: root)
    XCTAssertEqual(target.commentProtocol, .nip22)

    let strategy = NIP22ThreadStrategy()
    let query = try strategy.replyQuery(for: target, cursor: nil, limit: 40)
    XCTAssertEqual(query.eventKinds, [1111, 1244, 1])
    XCTAssertEqual(query.indexedTag, "a")
    XCTAssertEqual(query.indexedValue, coordinate)

    // A standard NIP-22 comment and a legacy kind 1 reply marked as the reply
    // of the article's address.
    let standard = try signedEvent(from: strategy.makeReplyDraft(
      content: "Standard", target: target, parseProfileMentions: false))
    let legacy = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .textNote,
      tags: [
        EventTag(id: "a", otherInformation: coordinate, "wss://legacy.example", "root"),
        EventTag(id: "p", otherInformation: rootAuthor),
      ], content: "Legacy article reply", createdAt: Timestamp(timestamp: 100))
    let mention = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: .textNote,
      tags: [EventTag(id: "a", otherInformation: coordinate, "wss://x.example", "mention")],
      content: "Only a reference", createdAt: Timestamp(timestamp: 110))
    let unmarked = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: .textNote,
      tags: [EventTag(id: "a", otherInformation: coordinate)],
      content: "Unmarked reference", createdAt: Timestamp(timestamp: 120))

    let processed = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: [standard, legacy, mention, unmarked], outcome: .answered)],
      target: target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertEqual(Set(processed.directItems.map(\.id)), [standard.id, legacy.id])

    let legacyItem = try XCTUnwrap(processed.directItems.first { $0.id == legacy.id })
    XCTAssertEqual(legacyItem.kind, 1)
    XCTAssertEqual(legacyItem.root.canonicalKey, root.canonicalKey)
    XCTAssertEqual(legacyItem.parentTarget?.focused.canonicalKey, root.canonicalKey)

    // Replying to a kind 1 comment publishes a kind 1 that keeps the article as root.
    let answerToLegacy = try NIP10ThreadStrategy().makeReplyDraft(
      content: "Answer", target: legacyItem.target, parseProfileMentions: false)
    XCTAssertEqual(answerToLegacy.kind.integerValue, 1)
    XCTAssertEqual(answerToLegacy.tags.first?.id, "a")
    XCTAssertEqual(answerToLegacy.tags.first?.otherInformation[safe: 0], coordinate)
    XCTAssertEqual(answerToLegacy.tags.first?.otherInformation[safe: 2], "root")
    XCTAssertEqual(eventTags(in: answerToLegacy).first?.otherInformation[safe: 0], legacy.id)
    let answerEvent = try signedEvent(from: answerToLegacy)
    let answerItem = try XCTUnwrap(ThreadItem(event: answerEvent, context: legacyItem.target))
    XCTAssertEqual(answerItem.root.canonicalKey, root.canonicalKey)
    XCTAssertEqual(answerItem.parent?.eventID, legacy.id)

    // The thread of a kind 1 comment under an article reads NIP-22 and kind 1 answers.
    let legacyQuery = try ThreadProtocolStrategies.strategy(for: legacyItem.target)
      .replyQuery(for: legacyItem.target, cursor: nil, limit: 40)
    XCTAssertEqual(legacyQuery.eventKinds, [1, 1111, 1244])
    XCTAssertEqual(legacyQuery.indexedTag, "e")
    XCTAssertEqual(legacyQuery.indexedValue, legacy.id)
    // Another client can send a NIP-22 reply to this legacy kind 1 note.
    // Construct the received event directly. Our composer uses NIP-10 here.
    let nip22AnswerToLegacy = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "3", count: 64), kind: .custom(1111),
      tags: [
        EventTag(id: "A", otherInformation: coordinate, "wss://article.example"),
        EventTag(id: "K", otherInformation: "30023"),
        EventTag(id: "P", otherInformation: rootAuthor),
        EventTag(id: "e", otherInformation: legacy.id, "", legacy.publicKey),
        EventTag(id: "k", otherInformation: "1"),
        EventTag(id: "p", otherInformation: legacy.publicKey),
      ], content: "NIP-22 answer", createdAt: Timestamp(timestamp: 125))
    let nestedPage = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: [answerEvent, nip22AnswerToLegacy], outcome: .answered)],
      target: legacyItem.target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertEqual(Set(nestedPage.directItems.map(\.id)), [answerEvent.id, nip22AnswerToLegacy.id])

    // Replying to a NIP-22 comment publishes a NIP-22 comment.
    let standardItem = try XCTUnwrap(ThreadItem(event: standard))
    let answerToStandard = try ThreadProtocolStrategies.strategy(for: standardItem.target)
      .makeReplyDraft(content: "Answer", target: standardItem.target, parseProfileMentions: false)
    XCTAssertEqual(answerToStandard.kind.integerValue, 1111)

    // A kind 1 reply to the NIP-22 comment is still a direct child of it.
    let legacyToStandard = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "4", count: 64), kind: .textNote,
      tags: [
        EventTag(id: "a", otherInformation: coordinate, "", "root"),
        EventTag(id: "e", otherInformation: standard.id, "", "reply"),
      ], content: "Kind 1 under a comment", createdAt: Timestamp(timestamp: 130))
    let page = NostrThreadRepository.processRelayPage(
      relayPages: [ThreadRelayPage(events: [legacyToStandard], outcome: .answered)],
      target: standardItem.target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertEqual(page.directItems.map(\.id), [legacyToStandard.id])
  }

  func testCommentWithoutRootKindIsReadAndRepliesOnlyOnceTheRootIsKnown() throws {
    func comment(_ tags: [EventTag]) throws -> Event {
      try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: .custom(1111), tags: tags,
        content: "No K tag", createdAt: Timestamp(timestamp: 100))
    }
    let parentID = String(repeating: "e", count: 64)
    let nested = try XCTUnwrap(ThreadItem(event: comment([
      EventTag(id: "E", otherInformation: rootID, "wss://root.example"),
      EventTag(id: "e", otherInformation: parentID),
      EventTag(id: "k", otherInformation: "1111"),
    ])))
    XCTAssertEqual(nested.root.eventID, rootID)
    XCTAssertNil(nested.root.nostrKind)
    XCTAssertEqual(nested.parent?.nostrKind, 1111)
    XCTAssertEqual(nested.target.commentProtocol, .nip22)

    let strategy = NIP22ThreadStrategy()
    XCTAssertThrowsError(
      try strategy.makeReplyDraft(content: "Reply", target: nested.target, parseProfileMentions: false)
    ) {
      guard case ThreadProtocolValidationError.missingRootKind = $0 else {
        return XCTFail("Unexpected error \($0)")
      }
    }

    let rootEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64), kind: .textNote, tags: [],
      content: "Root", createdAt: Timestamp(timestamp: 50))
    let target = nested.target.withRoot(try XCTUnwrap(ThreadItem(event: rootEvent)))
    let draft = try strategy.makeReplyDraft(content: "Reply", target: target, parseProfileMentions: false)
    XCTAssertEqual(tagValue("E", in: draft), rootID)
    XCTAssertEqual(tagValue("K", in: draft), "1")
    XCTAssertEqual(tagValue("P", in: draft), rootEvent.publicKey)
    XCTAssertEqual(tagValue("e", in: draft), nested.id)
    XCTAssertEqual(tagValue("k", in: draft), "1111")

    let direct = try XCTUnwrap(ThreadItem(event: comment([
      EventTag(id: "E", otherInformation: rootID), EventTag(id: "e", otherInformation: rootID),
      EventTag(id: "k", otherInformation: "1068"),
    ])))
    XCTAssertEqual(direct.root.nostrKind, 1068)

    let coordinate = "30023:\(rootAuthor):article"
    let onArticle = try XCTUnwrap(ThreadItem(event: comment([
      EventTag(id: "A", otherInformation: coordinate), EventTag(id: "e", otherInformation: parentID),
      EventTag(id: "k", otherInformation: "1111"),
    ])))
    XCTAssertEqual(onArticle.root.nostrKind, 30023)

    XCTAssertNil(ThreadItem(event: try comment([
      EventTag(id: "E", otherInformation: rootID), EventTag(id: "K", otherInformation: "note"),
      EventTag(id: "e", otherInformation: parentID), EventTag(id: "k", otherInformation: "1111"),
    ])))
    XCTAssertNil(ThreadItem(event: try comment([
      EventTag(id: "E", otherInformation: rootID), EventTag(id: "e", otherInformation: parentID),
    ])))
  }

  func testReopeningLegacyReplyPreservesItsTypedParentUnderAPoll() throws {
    let root = ThreadReference.event(id: rootID, kind: 1068, publicKey: rootAuthor, relayHints: [])
    let poll = ThreadTarget(focused: root)
    let standard = try signedEvent(from: NIP22ThreadStrategy().makeReplyDraft(
      content: "Standard comment", target: poll, parseProfileMentions: false))
    let parent = try XCTUnwrap(ThreadItem(event: standard))
    let legacy = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .textNote,
      tags: [
        EventTag(id: "e", otherInformation: rootID, "", "root"),
        EventTag(id: "e", otherInformation: standard.id, "wss://comment.example", "reply"),
      ], content: "Legacy reply to a comment", createdAt: Timestamp(timestamp: 100)
    )
    let child = try XCTUnwrap(ThreadItem(event: legacy, context: parent.target))
    let reopened = try XCTUnwrap(ThreadItem(event: legacy, context: child.target))
    XCTAssertEqual(reopened.kind, 1)
    XCTAssertEqual(reopened.root.nostrKind, 1068)
    XCTAssertEqual(reopened.parentTarget?.focused.eventID, standard.id)
    XCTAssertEqual(reopened.parentTarget?.focused.nostrKind, 1111)
    XCTAssertEqual(reopened.parentTarget?.focused.relayHints, ["wss://comment.example"])
    XCTAssertEqual(reopened.parentTarget?.commentProtocol, .nip22)
  }

  func testReplyPaginationPreservesTiesAndRetriesAnUnfinishedBoundary() throws {
    let target = ThreadTarget(focused: .event(id: rootID, kind: 1, publicKey: rootAuthor, relayHints: []))
    func reply(_ label: String, _ timestamp: Int) throws -> Event {
      try NostrEventFactory.signedEvent(
        privateKeyHex: String(repeating: "2", count: 64), kind: .textNote,
        tags: [EventTag(id: "e", otherInformation: rootID, "", "root")],
        content: label, createdAt: Timestamp(timestamp: timestamp)
      )
    }
    let newest = try reply("Newest", 200)
    let tied = try ["a", "b", "c"].map { try reply($0, 100) }
    let oldest = try reply("Oldest", 60)
    let first = NostrThreadRepository.processRelayPage(relayPages: [
      ThreadRelayPage(events: [newest, tied[0]], outcome: .answered),
      ThreadRelayPage(events: [tied[1], oldest], outcome: .answered),
    ], target: target, cursor: nil, limit: 1, rawPageSize: 2)
    XCTAssertEqual(first.directItems.map(\.id), [newest.id])
    XCTAssertEqual(first.nextCursor?.until, 100)

    let stillFull = NostrThreadRepository.processRelayPage(relayPages: [
      ThreadRelayPage(events: Array(tied.prefix(2)), outcome: .answered),
    ], target: target, cursor: first.nextCursor, limit: 1, rawPageSize: 2)
    XCTAssertTrue(stillFull.directItems.isEmpty)
    XCTAssertEqual(stillFull.nextCursor?.until, 100)
    XCTAssertEqual(stillFull.nextCursor?.relayLimit, 4)

    let recovered = NostrThreadRepository.processRelayPage(relayPages: [
      ThreadRelayPage(events: tied + [oldest], outcome: .answered),
    ], target: target, cursor: stillFull.nextCursor, limit: 1, rawPageSize: 4)
    XCTAssertEqual(recovered.directItems.map(\.id), tied.map(\.id).sorted())
    XCTAssertEqual(recovered.nextCursor?.until, 60)
    XCTAssertFalse(recovered.rawExhausted)

    let partial = NostrThreadRepository.processRelayPage(relayPages: [
      ThreadRelayPage(events: tied, outcome: .answered),
      ThreadRelayPage(events: [], outcome: .timedOut),
    ], target: target, cursor: stillFull.nextCursor, limit: 1, rawPageSize: 4)
    XCTAssertEqual(partial.directItems.map(\.id), tied.map(\.id).sorted())
    XCTAssertEqual(partial.nextCursor, stillFull.nextCursor)
    XCTAssertTrue(partial.isIncomplete)
    XCTAssertFalse(partial.rawExhausted)
  }

  func testProcessRelayPageAllowsExplicitRefusalWhenOtherRelaysAnswered() throws {
    let target = ThreadTarget(focused: .event(id: rootID, kind: 1, publicKey: rootAuthor, relayHints: []))
    let reply = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "2", count: 64), kind: .textNote,
      tags: [EventTag(id: "e", otherInformation: rootID, "", "root")],
      content: "Healthy relay reply", createdAt: Timestamp(timestamp: 200)
    )

    let withReply = NostrThreadRepository.processRelayPage(
      relayPages: [
        ThreadRelayPage(events: [reply], outcome: .answered),
        ThreadRelayPage(events: [], outcome: .refused),
      ],
      target: target,
      cursor: nil,
      limit: 10,
      rawPageSize: 40
    )
    XCTAssertEqual(withReply.directItems.map(\.id), [reply.id])
    XCTAssertFalse(withReply.isIncomplete)
    XCTAssertTrue(withReply.rawExhausted)

    let allRefused = NostrThreadRepository.processRelayPage(
      relayPages: [
        ThreadRelayPage(events: [], outcome: .refused),
        ThreadRelayPage(events: [], outcome: .refused),
      ],
      target: target,
      cursor: nil,
      limit: 10,
      rawPageSize: 40
    )
    XCTAssertTrue(allRefused.isIncomplete)
    XCTAssertFalse(allRefused.rawExhausted)

    let noRelays = NostrThreadRepository.processRelayPage(
      relayPages: [],
      target: target,
      cursor: nil,
      limit: 10,
      rawPageSize: 40
    )
    XCTAssertTrue(noRelays.isIncomplete)
    XCTAssertFalse(noRelays.rawExhausted)
  }

  @MainActor
  func testParticipatingRelaysPreferConnectedReadRelaysOverConnectingAndWriteOnlyRelays() throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])

    let admission = HomeLiveEventAdmission()

    func makeRelay(_ url: String, connected: Bool, connecting: Bool) -> NostrRelay {
      let relay = NostrRelay(
        urlString: url,
        modelContainer: container,
        persistenceActor: RelayPersistenceActor(modelContainer: container),
        zapReceiptValidator: ZapReceiptValidator(modelContainer: container),
        homeLiveAdmission: { eventID, createdAt, item in
          admission.admit(eventID: eventID, createdAt: createdAt, item: item)
        }
      )
      relay.connected = connected
      relay.isConnecting = connecting
      return relay
    }

    let connectedRead = makeRelay("wss://read.example.com", connected: true, connecting: false)
    let connectingRead = makeRelay("wss://retrying.example.com", connected: false, connecting: true)
    let connectedWriteOnly = makeRelay("wss://writeonly.example.com", connected: true, connecting: false)
    let relays = [connectedRead, connectingRead, connectedWriteOnly]

    XCTAssertEqual(
      NostrThreadRepository.participatingRelays(
        from: relays,
        readRelayAddresses: ["wss://read.example.com", "wss://retrying.example.com"]
      ).map(\.urlString),
      ["wss://read.example.com"]
    )

    connectedRead.connected = false
    connectedRead.isConnecting = false
    XCTAssertEqual(
      NostrThreadRepository.participatingRelays(
        from: relays,
        readRelayAddresses: ["wss://read.example.com", "wss://retrying.example.com"]
      ).map(\.urlString),
      ["wss://retrying.example.com"]
    )
  }

  /// A `note` link carries no kind and an `nevent` link may not either, so the
  /// kind of its target is a guess that must not reject the real event.
  func testLinkWithoutKindOpensAShortVideo() throws {
    let video = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(22),
      tags: [
        EventTag(id: "title", otherInformation: "Short clip"),
        EventTag(
          id: "imeta", otherInformation: "url https://cdn.example.com/clip.mp4", "m video/mp4"),
      ],
      content: "Vertical demo",
      createdAt: Timestamp(timestamp: 1_700_000_010)
    )
    let target = NostrEventReference(id: video.id).threadTarget
    let item = try XCTUnwrap(NostrThreadRepository.focusedItem(from: video, for: target))
    XCTAssertEqual(item.kind, 22)
    XCTAssertEqual(item.commentProtocol, .nip22)
    XCTAssertNotNil(item.typedContent)

    let reaction = try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .custom(7),
      tags: [],
      content: "+",
      createdAt: Timestamp(timestamp: 1_700_000_011)
    )
    XCTAssertNil(
      NostrThreadRepository.focusedItem(
        from: reaction, for: NostrEventReference(id: reaction.id).threadTarget))
  }

  private func eventTags(in draft: NostrWriteEventDraft) -> [EventTag] {
    draft.tags.filter { $0.id == "e" }
  }

  private func publicKeyTags(in draft: NostrWriteEventDraft) -> [String] {
    draft.tags
      .filter { $0.id == "p" }
      .compactMap { $0.otherInformation.first }
  }

  private func tagValue(_ id: String, in draft: NostrWriteEventDraft) -> String? {
    draft.tags.first { $0.id == id }?.otherInformation.first
  }

  private func signedEvent(from draft: NostrWriteEventDraft) throws -> Event {
    let privateKeyHex = String(repeating: "1", count: 64)
    return try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event
  }
}

@MainActor
final class ThreadControllerTests: XCTestCase {
  func testCompletedEmptyReplyReadDoesNotShowAnErrorWhenAnotherRelayTimesOut() async {
    let target = ThreadTarget(focused: .event(id: "post", kind: 1, publicKey: "author", relayHints: []))
    let processed = NostrThreadRepository.processRelayPage(relayPages: [
      ThreadRelayPage(events: [], outcome: .answered),
      ThreadRelayPage(events: [], outcome: .timedOut)
    ], target: target, cursor: nil, limit: 10, rawPageSize: 40)
    XCTAssertTrue(processed.hasCompletedEmptyRead)
    XCTAssertTrue(processed.isIncomplete)
    XCTAssertNil(processed.nextCursor)

    let repository = ThreadRepositorySpy()
    let controller = ThreadController(target: target)
    controller.start(repository: repository)
    repository.completeReplies(with: ThreadPage(items: processed.directItems, cursor: processed.nextCursor,
      exhausted: processed.rawExhausted, isIncomplete: processed.isIncomplete,
      hasCompletedEmptyRead: processed.hasCompletedEmptyRead))
    await settle()
    XCTAssertTrue(controller.directReplies.isEmpty)
    XCTAssertNil(controller.errorMessage)
    XCTAssertTrue(controller.canLoadOlderReplies)
  }

  func testInitialRelayPageMergesNewRepliesWithCachedReplies() async {
    let target = ThreadTarget(focused: .event(id: "poll", kind: 1068, publicKey: "author", relayHints: []))
    let repository = ThreadRepositorySpy()
    let cached = makeItem(id: "cached", createdAt: 20, target: target)
    repository.cachedReplyItems = [cached]
    let controller = ThreadController(target: target)
    controller.start(repository: repository)
    XCTAssertEqual(controller.directReplies.map(\.id), ["cached"])

    repository.completeReplies(with: ThreadPage(
      items: [makeItem(id: "newer", createdAt: 30, target: target), cached,
        makeItem(id: "older", createdAt: 10, target: target)],
      cursor: ThreadCursor(until: 9), exhausted: true))
    await settle()
    XCTAssertEqual(controller.directReplies.map(\.id), ["newer", "cached", "older"])
    XCTAssertTrue(controller.hasReachedReplyEnd)
  }

  func testRetryMergesSameSecondRepliesAroundCachedRows() async {
    let target = ThreadTarget(focused: .event(id: "poll", kind: 1068, publicKey: "author", relayHints: []))
    let repository = ThreadRepositorySpy()
    let cached = makeItem(id: "b", createdAt: 20, target: target)
    repository.cachedReplyItems = [cached]
    let controller = ThreadController(target: target)
    controller.start(repository: repository)

    repository.completeReplies(with: ThreadPage(items: [cached], cursor: nil, exhausted: false, isIncomplete: true))
    await settle()
    XCTAssertNotNil(controller.errorMessage)
    XCTAssertFalse(controller.hasReachedReplyEnd)

    controller.retry()
    repository.completeReplies(with: ThreadPage(items: [
      makeItem(id: "a", createdAt: 20, target: target), cached,
      makeItem(id: "c", createdAt: 20, target: target),
    ], cursor: nil, exhausted: true))
    await settle()
    XCTAssertEqual(controller.directReplies.map(\.id), ["a", "b", "c"])
    XCTAssertNil(controller.errorMessage)
    XCTAssertTrue(controller.hasReachedReplyEnd)
  }

  func testControllerDeduplicatesPagesAndGuardsConcurrentLoads() async {
    let target = ThreadTarget(
      focused: .event(
        id: String(repeating: "a", count: 64),
        kind: 1,
        publicKey: String(repeating: "b", count: 64),
        relayHints: []
      )
    )
    let repository = ThreadRepositorySpy()
    let controller = ThreadController(target: target)

    controller.start(repository: repository)
    XCTAssertEqual(repository.replyFetchCount, 1)

    controller.loadOlderReplies()
    XCTAssertEqual(repository.replyFetchCount, 1)

    repository.completeReplies(
      with: ThreadPage(
        items: [makeItem(id: "first", createdAt: 30, target: target)],
        cursor: ThreadCursor(until: 29),
        exhausted: false
      )
    )
    await Task.yield()
    controller.loadOlderReplies()
    controller.loadOlderReplies()
    XCTAssertEqual(repository.replyFetchCount, 2)

    repository.completeReplies(
      with: ThreadPage(
        items: [
          makeItem(id: "first", createdAt: 30, target: target),
          makeItem(id: "second", createdAt: 20, target: target),
        ],
        cursor: ThreadCursor(until: 19),
        exhausted: true
      )
    )
    await Task.yield()

    XCTAssertEqual(controller.directReplies.map(\.id), ["first", "second"])
    XCTAssertTrue(controller.hasReachedReplyEnd)
  }

  func testControllerPresentsBufferedOlderRepliesOnePagePerDemandWithoutReorderingVisibleReplies() async {
    let target = ThreadTarget(
      focused: .event(id: "root", kind: 1, publicKey: "author", relayHints: [])
    )
    let repository = ThreadRepositorySpy()
    let controller = ThreadController(target: target)

    controller.start(repository: repository)
    repository.completeReplies(
      with: ThreadPage(
        items: [makeItem(id: "newest", createdAt: 100, target: target)],
        cursor: ThreadCursor(until: 99),
        exhausted: false
      )
    )
    await Task.yield()

    controller.loadOlderReplies()
    XCTAssertEqual(repository.replyFetchCount, 2)
    let olderIDs = (0..<(controller.pageSize + 2)).map { "older-\($0)" }
    repository.completeReplies(
      with: ThreadPage(
        items: olderIDs.enumerated().reversed().map { index, id in
          makeItem(id: id, createdAt: TimeInterval(90 - index), target: target)
        },
        cursor: ThreadCursor(until: 9),
        exhausted: true
      )
    )
    await Task.yield()

    XCTAssertEqual(
      controller.directReplies.map(\.id),
      ["newest"] + olderIDs.prefix(controller.pageSize)
    )
    XCTAssertFalse(controller.hasReachedReplyEnd)

    controller.loadOlderReplies()

    XCTAssertEqual(repository.replyFetchCount, 2)
    XCTAssertEqual(controller.directReplies.map(\.id), ["newest"] + olderIDs)
    XCTAssertTrue(controller.hasReachedReplyEnd)
  }

  func testControllerDoesNotAutoLoopOlderRepliesWhileErrorMessageIsShown() async {
    let target = ThreadTarget(
      focused: .event(id: "root", kind: 1, publicKey: "author", relayHints: [])
    )
    let repository = ThreadRepositorySpy()
    let controller = ThreadController(target: target)

    controller.start(repository: repository)
    XCTAssertEqual(repository.replyFetchCount, 1)

    repository.completeReplies(
      with: ThreadPage(
        items: [makeItem(id: "first", createdAt: 30, target: target)],
        cursor: ThreadCursor(until: 29),
        exhausted: false,
        isIncomplete: true
      )
    )
    await Task.yield()

    XCTAssertEqual(controller.errorMessage, "Couldn’t finish loading replies.")
    XCTAssertFalse(controller.isLoadingOlderReplies)

    // Near-end automatic scroll triggers must not wipe the error or start an auto-retry loop.
    controller.loadOlderReplies()
    XCTAssertEqual(repository.replyFetchCount, 1)
    XCTAssertEqual(controller.errorMessage, "Couldn’t finish loading replies.")
    XCTAssertFalse(controller.isLoadingOlderReplies)

    // Explicit user retry clears the error and fetches the next page.
    controller.retry()
    XCTAssertNil(controller.errorMessage)
    XCTAssertEqual(repository.replyFetchCount, 2)
  }

  func testControllerCancelsOutstandingRepositoryRequests() {
    let target = ThreadTarget(
      focused: .event(id: "root", kind: 1, publicKey: nil, relayHints: [])
    )
    let repository = ThreadRepositorySpy()
    let controller = ThreadController(target: target)

    controller.start(repository: repository)
    controller.cancel()

    XCTAssertEqual(repository.cancelCount, 2)
  }

  @MainActor
  func testConversationConnectorFollowsContentHeight() {
    let proposal = CGSize(width: 340, height: 1_000)

    func ancestorHeight(contentHeight: CGFloat) -> CGFloat {
      let row = ThreadConversationRow {
        Circle().frame(width: 44, height: 44)
      } content: {
        Color.clear.frame(height: contentHeight)
      }
      return UIHostingController(rootView: row).sizeThatFits(in: proposal).height
    }

    XCTAssertEqual(ancestorHeight(contentHeight: 36), 68, accuracy: 1)
    XCTAssertEqual(ancestorHeight(contentHeight: 84), 104, accuracy: 1)

    let earlier = ThreadConversationRow(avatarHeight: 0, bottomPadding: 0) {
      EmptyView()
    } content: {
      Text("Show Earlier Notes").frame(minHeight: 44)
    }
    let height = UIHostingController(rootView: earlier).sizeThatFits(in: proposal).height
    XCTAssertEqual(height, 44, accuracy: 1)
  }

  func testReplySummaryConnectorStaysInAvatarGutterInBothLayoutDirections() {
    let row = CGRect(x: 0, y: 0, width: 320, height: 240)
    let leftAvatars = CGRect(x: 50, y: 206, width: 38, height: 22)
    let rightAvatars = CGRect(x: row.maxX - leftAvatars.maxX, y: 206, width: 38, height: 22)

    let left = ThreadReplySummaryConnector(avatarStack: leftAvatars, layoutDirection: .leftToRight)
      .path(in: row)
    let right = ThreadReplySummaryConnector(avatarStack: rightAvatars, layoutDirection: .rightToLeft)
      .path(in: row)

    let avatar = EventCardLayoutMetrics.avatarMetrics(for: .threadReply)
    let gap = ReplyThreadMetrics.avatarGap
    let startX = avatar.columnWidth / 2
    let avatarCenterY = EventCardLayoutMetrics.cardVerticalPadding + avatar.frameHeight / 2
    let startY = avatarCenterY + avatar.size / 2 + gap
    let endX = leftAvatars.minX - gap
    let endY = leftAvatars.midY

    XCTAssertEqual(left.boundingRect, CGRect(x: startX, y: startY, width: endX - startX, height: endY - startY))
    XCTAssertEqual(
      right.boundingRect,
      CGRect(x: row.maxX - endX, y: startY, width: endX - startX, height: endY - startY)
    )
    XCTAssertEqual(left.currentPoint, CGPoint(x: endX, y: endY))
    XCTAssertEqual(right.currentPoint, CGPoint(x: rightAvatars.maxX + gap, y: rightAvatars.midY))
  }

  func testControllerResolvesCachedAncestorsOldestFirstWithoutAskingRelays() {
    let chain = makeThreadChain(["root", "a", "b", "focused"])
    let repository = ThreadRepositorySpy()
    chain.forEach { repository.cachedItems[$0.id] = $0 }
    let controller = ThreadController(target: chain[3].target)

    controller.start(repository: repository)

    XCTAssertEqual(controller.ancestors.map(\.id), ["root", "a", "b"])
    XCTAssertNil(controller.earlierTarget)
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertTrue(repository.focusedFetchTargets.isEmpty)
  }

  func testControllerShowsOnlyTheNearestAncestorsAndLeadsToTheNoteAboveThem() {
    let chain = makeThreadChain(["root", "a", "b", "c", "d", "focused"])
    let repository = ThreadRepositorySpy()
    chain.forEach { repository.cachedItems[$0.id] = $0 }
    let controller = ThreadController(target: chain[5].target)

    controller.start(repository: repository)

    XCTAssertEqual(controller.ancestors.map(\.id), ["b", "c", "d"])
    XCTAssertEqual(controller.earlierTarget?.focused.eventID, "a")
    XCTAssertEqual(controller.earlierTarget?.root.eventID, "root")
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertTrue(repository.focusedFetchTargets.isEmpty)
  }

  func testControllerAsksRelaysOnlyForTheParentTheCacheLacksAndKeepsWalkingUp() async {
    let chain = makeThreadChain(["root", "a", "focused"])
    let repository = ThreadRepositorySpy()
    repository.cachedItems["root"] = chain[0]
    repository.cachedItems["focused"] = chain[2]
    let controller = ThreadController(target: chain[2].target)

    controller.start(repository: repository)

    XCTAssertTrue(controller.isLoadingAncestors)
    XCTAssertTrue(controller.ancestors.isEmpty)
    XCTAssertEqual(repository.focusedFetchTargets.map { $0.focused.eventID }, ["a"])

    repository.completeFocused(with: chain[1])
    await settle()

    XCTAssertEqual(controller.ancestors.map(\.id), ["root", "a"])
    XCTAssertNil(controller.earlierTarget)
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertEqual(repository.focusedFetchTargets.count, 1)
  }

  func testControllerLeadsToTheUnresolvedParentWhenRelaysDoNotReturnIt() async {
    let chain = makeThreadChain(["root", "a", "focused"])
    let repository = ThreadRepositorySpy()
    repository.cachedItems["focused"] = chain[2]
    let controller = ThreadController(target: chain[2].target)

    controller.start(repository: repository)
    repository.completeFocused(with: nil)
    await settle()

    XCTAssertTrue(controller.ancestors.isEmpty)
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertEqual(controller.earlierTarget?.focused.eventID, "a")
  }

  func testControllerDoesNotLoopOnAParentThatPointsBackAtTheFocusedNote() async {
    let reference = ThreadReference.event(id: "loop", kind: 1, publicKey: "author", relayHints: [])
    let looping = ThreadItem(
      id: "loop",
      reference: reference,
      root: ThreadReference.event(id: "root", kind: 1, publicKey: "author", relayHints: []),
      parent: reference,
      commentProtocol: .nip10,
      publicKey: "author",
      kind: 1,
      createdAt: Date(timeIntervalSince1970: 1),
      content: "loop",
      tags: [],
      participantPublicKeys: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      rawEventJSON: nil
    )
    let repository = ThreadRepositorySpy()
    repository.cachedItems["loop"] = looping
    let controller = ThreadController(target: looping.target)

    controller.start(repository: repository)
    repository.completeFocused(with: looping)
    await settle()

    XCTAssertTrue(controller.ancestors.isEmpty)
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertEqual(repository.focusedFetchTargets.count, 1)
  }

  func testControllerDropsAnAncestorLookupThatFinishesAfterCancellationAndResumesOnReturn() async {
    let chain = makeThreadChain(["root", "a", "focused"])
    let repository = ThreadRepositorySpy()
    repository.cachedItems["root"] = chain[0]
    repository.cachedItems["focused"] = chain[2]
    let controller = ThreadController(target: chain[2].target)

    controller.start(repository: repository)
    controller.cancel()
    XCTAssertFalse(controller.isLoadingAncestors)
    XCTAssertEqual(repository.cancelCount, 2)

    repository.completeFocused(with: chain[1])
    await settle()
    XCTAssertTrue(controller.ancestors.isEmpty)

    controller.start(repository: repository)
    XCTAssertTrue(controller.isLoadingAncestors)
    XCTAssertEqual(repository.focusedFetchTargets.map { $0.focused.eventID }, ["a", "a"])
  }

  func testControllerPublishesCachedReplySummariesForVisibleReplies() async {
    let target = ThreadTarget(
      focused: .event(id: "root", kind: 1, publicKey: "author", relayHints: [])
    )
    let repository = ThreadRepositorySpy()
    let summary = ThreadReplySummary(
      replies: [
        ThreadReplyStub(id: "deep", publicKey: "bb", createdAt: Date(timeIntervalSince1970: 5))
      ]
    )
    repository.summaries = ["first": summary!]
    let controller = ThreadController(target: target)

    controller.start(repository: repository)
    XCTAssertTrue(controller.replySummaries.isEmpty)

    repository.completeReplies(
      with: ThreadPage(
        items: [makeItem(id: "first", createdAt: 30, target: target)],
        cursor: ThreadCursor(until: 29),
        exhausted: true
      )
    )
    await settle()

    XCTAssertEqual(controller.replySummaries["first"]?.replyCount, 1)
    XCTAssertEqual(controller.replySummaries["first"]?.participantPublicKeys, ["bb"])
  }

  private func settle() async {
    await Task.yield()
    await Task.yield()
  }

  private func makeItem(
    id: String,
    createdAt timestamp: TimeInterval = 1,
    target: ThreadTarget
  ) -> ThreadItem {
    let reference = ThreadReference.event(
      id: id,
      kind: 1,
      publicKey: "author",
      relayHints: []
    )
    return ThreadItem(
      id: id,
      reference: reference,
      root: target.root,
      parent: target.focused,
      commentProtocol: .nip10,
      publicKey: "author",
      kind: 1,
      createdAt: Date(timeIntervalSince1970: timestamp),
      content: id,
      tags: [],
      participantPublicKeys: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      rawEventJSON: nil
    )
  }
}

/// A conversation from its root down to the last id, each note answering the one
/// before it. Every note shares the root, as NIP-10 replies do.
private func makeThreadChain(_ ids: [String]) -> [ThreadItem] {
  func reference(_ id: String) -> ThreadReference {
    .event(id: id, kind: 1, publicKey: "author", relayHints: [])
  }

  return ids.enumerated().map { index, id in
    ThreadItem(
      id: id,
      reference: reference(id),
      root: reference(ids[0]),
      parent: index == 0 ? nil : reference(ids[index - 1]),
      commentProtocol: .nip10,
      publicKey: "author",
      kind: 1,
      createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
      content: id,
      tags: [],
      participantPublicKeys: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      rawEventJSON: nil
    )
  }
}

final class ThreadConversationContextTests: XCTestCase {
  func testRootHasNoParentTarget() {
    XCTAssertNil(makeThreadChain(["root"])[0].parentTarget)
  }

  func testParentOfADirectReplyOpensAsThePlainRootThread() {
    let reply = makeThreadChain(["root", "reply"])[1]

    let target = reply.parentTarget

    XCTAssertEqual(target?.focused.canonicalKey, "e:root")
    XCTAssertEqual(target?.root.canonicalKey, "e:root")
    XCTAssertEqual(target?.commentProtocol, .nip10)
  }

  func testParentOfANestedReplyKeepsTheRootAndProtocol() {
    let reply = makeThreadChain(["root", "a", "b"])[2]

    let target = reply.parentTarget

    XCTAssertEqual(target?.focused.canonicalKey, "e:a")
    XCTAssertEqual(target?.root.canonicalKey, "e:root")
    XCTAssertEqual(target?.commentProtocol, .nip10)
  }

  func testNoteWithoutReplyTagsHasNoReplyContext() {
    XCTAssertNil(ThreadReplyContext(tags: []))
    XCTAssertNil(
      ThreadReplyContext(
        tags: [NostrTag(id: "p", values: [String(repeating: "a", count: 64)])]
      )
    )
  }

  func testMentionedNoteIsNotAReplyContext() {
    XCTAssertNil(
      ThreadReplyContext(tags: [NostrTag(id: "e", values: ["quoted", "", "mention"])])
    )
  }

  func testDirectReplyContextPointsAtTheRootAndNamesItsAuthor() {
    let author = String(repeating: "a", count: 64)

    let context = ThreadReplyContext(
      tags: [NostrTag(id: "e", values: ["root", "", "root", author])]
    )

    XCTAssertEqual(context?.target.focused.canonicalKey, "e:root")
    XCTAssertEqual(context?.target.root.canonicalKey, "e:root")
    XCTAssertEqual(context?.parentAuthorPublicKey, author)
  }

  func testNestedReplyContextPointsAtTheParentAndKeepsTheRoot() {
    let rootAuthor = String(repeating: "b", count: 64)
    let parentAuthor = String(repeating: "c", count: 64)

    let context = ThreadReplyContext(
      tags: [
        NostrTag(id: "e", values: ["root", "", "root", rootAuthor]),
        NostrTag(id: "e", values: ["parent", "", "reply", parentAuthor]),
      ]
    )

    XCTAssertEqual(context?.target.focused.canonicalKey, "e:parent")
    XCTAssertEqual(context?.target.root.canonicalKey, "e:root")
    XCTAssertEqual(context?.target.commentProtocol, .nip10)
    XCTAssertEqual(context?.parentAuthorPublicKey, parentAuthor)
  }

  func testPositionalTagsOfOlderClientsAnswerTheLastNote() {
    let context = ThreadReplyContext(
      tags: [
        NostrTag(id: "e", values: ["first"]),
        NostrTag(id: "e", values: ["second"]),
      ]
    )

    XCTAssertEqual(context?.target.focused.canonicalKey, "e:second")
    XCTAssertEqual(context?.target.root.canonicalKey, "e:first")
    XCTAssertNil(context?.parentAuthorPublicKey)
  }

  func testReplyContextLooksUpTheAnsweredNoteByEventID() {
    let rootAuthor = String(repeating: "b", count: 64)
    let parentAuthor = String(repeating: "c", count: 64)

    let direct = ThreadReplyContext(
      tags: [NostrTag(id: "e", values: ["root", "wss://relay.example.com", "root", rootAuthor])]
    )
    XCTAssertEqual(direct?.parentEventReference?.id, "root")
    XCTAssertEqual(direct?.parentEventReference?.publicKey, rootAuthor)
    XCTAssertEqual(direct?.parentEventReference?.relayHints, ["wss://relay.example.com"])
    XCTAssertNil(direct?.parentEventReference?.kind)
    XCTAssertEqual(direct?.answersNoteInThread, false)

    let nested = ThreadReplyContext(
      tags: [
        NostrTag(id: "e", values: ["root", "", "root", rootAuthor]),
        NostrTag(id: "e", values: ["parent", "", "reply", parentAuthor]),
      ]
    )
    XCTAssertEqual(nested?.parentEventReference?.id, "parent")
    XCTAssertEqual(nested?.parentEventReference?.publicKey, parentAuthor)
    XCTAssertEqual(nested?.answersNoteInThread, true)
  }

  func testSingleParticipantTagProvidesParentAuthorWhenEventTagOmitsIt() {
    let onlyAuthor = String(repeating: "d", count: 64)
    let secondAuthor = String(repeating: "e", count: 64)

    let single = ThreadReplyContext(
      tags: [
        NostrTag(id: "e", values: ["root", "", "root"]),
        NostrTag(id: "p", values: [onlyAuthor]),
      ]
    )
    XCTAssertEqual(single?.parentAuthorPublicKey, onlyAuthor)
    XCTAssertEqual(single?.parentEventReference?.publicKey, onlyAuthor)

    let multiple = ThreadReplyContext(
      tags: [
        NostrTag(id: "e", values: ["parent", "", "reply"]),
        NostrTag(id: "p", values: [onlyAuthor]),
        NostrTag(id: "p", values: [secondAuthor]),
      ]
    )
    XCTAssertNil(multiple?.parentAuthorPublicKey)
  }

  func testCachedFeedRowsWithoutTagsStillAnswerTheirParent() {
    let root = String(repeating: "a", count: 64)
    let parent = String(repeating: "b", count: 64)

    let nested = ThreadReplyContext(feedItem: cachedRow(replyTo: parent, root: root))
    XCTAssertEqual(nested?.target.focused.canonicalKey, "e:\(parent)")
    XCTAssertEqual(nested?.target.root.canonicalKey, "e:\(root)")
    XCTAssertEqual(nested?.answersNoteInThread, true)
    XCTAssertEqual(nested?.parentEventReference?.id, parent)
    XCTAssertNil(nested?.parentAuthorPublicKey)

    let direct = ThreadReplyContext(feedItem: cachedRow(replyTo: nil, root: root))
    XCTAssertEqual(direct?.target.focused.canonicalKey, "e:\(root)")
    XCTAssertEqual(direct?.answersNoteInThread, false)

    XCTAssertNil(ThreadReplyContext(feedItem: cachedRow(replyTo: nil, root: nil)))
    XCTAssertNil(ThreadReplyContext(feedItem: cachedRow(replyTo: "not an id", root: nil)))
  }

  private func cachedRow(replyTo: String?, root: String?) -> FeedItem {
    FeedItem(
      id: "row",
      pubkey: String(repeating: "c", count: 64),
      createdAt: Date(timeIntervalSince1970: 1),
      createdAtTimestamp: 1,
      content: "Damn son",
      tags: [],
      replyTo: replyTo,
      rootEventId: root,
      hashtags: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      repost: nil
    )
  }

  func testReplyContextAuthorIsNormalizedOrDropped() {
    let upper = String(repeating: "AB", count: 32)

    XCTAssertEqual(
      ThreadReplyContext(tags: [NostrTag(id: "e", values: ["root", "", "root", upper])])?
        .parentAuthorPublicKey,
      upper.lowercased()
    )
    XCTAssertNil(
      ThreadReplyContext(tags: [NostrTag(id: "e", values: ["root", "", "root", "abc"])])?
        .parentAuthorPublicKey
    )
    XCTAssertNil(
      ThreadReplyContext(tags: [NostrTag(id: "e", values: ["root", "", "root", "not hex!"])])?
        .parentAuthorPublicKey
    )
  }

  func testSummaryCountsUniqueRepliesAndListsTheNewestAuthorsFirst() {
    let summary = ThreadReplySummary(
      replies: [
        ThreadReplyStub(id: "1", publicKey: "AA", createdAt: Date(timeIntervalSince1970: 10)),
        ThreadReplyStub(id: "2", publicKey: "bb", createdAt: Date(timeIntervalSince1970: 30)),
        ThreadReplyStub(id: "3", publicKey: "aa", createdAt: Date(timeIntervalSince1970: 20)),
        ThreadReplyStub(id: "2", publicKey: "bb", createdAt: Date(timeIntervalSince1970: 30)),
      ]
    )

    XCTAssertEqual(summary?.replyCount, 3)
    XCTAssertEqual(summary?.participantPublicKeys, ["bb", "aa"])
  }

  func testSummaryNamesAtMostTheThreeMostRecentDistinctAuthors() {
    let authors = ["a1", "b2", "c3", "d4", "e5"]
    let summary = ThreadReplySummary(
      replies: authors.enumerated().map { index, author in
        ThreadReplyStub(
          id: "reply-\(index)",
          publicKey: author,
          createdAt: Date(timeIntervalSince1970: TimeInterval(index))
        )
      }
    )

    XCTAssertEqual(summary?.replyCount, 5)
    XCTAssertEqual(summary?.participantPublicKeys, ["e5", "d4", "c3"])
  }

  func testSummaryIsAbsentWhenNothingIsCachedUnderTheReply() {
    XCTAssertNil(ThreadReplySummary(replies: []))
  }

  func testRepositoryGroupsCachedRepliesUnderTheCommentTheyAnswer() {
    let comments = makeThreadChain(["root", "first", "second"]).dropFirst().map { $0 }
    let stored = [
      ThreadStoredReply(
        parentKey: "e:first",
        reply: ThreadReplyStub(id: "x", publicKey: "aa", createdAt: Date(timeIntervalSince1970: 5))
      ),
      ThreadStoredReply(
        parentKey: "e:first",
        reply: ThreadReplyStub(id: "y", publicKey: "bb", createdAt: Date(timeIntervalSince1970: 6))
      ),
      ThreadStoredReply(
        parentKey: "e:first",
        reply: ThreadReplyStub(id: "x", publicKey: "aa", createdAt: Date(timeIntervalSince1970: 5))
      ),
      ThreadStoredReply(
        parentKey: "e:elsewhere",
        reply: ThreadReplyStub(id: "z", publicKey: "cc", createdAt: Date(timeIntervalSince1970: 7))
      ),
    ]

    let summaries = NostrThreadRepository.replySummaries(for: comments, stored: stored)

    XCTAssertEqual(Set(summaries.keys), ["first"])
    XCTAssertEqual(summaries["first"]?.replyCount, 2)
    XCTAssertEqual(summaries["first"]?.participantPublicKeys, ["bb", "aa"])
  }
}

private final class ThreadRepositorySpy: ThreadRepositoryProtocol {
  private(set) var replyFetchCount = 0
  private(set) var cancelCount = 0
  private(set) var focusedFetchTargets: [ThreadTarget] = []
  /// What the cache holds, by event ID.
  var cachedItems: [String: ThreadItem] = [:]
  var cachedReplyItems: [ThreadItem] = []
  var summaries: [String: ThreadReplySummary] = [:]
  private var replyCompletions: [(Result<ThreadPage<ThreadItem>, Error>) -> Void] = []
  private var focusedCompletions: [(Result<ThreadItem?, Error>) -> Void] = []

  func cachedFocusedItem(for target: ThreadTarget) -> ThreadItem? {
    target.focused.eventID.flatMap { cachedItems[$0] }
  }
  func cachedReplies(for target: ThreadTarget, limit: Int) -> [ThreadItem] { Array(cachedReplyItems.prefix(limit)) }
  func cachedReplySummaries(for replies: [ThreadItem]) -> [String: ThreadReplySummary] {
    summaries
  }

  @MainActor
  func persistPublishedEvent(_ event: Event) -> ThreadItem? { nil }

  func fetchFocusedItem(
    for target: ThreadTarget,
    completion: @escaping (Result<ThreadItem?, Error>) -> Void
  ) -> ThreadRequest {
    focusedFetchTargets.append(target)
    focusedCompletions.append(completion)
    return ThreadRequest { [weak self] in self?.cancelCount += 1 }
  }

  func fetchReplyPage(
    for target: ThreadTarget,
    cursor: ThreadCursor?,
    limit: Int,
    completion: @escaping (Result<ThreadPage<ThreadItem>, Error>) -> Void
  ) -> ThreadRequest {
    replyFetchCount += 1
    replyCompletions.append(completion)
    return ThreadRequest { [weak self] in self?.cancelCount += 1 }
  }

  func completeReplies(with page: ThreadPage<ThreadItem>) {
    replyCompletions.removeFirst()(.success(page))
  }

  func completeFocused(with item: ThreadItem?) {
    focusedCompletions.removeFirst()(.success(item))
  }
}

private extension Collection {
  subscript(safe index: Index) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}
