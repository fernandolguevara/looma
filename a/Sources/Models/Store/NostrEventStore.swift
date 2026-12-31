// a

import Foundation
import GRDB
import NostrKit

/// Which events a store query returns, in NIP-01 terms. Tag conditions use
/// single-letter tag names, the ones relays index.
struct StoreFilter: Equatable, Sendable {
  var ids: [String]? = nil
  var authors: [String]? = nil
  var kinds: [Int]? = nil
  /// Tag name (one letter) to accepted values: `["e": [noteID]]`.
  var tags: [String: [String]] = [:]
  var since: Int? = nil
  var until: Int? = nil
  var limit: Int? = nil
}

/// The device's copy of signed Nostr events, in SQLite through GRDB.
///
/// The rules relays follow are applied here once, so every reader gets the
/// same answer (NIP-01, NIP-09):
/// - an event is kept once, by id, and only if its id and signature verify;
/// - a replaceable event (kinds 0, 3, 10000–19999) keeps only the newest per
///   author and kind, an addressable one (30000–39999) the newest per author,
///   kind and `d` tag; on equal times the lowest id wins;
/// - a deletion (kind 5) removes the author's events it names and keeps them
///   from coming back;
/// - ephemeral events (20000–29999) are never stored;
/// - follow lists (kind 3) are not stored either: each names hundreds of keys,
///   and what the app needs from them lives in `RContactList`.
///
/// Every single-letter tag is indexed with its event's kind, author and time,
/// so replies, mentions, hashtags and reactions are index lookups.
/// GRDB's database writers are safe to use from any thread.
final class NostrEventStore: @unchecked Sendable {
  static let shared = NostrEventStore.openDefault()

  let writer: any DatabaseWriter
  /// A read-only connection only the main thread uses. The pool's readers are
  /// shared with ingestion and lookups running at lower priority; a screen's
  /// synchronous read waiting for one of them is a priority inversion (the
  /// Thread Performance Checker reported it), so the main thread never asks
  /// the pool. Every other thread reads through the pool.
  private let mainThreadReader: any DatabaseReader

  /// The connection for a synchronous read on the calling thread.
  private var synchronousReader: any DatabaseReader {
    Thread.isMainThread ? mainThreadReader : writer
  }

  /// `mainThreadReader` defaults to `writer`, which is what an in-memory
  /// store (tests, the fallback) needs: a single connection.
  init(writer: any DatabaseWriter, mainThreadReader: (any DatabaseReader)? = nil) throws {
    self.writer = writer
    self.mainThreadReader = mainThreadReader ?? writer
    try Self.migrator.migrate(writer)
  }

  /// The app's store in Application Support. If it cannot be opened (a full
  /// disk, a damaged file), the app keeps working with a store in memory.
  private static func openDefault() -> NostrEventStore {
    do {
      let directory = try FileManager.default.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("EventStore", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      var configuration = Configuration()
      configuration.prepareDatabase { db in
        try db.execute(sql: "PRAGMA synchronous = NORMAL")
      }
      let path = directory.appendingPathComponent("events.sqlite").path
      let pool = try DatabasePool(path: path, configuration: configuration)
      // Opened once the pool has created the file in WAL mode, so the
      // read-only connection sees every committed write.
      var mainThreadConfiguration = Configuration()
      mainThreadConfiguration.readonly = true
      mainThreadConfiguration.label = "EventStore.mainThread"
      let mainThreadReader = try DatabaseQueue(path: path, configuration: mainThreadConfiguration)
      return try NostrEventStore(writer: pool, mainThreadReader: mainThreadReader)
    } catch {
      print("[EventStore] Using an in-memory store: \(error)")
      // An in-memory queue with the same schema cannot fail to open.
      return try! NostrEventStore(writer: DatabaseQueue())
    }
  }

  private static var migrator: DatabaseMigrator {
    var migrator = DatabaseMigrator()
    migrator.registerMigration("v1") { db in
      try db.execute(sql: """
        CREATE TABLE events(
          rowid INTEGER PRIMARY KEY,
          id TEXT NOT NULL UNIQUE,
          pubkey TEXT NOT NULL,
          kind INTEGER NOT NULL,
          created_at INTEGER NOT NULL,
          d_tag TEXT,
          json TEXT NOT NULL
        );
        CREATE INDEX events_author ON events(pubkey, kind, created_at DESC);
        CREATE INDEX events_kind ON events(kind, created_at DESC);
        CREATE INDEX events_coordinate ON events(pubkey, kind, d_tag) WHERE d_tag IS NOT NULL;
        CREATE TABLE tags(
          event INTEGER NOT NULL REFERENCES events(rowid) ON DELETE CASCADE,
          name TEXT NOT NULL,
          value TEXT NOT NULL,
          kind INTEGER NOT NULL,
          pubkey TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX tags_value ON tags(name, value, kind, created_at DESC);
        CREATE INDEX tags_event ON tags(event);
        CREATE TABLE deletions(
          event_id TEXT NOT NULL,
          pubkey TEXT NOT NULL,
          PRIMARY KEY(event_id, pubkey)
        ) WITHOUT ROWID;
        """)
    }
    migrator.registerMigration("own-reaction-backfill") { db in
      try db.execute(sql: """
        CREATE TABLE own_reaction_backfill(
          pubkey TEXT NOT NULL,
          relay_url TEXT NOT NULL,
          until_timestamp INTEGER,
          PRIMARY KEY(pubkey, relay_url)
        ) WITHOUT ROWID
        """)
    }
    migrator.registerMigration("event-source-relay") { db in
      try db.execute(sql: "ALTER TABLE events ADD COLUMN source_relay_url TEXT")
    }
    migrator.registerMigration("event-expiration") { db in
      try db.execute(sql: """
        ALTER TABLE events ADD COLUMN expires_at INTEGER;
        UPDATE events SET expires_at = (
          SELECT MIN(CAST(value AS INTEGER)) FROM tags WHERE event = events.rowid
            AND name = 'expiration' AND value <> '' AND value NOT GLOB '*[^0-9]*'
        ) WHERE rowid IN (SELECT event FROM tags WHERE name = 'expiration');
        """)
    }
    migrator.registerMigration("post-deletion-delivery") { db in
      try db.execute(sql: """
        CREATE TABLE post_publication_relays(
          event_id TEXT NOT NULL, relay_url TEXT NOT NULL, PRIMARY KEY(event_id, relay_url)
        ) WITHOUT ROWID;
        CREATE TABLE post_deletion_requests(
          event_id TEXT PRIMARY KEY, pubkey TEXT NOT NULL, json TEXT NOT NULL
        ) WITHOUT ROWID;
        CREATE TABLE pending_post_deletions(
          event_id TEXT NOT NULL REFERENCES post_deletion_requests(event_id) ON DELETE CASCADE,
          relay_url TEXT NOT NULL, PRIMARY KEY(event_id, relay_url)
        ) WITHOUT ROWID;
        """)
    }
    migrator.registerMigration("drop-follow-lists") { db in
      // Most tag rows belong to follow lists, so the others are copied out
      // instead of deleting millions of rows from two indexes. Foreign keys
      // are off during a migration: nothing cascades from `events`.
      try db.execute(sql: """
        CREATE TABLE kept_tags(
          event INTEGER NOT NULL REFERENCES events(rowid) ON DELETE CASCADE,
          name TEXT NOT NULL,
          value TEXT NOT NULL,
          kind INTEGER NOT NULL,
          pubkey TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        INSERT INTO kept_tags SELECT * FROM tags WHERE kind <> 3;
        DROP TABLE tags;
        ALTER TABLE kept_tags RENAME TO tags;
        CREATE INDEX tags_value ON tags(name, value, kind, created_at DESC);
        CREATE INDEX tags_event ON tags(event);
        DELETE FROM events WHERE kind = 3;
        """)
    }
    migrator.registerMigration("feed-text-hashtags") { db in
      try indexStoredFeedHashtags(
        where: "(instr(json, '#') > 0 OR instr(json, '$') > 0)", db: db
      )
    }
    // `#B&W` used to be indexed as `b`.
    migrator.registerMigration("feed-text-hashtags-ampersand") { db in
      try indexStoredFeedHashtags(
        where: "(instr(json, '#') > 0 OR instr(json, '$') > 0) AND instr(json, '&') > 0",
        db: db
      )
    }
    migrator.registerMigration("post-search") { db in try PostSearchIndex.create(in: db) }
    return migrator
  }

  /// Indexes again the hashtags written in the stored feed events that match
  /// `condition`.
  private static func indexStoredFeedHashtags(where condition: String, db: Database) throws {
    let kinds = TextNoteFeedPolicy.rawEventKinds.filter { !NIP18.repostKinds.contains($0) }
    let placeholders = Array(repeating: "?", count: kinds.count).joined(separator: ",")
    let rows = try Row.fetchCursor(db, sql: """
      SELECT rowid, kind, pubkey, created_at, json_extract(json, '$.content') AS content
      FROM events WHERE kind IN (\(placeholders)) AND \(condition) AND json_valid(json)
      """, arguments: StatementArguments(kinds))
    while let row = try rows.next() {
      guard let content: String = row["content"] else { continue }
      let rowID: Int64 = row["rowid"]
      try db.execute(
        sql: "DELETE FROM tags WHERE event = ? AND name = 'feed-hashtag'", arguments: [rowID]
      )
      try indexFeedHashtags(
        in: content, rowID: rowID, kind: row["kind"],
        pubkey: row["pubkey"], timestamp: row["created_at"], db: db
      )
    }
  }

  private static func indexFeedHashtags(
    in content: String, rowID: Int64, kind: Int, pubkey: String, timestamp: Int, db: Database
  ) throws {
    guard content.contains("#") || content.contains("$") else { return }
    for hashtag in NIP24.hashtagNames(in: content) {
      try db.execute(sql: """
        INSERT INTO tags(event, name, value, kind, pubkey, created_at)
        VALUES (?, 'feed-hashtag', ?, ?, ?, ?)
        """, arguments: [rowID, hashtag, kind, pubkey, timestamp])
    }
  }

  // MARK: Writing

  func ownReactionBackfillProgress(
    for source: OwnReactionBackfill.Source
  ) async throws -> OwnReactionBackfill.Progress {
    try await writer.read { db in
      guard let row = try Row.fetchOne(
        db,
        sql: "SELECT until_timestamp FROM own_reaction_backfill WHERE pubkey = ? AND relay_url = ?",
        arguments: [source.publicKey, source.relayURL.absoluteString]
      ) else { return .start }
      let until: Int? = row["until_timestamp"]
      return until.map(OwnReactionBackfill.Progress.through) ?? .finished
    }
  }

  /// A cursor only survives if the page was committed in the same transaction.
  func storeOwnReactionPage(
    _ events: [Event],
    from source: OwnReactionBackfill.Source,
    advancingTo progress: OwnReactionBackfill.Progress?
  ) async throws -> [Event] {
    let verified = Self.verified(events)
    guard verified.count == events.count,
      verified.allSatisfy({ $0.kind.integerValue == 7 && $0.publicKey == source.publicKey })
    else { throw OwnReactionBackfill.PageError.unverifiedReaction }
    return try await writer.write { db in
      let added = try verified.filter { try Self.insert($0, in: db) }
      if let progress {
        switch progress {
        case .start:
          break
        case .through, .finished:
          try db.execute(
            sql: """
              INSERT INTO own_reaction_backfill(pubkey, relay_url, until_timestamp) VALUES (?, ?, ?)
              ON CONFLICT(pubkey, relay_url) DO UPDATE SET until_timestamp = excluded.until_timestamp
              """,
            arguments: [source.publicKey, source.relayURL.absoluteString, progress.until]
          )
        }
      }
      return added
    }
  }

  /// Verifies and stores `events`, applying the replaceable, addressable and
  /// deletion rules. Returns the ids that were stored; an event that is
  /// invalid, already stored, older than the stored version or deleted is
  /// not. Verification runs before the write, off the caller's actor.
  @discardableResult
  func insert(_ events: [Event]) async throws -> [String] {
    try await insertDeliveries(events.map { Delivery(event: $0) })
  }

  struct Delivery {
    let event: Event
    var relayURL: URL? = nil
  }

  /// Records a directly observed relay alongside a verified original. A
  /// second delivery can fill in the source of an older cached event.
  @discardableResult
  func insertDeliveries(_ deliveries: [Delivery]) async throws -> [String] {
    var candidates: [String: Delivery] = [:]
    var candidateOrder: [String] = []
    for delivery in deliveries where Self.isStored(delivery.event.kind.integerValue) {
      let id = delivery.event.id
      if let previous = candidates[id] {
        if previous.relayURL == nil, delivery.relayURL != nil,
          NostrEventVerifier.shared.isValid(delivery.event)
        {
          candidates[id] = delivery
        }
      } else {
        candidateOrder.append(id)
        candidates[id] = delivery
      }
    }
    let candidateIDs = candidateOrder
    guard !candidateIDs.isEmpty else { return [] }

    // Skip cached events unless a verified delivery can fill a missing source.
    let known = try await writer.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT id, source_relay_url IS NOT NULL AS has_source FROM events
          WHERE id IN (\(Array(repeating: "?", count: candidateIDs.count).joined(separator: ",")))
          """,
        arguments: StatementArguments(candidateIDs)
      )
      return Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as String, $0["has_source"] as Bool) })
    }
    let pending = candidateIDs.compactMap { candidates[$0] }.filter {
      known[$0.event.id] == nil || (known[$0.event.id] == false && $0.relayURL != nil)
    }
    let verified = Self.verified(pending.map(\.event))
    guard !verified.isEmpty else { return [] }
    let sourceURLs = candidates.compactMapValues(\.relayURL)
    return try await writer.write { db in
      var added: [String] = []
      for event in verified {
        let source = sourceURLs[event.id].flatMap(NIP18.shareableRelayURL)?.absoluteString
        if known[event.id] == nil, try Self.insert(event, sourceRelayURL: source, in: db) {
          added.append(event.id)
        } else if let source {
          try db.execute(
            sql: "UPDATE events SET source_relay_url = ? WHERE id = ? AND source_relay_url IS NULL",
            arguments: [source, event.id]
          )
        }
      }
      return added
    }
  }

  /// The events whose id and signature verify, checked on every core. Events
  /// the relay connections already verified only have their id recomputed.
  private static func verified(_ events: [Event]) -> [Event] {
    let verifier = NostrEventVerifier.shared
    guard events.count > 1 else {
      return events.filter { verifier.isValid($0) }
    }
    let valid = UnsafeMutableBufferPointer<Bool>.allocate(capacity: events.count)
    valid.initialize(repeating: false)
    defer { valid.deallocate() }
    DispatchQueue.concurrentPerform(iterations: events.count) { index in
      valid[index] = verifier.isValid(events[index])
    }
    return events.indices.compactMap { valid[$0] ? events[$0] : nil }
  }

  private static func isEphemeral(_ kind: Int) -> Bool { (20_000..<30_000).contains(kind) }
  private static func isStored(_ kind: Int) -> Bool { !isEphemeral(kind) && kind != 3 }
  private static func isReplaceable(_ kind: Int) -> Bool {
    kind == 0 || kind == 3 || (10_000..<20_000).contains(kind)
  }
  private static func isAddressable(_ kind: Int) -> Bool { (30_000..<40_000).contains(kind) }

  private static func dTag(of event: Event) -> String? {
    guard isAddressable(event.kind.integerValue) else { return nil }
    return event.tags.first(where: { $0.id == "d" })?.otherInformation.first ?? ""
  }

  /// NIP-01: the newer event wins; on equal times, the lowest id.
  private static func supersedes(
    _ event: Event, createdAt: Int, id: String
  ) -> Bool {
    let time = event.createdAt.timestamp
    return time > createdAt || (time == createdAt && event.id < id)
  }

  private static func insert(_ event: Event, sourceRelayURL: String? = nil, in db: Database) throws -> Bool {
    let kind = event.kind.integerValue
    let pubkey = event.publicKey.lowercased()

    if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM events WHERE id = ?)", arguments: [event.id]) == true {
      return false
    }
    if try Bool.fetchOne(
      db,
      sql: "SELECT EXISTS(SELECT 1 FROM deletions WHERE event_id = ? AND pubkey = ?)",
      arguments: [event.id, pubkey]
    ) == true {
      return false
    }

    let dTag = dTag(of: event)
    if isReplaceable(kind) || dTag != nil {
      let current = try Row.fetchAll(
        db,
        sql: dTag == nil
          ? "SELECT rowid, id, created_at FROM events WHERE pubkey = ? AND kind = ?"
          : "SELECT rowid, id, created_at FROM events WHERE pubkey = ? AND kind = ? AND d_tag = ?",
        arguments: dTag == nil ? [pubkey, kind] : [pubkey, kind, dTag]
      )
      for row in current {
        let rowID: Int64 = row["rowid"]
        guard supersedes(event, createdAt: row["created_at"], id: row["id"]) else { return false }
        try db.execute(sql: "DELETE FROM events WHERE rowid = ?", arguments: [rowID])
      }
    }

    let json = String(data: try JSONEncoder().encode(event), encoding: .utf8) ?? ""
    try db.execute(
      sql: """
        INSERT INTO events(id, pubkey, kind, created_at, d_tag, json, source_relay_url, expires_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        """,
      arguments: [
        event.id, pubkey, kind, event.createdAt.timestamp, dTag, json, sourceRelayURL,
        NIP40.timestamp(of: event),
      ]
    )
    let rowID = db.lastInsertedRowID
    let insertTag = try db.cachedStatement(sql: """
      INSERT INTO tags(event, name, value, kind, pubkey, created_at) VALUES (?, ?, ?, ?, ?, ?)
      """)
    for tag in event.tags where tag.id.count == 1 {
      guard let value = tag.otherInformation.first else { continue }
      // Hashtags are compared without case (NIP-24 asks for lowercase).
      let indexedValue = tag.id == "t" ? value.lowercased() : value
      try insertTag.execute(arguments: [rowID, tag.id, indexedValue, kind, pubkey, event.createdAt.timestamp])
    }
    if TextNoteFeedPolicy.rawEventKinds.contains(kind), !NIP18.repostKinds.contains(kind) {
      try indexFeedHashtags(
        in: event.content, rowID: rowID, kind: kind,
        pubkey: pubkey, timestamp: event.createdAt.timestamp, db: db
      )
    }
    try PostSearchIndex.insert(event, rowID: rowID, in: db)

    if kind == 5 {
      // NIP-09: only the author's own events are deleted.
      for tag in event.tags where tag.id == "e" {
        guard let deletedID = tag.otherInformation.first else { continue }
        try db.execute(
          sql: "INSERT OR IGNORE INTO deletions(event_id, pubkey) VALUES (?, ?)",
          arguments: [deletedID, pubkey]
        )
        try db.execute(
          sql: "DELETE FROM events WHERE id = ? AND pubkey = ?",
          arguments: [deletedID, pubkey]
        )
      }
    }
    return true
  }

  // MARK: Retention

  /// Events of other people older than this are pruned.
  static let retention: TimeInterval = 30 * 24 * 60 * 60
  private static let lastPrunedDefaultsKey = "eventStore.lastPrunedAt"

  /// Removes events older than `cutoff`, except the ones `keepingAuthors`
  /// wrote, the gift wraps addressed to them, and every replaceable and
  /// addressable event (only their newest version is kept anyway). Deletion
  /// records stay, so a deleted event never comes back. Returns how many events were removed.
  @discardableResult
  func prune(before cutoff: Date, keepingAuthors authors: Set<String>) async throws -> Int {
    let kept = authors.map { $0.lowercased() }
    return try await writer.write { db in
      var arguments = StatementArguments([Int(cutoff.timeIntervalSince1970)])
      arguments += StatementArguments(kept)
      // Gift wraps (kind 1059) are signed by throwaway keys, so a wrap sent
      // to a kept key is kept by its `p` tag: it is that account's inbox.
      arguments += StatementArguments(kept)
      let placeholders = Array(repeating: "?", count: kept.count).joined(separator: ",")
      let keptAuthors = kept.isEmpty
        ? ""
        : """
          AND pubkey NOT IN (\(placeholders))
          AND NOT (kind = 1059 AND rowid IN (
            SELECT event FROM tags WHERE name = 'p' AND value IN (\(placeholders))
          ))
          """
      try db.execute(sql: """
        DELETE FROM events
        WHERE created_at < ?
          AND kind <> 0
          AND NOT (kind BETWEEN 10000 AND 19999)
          AND NOT (kind BETWEEN 30000 AND 39999)
          \(keptAuthors)
        """, arguments: arguments)
      return db.changesCount
    }
  }

  /// Prunes at most once a day, keeping `retention` of other people's events.
  func pruneIfDue(keepingAuthors authors: Set<String>, now: Date = Date()) async {
    await compactIfMostlyFree()
    let defaults = UserDefaults.standard
    if let last = defaults.object(forKey: Self.lastPrunedDefaultsKey) as? Date,
      now.timeIntervalSince(last) < 24 * 60 * 60
    {
      return
    }
    do {
      try await prune(before: now.addingTimeInterval(-Self.retention), keepingAuthors: authors)
      defaults.set(now, forKey: Self.lastPrunedDefaultsKey)
    } catch {
      print("[EventStore] Pruning failed: \(error)")
    }
  }

  /// SQLite keeps the pages of deleted rows. Once they are most of the file,
  /// it is rewritten so the space goes back to the device.
  private func compactIfMostlyFree() async {
    do {
      try await writer.writeWithoutTransaction { db in
        let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
        let free = try Int.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0
        guard free > pages / 2 else { return }
        try db.execute(sql: "VACUUM")
        try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
      }
    } catch {
      print("[EventStore] Compacting failed: \(error)")
    }
  }

  /// Removes every stored event and deletion record, for Wipe Local Data.
  func removeAll() async throws {
    try await writer.write { db in
      try db.execute(sql: """
        DELETE FROM tags; DELETE FROM events; DELETE FROM deletions; DELETE FROM own_reaction_backfill;
        DELETE FROM pending_post_deletions; DELETE FROM post_deletion_requests; DELETE FROM post_publication_relays;
        DELETE FROM post_search_backfill;
        """)
    }
  }

  /// Records an actual relay acknowledgement. A late acknowledgement for a
  /// deleted post adds that destination to the existing signed request.
  func recordPostPublication(eventID: String, relayURL: URL) async throws -> Bool {
    let address = PublishedRelayListPolicy.normalizedString(relayURL)
    return try await writer.write { db in
      try db.execute(
        sql: "INSERT OR IGNORE INTO post_publication_relays VALUES (?, ?)",
        arguments: [eventID, address]
      )
      guard db.changesCount > 0 else { return false }
      try db.execute(sql: """
        INSERT OR IGNORE INTO pending_post_deletions
        SELECT event_id, ? FROM post_deletion_requests WHERE event_id = ?
        """, arguments: [address, eventID])
      return db.changesCount > 0
    }
  }

  func queuePostDeletion(_ request: Event, target: NostrEventReference, legacyRelayURLs: [URL]) async throws -> Int {
    guard NIP09.matches(request, target: target), NostrEventVerifier.shared.isValid(request)
    else { throw NIP09.DeletionError.unavailable }
    let json = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
    return try await writer.write { db in
      guard let row = try Row.fetchOne(
        db, sql: "SELECT kind, pubkey, source_relay_url FROM events WHERE id = ?",
        arguments: [target.id]
      ), row["pubkey"] as String == request.publicKey, row["kind"] as Int == target.kind
      else { throw NIP09.DeletionError.unavailable }
      var destinations = try String.fetchAll(
        db, sql: "SELECT relay_url FROM post_publication_relays WHERE event_id = ?",
        arguments: [target.id]
      )
      if destinations.isEmpty {
        destinations = legacyRelayURLs.map(PublishedRelayListPolicy.normalizedString)
        if let source: String = row["source_relay_url"], let url = URL(string: source) {
          destinations.append(PublishedRelayListPolicy.normalizedString(url))
        }
      }
      let unique = Set(destinations)
      guard !unique.isEmpty else { throw NIP09.DeletionError.noRelays }
      try db.execute(sql: "INSERT INTO post_deletion_requests VALUES (?, ?, ?)",
                     arguments: [target.id, request.publicKey, json])
      for address in unique {
        try db.execute(sql: "INSERT INTO pending_post_deletions VALUES (?, ?)", arguments: [target.id, address])
      }
      _ = try Self.insert(request, in: db)
      return unique.count
    }
  }

  struct PostDeletionDelivery {
    let targetID: String
    let relayURL: URL
    let request: Event
  }

  func pendingPostDeletions(author: String, targetID: String? = nil) async throws -> [PostDeletionDelivery] {
    try await writer.read { db in
      let rows = try Row.fetchAll(db, sql: """
        SELECT pending.event_id, pending.relay_url, requests.json FROM pending_post_deletions pending
        JOIN post_deletion_requests requests USING (event_id)
        WHERE requests.pubkey = ? AND (? IS NULL OR pending.event_id = ?)
        ORDER BY pending.event_id, pending.relay_url
        """, arguments: [author, targetID, targetID])
      let decoder = JSONDecoder()
      return try rows.compactMap { row in
        guard let relayURL = URL(string: row["relay_url"]) else { return nil }
        let json: String = row["json"]
        return PostDeletionDelivery(targetID: row["event_id"], relayURL: relayURL,
                                    request: try decoder.decode(Event.self, from: Data(json.utf8)))
      }
    }
  }

  func confirmPostDeletion(_ delivery: PostDeletionDelivery) async throws {
    try await writer.write { db in
      try db.execute(sql: "DELETE FROM pending_post_deletions WHERE event_id = ? AND relay_url = ?",
                     arguments: [delivery.targetID, delivery.relayURL.absoluteString])
    }
  }

  // MARK: Reading

  /// Which notes and reposts a feed page may hold. A note or repost matches
  /// when its author is in `authors`, when it is a repost of someone in
  /// `repostedAuthors` (its `p` tag, NIP-18), or when it has one of
  /// `hashtags`; with none of the three, every note and repost matches.
  struct FeedEventQuery: Equatable, Sendable {
    var authors: [String]? = nil
    var repostedAuthors: [String]? = nil
    var hashtags: [String]? = nil
    var includesReplies = false
    var repostsOnly = false
    var until: Int
    var limit: Int
  }

  /// Supported posts and reposts for a feed page, newest first.
  /// Call from a background task for interactive feed pagination.
  func feedEventsNow(_ query: FeedEventQuery) -> [Event] {
    guard query.limit > 0 else { return [] }
    let feedKinds = query.repostsOnly
      ? NIP18.repostKinds
      : query.includesReplies ? TextNoteFeedPolicy.rawEventKinds : TextNoteFeedPolicy.homeRawEventKinds

    func list(_ count: Int) -> String {
      Array(repeating: "?", count: count).joined(separator: ",")
    }

    let kindFilter = "kind IN (\(list(feedKinds.count))) AND created_at <= ?"
    let bounds = StatementArguments(feedKinds + [query.until])
    let scoped = query.authors != nil || query.repostedAuthors != nil || query.hashtags != nil
    if !scoped {
      return (try? synchronousReader.read { db in
        try Self.events(db, sql: """
          SELECT json FROM events WHERE \(kindFilter) AND (expires_at IS NULL OR expires_at > unixepoch())
          ORDER BY created_at DESC, id ASC LIMIT ?
          """, arguments: bounds + [query.limit])
      }) ?? []
    }

    var matches: [String] = []
    var arguments = StatementArguments()
    if let authors = query.authors?.map({ $0.lowercased() }), !authors.isEmpty {
      matches.append("""
        SELECT rowid, created_at FROM events WHERE pubkey IN (\(list(authors.count))) AND \(kindFilter)
        """)
      arguments += StatementArguments(authors) + bounds
    }
    if let reposted = query.repostedAuthors?.map({ $0.lowercased() }), !reposted.isEmpty {
      matches.append("""
        SELECT DISTINCT event, created_at FROM tags
        WHERE name = 'p' AND value IN (\(list(reposted.count)))
          AND kind IN (\(list(NIP18.repostKinds.count))) AND created_at <= ?
        """)
      arguments += StatementArguments(reposted) + StatementArguments(NIP18.repostKinds + [query.until])
    }
    if let hashtags = query.hashtags?.map({ $0.lowercased() }), !hashtags.isEmpty {
      matches.append("""
        SELECT DISTINCT event, created_at FROM tags
        WHERE name IN ('t', 'feed-hashtag') AND value IN (\(list(hashtags.count))) AND \(kindFilter)
        """)
      arguments += StatementArguments(hashtags) + bounds
    }
    guard !matches.isEmpty else { return [] }
    arguments += [query.limit, query.limit]

    // Resolve scope membership through the author and tag indexes before
    // reading event rows. Include all matches at the boundary second so
    // ordering by id selects the same rows when timestamps tie.
    return (try? synchronousReader.read { db in
      try Self.events(db, sql: """
        WITH matches(event, created_at) AS MATERIALIZED (
          \(matches.joined(separator: " UNION "))
        ), available AS MATERIALIZED (
          SELECT matches.event, matches.created_at FROM matches JOIN events ON events.rowid = matches.event
          WHERE events.expires_at IS NULL OR events.expires_at > unixepoch()
        ), recent AS (
          SELECT created_at FROM available ORDER BY created_at DESC LIMIT ?
        )
        SELECT events.json
        FROM available JOIN events ON events.rowid = available.event
        WHERE available.created_at >= (SELECT MIN(created_at) FROM recent)
        ORDER BY available.created_at DESC, events.id ASC LIMIT ?
        """, arguments: arguments)
    }) ?? []
  }

  /// For a synchronous read during layout or from a cache method. Indexed
  /// lookups take well under a millisecond; anything larger should use the
  /// async reads.
  /// Whether the store holds this event with this kind, without reading it.
  func hasEvent(id: String, kind: Int) async -> Bool {
    let exists = try? await writer.read { db in
      try Bool.fetchOne(
        db,
        sql: "SELECT EXISTS(SELECT 1 FROM events WHERE id = ? AND kind = ?)",
        arguments: [id, kind]
      )
    }
    return exists == true
  }

  /// The id, author (lowercased) and time of a stored event, read without
  /// decoding it.
  struct EventSummary: Equatable, Sendable {
    let id: String
    let pubkey: String
    let createdAt: Int
  }

  /// The newest events of these kinds, optionally by these authors, without
  /// reading their content: enough to collect ids or keys.
  func recentEventSummariesNow(
    kinds: [Int],
    authors: [String]? = nil,
    limit: Int
  ) -> [EventSummary] {
    guard !kinds.isEmpty, limit > 0 else { return [] }
    var conditions = ["kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))"]
    var arguments = StatementArguments(kinds)
    if let authors {
      guard !authors.isEmpty else { return [] }
      conditions.append("pubkey IN (\(Array(repeating: "?", count: authors.count).joined(separator: ",")))")
      arguments += StatementArguments(authors.map { $0.lowercased() })
    }
    arguments += [limit]
    let sql = """
      SELECT id, pubkey, created_at FROM events
      WHERE \(conditions.joined(separator: " AND "))
      ORDER BY created_at DESC, id ASC LIMIT ?
      """
    return (try? synchronousReader.read { db in
      try Row.fetchAll(db, sql: sql, arguments: arguments).map {
        EventSummary(id: $0["id"], pubkey: $0["pubkey"], createdAt: $0["created_at"])
      }
    }) ?? []
  }

  /// The ids of the stored profile events (kind 0) of these keys.
  func profileEventIDsNow(publicKeys: Set<String>) -> Set<String> {
    Set(
      recentEventSummariesNow(
        kinds: [0], authors: Array(publicKeys), limit: publicKeys.count
      ).map(\.id)
    )
  }

  /// The values of one single-letter tag on the newest `limit` events of
  /// these kinds, with the id of the event carrying each (`t` values are
  /// lowercased, as stored).
  func recentTagValuesNow(
    name: String,
    kinds: [Int],
    limit: Int
  ) -> [(eventID: String, value: String)] {
    guard !kinds.isEmpty, limit > 0 else { return [] }
    var arguments = StatementArguments(kinds)
    arguments += [limit, name]
    // SQLite can reorder an inner join and scan every tag with this name.
    // CROSS JOIN keeps the limited events first so tags_event serves each lookup.
    let sql = """
      SELECT recent.id, tags.value FROM (
        SELECT rowid, id FROM events
        WHERE kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))
        ORDER BY created_at DESC, id ASC LIMIT ?
      ) AS recent
      CROSS JOIN tags ON tags.event = recent.rowid
      WHERE tags.name = ?
      """
    return (try? synchronousReader.read { db in
      try Row.fetchAll(db, sql: sql, arguments: arguments).map {
        (eventID: $0[0] as String, value: $0[1] as String)
      }
    }) ?? []
  }

  func eventNow(id: String) -> Event? {
    try? synchronousReader.read { db in
      try Self.events(
        db, sql: "SELECT json FROM events WHERE id = ? AND (expires_at IS NULL OR expires_at > unixepoch())",
        arguments: [id]
      ).first
    }
  }

  /// The ids of the events that match `filter`, newest first, without
  /// reading the events themselves.
  func eventIDsNow(matching filter: StoreFilter) -> [String] {
    (try? synchronousReader.read { db in
      let (whereSQL, arguments) = Self.whereClause(filter)
      var sql = "SELECT id FROM events \(whereSQL) ORDER BY created_at DESC, id ASC"
      var allArguments = arguments
      if let limit = filter.limit {
        sql += " LIMIT ?"
        allArguments += [limit]
      }
      return try String.fetchAll(db, sql: sql, arguments: allArguments)
    }) ?? []
  }

  /// The synchronous form of `events(matching:)`, for small indexed reads.
  func eventsNow(matching filter: StoreFilter) -> [Event] {
    (try? synchronousReader.read { db in try Self.fetch(filter, in: db) }) ?? []
  }

  func event(id: String) async throws -> Event? {
    try await writer.read { db in
      try Self.events(
        db, sql: "SELECT json FROM events WHERE id = ? AND (expires_at IS NULL OR expires_at > unixepoch())",
        arguments: [id]
      ).first
    }
  }

  /// Evidence review can inspect the retained signed bytes of an expired
  /// event. Normal event readers continue to exclude it.
  func moderationEvidence(for reference: NostrEventReference) async throws -> Event? {
    guard let author = reference.publicKey else { return nil }
    let event: Event? = try await writer.read { db in
      try Self.events(db, sql: "SELECT json FROM events WHERE id = ? AND pubkey = ?",
                      arguments: [reference.id, author.lowercased()]).first
    }
    guard let event, EmbeddedEventLookup.matches(event, reference),
      NostrEventVerifier.shared.isValid(event) else { return nil }
    return event
  }

  func deletedAuthorsNow(for ids: Set<String>) -> [String: Set<String>] {
    guard !ids.isEmpty else { return [:] }
    return (try? writer.read { db in
      let rows = try Row.fetchAll(db, sql: """
        SELECT event_id, pubkey FROM deletions WHERE event_id IN (\(ids.map { _ in "?" }.joined(separator: ",")))
        """, arguments: StatementArguments(ids))
      var authors: [String: Set<String>] = [:]
      for row in rows {
        authors[row["event_id"], default: []].insert(row["pubkey"])
      }
      return authors
    }) ?? [:]
  }

  func isExpired(_ reference: NostrEventReference) async -> Bool {
    (try? await writer.read { db in
      try Bool.fetchOne(db, sql: """
        SELECT EXISTS(SELECT 1 FROM events WHERE id = ? AND expires_at <= unixepoch()
          AND (? IS NULL OR pubkey = ?) AND (? IS NULL OR kind = ?))
        """, arguments: [
          reference.id, reference.publicKey, reference.publicKey?.lowercased(), reference.kind, reference.kind,
        ]) ?? false
    }) ?? false
  }

  func sourceRelayURL(eventID: String) async -> URL? {
    let address = try? await writer.read { db in
      try String.fetchOne(
        db, sql: "SELECT source_relay_url FROM events WHERE id = ?", arguments: [eventID]
      )
    }
    return address.flatMap(URL.init(string:))
  }

  /// Reconstitutes a signed original from a repost. The normal store write
  /// enforces known deletions before the recovered event can be displayed.
  func recoverOriginal(matching reference: NostrEventReference, from copies: [Event]? = nil) async throws -> Event? {
    let reposts: [Event]
    if let copies {
      reposts = copies
    } else {
      reposts = try await events(matching: StoreFilter(kinds: NIP18.repostKinds, tags: ["e": [reference.id]]))
    }
    guard let original = reposts.lazy.compactMap({
      NIP18.recoveredOriginal(from: $0, matching: reference)
    }).first else { return nil }
    try await insert([original])
    return try await event(id: original.id)
  }

  /// Events that match `filter`, newest first (equal times by id).
  func events(matching filter: StoreFilter) async throws -> [Event] {
    try await writer.read { db in try Self.fetch(filter, in: db) }
  }

  /// How many events match `filter`, without reading them.
  func count(matching filter: StoreFilter) async throws -> Int {
    try await writer.read { db in
      let (whereSQL, arguments) = Self.whereClause(filter)
      return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM events \(whereSQL)", arguments: arguments) ?? 0
    }
  }

  /// The events that match `filter` now and after every change to the
  /// store: a subscription to the device's own relay.
  func observe(_ filter: StoreFilter) -> AsyncValueObservation<[Event]> {
    ValueObservation
      .tracking { db in try Self.fetch(filter, in: db) }
      .values(in: writer)
  }

  private static func fetch(_ filter: StoreFilter, in db: Database) throws -> [Event] {
    let (whereSQL, arguments) = whereClause(filter)
    var sql = "SELECT json FROM events \(whereSQL) ORDER BY created_at DESC, id ASC"
    var allArguments = arguments
    if let limit = filter.limit {
      sql += " LIMIT ?"
      allArguments += [limit]
    }
    return try events(db, sql: sql, arguments: allArguments)
  }

  private static func whereClause(_ filter: StoreFilter) -> (String, StatementArguments) {
    var conditions = ["(expires_at IS NULL OR expires_at > unixepoch())"]
    var arguments = StatementArguments()

    func list(_ values: [String]) -> String {
      Array(repeating: "?", count: values.count).joined(separator: ",")
    }

    if let ids = filter.ids {
      conditions.append("id IN (\(list(ids)))")
      arguments += StatementArguments(ids)
    }
    if let authors = filter.authors {
      let lowercased = authors.map { $0.lowercased() }
      conditions.append("pubkey IN (\(list(lowercased)))")
      arguments += StatementArguments(lowercased)
    }
    if let kinds = filter.kinds {
      conditions.append("kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))")
      arguments += StatementArguments(kinds)
    }
    for (name, values) in filter.tags.sorted(by: { $0.key < $1.key }) {
      let indexedValues = name == "t" ? values.map { $0.lowercased() } : values
      conditions.append("""
        rowid IN (SELECT event FROM tags WHERE name = ? AND value IN (\(list(indexedValues))))
        """)
      arguments += [name]
      arguments += StatementArguments(indexedValues)
    }
    if let since = filter.since {
      conditions.append("created_at >= ?")
      arguments += [since]
    }
    if let until = filter.until {
      conditions.append("created_at <= ?")
      arguments += [until]
    }
    let whereSQL = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
    return (whereSQL, arguments)
  }

  private static func events(_ db: Database, sql: String, arguments: StatementArguments) throws -> [Event] {
    let decoder = JSONDecoder()
    return try String.fetchAll(db, sql: sql, arguments: arguments).compactMap {
      try? decoder.decode(Event.self, from: Data($0.utf8))
    }
  }
}
