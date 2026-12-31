// a

import Foundation
import GRDB
import NostrKit

/// Matches typed search text against real hashtags stored on this device.
enum SearchHashtagMatcher {
  static func matches(
    for rawQuery: String,
    counts: [String: Int],
    limit: Int = 24
  ) -> [HashtagSuggestion] {
    let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasHashPrefix = trimmed.hasPrefix("#")
    let token = NostrInlineText.normalizedHashtagName(trimmed)
    guard !token.isEmpty,
      !token.contains(where: \.isWhitespace),
      token.count >= 2 || hasHashPrefix
    else {
      return []
    }

    var results = counts.compactMap { hashtag, count -> HashtagSuggestion? in
      guard count > 0, hashtag.contains(token) else { return nil }
      return HashtagSuggestion(hashtag: hashtag, count: count)
    }
    .sorted { lhs, rhs in
      let lhsExact = lhs.hashtag == token
      let rhsExact = rhs.hashtag == token
      if lhsExact != rhsExact { return lhsExact }
      let lhsPrefix = lhs.hashtag.hasPrefix(token)
      let rhsPrefix = rhs.hashtag.hasPrefix(token)
      if lhsPrefix != rhsPrefix { return lhsPrefix }
      if lhs.count != rhs.count { return lhs.count > rhs.count }
      return lhs.hashtag < rhs.hashtag
    }

    if hasHashPrefix {
      if let existingIndex = results.firstIndex(where: { $0.hashtag == token }) {
        let exact = results.remove(at: existingIndex)
        results.insert(exact, at: 0)
      } else {
        results.insert(HashtagSuggestion(hashtag: token, count: counts[token] ?? 0), at: 0)
      }
    }

    return Array(results.prefix(limit))
  }
}

/// The words the device indexes for each post, and how typed text asks for
/// them. Both sides go through `searchable(_:)`, so they always split alike.
enum PostSearchText {
  /// Posts a feed row can render. Voice posts are left out: their content is
  /// only the address of the recording. Direct messages are never indexed.
  static let kinds = [1, 1111] + LookupOnlyEventKind.all.filter {
    $0 != LookupOnlyEventKind.voiceMessage && $0 != LookupOnlyEventKind.voiceReply
  }

  /// A post's text, plus the text its kind keeps in tags: titles, a
  /// highlight's comment and a poll's options.
  static func indexedText(of event: Event) -> String {
    let tagTexts: [String] = event.tags.compactMap { tag in
      switch tag.id {
      case "title", "comment": tag.otherInformation.first
      case "option" where event.kind.integerValue == LookupOnlyEventKind.poll:
        tag.otherInformation.dropFirst().first
      default: nil
      }
    }
    return searchable(([event.content] + tagTexts).joined(separator: "\n"))
  }

  /// The FTS5 expression for typed text: every word, in any order, the last
  /// one possibly unfinished. Nil when there is too little to look for.
  static func matchExpression(for query: String) -> String? {
    let words = query.split(whereSeparator: \.isWhitespace)
      .map { searchable(String($0)).trimmingCharacters(in: .whitespaces) }
      .filter { $0.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) } }
    guard !words.isEmpty,
      words.count > 1 || words[0].count > 1 || words[0].unicodeScalars.contains(where: isUnspaced)
    else { return nil }
    // Quoted, a word is only text: nothing typed is read as FTS5 syntax.
    return words
      .map { "\"\($0.replacingOccurrences(of: "\"", with: "\"\""))\"" }
      .joined(separator: " ") + "*"
  }

  private static let nostrIdentifier = try! NSRegularExpression(
    pattern: "(?:nostr:)?(?:npub|note|nevent|nprofile|naddr)1[02-9ac-hj-np-z]{20,}",
    options: .caseInsensitive
  )
  /// A longer unbroken run of ASCII is embedded data, not a word or a link.
  private static let maximumASCIIRun = 200

  /// Leaves out Nostr identifiers, media addresses and embedded data, and puts each Chinese or
  /// Japanese character on its own: those scripts do not separate words with
  /// spaces, and the tokenizer would keep a whole sentence as one word.
  private static func searchable(_ text: String) -> String {
    var text = text
    if text.contains("1") {
      text = nostrIdentifier.stringByReplacingMatches(
        in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " "
      )
    }
    var result = ""
    for run in text.split(whereSeparator: \.isWhitespace) {
      let isASCII = run.utf8.allSatisfy { $0 < 0x80 }
      if isASCII, run.utf8.count > maximumASCIIRun || isMediaLink(run) { continue }
      if !result.isEmpty { result.append(" ") }
      if isASCII {
        result.append(contentsOf: run)
        continue
      }
      for scalar in run.unicodeScalars {
        if isUnspaced(scalar) {
          result.append(" ")
          result.unicodeScalars.append(scalar)
          result.append(" ")
        } else {
          result.unicodeScalars.append(scalar)
        }
      }
    }
    return result
  }

  /// A picture, video or sound shows in the post without its address, so a
  /// word found there (a media host's name) would look like a wrong result.
  private static func isMediaLink(_ run: Substring) -> Bool {
    guard run.lowercased().hasPrefix("http"), let url = URL(string: String(run)) else { return false }
    return mediaExtensions.contains(url.pathExtension.lowercased())
  }

  private static let mediaExtensions: Set<String> = [
    "jpg", "jpeg", "png", "gif", "webp", "avif", "heic", "svg",
    "mp4", "mov", "m4v", "webm", "m3u8", "mp3", "m4a", "ogg", "wav",
  ]

  /// Hiragana, katakana and Han characters.
  private static func isUnspaced(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF: true
    default: false
    }
  }
}

/// The full-text index over stored posts: an FTS5 table that keeps only the
/// index, not a second copy of the text. Its row ids are those of `events`.
enum PostSearchIndex {
  static func create(in db: Database) throws {
    // The trigger covers every way an event leaves the store: a deletion, a
    // newer version, pruning and Wipe Local Data.
    // Events stored before this index exists are added later, newest first,
    // by `indexOlderPosts`: a large store must not hold up the launch.
    try db.execute(sql: """
      CREATE VIRTUAL TABLE post_search USING fts5(
        text, content='', contentless_delete=1, tokenize='unicode61 remove_diacritics 2'
      );
      CREATE TRIGGER post_search_delete AFTER DELETE ON events BEGIN
        DELETE FROM post_search WHERE rowid = old.rowid;
      END;
      CREATE TABLE post_search_backfill(before_rowid INTEGER NOT NULL);
      INSERT INTO post_search_backfill SELECT MAX(rowid) + 1 FROM events HAVING COUNT(*) > 0;
      """)
  }

  static func insert(_ event: Event, rowID: Int64, in db: Database) throws {
    guard PostSearchText.kinds.contains(event.kind.integerValue) else { return }
    try insert(PostSearchText.indexedText(of: event), rowID: rowID, in: db)
  }

  static func insert(_ text: String, rowID: Int64, in db: Database) throws {
    guard !text.isEmpty else { return }
    try db.cachedStatement(sql: "INSERT INTO post_search(rowid, text) VALUES (?, ?)")
      .execute(arguments: [rowID, text])
  }
}

extension NostrEventStore {
  /// Where a page of results ended.
  struct PostSearchCursor: Equatable, Sendable {
    let createdAt: Int
    let id: String
  }

  struct PostSearchPage: Sendable {
    var items: [FeedItem] = []
    /// Nil after the last page.
    var next: PostSearchCursor?
    /// False while posts stored by an earlier version are still being added.
    var coversAllPosts = true
  }

  /// Stored posts with every word of `query`, newest first.
  func searchPosts(
    _ query: String, after cursor: PostSearchCursor? = nil, limit: Int = 40
  ) async throws -> PostSearchPage {
    guard limit > 0, let match = PostSearchText.matchExpression(for: query) else { return PostSearchPage() }
    var arguments: StatementArguments = [match]
    var continuation = ""
    if let cursor {
      continuation = "AND (events.created_at < ? OR (events.created_at = ? AND events.id > ?))"
      arguments += [cursor.createdAt, cursor.createdAt, cursor.id]
    }
    arguments += [limit]
    let sql = """
      SELECT events.id, events.created_at, events.json
      FROM post_search JOIN events ON events.rowid = post_search.rowid
      WHERE post_search MATCH ?
        AND (events.expires_at IS NULL OR events.expires_at > unixepoch()) \(continuation)
      ORDER BY events.created_at DESC, events.id ASC LIMIT ?
      """
    return try await writer.read { [arguments] db in
      let rows = try Row.fetchAll(db, sql: sql, arguments: arguments)
      let decoder = JSONDecoder()
      var page = PostSearchPage()
      page.items = rows.compactMap { row in
        let json: String = row["json"]
        guard let event = try? decoder.decode(Event.self, from: Data(json.utf8)) else { return nil }
        return FeedItem(networkEvent: event, includeReplies: true) ?? FeedItem(commentEvent: event)
      }
      if rows.count == limit, let last = rows.last {
        page.next = PostSearchCursor(createdAt: last["created_at"], id: last["id"])
      }
      page.coversAllPosts = try Bool.fetchOne(
        db, sql: "SELECT NOT EXISTS(SELECT 1 FROM post_search_backfill)"
      ) ?? true
      return page
    }
  }

  /// Adds the posts stored before the index existed, newest first, in small
  /// writes that let relay events through. Stops when cancelled and continues
  /// from there the next time; once finished it returns immediately.
  func indexOlderPosts(batchSize: Int = 500) async {
    do {
      while !Task.isCancelled, try await indexNextOlderPosts(batchSize: batchSize) {}
    } catch is CancellationError {
    } catch {
      print("[EventStore] Indexing older posts failed: \(error)")
    }
  }

  /// Returns whether more may be left.
  private func indexNextOlderPosts(batchSize: Int) async throws -> Bool {
    struct Post: Sendable {
      let rowID: Int64
      let id: String
      let text: String
    }
    let kinds = PostSearchText.kinds
    // Text is prepared in the read, so the write stays short.
    let posts: [Post]? = try await writer.read { db in
      guard let before = try Int64.fetchOne(db, sql: "SELECT MIN(before_rowid) FROM post_search_backfill")
      else { return nil }
      let decoder = JSONDecoder()
      // `+kind` keeps SQLite on the row id order instead of the kind index.
      return try Row.fetchAll(db, sql: """
        SELECT rowid, id, json FROM events
        WHERE rowid < ? AND +kind IN (\(kinds.map(String.init).joined(separator: ",")))
        ORDER BY rowid DESC LIMIT ?
        """, arguments: [before, batchSize]).map { row in
          let json: String = row["json"]
          let event = try? decoder.decode(Event.self, from: Data(json.utf8))
          return Post(rowID: row["rowid"], id: row["id"], text: event.map(PostSearchText.indexedText) ?? "")
        }
    }
    guard let posts else { return false }
    guard let last = posts.last else {
      try await writer.write { db in try db.execute(sql: "DELETE FROM post_search_backfill") }
      return false
    }
    try await writer.write { db in
      for post in posts {
        // Since the read, the event may have been deleted, its row id reused,
        // or the post indexed by an overlapping run.
        let isMissing = try Bool.fetchOne(db, sql: """
          SELECT EXISTS(SELECT 1 FROM events WHERE rowid = ? AND id = ?)
            AND NOT EXISTS(SELECT 1 FROM post_search WHERE rowid = ?)
          """, arguments: [post.rowID, post.id, post.rowID]) ?? false
        if isMissing { try PostSearchIndex.insert(post.text, rowID: post.rowID, in: db) }
      }
      try db.execute(
        sql: "UPDATE post_search_backfill SET before_rowid = MIN(before_rowid, ?)", arguments: [last.rowID]
      )
    }
    return true
  }
}
