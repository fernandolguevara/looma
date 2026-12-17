import Foundation
import GRDB
import NostrKit
import SwiftData
import XCTest

@testable import a

final class FeedStoreReaderTests: XCTestCase {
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

  private func publicKey(_ privateKey: String) throws -> String {
    try XCTUnwrap(privkey_to_pubkey(privkey: privateKey))
  }

  func testCrewPagesHoldItsAuthorsAndRepostsOfThem() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let aliceNote = try event(alice, kind: 1, content: "alice", at: 100)
    let carolNote = try event(carol, kind: 1, content: "carol", at: 110)
    let repostOfAlice = try event(carol, kind: 6, tags: [
      EventTag(id: "e", otherInformation: aliceNote.id),
      EventTag(id: "p", otherInformation: aliceNote.publicKey),
    ], at: 120)
    try await store.insert([aliceNote, carolNote, repostOfAlice])

    let items = FeedStoreReader.items(
      scope: .crew(pubkeys: [try publicKey(alice)]),
      through: Date(timeIntervalSince1970: 1_000),
      limit: 10,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [repostOfAlice.id, aliceNote.id])
    let repost = try XCTUnwrap(items.first)
    XCTAssertNil(repost.unresolvedRepostReference, "The reposted note is read from the store")
    XCTAssertEqual(repost.content, "alice")
  }

  func testHashtagsMatchWithoutCaseAndTimeBoundsApply() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let tagged = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "Nostr")], content: "#Nostr", at: 100)
    let later = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "nostr")], content: "#nostr", at: 300)
    try await store.insert([tagged, later])

    let items = FeedStoreReader.items(
      scope: .verse(authors: [], hashtags: ["NOSTR"]),
      through: Date(timeIntervalSince1970: 200),
      limit: 10,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [tagged.id])
  }

  func testARepostWithAForgedEmbeddedNoteFallsBackToItsReference() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let original = try event(alice, kind: 1, content: "real", at: 100)
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any]
    )
    json["content"] = "forged"
    let forgedJSON = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: original.id),
      EventTag(id: "p", otherInformation: original.publicKey),
    ], content: forgedJSON, at: 120)

    XCTAssertNil(RRepost.embeddedTextNoteEvent(from: repost), "A forged embedded note is never used")
    XCTAssertEqual(
      FeedItem(networkEvent: repost)?.unresolvedRepostReference?.id, original.id,
      "A repost from a relay shows the reference, not the forged note"
    )
    let unresolved = FeedStoreReader.items(from: [repost], store: store)
    XCTAssertEqual(unresolved.first?.unresolvedRepostReference?.id, original.id)
    XCTAssertEqual(unresolved.first?.content, "")

    try await store.insert([original])
    let resolved = FeedStoreReader.items(from: [repost], store: store)
    XCTAssertEqual(resolved.first?.content, "real")
  }

  @MainActor
  func testCachedPagesComeFromTheStoreWhenItCanFillThem() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let notes = try (0..<3).map { try event(alice, kind: 1, content: "note \($0)", at: 100 + $0) }
    try await store.insert(notes)
    let context = ModelContext(container)
    context.insert(RTextNote(
      eventId: "legacy", publicKey: try publicKey(alice), content: "from SwiftData",
      createdAt: Date(timeIntervalSince1970: 50)
    ))
    try context.save()

    let full = HomeFeedController.cachedItems(
      in: container, scope: .global, through: Date(timeIntervalSince1970: 1_000),
      limit: 3, fetchLimit: 24, store: store
    )
    XCTAssertEqual(full.map(\.id), notes.reversed().map(\.id), "A page the store fills ignores SwiftData")

    let filled = HomeFeedController.cachedItems(
      in: container, scope: .global, through: Date(timeIntervalSince1970: 1_000),
      limit: 5, fetchLimit: 40, store: store
    )
    XCTAssertEqual(filled.map(\.id), notes.reversed().map(\.id) + ["legacy"], "Older history comes from SwiftData")
  }

  @MainActor
  func testAStoreFilledPageStillShowsRowsOnlySwiftDataHolds() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let notes = try [100, 102, 104].map { try event(alice, kind: 1, content: "note \($0)", at: $0) }
    try await store.insert(notes)
    let context = ModelContext(container)
    context.insert(RTextNote(
      eventId: "only-in-swiftdata", publicKey: try publicKey(alice), content: "not in the store",
      createdAt: Date(timeIntervalSince1970: 103)
    ))
    try context.save()

    let page = HomeFeedController.cachedItems(
      in: container, scope: .global, through: Date(timeIntervalSince1970: 1_000),
      limit: 3, fetchLimit: 24, store: store
    )

    XCTAssertEqual(page.map(\.id), [notes[2].id, "only-in-swiftdata", notes[1].id])
  }

  @MainActor
  func testAnEmptyFeedLoadsOnceTheStoreAddsARowItShows() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.configure(modelContainer: container, nostrData: .shared, allowsExternalRelayReads: false)
    XCTAssertEqual(controller.restoreCachedPage(), 0)

    let note = try event(alice, kind: 1, content: "first", at: Int(Date().timeIntervalSince1970) - 60)
    try await store.insert([note])
    controller.receiveStoredEvents([note])

    XCTAssertEqual(controller.visibleItems.map(\.id), [note.id])
  }

  @MainActor
  func testAFoundNoteCompletesItsRepostRowInPlace() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let now = Int(Date().timeIntervalSince1970)
    let note = try event(alice, kind: 1, content: "the note", at: now - 120)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "p", otherInformation: note.publicKey),
    ], at: now - 60)
    try await store.insert([repost])
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.configure(modelContainer: container, nostrData: .shared, allowsExternalRelayReads: false)
    controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.first?.unresolvedRepostReference?.id, note.id)

    controller.completeRepost(repost.id, with: try XCTUnwrap(FeedItem(networkEvent: note)))

    let row = try XCTUnwrap(controller.visibleItems.first)
    XCTAssertEqual(controller.visibleItems.count, 1)
    XCTAssertEqual(row.id, repost.id)
    XCTAssertNil(row.unresolvedRepostReference)
    XCTAssertEqual(row.content, "the note")
    XCTAssertEqual(row.repost?.publicKey, repost.publicKey)
  }

  @MainActor
  func testHashtagSuggestionsCountStoredNotesThenOlderSwiftDataOnes() async throws {
    let schema = Schema([RTextNote.self, RRepost.self, RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let store = try NostrEventStore(writer: DatabaseQueue())
    let first = try event(alice, kind: 1, tags: [
      EventTag(id: "t", otherInformation: "#Nostr"),
      EventTag(id: "t", otherInformation: "nostr"),
    ], content: "first", at: 200)
    let second = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "nostr")], content: "second", at: 210)
    try await store.insert([first, second])
    let context = ModelContext(container)
    context.insert(RTextNote(
      eventId: "legacy", publicKey: try publicKey(carol), content: "old",
      createdAt: Date(timeIntervalSince1970: 50), taggedHashtagsText: "nostr swiftui"
    ))
    context.insert(RTextNote(
      eventId: first.id, publicKey: first.publicKey, content: "first",
      createdAt: Date(timeIntervalSince1970: 200), taggedHashtagsText: "nostr"
    ))
    try context.save()

    let counts = HashtagCompletion.cachedCounts(in: context, noteLimit: 10, store: store)
    XCTAssertEqual(counts["nostr"], 3, "Once per note, and the note both stores hold counts once")
    XCTAssertEqual(counts["swiftui"], 1)

    let storeOnly = HashtagCompletion.cachedCounts(in: context, noteLimit: 2, store: store)
    XCTAssertEqual(storeOnly["nostr"], 2, "A store that fills the limit leaves SwiftData out")
    XCTAssertNil(storeOnly["swiftui"])
  }
}
