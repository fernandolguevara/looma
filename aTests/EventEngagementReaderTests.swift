import Foundation
import GRDB
import NostrKit
import XCTest

@testable import a

final class EventEngagementReaderTests: XCTestCase {
  private let alice = String(repeating: "1", count: 64)
  private let bob = String(repeating: "2", count: 64)
  private let carol = String(repeating: "3", count: 64)

  private func event(
    _ privateKey: String,
    kind: Int,
    tags: [EventTag] = [],
    content: String = "",
    at timestamp: Int
  ) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey,
      kind: kind == 1 ? .textNote : .custom(kind),
      tags: tags,
      content: content,
      createdAt: Timestamp(timestamp: timestamp)
    )
  }

  private func eTag(_ id: String, marker: String? = nil) -> EventTag {
    marker.map { EventTag(id: "e", otherInformation: id, "", $0) }
      ?? EventTag(id: "e", otherInformation: id)
  }

  func testRepostsAndDirectRepliesCountForTheNoteTheyPointAt() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let root = try event(alice, kind: 1, content: "root", at: 100)
    let reply = try event(bob, kind: 1, tags: [eTag(root.id, marker: "root")], content: "reply", at: 110)
    let nested = try event(carol, kind: 1, tags: [
      eTag(root.id, marker: "root"), eTag(reply.id, marker: "reply"),
    ], content: "nested", at: 120)
    let mention = try event(carol, kind: 1, tags: [eTag(root.id, marker: "mention")], content: "quote", at: 130)
    let repost = try event(bob, kind: 6, tags: [
      eTag(root.id), EventTag(id: "p", otherInformation: root.publicKey),
    ], at: 140)
    try await store.insert([root, reply, nested, mention, repost])

    let engagement = await EventEngagementReader.engagement(for: [root.id, reply.id], store: store)

    XCTAssertEqual(engagement.replyIDs(to: root.id), [reply.id], "Only the direct reply, not the nested one or the mention")
    XCTAssertEqual(engagement.replyIDs(to: reply.id), [nested.id])
    XCTAssertEqual(engagement.reposterPublicKeys(of: root.id), [repost.publicKey.lowercased()])
    XCTAssertTrue(engagement.hasReply(to: root.id, by: reply.publicKey.uppercased()))
    XCTAssertFalse(engagement.hasReply(to: root.id, by: nested.publicKey))
  }

  func testNIP22CommentsCountForTheEventOrCommentTheyAnswer() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let picture = try event(alice, kind: 20, content: "picture", at: 100)
    let pictureReference = ThreadReference.event(
      id: picture.id, kind: 20, publicKey: picture.publicKey, relayHints: []
    )
    let comment = try PostEventContent(
      privateKeyHex: bob,
      draft: NIP22ThreadStrategy().makeReplyDraft(
        content: "comment",
        target: ThreadTarget(
          focused: pictureReference, root: pictureReference,
          commentProtocol: .nip22, participantPublicKeys: [picture.publicKey]
        ),
        parseProfileMentions: false
      )
    ).event
    let commentReference = ThreadReference.event(
      id: comment.id, kind: 1111, publicKey: comment.publicKey, relayHints: []
    )
    let nested = try PostEventContent(
      privateKeyHex: carol,
      draft: NIP22ThreadStrategy().makeReplyDraft(
        content: "nested",
        target: ThreadTarget(
          focused: commentReference, root: pictureReference,
          commentProtocol: .nip22, participantPublicKeys: [picture.publicKey, comment.publicKey]
        ),
        parseProfileMentions: false
      )
    ).event
    try await store.insert([picture, comment, nested])

    let engagement = await EventEngagementReader.engagement(for: [picture.id, comment.id], store: store)

    XCTAssertEqual(engagement.replyIDs(to: picture.id), [comment.id], "Not the nested comment")
    XCTAssertEqual(engagement.replyIDs(to: comment.id), [nested.id])
    XCTAssertTrue(EventEngagementReader.touches([nested], eventIDs: [comment.id]))
  }

  func testLikesCountForTheNoteTheirLastETagNames() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let other = try event(alice, kind: 1, content: "other", at: 101)
    let like = try event(bob, kind: 7, tags: [
      eTag(other.id), eTag(note.id), EventTag(id: "p", otherInformation: note.publicKey),
    ], content: "+", at: 110)
    let heart = try event(carol, kind: 7, tags: [eTag(note.id)], content: "\u{2764}\u{FE0F}", at: 120)
    let emoji = try event(carol, kind: 7, tags: [eTag(other.id)], content: "🤙", at: 130)
    try await store.insert([note, other, like, heart, emoji])

    let engagement = await EventEngagementReader.engagement(for: [note.id, other.id], store: store)

    XCTAssertEqual(
      engagement.likerPublicKeys(of: note.id),
      [like.publicKey.lowercased(), heart.publicKey.lowercased()]
    )
    XCTAssertTrue(engagement.likerPublicKeys(of: other.id).isEmpty, "Only `+` and hearts are likes")
    XCTAssertEqual(NostrReaction(event: like)?.reactedEventId, note.id)
    XCTAssertEqual(NostrReaction(event: like)?.targetPublicKey, note.publicKey)
    XCTAssertTrue(EventEngagementReader.touches([heart], eventIDs: [note.id]))
  }

  func testOwnReactionsAreFetchedByAuthor() throws {
    let json = try XCTUnwrap(NostrData.ownReactionsFilterJSON(publicKey: alice))
    let filter = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    )
    XCTAssertEqual(filter["kinds"] as? [Int], [7])
    XCTAssertEqual(filter["authors"] as? [String], [alice])
    XCTAssertEqual(filter["limit"] as? Int, NostrData.ownReactionsFetchLimit)
  }

  func testOnlyRepostsRepliesAndReactionsOfShownNotesTouchThem() throws {
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let reply = try event(bob, kind: 1, tags: [eTag(note.id)], content: "reply", at: 110)
    let reaction = try event(bob, kind: 7, tags: [eTag(note.id)], content: "+", at: 120)
    let report = try event(bob, kind: 1984, tags: [eTag(note.id)], content: "", at: 130)

    XCTAssertTrue(EventEngagementReader.touches([reply], eventIDs: [note.id]))
    XCTAssertTrue(EventEngagementReader.touches([reaction], eventIDs: [note.id]))
    XCTAssertFalse(EventEngagementReader.touches([report], eventIDs: [note.id]))
    XCTAssertFalse(EventEngagementReader.touches([reply], eventIDs: ["other"]))
  }

  @MainActor
  func testACardReadsAgainWhenTheStoreAddsAReplyToItsNote() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let note = try event(alice, kind: 1, content: "note", at: 100)
    try await store.insert([note])
    let model = StoredEngagementModel(store: store, ingester: ingester)
    model.track(note.id)
    await model.pendingRead?.value
    XCTAssertEqual(model.engagement, EventEngagementReader.Engagement())

    let reply = try event(bob, kind: 1, tags: [eTag(note.id)], content: "reply", at: 110)
    ingester.submit(reply)
    await ingester.flushNow()
    await model.pendingRead?.value

    XCTAssertEqual(model.engagement.replyIDs(to: note.id), [reply.id])
  }
}
