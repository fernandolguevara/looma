import Foundation
import GRDB
import SwiftData
import XCTest

/// Benchmark spike for the event store engine (stage 3 of
/// docs/implementation-plans/local-relay.md): the same generated events and
/// the same questions, answered by SwiftData and by SQLite through GRDB.
///
/// It is opt-in because loading 100,000 events takes minutes. It runs only
/// when `build/run-event-store-benchmark` exists in the repository, and it
/// writes its table to `build/event-store-benchmark.md` (both ignored by Git).
/// Debug builds and the simulator flatter neither engine in particular, but
/// absolute numbers on an iPhone will be slower.
final class EventStoreBenchmarkTests: XCTestCase {
  private static let eventCount = 100_000
  private static let authorCount = 2_000
  private static let queryRuns = 15

  private static var repositoryURL: URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  }

  @MainActor
  func testCompareSwiftDataAndSQLite() throws {
    let buildURL = Self.repositoryURL.appendingPathComponent("build")
    try XCTSkipUnless(
      FileManager.default.fileExists(atPath: buildURL.appendingPathComponent("run-event-store-benchmark").path),
      "Opt-in: create build/run-event-store-benchmark to run the event store benchmark."
    )

    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("event-store-benchmark-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let dataset = BenchDataset(eventCount: Self.eventCount, authorCount: Self.authorCount)
    let questions = BenchQuestions(dataset: dataset)
    let extra = BenchDataset.extraBatch(after: dataset, count: 1_000)

    let sqliteURL = directory.appendingPathComponent("events.sqlite")
    let swiftDataURL = directory.appendingPathComponent("events.store")

    var results: [BenchResult] = []

    // SQLite through GRDB.
    var sqlite: SQLiteBenchStore? = try SQLiteBenchStore(url: sqliteURL)
    let sqliteLoad = try Self.time {
      for batch in dataset.events.chunked(into: 1_000) { try sqlite!.insert(batch) }
    }
    let sqliteAnswers = try questions.answer(with: sqlite!)
    let sqliteTimes = try questions.time(with: sqlite!, runs: Self.queryRuns)
    let sqliteInsert = try Self.median(runs: 5) { index in
      try sqlite!.insert(extra.map { $0.renamed(index) })
    }
    sqlite = nil
    let sqliteCold = try Self.median(runs: 5) { _ in
      let reopened = try SQLiteBenchStore(url: sqliteURL)
      _ = try reopened.latestNotes(authors: questions.authors, limit: 50)
    }
    let sqliteSize = Self.size(ofFilesStartingWith: "events.sqlite", in: directory)

    // SwiftData.
    var swiftData: SwiftDataBenchStore? = try SwiftDataBenchStore(url: swiftDataURL)
    let swiftDataLoad = try Self.time {
      for batch in dataset.events.chunked(into: 1_000) { try swiftData!.insert(batch) }
    }
    let swiftDataAnswers = try questions.answer(with: swiftData!)
    let swiftDataTimes = try questions.time(with: swiftData!, runs: Self.queryRuns)
    let swiftDataInsert = try Self.median(runs: 5) { index in
      try swiftData!.insert(extra.map { $0.renamed(index) })
    }
    swiftData = nil
    let swiftDataCold = try Self.median(runs: 5) { _ in
      let reopened = try SwiftDataBenchStore(url: swiftDataURL)
      _ = try reopened.latestNotes(authors: questions.authors, limit: 50)
    }
    let swiftDataSize = Self.size(ofFilesStartingWith: "events.store", in: directory)

    // Both engines must answer the same questions the same way, or the
    // timings compare different work.
    XCTAssertEqual(sqliteAnswers, swiftDataAnswers)

    results.append(.init(name: "Load \(Self.eventCount.formatted()) events (batches of 1,000)", sqlite: sqliteLoad, swiftData: swiftDataLoad))
    results.append(.init(name: "Insert 1,000 events into the loaded store", sqlite: sqliteInsert, swiftData: swiftDataInsert))
    let swiftDataTimesByName = Dictionary(swiftDataTimes, uniquingKeysWith: { first, _ in first })
    for (name, sqliteTime) in sqliteTimes {
      results.append(.init(name: name, sqlite: sqliteTime, swiftData: swiftDataTimesByName[name] ?? Double.nan))
    }
    results.append(.init(name: "Cold open and first feed page (50 notes)", sqlite: sqliteCold, swiftData: swiftDataCold))

    let report = Self.report(
      results,
      sqliteSize: sqliteSize,
      swiftDataSize: swiftDataSize,
      dataset: dataset,
      answers: sqliteAnswers
    )
    print(report)
    try FileManager.default.createDirectory(at: buildURL, withIntermediateDirectories: true)
    try report.write(to: buildURL.appendingPathComponent("event-store-benchmark.md"), atomically: true, encoding: .utf8)
    let attachment = XCTAttachment(string: report)
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  // MARK: Measuring

  private static func time(_ body: () throws -> Void) rethrows -> Double {
    let clock = ContinuousClock()
    let start = clock.now
    try body()
    return milliseconds(clock.now - start)
  }

  /// Median of `runs` timed runs after one warm-up run.
  private static func median(runs: Int, _ body: (Int) throws -> Void) rethrows -> Double {
    try body(-1)
    var samples: [Double] = []
    for index in 0..<runs {
      samples.append(try time { try body(index) })
    }
    return samples.sorted()[samples.count / 2]
  }

  fileprivate static func median(runs: Int, _ body: () throws -> Void) rethrows -> Double {
    try median(runs: runs) { (_: Int) in try body() }
  }

  private static func milliseconds(_ duration: Duration) -> Double {
    let parts = duration.components
    return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
  }

  private static func size(ofFilesStartingWith prefix: String, in directory: URL) -> Int {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter { $0.hasPrefix(prefix) }.reduce(0) { total, name in
      let attributes = try? FileManager.default.attributesOfItem(
        atPath: directory.appendingPathComponent(name).path
      )
      return total + ((attributes?[.size] as? NSNumber)?.intValue ?? 0)
    }
  }

  private static func report(
    _ results: [BenchResult],
    sqliteSize: Int,
    swiftDataSize: Int,
    dataset: BenchDataset,
    answers: BenchAnswers
  ) -> String {
    func format(_ value: Double) -> String {
      value >= 100 ? String(format: "%.0f ms", value) : String(format: "%.2f ms", value)
    }
    func ratio(_ result: BenchResult) -> String {
      String(format: "%.1f×", result.swiftData / result.sqlite)
    }
    var lines = [
      "# Event store benchmark",
      "",
      "\(dataset.events.count.formatted()) events from \(dataset.authors.count.formatted()) authors, \(dataset.tagCount.formatted()) indexed tags. Debug build, simulator. Queries: median of \(queryRuns) runs after a warm-up.",
      "",
      "| Operation | SQLite (GRDB) | SwiftData | SwiftData ÷ SQLite |",
      "| --- | ---: | ---: | ---: |",
    ]
    for result in results {
      lines.append("| \(result.name) | \(format(result.sqlite)) | \(format(result.swiftData)) | \(ratio(result)) |")
    }
    let sqliteMB = String(format: "%.1f MB", Double(sqliteSize) / 1_048_576)
    let swiftDataMB = String(format: "%.1f MB", Double(swiftDataSize) / 1_048_576)
    lines.append("| Size on disk | \(sqliteMB) | \(swiftDataMB) | |")
    lines.append("")
    lines.append("Both engines returned the same answers: \(answers.summary).")
    return lines.joined(separator: "\n")
  }
}

private struct BenchResult {
  let name: String
  let sqlite: Double
  let swiftData: Double
}

// MARK: - Data

/// One event as a relay would send it. Signatures are not part of the
/// benchmark: both engines would store the same verified events.
struct BenchEventValue {
  let id: String
  let pubkey: String
  let kind: Int
  let createdAt: Int
  let content: String
  let tags: [[String]]

  var tagsJSON: String {
    let data = (try? JSONSerialization.data(withJSONObject: tags)) ?? Data("[]".utf8)
    return String(data: data, encoding: .utf8) ?? "[]"
  }

  /// Single-letter tags, the ones NIP-01 filters can ask for.
  var indexedTags: [(name: String, value: String)] {
    tags.compactMap { tag in
      guard tag.count >= 2, tag[0].count == 1 else { return nil }
      return (tag[0], tag[1])
    }
  }

  func renamed(_ run: Int) -> BenchEventValue {
    BenchEventValue(
      id: String(id.prefix(56)) + String(format: "%08x", UInt32(run + 2)),
      pubkey: pubkey, kind: kind, createdAt: createdAt, content: content, tags: tags
    )
  }
}

/// Deterministic events shaped like a real feed: notes, replies, reactions,
/// reposts, profiles, follow lists and comments.
struct BenchDataset {
  let events: [BenchEventValue]
  let authors: [String]
  let popularNoteIDs: [String]
  let hashtags: [String]

  var tagCount: Int { events.reduce(0) { $0 + $1.indexedTags.count } }

  init(eventCount: Int, authorCount: Int, seed: UInt64 = 0x00a_bec4) {
    var random = SplitMix64(seed: seed)
    let authors = (0..<authorCount).map { _ in random.hex64() }
    let hashtags = ["nostr", "bitcoin", "art", "music", "photography", "dev", "news", "food", "travel", "memes"]
      + (0..<40).map { "topic\($0)" }
    let start = 1_760_000_000
    var events: [BenchEventValue] = []
    var noteIDs: [String] = []
    var popular: [String] = []
    events.reserveCapacity(eventCount)

    for index in 0..<eventCount {
      let author = authors[random.zipf(authorCount)]
      let createdAt = start + index * 60 + random.int(60)
      let roll = random.int(100)
      let id = random.hex64()
      var tags: [[String]] = []
      var kind = 1
      var content = "Note \(index) " + String(repeating: "lorem ipsum ", count: 1 + random.int(12))

      func target() -> String? {
        guard !noteIDs.isEmpty else { return nil }
        if !popular.isEmpty, random.int(2) == 0 { return popular[random.int(popular.count)] }
        return noteIDs[random.int(noteIDs.count)]
      }

      switch roll {
      case 0..<62:
        if random.int(10) < 3, let parent = target() {
          tags.append(["e", parent, "", "root"])
          tags.append(["p", authors[random.int(authorCount)]])
        }
        if random.int(10) < 2 {
          for _ in 0...random.int(2) {
            let tag = hashtags[random.zipf(hashtags.count)]
            tags.append(["t", tag])
            content += " #\(tag)"
          }
        }
        if random.int(10) == 0 { tags.append(["p", authors[random.int(authorCount)]]) }
        noteIDs.append(id)
        if popular.count < 500 { popular.append(id) }
      case 62..<82:
        guard let note = target() else { continue }
        kind = 7
        content = "+"
        tags = [["e", note], ["p", authors[random.int(authorCount)]], ["k", "1"]]
      case 82..<87:
        guard let note = target() else { continue }
        kind = 6
        content = ""
        tags = [["e", note, ""], ["p", authors[random.int(authorCount)]]]
      case 87..<92:
        kind = 0
        content = "{\"name\":\"user\(random.int(100_000))\",\"about\":\"benchmark profile\"}"
      case 92..<93:
        kind = 3
        content = ""
        tags = (0..<150).map { _ in ["p", authors[random.int(authorCount)]] }
      default:
        guard let note = target() else { continue }
        kind = 1111
        tags = [["E", note, "", ""], ["K", "1"], ["e", note], ["k", "1"]]
      }

      events.append(BenchEventValue(
        id: id, pubkey: author, kind: kind, createdAt: createdAt, content: content, tags: tags
      ))
    }

    self.events = events
    self.authors = authors
    self.popularNoteIDs = popular
    self.hashtags = hashtags
  }

  static func extraBatch(after dataset: BenchDataset, count: Int) -> [BenchEventValue] {
    let later = (dataset.events.last?.createdAt ?? 0) + 60
    var random = SplitMix64(seed: 0xfeed)
    return (0..<count).map { index in
      BenchEventValue(
        id: random.hex64(),
        pubkey: dataset.authors[random.int(dataset.authors.count)],
        kind: 1,
        createdAt: later + index,
        content: "Fresh note \(index) #nostr",
        tags: [["t", "nostr"], ["e", dataset.popularNoteIDs[index % dataset.popularNoteIDs.count]]]
      )
    }
  }
}

/// A small, fast, reproducible generator.
struct SplitMix64 {
  private var state: UInt64

  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  mutating func int(_ upperBound: Int) -> Int {
    Int(next() % UInt64(max(upperBound, 1)))
  }

  /// Skewed toward small indices, like real activity: a few authors and
  /// hashtags account for most events.
  mutating func zipf(_ upperBound: Int) -> Int {
    let uniform = Double(next() % 1_000_000) / 1_000_000
    return min(Int(pow(uniform, 3) * Double(upperBound)), upperBound - 1)
  }

  mutating func hex64() -> String {
    (0..<4).map { _ in String(format: "%016llx", next()) }.joined()
  }
}

// MARK: - Questions

/// A row as a feed would draw it.
struct BenchRow: Equatable {
  let id: String
  let pubkey: String
  let createdAt: Int
  let content: String
  let tagsJSON: String
}

/// A note with what its card shows around it.
struct BenchNoteDetail: Equatable {
  let note: BenchRow?
  let authorProfile: BenchRow?
  let reactionCount: Int
  let viewerReacted: Bool
}

protocol BenchStore {
  func insert(_ events: [BenchEventValue]) throws
  func latestNotes(authors: [String], limit: Int) throws -> [BenchRow]
  func taggedNotes(name: String, value: String, kind: Int, limit: Int) throws -> [BenchRow]
  func noteDetail(id: String, viewer: String) throws -> BenchNoteDetail
  func newestReplaceable(kind: Int, authors: [String]) throws -> [BenchRow]
}

struct BenchAnswers: Equatable {
  let latest: [String]
  let replies: [String]
  let mentions: [String]
  let hashtag: [String]
  let detail: BenchNoteDetail
  let profiles: [String]
  let followLists: [String]

  var summary: String {
    "\(latest.count) latest notes, \(replies.count) replies, \(mentions.count) mentions, \(hashtag.count) hashtag notes, \(detail.reactionCount) reactions on the detailed note, \(profiles.count) profiles, \(followLists.count) follow lists"
  }
}

struct BenchQuestions {
  let authors: [String]
  let popularNote: String
  let mentioned: String
  let hashtag: String
  let viewer: String

  init(dataset: BenchDataset) {
    authors = Array(dataset.authors.prefix(500))
    popularNote = dataset.popularNoteIDs[0]
    mentioned = dataset.authors[1]
    hashtag = dataset.hashtags[0]
    viewer = dataset.authors[2]
  }

  func answer(with store: BenchStore) throws -> BenchAnswers {
    BenchAnswers(
      latest: try store.latestNotes(authors: authors, limit: 50).map(\.id),
      replies: try store.taggedNotes(name: "e", value: popularNote, kind: 1, limit: 200).map(\.id),
      mentions: try store.taggedNotes(name: "p", value: mentioned, kind: 1, limit: 50).map(\.id),
      hashtag: try store.taggedNotes(name: "t", value: hashtag, kind: 1, limit: 50).map(\.id),
      detail: try store.noteDetail(id: popularNote, viewer: viewer),
      profiles: try store.newestReplaceable(kind: 0, authors: authors).map(\.id).sorted(),
      followLists: try store.newestReplaceable(kind: 3, authors: authors).map(\.id).sorted()
    )
  }

  func time(with store: BenchStore, runs: Int) throws -> [(String, Double)] {
    [
      ("Latest 50 notes from 500 authors", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.latestNotes(authors: authors, limit: 50)
      }),
      ("Replies to a note (#e)", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.taggedNotes(name: "e", value: popularNote, kind: 1, limit: 200)
      }),
      ("Latest 50 mentions of a key (#p)", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.taggedNotes(name: "p", value: mentioned, kind: 1, limit: 50)
      }),
      ("Latest 50 notes with a hashtag (#t)", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.taggedNotes(name: "t", value: hashtag, kind: 1, limit: 50)
      }),
      ("A note with its author, reaction count and the viewer's reaction", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.noteDetail(id: popularNote, viewer: viewer)
      }),
      ("Newest kind 0 for 500 authors", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.newestReplaceable(kind: 0, authors: authors)
      }),
      ("Newest kind 3 for 500 authors", try EventStoreBenchmarkTests.median(runs: runs) {
        _ = try store.newestReplaceable(kind: 3, authors: authors)
      }),
    ]
  }
}

extension Array {
  fileprivate func chunked(into size: Int) -> [[Element]] {
    stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
  }
}

// MARK: - SQLite through GRDB

final class SQLiteBenchStore: BenchStore {
  private let pool: DatabasePool

  init(url: URL) throws {
    var configuration = Configuration()
    configuration.prepareDatabase { db in
      try db.execute(sql: "PRAGMA synchronous = NORMAL")
    }
    pool = try DatabasePool(path: url.path, configuration: configuration)
    try pool.write { db in
      try db.execute(sql: """
        CREATE TABLE IF NOT EXISTS events(
          rowid INTEGER PRIMARY KEY,
          id TEXT NOT NULL UNIQUE,
          pubkey TEXT NOT NULL,
          kind INTEGER NOT NULL,
          created_at INTEGER NOT NULL,
          content TEXT NOT NULL,
          tags TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS events_author ON events(pubkey, kind, created_at DESC);
        CREATE INDEX IF NOT EXISTS events_kind ON events(kind, created_at DESC);
        CREATE TABLE IF NOT EXISTS tags(
          event INTEGER NOT NULL REFERENCES events(rowid) ON DELETE CASCADE,
          name TEXT NOT NULL,
          value TEXT NOT NULL,
          kind INTEGER NOT NULL,
          pubkey TEXT NOT NULL,
          created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS tags_value ON tags(name, value, kind, created_at DESC);
        """)
    }
  }

  func insert(_ events: [BenchEventValue]) throws {
    try pool.write { db in
      let insertEvent = try db.cachedStatement(sql: """
        INSERT OR IGNORE INTO events(id, pubkey, kind, created_at, content, tags)
        VALUES (?, ?, ?, ?, ?, ?)
        """)
      let insertTag = try db.cachedStatement(sql: """
        INSERT INTO tags(event, name, value, kind, pubkey, created_at) VALUES (?, ?, ?, ?, ?, ?)
        """)
      for event in events {
        try insertEvent.execute(arguments: [
          event.id, event.pubkey, event.kind, event.createdAt, event.content, event.tagsJSON,
        ])
        guard db.changesCount > 0 else { continue }
        let rowID = db.lastInsertedRowID
        for tag in event.indexedTags {
          try insertTag.execute(arguments: [
            rowID, tag.name, tag.value, event.kind, event.pubkey, event.createdAt,
          ])
        }
      }
    }
  }

  private static func rows(_ db: Database, sql: String, arguments: StatementArguments) throws -> [BenchRow] {
    try Row.fetchAll(db, sql: sql, arguments: arguments).map {
      BenchRow(id: $0["id"], pubkey: $0["pubkey"], createdAt: $0["created_at"], content: $0["content"], tagsJSON: $0["tags"])
    }
  }

  private static func placeholders(_ count: Int) -> String {
    Array(repeating: "?", count: count).joined(separator: ",")
  }

  func latestNotes(authors: [String], limit: Int) throws -> [BenchRow] {
    try pool.read { db in
      var arguments = StatementArguments(authors)
      arguments += [limit]
      return try Self.rows(db, sql: """
        SELECT id, pubkey, created_at, content, tags FROM events
        WHERE kind = 1 AND pubkey IN (\(Self.placeholders(authors.count)))
        ORDER BY created_at DESC, id DESC LIMIT ?
        """, arguments: arguments)
    }
  }

  func taggedNotes(name: String, value: String, kind: Int, limit: Int) throws -> [BenchRow] {
    try pool.read { db in
      try Self.rows(db, sql: """
        SELECT e.id, e.pubkey, e.created_at, e.content, e.tags FROM tags t
        JOIN events e ON e.rowid = t.event
        WHERE t.name = ? AND t.value = ? AND t.kind = ?
        ORDER BY t.created_at DESC, e.id DESC LIMIT ?
        """, arguments: [name, value, kind, limit])
    }
  }

  func noteDetail(id: String, viewer: String) throws -> BenchNoteDetail {
    try pool.read { db in
      let note = try Self.rows(db, sql: """
        SELECT id, pubkey, created_at, content, tags FROM events WHERE id = ?
        """, arguments: [id]).first
      let profile = try note.flatMap { note in
        try Self.rows(db, sql: """
          SELECT id, pubkey, created_at, content, tags FROM events
          WHERE pubkey = ? AND kind = 0 ORDER BY created_at DESC, id DESC LIMIT 1
          """, arguments: [note.pubkey]).first
      }
      let reactions = try Int.fetchOne(db, sql: """
        SELECT COUNT(*) FROM tags WHERE name = 'e' AND value = ? AND kind = 7
        """, arguments: [id]) ?? 0
      let reacted = try Bool.fetchOne(db, sql: """
        SELECT EXISTS(SELECT 1 FROM tags WHERE name = 'e' AND value = ? AND kind = 7 AND pubkey = ?)
        """, arguments: [id, viewer]) ?? false
      return BenchNoteDetail(note: note, authorProfile: profile, reactionCount: reactions, viewerReacted: reacted)
    }
  }

  func newestReplaceable(kind: Int, authors: [String]) throws -> [BenchRow] {
    try pool.read { db in
      var arguments = StatementArguments([kind])
      arguments += StatementArguments(authors)
      // SQLite returns the bare columns of the row that holds MAX().
      return try Row.fetchAll(db, sql: """
        SELECT id, pubkey, MAX(created_at) AS created_at, content, tags FROM events
        WHERE kind = ? AND pubkey IN (\(Self.placeholders(authors.count)))
        GROUP BY pubkey
        """, arguments: arguments).map {
          BenchRow(id: $0["id"], pubkey: $0["pubkey"], createdAt: $0["created_at"], content: $0["content"], tagsJSON: $0["tags"])
        }
    }
  }
}

// MARK: - SwiftData

@Model
final class BenchEventModel {
  #Index<BenchEventModel>([\.pubkey, \.kind, \.createdAt], [\.kind, \.createdAt])

  @Attribute(.unique) var id: String
  var pubkey: String
  var kind: Int
  var createdAt: Int
  var content: String
  var tagsJSON: String
  @Relationship(deleteRule: .cascade, inverse: \BenchTagModel.event)
  var indexedTags: [BenchTagModel] = []

  init(_ value: BenchEventValue) {
    id = value.id
    pubkey = value.pubkey
    kind = value.kind
    createdAt = value.createdAt
    content = value.content
    tagsJSON = value.tagsJSON
  }

  var row: BenchRow {
    BenchRow(id: id, pubkey: pubkey, createdAt: createdAt, content: content, tagsJSON: tagsJSON)
  }
}

@Model
final class BenchTagModel {
  #Index<BenchTagModel>([\.name, \.value, \.kind, \.createdAt])

  var name: String
  var value: String
  var kind: Int
  var pubkey: String
  var createdAt: Int
  var event: BenchEventModel?

  init(name: String, value: String, kind: Int, pubkey: String, createdAt: Int) {
    self.name = name
    self.value = value
    self.kind = kind
    self.pubkey = pubkey
    self.createdAt = createdAt
  }
}

final class SwiftDataBenchStore: BenchStore {
  private let container: ModelContainer
  private let context: ModelContext

  init(url: URL) throws {
    let schema = Schema([BenchEventModel.self, BenchTagModel.self])
    container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
    context = ModelContext(container)
    context.autosaveEnabled = false
  }

  func insert(_ events: [BenchEventValue]) throws {
    // A fresh context per batch, as a background writer would use.
    let writer = ModelContext(container)
    writer.autosaveEnabled = false
    for value in events {
      let event = BenchEventModel(value)
      writer.insert(event)
      for tag in value.indexedTags {
        let row = BenchTagModel(
          name: tag.name, value: tag.value, kind: value.kind, pubkey: value.pubkey, createdAt: value.createdAt
        )
        writer.insert(row)
        row.event = event
      }
    }
    try writer.save()
  }

  func latestNotes(authors: [String], limit: Int) throws -> [BenchRow] {
    var descriptor = FetchDescriptor<BenchEventModel>(
      predicate: #Predicate { $0.kind == 1 && authors.contains($0.pubkey) },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse), SortDescriptor(\.id, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    return try context.fetch(descriptor).map(\.row)
  }

  func taggedNotes(name: String, value: String, kind: Int, limit: Int) throws -> [BenchRow] {
    var descriptor = FetchDescriptor<BenchTagModel>(
      predicate: #Predicate { $0.name == name && $0.value == value && $0.kind == kind },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    descriptor.relationshipKeyPathsForPrefetching = [\.event]
    let rows = try context.fetch(descriptor).compactMap { $0.event?.row }
    // Same tie order as SQLite: newest first, then id.
    return rows.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
  }

  func noteDetail(id: String, viewer: String) throws -> BenchNoteDetail {
    var noteDescriptor = FetchDescriptor<BenchEventModel>(predicate: #Predicate { $0.id == id })
    noteDescriptor.fetchLimit = 1
    let note = try context.fetch(noteDescriptor).first?.row
    var profile: BenchRow?
    if let author = note?.pubkey {
      var profileDescriptor = FetchDescriptor<BenchEventModel>(
        predicate: #Predicate { $0.pubkey == author && $0.kind == 0 },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse), SortDescriptor(\.id, order: .reverse)]
      )
      profileDescriptor.fetchLimit = 1
      profile = try context.fetch(profileDescriptor).first?.row
    }
    let reactions = try context.fetchCount(FetchDescriptor<BenchTagModel>(
      predicate: #Predicate { $0.name == "e" && $0.value == id && $0.kind == 7 }
    ))
    var viewerDescriptor = FetchDescriptor<BenchTagModel>(
      predicate: #Predicate { $0.name == "e" && $0.value == id && $0.kind == 7 && $0.pubkey == viewer }
    )
    viewerDescriptor.fetchLimit = 1
    let reacted = try context.fetchCount(viewerDescriptor) > 0
    return BenchNoteDetail(note: note, authorProfile: profile, reactionCount: reactions, viewerReacted: reacted)
  }

  func newestReplaceable(kind: Int, authors: [String]) throws -> [BenchRow] {
    // No GROUP BY: fetch every version, newest first, and keep the first per author.
    let descriptor = FetchDescriptor<BenchEventModel>(
      predicate: #Predicate { $0.kind == kind && authors.contains($0.pubkey) },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    var seen = Set<String>()
    return try context.fetch(descriptor).compactMap { event in
      seen.insert(event.pubkey).inserted ? event.row : nil
    }
  }
}
