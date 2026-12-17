import Foundation
import GRDB
import NostrKit
import XCTest

@testable import a

final class NostrEventStoreTests: XCTestCase {
  private let alice = String(repeating: "1", count: 64)
  private let bob = String(repeating: "2", count: 64)

  private func store() throws -> NostrEventStore {
    try NostrEventStore(writer: DatabaseQueue())
  }

  private func event(
    _ privateKey: String,
    kind: Int,
    tags: [EventTag] = [],
    content: String = "",
    at timestamp: Int
  ) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey,
      kind: .custom(kind),
      tags: tags,
      content: content,
      createdAt: Timestamp(timestamp: timestamp)
    )
  }

  func testStoresEachValidEventOnce() async throws {
    let store = try store()
    let note = try event(alice, kind: 1, content: "hello", at: 1_700_000_000)
    // Same id and signature, different content: the id no longer verifies.
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(note)) as? [String: Any]
    )
    json["content"] = "tampered"
    let forged = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: json))

    let first = try await store.insert([note, note])
    let again = try await store.insert([note])
    let rejected = try await store.insert([forged])

    XCTAssertEqual(first, [note.id])
    XCTAssertEqual(again, [])
    XCTAssertEqual(rejected, [])
    let stored = try await store.event(id: note.id)
    XCTAssertEqual(stored?.content, "hello")
  }

  func testReplaceableKeepsOnlyTheNewestVersion() async throws {
    let store = try store()
    let older = try event(alice, kind: 0, content: "{\"name\":\"old\"}", at: 100)
    let newer = try event(alice, kind: 0, content: "{\"name\":\"new\"}", at: 200)

    try await store.insert([newer])
    let late = try await store.insert([older])
    XCTAssertEqual(late, [], "An older version that arrives later is ignored")

    let profiles = try await store.events(matching: StoreFilter(authors: [newer.publicKey], kinds: [0]))
    XCTAssertEqual(profiles.map(\.id), [newer.id])

    let newest = try event(alice, kind: 0, content: "{\"name\":\"newest\"}", at: 300)
    try await store.insert([newest])
    let replaced = try await store.events(matching: StoreFilter(authors: [newer.publicKey], kinds: [0]))
    XCTAssertEqual(replaced.map(\.id), [newest.id])
  }

  func testAddressableKeepsTheNewestPerIdentifier() async throws {
    let store = try store()
    let first = try event(alice, kind: 30023, tags: [EventTag(id: "d", otherInformation: "one")], at: 100)
    let second = try event(alice, kind: 30023, tags: [EventTag(id: "d", otherInformation: "two")], at: 100)
    let firstEdited = try event(alice, kind: 30023, tags: [EventTag(id: "d", otherInformation: "one")], at: 200)

    try await store.insert([first, second, firstEdited])

    let articles = try await store.events(matching: StoreFilter(kinds: [30023]))
    XCTAssertEqual(Set(articles.map(\.id)), [second.id, firstEdited.id])
  }

  func testDeletionRemovesOnlyTheAuthorsEventsAndKeepsThemAway() async throws {
    let store = try store()
    let note = try event(alice, kind: 1, content: "oops", at: 100)
    let other = try event(bob, kind: 1, content: "not yours", at: 100)
    let deletion = try event(alice, kind: 5, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "e", otherInformation: other.id),
    ], at: 200)

    try await store.insert([note, other, deletion])
    let removed = try await store.event(id: note.id)
    let kept = try await store.event(id: other.id)
    XCTAssertNil(removed)
    XCTAssertNotNil(kept, "A deletion by someone else is ignored")

    let returned = try await store.insert([note])
    XCTAssertEqual(returned, [], "A deleted event does not come back")
  }

  func testEphemeralEventsAreNotStored() async throws {
    let store = try store()
    let ephemeral = try event(alice, kind: 20_001, at: 100)

    let stored = try await store.insert([ephemeral])

    XCTAssertEqual(stored, [])
  }

  func testFiltersByTagsAuthorsKindsAndTimeNewestFirst() async throws {
    let store = try store()
    let root = try event(alice, kind: 1, content: "root #nostr", at: 100)
    let reply = try event(bob, kind: 1, tags: [
      EventTag(id: "e", otherInformation: root.id),
      EventTag(id: "p", otherInformation: root.publicKey),
    ], content: "reply", at: 200)
    let reaction = try event(bob, kind: 7, tags: [
      EventTag(id: "e", otherInformation: root.id),
    ], content: "+", at: 300)
    let tagged = try event(alice, kind: 1, tags: [
      EventTag(id: "t", otherInformation: "nostr"),
    ], content: "#nostr", at: 400)
    try await store.insert([root, reply, reaction, tagged])

    let replies = try await store.events(matching: StoreFilter(kinds: [1], tags: ["e": [root.id]]))
    XCTAssertEqual(replies.map(\.id), [reply.id])

    let references = try await store.events(matching: StoreFilter(tags: ["e": [root.id]]))
    XCTAssertEqual(references.map(\.id), [reaction.id, reply.id], "Newest first")

    let reactionCount = try await store.count(matching: StoreFilter(kinds: [7], tags: ["e": [root.id]]))
    XCTAssertEqual(reactionCount, 1)

    let hashtag = try await store.events(matching: StoreFilter(tags: ["t": ["nostr"]]))
    XCTAssertEqual(hashtag.map(\.id), [tagged.id])

    let window = try await store.events(matching: StoreFilter(
      authors: [root.publicKey.uppercased()], kinds: [1], since: 150, until: 450, limit: 1
    ))
    XCTAssertEqual(window.map(\.id), [tagged.id])
  }

  func testObservationDeliversNewMatchingEvents() async throws {
    let store = try store()
    let filter = StoreFilter(kinds: [1])
    let note = try event(alice, kind: 1, content: "live", at: 100)
    var iterator = store.observe(filter).makeAsyncIterator()

    let initial = try await iterator.next()
    XCTAssertEqual(initial?.count, 0)

    try await store.insert([note])
    let updated = try await iterator.next()
    XCTAssertEqual(updated?.map(\.id), [note.id])
  }

  func testPruneKeepsOwnEventsAndLatestVersionsOfReplaceableOnes() async throws {
    let store = try store()
    let day = 24 * 60 * 60
    let now = 1_800_000_000
    let oldNote = try event(bob, kind: 1, content: "old", at: now - 40 * day)
    let recentNote = try event(bob, kind: 1, content: "recent", at: now - day)
    let oldOwnNote = try event(alice, kind: 1, content: "mine", at: now - 40 * day)
    let oldProfile = try event(bob, kind: 0, content: "{}", at: now - 40 * day)
    let oldArticle = try event(bob, kind: 30023, tags: [EventTag(id: "d", otherInformation: "a")], at: now - 40 * day)
    let oldReaction = try event(bob, kind: 7, tags: [EventTag(id: "e", otherInformation: oldOwnNote.id)], content: "+", at: now - 40 * day)
    try await store.insert([oldNote, recentNote, oldOwnNote, oldProfile, oldArticle, oldReaction])

    let removed = try await store.prune(
      before: Date(timeIntervalSince1970: TimeInterval(now - 30 * day)),
      keepingAuthors: [oldOwnNote.publicKey.uppercased()]
    )

    XCTAssertEqual(removed, 2)
    let remaining = try await store.events(matching: StoreFilter())
    XCTAssertEqual(
      Set(remaining.map(\.id)),
      [recentNote.id, oldOwnNote.id, oldProfile.id, oldArticle.id]
    )
  }

  func testSynchronousReadsMatchTheAsyncOnes() async throws {
    let store = try store()
    let note = try event(alice, kind: 1, content: "now", at: 100)
    try await store.insert([note])

    XCTAssertEqual(store.eventNow(id: note.id)?.id, note.id)
    XCTAssertEqual(store.eventsNow(matching: StoreFilter(kinds: [1])).map(\.id), [note.id])
    XCTAssertEqual(store.eventIDsNow(matching: StoreFilter(kinds: [1])), [note.id])
  }

  func testPruneKeepsGiftWrapsSentToKeptKeys() async throws {
    let store = try store()
    let day = 24 * 60 * 60
    let now = 1_800_000_000
    let me = try XCTUnwrap(privkey_to_pubkey(privkey: alice))
    let stranger = String(repeating: "c", count: 64)
    // Gift wraps are signed by a throwaway key, never by the recipient.
    let throwaway = String(repeating: "3", count: 64)
    let wrapToMe = try event(
      throwaway, kind: 1059, tags: [EventTag(id: "p", otherInformation: me)], content: "sealed", at: now - 40 * day
    )
    let wrapToStranger = try event(
      throwaway, kind: 1059, tags: [EventTag(id: "p", otherInformation: stranger)], content: "sealed", at: now - 40 * day
    )
    try await store.insert([wrapToMe, wrapToStranger])

    let removed = try await store.prune(
      before: Date(timeIntervalSince1970: TimeInterval(now - 30 * day)),
      keepingAuthors: [me]
    )

    XCTAssertEqual(removed, 1)
    XCTAssertEqual(store.eventIDsNow(matching: StoreFilter()), [wrapToMe.id])
  }

  func testABatchKeepsOnlyTheEventsThatVerify() async throws {
    let store = try store()
    let notes = try (0..<20).map { try event(alice, kind: 1, content: "note \($0)", at: 100 + $0) }
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(notes[0])) as? [String: Any]
    )
    json["id"] = String(repeating: "f", count: 64)
    let forged = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: json))

    let stored = try await store.insert(notes + [forged])

    XCTAssertEqual(Set(stored), Set(notes.map(\.id)))
  }

  func testIngesterWritesRelayEventsOnceAndInBatches() async throws {
    let store = try store()
    let ingester = RelayEventIngester(store: store)
    let note = try event(alice, kind: 1, content: "from a relay", at: 100)
    let reaction = try event(bob, kind: 7, tags: [EventTag(id: "e", otherInformation: note.id)], content: "+", at: 101)

    ingester.submit(note)
    ingester.submit(note)
    ingester.submit(reaction)
    await ingester.flushNow()

    let stored = try await store.events(matching: StoreFilter())
    XCTAssertEqual(Set(stored.map(\.id)), [note.id, reaction.id])
  }

  @MainActor
  func testIngesterStoresARepostsSignedNoteAndReportsOnlyWhatItAdded() async throws {
    final class Reports { var ids: [String] = [] }
    let store = try store()
    let note = try event(alice, kind: 1, content: "reposted", at: 100)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "p", otherInformation: note.publicKey),
    ], content: String(decoding: try JSONEncoder().encode(note), as: UTF8.self), at: 110)

    let ingester = RelayEventIngester(store: store)
    let reports = Reports()
    ingester.observeStoredEvents { reports.ids += $0.map(\.id) }
    ingester.submit(repost)
    await ingester.flushNow()

    let stored = try await store.events(matching: StoreFilter())
    XCTAssertEqual(Set(stored.map(\.id)), [note.id, repost.id], "The embedded note is stored too")
    XCTAssertEqual(Set(reports.ids), [note.id, repost.id])

    // Another connection delivers the same note: the store already has it.
    let later = RelayEventIngester(store: store)
    let laterReports = Reports()
    later.observeStoredEvents { laterReports.ids += $0.map(\.id) }
    later.submit(note)
    await later.flushNow()
    XCTAssertEqual(laterReports.ids, [])
  }

  func testLightReadsReturnIdsKeysAndTagsWithoutTheEvents() async throws {
    let store = try store()
    let older = try event(alice, kind: 1, tags: [EventTag(id: "t", otherInformation: "Nostr")], content: "a", at: 100)
    let newer = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "swift")], content: "b", at: 200)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: older.id),
      EventTag(id: "p", otherInformation: older.publicKey),
    ], at: 300)
    try await store.insert([older, newer, repost])

    XCTAssertEqual(store.recentEventSummariesNow(kinds: [1], limit: 10).map(\.id), [newer.id, older.id])
    XCTAssertEqual(
      store.recentEventSummariesNow(kinds: [1], authors: [older.publicKey.uppercased()], limit: 10).map(\.id),
      [older.id]
    )
    XCTAssertEqual(store.recentEventSummariesNow(kinds: [1], authors: [], limit: 10), [])

    // The limit counts notes, not tags: only the newest note's hashtag.
    let tags = store.recentTagValuesNow(name: "t", kinds: [1], limit: 1)
    XCTAssertEqual(tags.map(\.eventID), [newer.id])
    XCTAssertEqual(tags.map(\.value), ["swift"])
    XCTAssertEqual(
      store.recentTagValuesNow(name: "p", kinds: [6], limit: 10).map(\.value),
      [older.publicKey]
    )

    let hasNote = await store.hasEvent(id: older.id, kind: 1)
    let hasRepost = await store.hasEvent(id: older.id, kind: 6)
    let hasMissing = await store.hasEvent(id: "missing", kind: 1)
    XCTAssertTrue(hasNote)
    XCTAssertFalse(hasRepost)
    XCTAssertFalse(hasMissing)
  }

  func testVerifierRemembersSignaturesButStillChecksTheContent() throws {
    let verifier = NostrEventVerifier()
    let note = try event(alice, kind: 1, content: "signed", at: 100)

    XCTAssertTrue(verifier.isValid(note))
    XCTAssertTrue(verifier.isValid(note), "A known id and signature is still valid")

    // Same id and signature as a verified event, different content.
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(note)) as? [String: Any]
    )
    json["content"] = "changed"
    let changed = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertFalse(verifier.isValid(changed))

    json["content"] = "signed"
    json["sig"] = String(repeating: "0", count: 128)
    let forged = try JSONDecoder().decode(Event.self, from: JSONSerialization.data(withJSONObject: json))
    XCTAssertFalse(verifier.isValid(forged))
  }
}
