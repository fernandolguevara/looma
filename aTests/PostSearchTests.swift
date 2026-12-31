import Foundation
import GRDB
import NostrKit
import XCTest

@testable import a

final class PostSearchTests: XCTestCase {
  private let alice = String(repeating: "1", count: 64)

  private func note(
    _ content: String, kind: Int = 1, tags: [EventTag] = [], at timestamp: Int = 100
  ) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: alice, kind: .custom(kind), tags: tags, content: content,
      createdAt: Timestamp(timestamp: timestamp)
    )
  }

  private func found(_ query: String, in store: NostrEventStore) async throws -> [String] {
    try await store.searchPosts(query).items.map(\.id)
  }

  func testFindsEveryWordInAnyOrderNewestFirst() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let old = try note("Lightning payments in the café", at: 100)
    let new = try note("Payments over #Lightning", at: 200)
    let other = try note("A storm is coming", at: 300)
    try await store.insert([old, new, other])

    let both = try await found("payments light", in: store)
    let accent = try await found("CAFE", in: store)
    let hashtag = try await found("#lightning", in: store)
    let unfinishedFirstWord = try await found("pay lightning", in: store)
    XCTAssertEqual(both, [new.id, old.id], "The last word may be unfinished")
    XCTAssertEqual(accent, [old.id], "Case and accents do not matter")
    XCTAssertEqual(hashtag, [new.id, old.id])
    XCTAssertEqual(unfinishedFirstWord, [])
  }

  func testTypedSyntaxIsOnlyText() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let post = try note("say \"hi\" OR don't")
    try await store.insert([post])
    for query in ["\"hi", "hi\" OR", "don't", "hi !!! -", "say AND" , "text:hi", "(hi", "hi*"] {
      _ = try await store.searchPosts(query)
    }
    let quoted = try await found("\"hi\" don't", in: store)
    XCTAssertEqual(quoted, [post.id])
    for query in ["", " ", "a", "!!", "\""] {
      XCTAssertNil(PostSearchText.matchExpression(for: query), query)
    }
  }

  func testFindsWordsInsideJapaneseText() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let post = try note("今日は東京で会議です")
    let reordered = try note("京東", at: 50)
    try await store.insert([post, reordered])
    let word = try await found("東京", in: store)
    let character = try await found("会", in: store)
    XCTAssertEqual(word, [post.id])
    XCTAssertEqual(character, [post.id])
  }

  func testIndexesTypedPostsAndCommentsButNotMessagesOrIdentifiers() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let npub = try XCTUnwrap(bech32_pubkey(alice))
    let picture = try note("", kind: 20, tags: [
      EventTag(id: "title", otherInformation: "Harbour sunset"),
    ])
    let reaction = try note("sunset", kind: 7)
    let message = try note("sunset", kind: 4)
    let mention = try note("hello nostr:\(npub) sunset", at: 50)
    try await store.insert([picture, reaction, message, mention])

    XCTAssertFalse(PostSearchText.indexedText(of: mention).contains("npub"))
    XCTAssertEqual(PostSearchText.indexedText(of: picture), "Harbour sunset")
    let links = try note("see https://host.example/a.JPG?w=1 https://github.com/nostr")
    XCTAssertEqual(PostSearchText.indexedText(of: links), "see https://github.com/nostr")
    let indexed = try await store.writer.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM post_search WHERE post_search MATCH 'sunset'")
    }
    XCTAssertEqual(indexed, 2)
  }

  func testPostsThatLeaveTheStoreLeaveTheIndex() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let deleted = try note("orchid one", at: 100)
    let pruned = try note("orchid two", at: 50)
    let kept = try note("orchid three", at: 300)
    let expired = try note("orchid four", tags: [EventTag(id: "expiration", otherInformation: "200")], at: 150)
    try await store.insert([deleted, pruned, kept, expired])
    try await store.insert([try note("", kind: 5, tags: [EventTag(id: "e", otherInformation: deleted.id)], at: 400)])
    try await store.prune(before: Date(timeIntervalSince1970: 80), keepingAuthors: [])
    let left = try await found("orchid", in: store)
    XCTAssertEqual(left, [kept.id])

    try await store.removeAll()
    let rows = try await store.writer.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM post_search WHERE post_search MATCH 'orchid'")
    }
    XCTAssertEqual(rows, 0)
  }

  func testPagesDoNotRepeatOrSkipPostsWithTheSameTime() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let posts = try (0..<7).map { try note("tulip \($0)", at: 100 + $0 / 4) }
    try await store.insert(posts)
    var ids: [String] = []
    var cursor: NostrEventStore.PostSearchCursor?
    repeat {
      let page = try await store.searchPosts("tulip", after: cursor, limit: 3)
      ids += page.items.map(\.id)
      cursor = page.next
    } while cursor != nil
    XCTAssertEqual(ids.count, 7)
    XCTAssertEqual(Set(ids), Set(posts.map(\.id)))
  }

  /// A store from before search: events without an index, and the marker the
  /// migration leaves.
  func testOlderPostsAreIndexedInBatchesOnce() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let posts = try (0..<5).map { try note("maple \($0)", at: 100 + $0) }
    try await store.insert(posts)
    try await store.writer.write { db in
      try db.execute(sql: """
        INSERT INTO post_search(post_search) VALUES ('delete-all');
        INSERT INTO post_search_backfill SELECT MAX(rowid) + 1 FROM events;
        """)
    }
    let recent = try note("maple new", at: 500)
    try await store.insert([recent])
    // Not indexed yet: deleting it must not disturb the index.
    try await store.insert([try note("", kind: 5, tags: [EventTag(id: "e", otherInformation: posts[4].id)], at: 600)])

    let before = try await store.searchPosts("maple")
    XCTAssertEqual(before.items.map(\.id), [recent.id])
    XCTAssertFalse(before.coversAllPosts)

    await store.indexOlderPosts(batchSize: 2)
    await store.indexOlderPosts(batchSize: 2)
    let after = try await store.searchPosts("maple")
    XCTAssertEqual(after.items.map(\.id), [recent.id] + posts[0..<4].reversed().map(\.id))
    XCTAssertTrue(after.coversAllPosts)
  }

  @MainActor
  func testControllerReplacesResultsAndClearsThem() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let rose = try note("rose")
    let lily = try note("lily", at: 200)
    try await store.insert([rose, lily])
    let search = PostSearchController(store: store)
    await search.search("rose", pause: .zero)
    XCTAssertEqual(search.items.map(\.id), [rose.id])
    await search.search("lily", pause: .zero)
    XCTAssertEqual(search.items.map(\.id), [lily.id])
    await search.search("", pause: .zero)
    XCTAssertEqual(search.phase, .idle)
    XCTAssertTrue(search.items.isEmpty)
  }

  func testHashtagMatcherMatchesRealHashtagsAndDirectHashPrefix() {
    let counts = ["bitcoin": 12, "bitcoiner": 3, "nostr": 8]
    // Plain word matches only real indexed hashtags, never unrelated words.
    XCTAssertEqual(
      SearchHashtagMatcher.matches(for: "bitcoin", counts: counts).map(\.hashtag),
      ["bitcoin", "bitcoiner"]
    )
    XCTAssertTrue(SearchHashtagMatcher.matches(for: "lightning", counts: counts).isEmpty)

    // Typing `#` offers opening that hashtag feed first, even with zero stored posts.
    XCTAssertEqual(
      SearchHashtagMatcher.matches(for: "#lightning", counts: counts).map(\.hashtag),
      ["lightning"]
    )
    XCTAssertEqual(
      SearchHashtagMatcher.matches(for: "#bitcoin", counts: counts).map(\.hashtag),
      ["bitcoin", "bitcoiner"]
    )
    XCTAssertTrue(SearchHashtagMatcher.matches(for: "two words", counts: counts).isEmpty)
  }
}
