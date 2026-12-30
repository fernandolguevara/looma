import Foundation
import NostrKit

struct ArticleDraft: Codable, Equatable, Identifiable {
  var id = UUID().uuidString.lowercased()
  var articleIdentifier: String?
  var title = ""
  var summary = ""
  var markdown = ""
  var cover: String?
  var contentWarning: String?
  var additionalTags: [[String]]?

  var displayTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
  var hasContent: Bool {
    !displayTitle.isEmpty && !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var tags: [EventTag] {
    var tags = [EventTag(id: "d", otherInformation: articleIdentifier ?? id)]
    if !title.isEmpty { tags.append(EventTag(id: "title", otherInformation: title)) }
    if !summary.isEmpty { tags.append(EventTag(id: "summary", otherInformation: summary)) }
    if let cover { tags.append(EventTag(id: "image", otherInformation: cover)) }
    if let contentWarning { tags.append(EventTag(id: "content-warning", otherInformation: contentWarning)) }
    if let additionalTags, let encoded = try? JSONEncoder().encode(additionalTags),
      let preserved = try? JSONDecoder().decode([EventTag].self, from: encoded) {
      tags.append(contentsOf: preserved)
    }
    return tags
  }

  func publication(coverURL: URL?, body: String? = nil, now: Date = .now) -> NostrWriteEventDraft {
    var tags = tags.filter { $0.id != "image" }
    if let coverURL { tags.append(EventTag(id: "image", otherInformation: coverURL.absoluteString)) }
    if !tags.contains(where: { $0.id == "published_at" }) {
      tags.append(EventTag(id: "published_at", otherInformation: String(Int64(now.timeIntervalSince1970))))
    }
    return NostrWriteEventDraft(kind: .custom(NostrAddressReference.articleKind), tags: tags,
      content: body ?? markdown, nips: contentWarning == nil ? [.nip23] : [.nip23, .nip36])
  }

  func preview(owner: String, localImage: ((String) -> URL?)? = nil) -> NostrArticleDocument? {
    NostrArticleDocument(id: id, publicKey: owner, kind: NostrAddressReference.articleKind,
      createdAt: .now, tags: tags.map(NostrTag.init(eventTag:)), content: markdown, draftImageURL: localImage)
  }

  static let photoPrefix = "a-draft-image:"
  private static let photoPattern = try! NSRegularExpression(pattern: "a-draft-image:[0-9a-fA-F-]{36}")

  var inlinePhotos: [String] {
    let range = NSRange(markdown.startIndex..<markdown.endIndex, in: markdown)
    return Array(Set(Self.photoPattern.matches(in: markdown, range: range).compactMap { match in
      Range(match.range, in: markdown).map { String(markdown[$0]) }
    })).sorted()
  }

  /// Portable NIP-37 payload. Local photos are represented by a reference;
  /// their bytes never enter the draft event or a public upload during editing.
  func unsignedEvent(owner: String, createdAt: Int64, previousWrapID: String) -> UnsignedArticleDraft {
    UnsignedArticleDraft(pubkey: owner, kind: NostrAddressReference.articleKind,
      tags: tags.map { [$0.id] + $0.otherInformation }, content: markdown, createdAt: createdAt,
      previousWrapID: previousWrapID)
  }

  static func from(_ event: UnsignedArticleDraft, id: String, owner: String) throws -> Self {
    guard event.kind == NostrAddressReference.articleKind,
      event.pubkey == nil || event.pubkey == owner
    else { throw ArticleDraftError.invalidRemoteData }

    func tag(_ name: String) -> String? {
      event.tags.first { $0.first == name }?.dropFirst().first
    }
    let articleID = tag("d").flatMap { $0.isEmpty || $0 == id ? nil : $0 }
    let editableTags = Set(["d", "title", "summary", "image", "content-warning"])
    let otherTags = event.tags.filter { $0.first.map { !editableTags.contains($0) } ?? false }
    return ArticleDraft(id: id, articleIdentifier: articleID, title: tag("title") ?? "", summary: tag("summary") ?? "",
      markdown: event.content, cover: tag("image"), contentWarning: tag("content-warning"),
      additionalTags: otherTags.isEmpty ? nil : otherTags)
  }
}

struct UnsignedArticleDraft: Codable {
  let pubkey: String?
  let kind: Int
  let tags: [[String]]
  let content: String
  var createdAt: Int64? = nil
  // Optional metadata inside the encrypted draft. Clients that don't track a
  // draft's base can omit it and still read or write the NIP-37 envelope.
  var previousWrapID: String? = nil

  enum CodingKeys: String, CodingKey {
    case pubkey, kind, tags, content
    case createdAt = "created_at"
    case previousWrapID = "a_previous_wrap"
  }
}

enum ArticleDraftError: LocalizedError {
  case invalidRemoteData, relayUnavailable, publicationFailed, missingPhoto, invalidCover, noWriteRelays, tooLong

  var errorDescription: String? {
    switch self {
    case .invalidRemoteData: "The private relay returned an unreadable draft or relay list."
    case .relayUnavailable: "Private storage couldn’t sync. Try again when your relays are available."
    case .publicationFailed: "No relay confirmed the article. Your draft is ready to retry."
    case .missingPhoto: "Replace or remove photos that are on another device before publishing."
    case .invalidCover: "Choose a photo or enter a valid web image URL."
    case .noWriteRelays: "Configure a write relay first."
    case .tooLong: "The article is too long to publish."
    }
  }
}

struct ArticleDraftVersion: Codable, Equatable, Comparable {
  let eventID: String
  let timestamp: Int64

  init(_ event: Event) {
    eventID = event.id
    timestamp = Int64(event.createdAt.timestamp)
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    lhs.timestamp == rhs.timestamp ? lhs.eventID > rhs.eventID : lhs.timestamp < rhs.timestamp
  }
}

struct ArticleDraftRecord: Codable {
  var draft: ArticleDraft?
  var base: ArticleDraftVersion?
  var pending: Event?
  var previousAttempt: ArticleDraftVersion?
  var parentWrapID: String?
  var needsSync: Bool
}

struct ArticleDraftCatalog: Codable {
  var records: [String: ArticleDraftRecord] = [:]
  var lastSyncTargets: Set<String>?
  var localOrder: [String]?
  var closedTabs: Set<String>?

  var drafts: [ArticleDraft] {
    let savedOrder = localOrder ?? []
    let order = savedOrder + Set(records.keys).subtracting(savedOrder).sorted()
    return order.compactMap { records[$0]?.draft }
  }

  mutating func addToOrder(_ id: String) {
    var order = localOrder ?? []
    if !order.contains(id) { order.append(id) }
    localOrder = order
  }

  mutating func edit(_ draft: ArticleDraft) {
    let previous = records[draft.id]
    let attempt = previous?.pending.map(ArticleDraftVersion.init) ?? previous?.previousAttempt
    records[draft.id] = ArticleDraftRecord(draft: draft, base: previous?.base, previousAttempt: attempt,
      parentWrapID: previous?.parentWrapID, needsSync: true)
    addToOrder(draft.id)
  }

  mutating func remove(_ id: String) {
    guard let record = records[id] else { return }
    if let base = record.pending.map(ArticleDraftVersion.init) ?? record.previousAttempt ?? record.base {
      records[id] = ArticleDraftRecord(draft: nil, base: base, needsSync: true)
    } else {
      records[id] = nil
    }
    localOrder?.removeAll { $0 == id }
    closedTabs?.remove(id)
  }

  /// Merge only the newest completed relay result for each coordinate. A local
  /// revision and a remote revision derived from the same base are both kept.
  @discardableResult
  mutating func accept(
    id: String, draft: ArticleDraft?, version: ArticleDraftVersion, parentWrapID: String? = nil
  ) -> String? {
    var local = records[id]
    if let base = local?.base, version <= base { return nil }
    if let pending = local?.pending, ArticleDraftVersion(pending) == version { return nil }
    if local?.previousAttempt == version {
      local?.base = version
      local?.previousAttempt = nil
      local?.parentWrapID = parentWrapID
      records[id] = local
      return nil
    }

    var conflictID: String?
    let concurrent = parentWrapID != nil && parentWrapID == local?.parentWrapID
    if local?.needsSync == true || concurrent, var fork = local?.draft, fork != draft {
      fork.id = UUID().uuidString.lowercased()
      fork.articleIdentifier = nil
      edit(fork)
      conflictID = fork.id
    }
    records[id] = ArticleDraftRecord(draft: draft, base: version, parentWrapID: parentWrapID, needsSync: false)
    if draft != nil { addToOrder(id) }
    return conflictID
  }
}

struct ArticleDraftDisk {
  private let root: URL

  init(root: URL = URL.applicationSupportDirectory.appending(path: "ArticleDrafts", directoryHint: .isDirectory)) {
    self.root = root
  }

  private func directory(owner: String) -> URL {
    root.appending(path: owner, directoryHint: .isDirectory)
  }

  func load(owner: String) throws -> ArticleDraftCatalog {
    let file = directory(owner: owner).appending(path: "drafts.json")
    do {
      return try JSONDecoder().decode(ArticleDraftCatalog.self, from: Data(contentsOf: file))
    } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
      return ArticleDraftCatalog()
    }
  }

  func save(_ catalog: ArticleDraftCatalog, owner: String) throws {
    try write(JSONEncoder().encode(catalog), name: "drafts.json", owner: owner)
  }

  func hasDrafts(owner: String) -> Bool {
    FileManager.default.fileExists(atPath: directory(owner: owner).appending(path: "drafts.json").path)
  }

  func relayList(owner: String) -> Event? {
    let file = directory(owner: owner).appending(path: "relay-list.json")
    guard let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(Event.self, from: data)
  }

  func saveRelayList(_ event: Event, owner: String) throws {
    try write(JSONEncoder().encode(event), name: "relay-list.json", owner: owner)
  }

  func storePhoto(_ data: Data, owner: String) throws -> String {
    let id = UUID().uuidString.lowercased()
    try write(data, name: id + ".jpg", owner: owner)
    return ArticleDraft.photoPrefix + id
  }

  func photoURL(_ reference: String, owner: String) -> URL? {
    guard reference.hasPrefix(ArticleDraft.photoPrefix),
      let id = UUID(uuidString: String(reference.dropFirst(ArticleDraft.photoPrefix.count)))
    else { return nil }
    let url = directory(owner: owner).appending(path: id.uuidString.lowercased() + ".jpg")
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  private func write(_ data: Data, name: String, owner: String) throws {
    let directory = directory(owner: owner)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try data.write(to: directory.appending(path: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }
}

enum ArticleDraftSync {
  static let wrapKind = 31234
  static let privateRelayListKind = 10013

  static func wrap(_ record: ArticleDraftRecord, id: String, owner: String, key: String) throws -> Event {
    let timestamp = nextTimestamp(after: [record.base, record.previousAttempt].compactMap { $0 }.max())
    let content: String
    if let draft = record.draft {
      let data = try JSONEncoder().encode(draft.unsignedEvent(owner: owner, createdAt: Int64(timestamp.timestamp),
        previousWrapID: record.base?.eventID ?? ""))
      content = try encrypt(String(decoding: data, as: UTF8.self), owner: owner, key: key)
    } else {
      content = ""
    }
    return try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(wrapKind),
      tags: [EventTag(id: "d", otherInformation: id),
             EventTag(id: "k", otherInformation: String(NostrAddressReference.articleKind))],
      content: content, createdAt: timestamp)
  }

  static func unwrap(_ event: Event, owner: String, key: String) throws -> (draft: ArticleDraft?, parentWrapID: String?) {
    guard event.publicKey == owner, let id = draftID(event),
      (try? NostrEventFactory.validateEventSignature(event)) != nil
    else { throw ArticleDraftError.invalidRemoteData }
    guard !event.content.isEmpty else { return (nil, nil) }
    let plaintext = try decrypt(event.content, owner: owner, key: key)
    let unsigned = try JSONDecoder().decode(UnsignedArticleDraft.self, from: Data(plaintext.utf8))
    return (try ArticleDraft.from(unsigned, id: id, owner: owner), unsigned.previousWrapID)
  }

  static func draftID(_ event: Event) -> String? {
    guard event.kind.integerValue == wrapKind,
      event.tags.first(where: { $0.id == "k" })?.otherInformation.first == String(NostrAddressReference.articleKind),
      let id = event.tags.first(where: { $0.id == "d" })?.otherInformation.first,
      !id.isEmpty else { return nil }
    return id
  }

  static func relayList(_ urls: [URL], owner: String, key: String, after: Event?) throws -> Event {
    let tags = urls.map { ["relay", $0.absoluteString] }
    let payload = String(decoding: try JSONEncoder().encode(tags), as: UTF8.self)
    return try NostrEventFactory.signedEvent(privateKeyHex: key, kind: .custom(privateRelayListKind),
      tags: [], content: encrypt(payload, owner: owner, key: key),
      createdAt: nextTimestamp(after: after.map(ArticleDraftVersion.init)))
  }

  static func relayURLs(from event: Event?, owner: String, key: String) throws -> [URL] {
    guard let event else { return [] }
    guard event.publicKey == owner, event.kind.integerValue == privateRelayListKind,
      (try? NostrEventFactory.validateEventSignature(event)) != nil
    else { throw ArticleDraftError.invalidRemoteData }
    let plaintext = try decrypt(event.content, owner: owner, key: key)
    let tags = try JSONDecoder().decode([[String]].self, from: Data(plaintext.utf8))
    return PublishedRelayListPolicy.uniqueURLs(tags.compactMap { tag in
      guard tag.count == 2, tag.first == "relay" else { return nil }
      return privateRelayURL(tag[1])
    })
  }

  static func privateRelayURL(_ address: String) -> URL? {
    guard let normalized = PublishedRelayListPolicy.normalizedRelayURL(address),
      let components = URLComponents(url: normalized, resolvingAgainstBaseURL: false),
      components.user == nil, components.password == nil, components.fragment == nil else { return nil }
    return normalized
  }

  static func newest(_ events: [Event]) -> Event? {
    events.max { ArticleDraftVersion($0) < ArticleDraftVersion($1) }
  }

  static func fetch(
    owner: String, kind: Int, relays: [URL], authentication: String? = nil
  ) async -> (events: [Event], complete: Bool) {
    guard let filter = EmbeddedEventLookup.filterJSON(["authors": [owner], "kinds": [kind]]) else {
      return ([], false)
    }
    var events = [Event]()
    var complete = true
    for start in stride(from: 0, to: relays.count, by: 4) {
      if Task.isCancelled { return (events, false) }
      await withTaskGroup(of: NostrOneShotResult.self) { group in
        for url in relays[start..<min(start + 4, relays.count)] {
          group.addTask {
            await NostrOneShotQuery.events(matchingFilterJSON: filter, from: url, timeout: 8,
              ingestReceivedEvents: false, authPrivateKeyHex: authentication)
          }
        }
        for await result in group {
          if result.didComplete {
            events.append(contentsOf: result.events.filter { $0.publicKey == owner && $0.kind.integerValue == kind })
          } else {
            complete = false
          }
        }
      }
    }
    return (events, complete)
  }

  static func publish(_ event: Event, to relays: [URL], key: String?) async -> Int {
    var accepted = 0
    for start in stride(from: 0, to: relays.count, by: 4) {
      if Task.isCancelled { break }
      await withTaskGroup(of: Bool.self) { group in
        for relay in relays[start..<min(start + 4, relays.count)] {
          group.addTask {
            await withCheckedContinuation { continuation in
              NostrAuthenticatedPublisher.publish(event, to: relay, authPrivateKeyHex: key) { result in
                switch result {
                case .success: continuation.resume(returning: true)
                case .failure: continuation.resume(returning: false)
                }
              }
            }
          }
        }
        for await success in group where success { accepted += 1 }
      }
    }
    return accepted
  }

  private static func nextTimestamp(after version: ArticleDraftVersion?) -> Timestamp {
    let seconds = max(Int64(Date().timeIntervalSince1970), (version?.timestamp ?? 0) + 1)
    return Timestamp(date: Date(timeIntervalSince1970: Double(seconds)))
  }

  private static func encrypt(_ plaintext: String, owner: String, key: String) throws -> String {
    let conversationKey = try NIP44.conversationKey(privateKeyHex: key, publicKeyHex: owner)
    return try NIP44.encrypt(plaintext, conversationKey: conversationKey)
  }

  private static func decrypt(_ ciphertext: String, owner: String, key: String) throws -> String {
    let conversationKey = try NIP44.conversationKey(privateKeyHex: key, publicKeyHex: owner)
    return try NIP44.decrypt(ciphertext, conversationKey: conversationKey)
  }
}
