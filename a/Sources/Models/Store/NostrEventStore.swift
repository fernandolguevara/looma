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
/// - ephemeral events (20000–29999) are never stored.
///
/// Every single-letter tag is indexed with its event's kind, author and time,
/// so replies, mentions, hashtags and reactions are index lookups.
/// GRDB's database writers are safe to use from any thread.
final class NostrEventStore: @unchecked Sendable {
  static let shared = NostrEventStore.openDefault()

  private let writer: any DatabaseWriter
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
    return migrator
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
    var seen = Set<String>()
    let candidates = events.filter {
      !Self.isEphemeral($0.kind.integerValue) && seen.insert($0.id).inserted
    }
    guard !candidates.isEmpty else { return [] }

    // The same event arrives from several relays: skip the ones already
    // stored before paying for their signatures.
    let candidateIDs = candidates.map(\.id)
    let known = try await writer.read { db in
      Set(try String.fetchAll(
        db,
        sql: "SELECT id FROM events WHERE id IN (\(Array(repeating: "?", count: candidateIDs.count).joined(separator: ",")))",
        arguments: StatementArguments(candidateIDs)
      ))
    }
    let verified = Self.verified(candidates.filter { !known.contains($0.id) })
    guard !verified.isEmpty else { return [] }
    return try await writer.write { db in
      try verified.compactMap { try Self.insert($0, in: db) ? $0.id : nil }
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

  private static func insert(_ event: Event, in db: Database) throws -> Bool {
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
      sql: "INSERT INTO events(id, pubkey, kind, created_at, d_tag, json) VALUES (?, ?, ?, ?, ?, ?)",
      arguments: [event.id, pubkey, kind, event.createdAt.timestamp, dTag, json]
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
          AND kind NOT IN (0, 3)
          AND NOT (kind BETWEEN 10000 AND 19999)
          AND NOT (kind BETWEEN 30000 AND 39999)
          \(keptAuthors)
        """, arguments: arguments)
      return db.changesCount
    }
  }

  /// Prunes at most once a day, keeping `retention` of other people's events.
  func pruneIfDue(keepingAuthors authors: Set<String>, now: Date = Date()) async {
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

  /// Removes every stored event and deletion record, for Wipe Local Data.
  func removeAll() async throws {
    try await writer.write { db in
      try db.execute(sql: "DELETE FROM tags; DELETE FROM events; DELETE FROM deletions; DELETE FROM own_reaction_backfill")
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
    var until: Int
    var limit: Int
  }

  /// Notes (kind 1) and reposts (kind 6) for a feed page, newest first, read
  /// synchronously because feed pages are read during layout like the
  /// SwiftData cache they replace.
  func feedEventsNow(_ query: FeedEventQuery) -> [Event] {
    var alternatives: [String] = []
    var arguments = StatementArguments([query.until])

    func list(_ count: Int) -> String {
      Array(repeating: "?", count: count).joined(separator: ",")
    }

    if let authors = query.authors?.map({ $0.lowercased() }), !authors.isEmpty {
      alternatives.append("pubkey IN (\(list(authors.count)))")
      arguments += StatementArguments(authors)
    }
    if let reposted = query.repostedAuthors?.map({ $0.lowercased() }), !reposted.isEmpty {
      alternatives.append("""
        (kind = 6 AND rowid IN (SELECT event FROM tags WHERE name = 'p' AND value IN (\(list(reposted.count)))))
        """)
      arguments += StatementArguments(reposted)
    }
    if let hashtags = query.hashtags?.map({ $0.lowercased() }), !hashtags.isEmpty {
      alternatives.append("rowid IN (SELECT event FROM tags WHERE name = 't' AND value IN (\(list(hashtags.count))))")
      arguments += StatementArguments(hashtags)
    }
    let scoped = query.authors != nil || query.repostedAuthors != nil || query.hashtags != nil
    // A scope that names no one and nothing selects nothing.
    guard !scoped || !alternatives.isEmpty else { return [] }
    let scopeSQL = alternatives.isEmpty ? "" : "AND (" + alternatives.joined(separator: " OR ") + ")"
    arguments += [query.limit]
    return (try? synchronousReader.read { db in
      try Self.events(db, sql: """
        SELECT json FROM events
        WHERE kind IN (1, 6) AND created_at <= ? \(scopeSQL)
        ORDER BY created_at DESC, id ASC LIMIT ?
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
    let sql = """
      SELECT recent.id, tags.value FROM (
        SELECT rowid, id FROM events
        WHERE kind IN (\(Array(repeating: "?", count: kinds.count).joined(separator: ",")))
        ORDER BY created_at DESC, id ASC LIMIT ?
      ) AS recent
      JOIN tags ON tags.event = recent.rowid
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
      try Self.events(db, sql: "SELECT json FROM events WHERE id = ?", arguments: [id]).first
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
      try Self.events(db, sql: "SELECT json FROM events WHERE id = ?", arguments: [id]).first
    }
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
    var conditions: [String] = []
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
