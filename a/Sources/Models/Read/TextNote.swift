// a

import Foundation
import NostrKit
import SwiftData

struct PersistedTextNoteSummary: Hashable, Sendable {
  enum Origin: Hashable, Sendable {
    case historicalRelay
    case liveRelay
    case localPublish
  }

  let id: String
  let eventId: String
  let publicKey: String
  let content: String
  let createdAt: Date
  let eventCreatedAt: Date
  let replyEventId: String?
  let hashtags: [String]
  let isSensitiveContent: Bool
  let sensitiveContentReason: String
  let origin: Origin
  let repost: FeedRepost?
  /// A kind 6 repost whose original note has not been resolved yet. Keeping
  /// the typed reference lets the visible row finish the lookup lazily under
  /// the selected account's external-relay privacy policy.
  let unresolvedRepostReference: NostrEventReference?
  /// The note's `e` tags, so a row built from this summary keeps its reply
  /// context (the answered note's author and relay hint).
  let eventTags: [NostrTag]

  var actorPublicKey: String {
    repost?.publicKey ?? publicKey
  }

  init(
    id: String? = nil,
    eventId: String,
    publicKey: String,
    content: String,
    createdAt: Date,
    eventCreatedAt: Date? = nil,
    replyEventId: String? = nil,
    hashtags: [String] = [],
    isSensitiveContent: Bool = false,
    sensitiveContentReason: String = "",
    origin: Origin = .historicalRelay,
    repost: FeedRepost? = nil,
    unresolvedRepostReference: NostrEventReference? = nil,
    eventTags: [NostrTag] = []
  ) {
    self.id = id ?? eventId
    self.eventId = eventId
    self.publicKey = publicKey
    self.content = content
    self.createdAt = createdAt
    self.eventCreatedAt = eventCreatedAt ?? createdAt
    self.replyEventId = replyEventId
    self.hashtags = hashtags
    self.isSensitiveContent = isSensitiveContent
      || ContentSafetyPolicy.hasSensitiveHashtag(hashtags)
    self.sensitiveContentReason = sensitiveContentReason
    self.origin = origin
    self.repost = repost
    self.unresolvedRepostReference = unresolvedRepostReference
    self.eventTags = eventTags
  }
}

enum TextNoteFeedPolicy {
  static let maximumFutureSkew: TimeInterval = 5 * 60

  private static let technicalRosterHeader = "channel:__roster"
  private static let minimumTechnicalRosterPayloadLength = 128
  private static let maximumTechnicalRosterPayloadLength = 8_192

  static func accepts(createdAt: Date, now: Date = Date()) -> Bool {
    createdAt <= now.addingTimeInterval(maximumFutureSkew)
  }

  static let rejectedContentMessage = "This looks like encoded data, not a post. A base64 image can still be published."

  static func accepts(content: String) -> Bool {
    if isTechnicalTransportEnvelope(content) || isMachineReadableDocument(content) {
      return false
    }
    if InlineNoteImage.match(in: content) != nil {
      return true
    }
    return !isOpaqueTokenDump(content)
  }

  static func isTechnicalTransportEnvelope(_ content: String) -> Bool {
    let lines = content.split(
      omittingEmptySubsequences: false,
      whereSeparator: { $0.isNewline }
    )
    guard lines.count == 2,
      lines[0] == technicalRosterHeader,
      lines[1].count >= minimumTechnicalRosterPayloadLength,
      lines[1].count <= maximumTechnicalRosterPayloadLength,
      lines[1].count.isMultiple(of: 2)
    else {
      return false
    }

    return lines[1].utf8.allSatisfy { byte in
      (48...57).contains(byte)
        || (65...70).contains(byte)
        || (97...102).contains(byte)
    }
  }

  /// A note whose whole body is a JSON object or array. Custom protocols publish
  /// these as kind 1, and they are not social text. A sentence that merely
  /// contains quotes or braces stays visible.
  static func isMachineReadableDocument(_ content: String) -> Bool {
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    let candidate = singleCodeFenceBody(trimmed) ?? trimmed
    guard candidate.count >= 2,
      let first = candidate.first,
      let last = candidate.last,
      (first == "{" && last == "}") || (first == "[" && last == "]"),
      let data = candidate.data(using: .utf8)
    else {
      return false
    }

    return (try? JSONSerialization.jsonObject(with: data)) != nil
  }

  private static func singleCodeFenceBody(_ content: String) -> String? {
    guard content.hasPrefix("```") else { return nil }
    let remainder = content.dropFirst(3)
    guard let newline = remainder.firstIndex(where: \.isNewline) else { return nil }
    let body = remainder[remainder.index(after: newline)...]
    guard body.hasSuffix("```") else { return nil }
    let inner = body.dropLast(3).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !inner.isEmpty else { return nil }
    return inner
  }

  /// A note made of long token runs, such as the wrapped blobs in the feed.
  /// URLs and Nostr identifiers are removed first. Real sentences keep enough words to stay.
  private static func isOpaqueTokenDump(_ content: String) -> Bool {
    let stripped = strippingTransportTokens(from: content)
    let scalars = stripped.unicodeScalars.filter {
      !CharacterSet.whitespacesAndNewlines.contains($0)
    }
    guard scalars.count >= 80 else { return false }

    let tokenCount = scalars.filter(isTokenScalar).count
    guard Double(tokenCount) / Double(scalars.count) >= 0.92 else { return false }

    let plainWords = stripped.split(whereSeparator: \.isWhitespace).filter(isPlainWord)
    return plainWords.count < 4
  }

  private static func strippingTransportTokens(from content: String) -> String {
    let range = NSRange(content.startIndex..., in: content)
    return transportTokenPattern.stringByReplacingMatches(
      in: content,
      range: range,
      withTemplate: " "
    )
  }

  private static func isTokenScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 48...57, 65...90, 97...122:
      return true
    case 43, 47, 61, 45, 95, 58:
      return true
    default:
      return false
    }
  }

  private static func isPlainWord(_ word: Substring) -> Bool {
    let scalars = word.unicodeScalars
    let letters = scalars.filter { CharacterSet.letters.contains($0) }
    guard letters.count >= 2, letters.count <= 24, letters.count == scalars.count else { return false }
    let vowels = CharacterSet(charactersIn: "aeiouáéíóúüAEIOUÁÉÍÓÚÜ")
    return letters.contains { vowels.contains($0) }
  }

  private static let transportTokenPattern: NSRegularExpression = {
    let pattern = #"(?i)(?:https?://|wss?://|www\.|nostr:)[^\s]+|\b(?:npub|nsec|note|nevent|nprofile|naddr)1[0-9a-z]{20,}\b"#
    return try! NSRegularExpression(pattern: pattern)
  }()
}

enum InlineNoteImage {
  struct Match {
    let data: Data
    /// Text that remains once the image payload is removed.
    let displayText: String
  }

  static func match(in content: String) -> Match? {
    if let dataImage = firstDataImage(in: content),
      let data = decodedImageData(dataImage.payload)
    {
      var text = content
      text.removeSubrange(dataImage.range)
      return Match(data: data, displayText: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    let compact = String(content.unicodeScalars.filter {
      !CharacterSet.whitespacesAndNewlines.contains($0)
    })
    guard compact.count >= 32, compact.count <= 8_000_000 else { return nil }

    if let data = decodedImageData(compact) {
      return Match(data: data, displayText: "")
    }

    guard let colon = compact.firstIndex(of: ":") else { return nil }
    let prefix = compact[..<colon]
    guard prefix.count <= 16, prefix.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
    let payload = String(compact[compact.index(after: colon)...])
    guard let data = decodedImageData(payload) else { return nil }
    return Match(data: data, displayText: "")
  }

  private struct DataImage {
    let payload: String
    let range: Range<String.Index>
  }

  private static func firstDataImage(in content: String) -> DataImage? {
    guard let match = dataImagePattern.firstMatch(
      in: content,
      range: NSRange(content.startIndex..., in: content)
    ),
      let fullRange = Range(match.range, in: content),
      match.numberOfRanges > 1,
      let payloadRange = Range(match.range(at: 1), in: content)
    else {
      return nil
    }
    return DataImage(payload: String(content[payloadRange]), range: fullRange)
  }

  private static func decodedImageData(_ payload: String) -> Data? {
    guard let data = decodeBase64(payload), isImageData(data) else { return nil }
    return data
  }

  private static func decodeBase64(_ string: String) -> Data? {
    let filtered = string.unicodeScalars.filter {
      !CharacterSet.whitespacesAndNewlines.contains($0)
    }
    var cleaned = String(String.UnicodeScalarView(filtered))
    if let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters), data.count >= 24 {
      return data
    }

    cleaned = cleaned.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    let remainder = cleaned.count % 4
    if remainder > 0 {
      cleaned.append(String(repeating: "=", count: 4 - remainder))
    }
    guard let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters), data.count >= 24 else {
      return nil
    }
    return data
  }

  private static func isImageData(_ data: Data) -> Bool {
    let bytes = [UInt8](data.prefix(16))
    if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return true }
    if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return true }
    if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return true }
    if data.count >= 12,
      bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
      data.subdata(in: 8..<12) == Data("WEBP".utf8)
    {
      return true
    }
    if bytes.count >= 12, bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
      return true
    }
    return false
  }

  private static let dataImagePattern: NSRegularExpression = {
    let pattern = #"(?i)data:image/[a-z0-9.+-]+;base64,([A-Za-z0-9+/=\s]+)"#
    return try! NSRegularExpression(pattern: pattern)
  }()
}

enum TextNoteFeedScope: Equatable {
  case global
  case authors(Set<String>)
  case terms([String])
  case verse(authors: Set<String>, hashtags: [String])

  var debugDescription: String {
    switch self {
    case .global:
      return "global"
    case .authors(let authors):
      return "authors(\(authors.count))"
    case .terms(let terms):
      return "terms(\(Self.normalizedTerms(terms).joined(separator: ",")))"
    case .verse(let authors, let hashtags):
      let tags = Self.normalizedTerms(hashtags).joined(separator: ",")
      return "verse(authors=\(authors.count),hashtags=\(tags))"
    }
  }

  var isGlobal: Bool {
    if case .global = self {
      return true
    }

    return false
  }

  var relayAuthors: [String]? {
    guard case .authors(let authors) = self else { return nil }
    return Array(authors).sorted()
  }

  func relayAuthorChunks(maximumCount: Int) -> [[String]] {
    guard case .authors(let authors) = self else { return [] }
    let ordered = authors.sorted()
    let chunkSize = max(1, maximumCount)
    return stride(from: 0, to: ordered.count, by: chunkSize).map { start in
      Array(ordered[start..<min(start + chunkSize, ordered.count)])
    }
  }

  var normalizedTerms: [String] {
    switch self {
    case .terms(let terms):
      return Self.normalizedTerms(terms)
    case .verse(_, let hashtags):
      return Self.normalizedTerms(hashtags)
    case .global, .authors:
      return []
    }
  }

  var relayHashtags: [String] {
    switch self {
    case .terms(let rawTerms):
      return rawTerms
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        .filter { $0.hasPrefix("#") }
        .map { String($0.drop(while: { $0 == "#" })) }
        .filter { !$0.isEmpty }
        .uniqued()
    case .verse(_, let hashtags):
      return Self.normalizedTerms(hashtags)
    case .global, .authors:
      return []
    }
  }

  var relaySearchTerms: [String] {
    guard case .terms(let terms) = self else { return [] }
    return terms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty && !$0.hasPrefix("#") }
      .uniqued()
  }

  func matches(_ note: RTextNote) -> Bool {
    matches(publicKey: note.publicKey, content: note.content)
      || matches(hashtags: note.taggedHashtags)
  }

  func matches(_ summary: PersistedTextNoteSummary) -> Bool {
    matches(actorPublicKey: summary.actorPublicKey, contentPublicKey: summary.publicKey, content: summary.content)
      || matches(hashtags: summary.hashtags)
  }

  func matches(_ event: Event) -> Bool {
    switch self {
    case .global:
      return true
    case .authors(let authors):
      return authors.contains(event.publicKey)
    case .terms:
      if matches(publicKey: event.publicKey, content: event.content) {
        return true
      }

      let tags = Set(
        event.tags
          .filter { $0.id.lowercased() == "t" }
          .compactMap { $0.otherInformation.first?.lowercased() }
      )
      return !tags.isDisjoint(with: Set(relayHashtags))
    case .verse(let authors, let hashtags):
      if authors.contains(event.publicKey) {
        return true
      }

      if matches(publicKey: event.publicKey, content: event.content) {
        return true
      }

      let tags = Set(
        event.tags
          .filter { $0.id.lowercased() == "t" }
          .compactMap { $0.otherInformation.first?.lowercased() }
      )
      return !tags.isDisjoint(with: Set(Self.normalizedTerms(hashtags)))
    }
  }

  func matches(publicKey: String, content: String) -> Bool {
    matches(actorPublicKey: publicKey, contentPublicKey: publicKey, content: content)
  }

  private func matches(actorPublicKey: String, contentPublicKey: String, content: String) -> Bool {
    switch self {
    case .global:
      return true
    case .authors(let authors):
      return authors.contains(actorPublicKey)
    case .terms:
      let terms = normalizedTerms
      guard !terms.isEmpty else { return false }

      let lowercasedContent = content.lowercased()
      return terms.contains { term in
        contentPublicKey.lowercased().contains(term)
          || actorPublicKey.lowercased().contains(term)
          || lowercasedContent.contains(term)
          || lowercasedContent.contains("#\(term)")
      }
    case .verse(let authors, let hashtags):
      if authors.contains(actorPublicKey) {
        return true
      }

      let terms = Self.normalizedTerms(hashtags)
      guard !terms.isEmpty else { return false }

      let lowercasedContent = content.lowercased()
      return terms.contains { term in
        lowercasedContent.contains("#\(term)") || lowercasedContent.contains(term)
      }
    }
  }

  private func matches(hashtags: [String]) -> Bool {
    let normalizedHashtags = Set(Self.normalizedTerms(hashtags))
    guard !normalizedHashtags.isEmpty else { return false }

    switch self {
    case .global:
      return true
    case .authors:
      return false
    case .terms, .verse:
      return !normalizedHashtags.isDisjoint(with: Set(relayHashtags))
    }
  }

  static func normalizedTerms(_ rawTerms: [String]) -> [String] {
    rawTerms
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .map { term in
        String(term.drop(while: { $0 == "#" }))
      }
      .filter { !$0.isEmpty }
      .uniqued()
  }
}

private extension Array where Element: Hashable {
  func uniqued() -> [Element] {
    var seen = Set<Element>()
    return filter { seen.insert($0).inserted }
  }
}

enum FeedScope: Hashable, Sendable {
  case global
  case verse(authors: Set<String>, hashtags: Set<String>)
  case crew(pubkeys: Set<String>)
  case profile(pubkey: String)

  var textNoteFeedScope: TextNoteFeedScope {
    switch self {
    case .global:
      return .global
    case .verse(let authors, let hashtags):
      return .verse(authors: authors, hashtags: Array(hashtags).sorted())
    case .crew(let pubkeys):
      return .authors(pubkeys)
    case .profile(let pubkey):
      return .authors([pubkey])
    }
  }

  var debugDescription: String {
    textNoteFeedScope.debugDescription
  }

  var includesReplies: Bool {
    if case .profile = self {
      return true
    }

    return false
  }

  /// False when the filter names no one and nothing: a crew with nobody in it
  /// or a verse with no watchers selects no notes, so there is nothing to ask.
  var selectsNotes: Bool {
    switch self {
    case .global, .profile:
      return true
    case .verse(let authors, let hashtags):
      return !authors.isEmpty || !hashtags.isEmpty
    case .crew(let pubkeys):
      return !pubkeys.isEmpty
    }
  }

  func accepts(_ item: FeedItem) -> Bool {
    TextNoteFeedPolicy.accepts(content: item.content)
      && (includesReplies || item.repost != nil || !item.isReply)
  }
}

struct FeedCursor: Hashable, Sendable {
  let until: Int64

  init(until: Int64) {
    self.until = until
  }

  init(date: Date) {
    self.until = Int64(date.timeIntervalSince1970)
  }

  var date: Date {
    Date(timeIntervalSince1970: TimeInterval(until))
  }
}

struct FeedPage<Item: Sendable>: Sendable {
  let items: [Item]
  let cursor: FeedCursor?
  let exhausted: Bool
}

struct NostrEventReference: Hashable, Sendable, Identifiable {
  let id: String
  let relayHints: [String]
  let kind: Int?
  let publicKey: String?

  init(
    id: String,
    relayHints: [String] = [],
    kind: Int? = nil,
    publicKey: String? = nil
  ) {
    self.id = id
    self.relayHints = relayHints
    self.kind = kind
    self.publicKey = publicKey
  }

  init?(rawValue: String) {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasNostrScheme = trimmed.range(
      of: "nostr:",
      options: [.anchored, .caseInsensitive]
    ) != nil
    let token = hasNostrScheme
      ? String(trimmed.dropFirst("nostr:".count))
      : trimmed

    guard let decoded = try? NIP19Codec.decode(token) else { return nil }

    switch decoded.entity {
    case .note:
      self.init(id: hex_encode(decoded.data))
    case .event:
      guard let decodedEvent = Self.decodeNEvent(decoded.data) else { return nil }
      self.init(
        id: decodedEvent.id,
        relayHints: decodedEvent.relayHints,
        kind: decodedEvent.kind,
        publicKey: decodedEvent.publicKey
      )
    default:
      return nil
    }
  }

  init?(url: URL) {
    guard url.scheme == "nostr" else { return nil }

    let token: String
    if let host = url.host, !host.isEmpty {
      token = host
    } else {
      token = url.absoluteString.replacingOccurrences(of: "nostr:", with: "")
    }

    self.init(rawValue: "nostr:\(token)")
  }

  var canonicalLink: String {
    encodedIdentifier.map { "nostr:\($0)" } ?? "nostr:\(id)"
  }

  /// The bare NIP-19 `note1` of the id, nil when the id is not 32 bytes.
  var noteIdentifier: String? {
    guard let bytes = hex_decode(id), bytes.count == 32 else { return nil }
    return try? NIP19Codec.encode(.note, bytes: bytes)
  }

  /// What other clients paste: `nevent1` when there is a relay hint, author or
  /// kind to carry, `note1` otherwise; nil when the id is not 32 bytes.
  var encodedIdentifier: String? {
    guard let bytes = hex_decode(id), bytes.count == 32 else {
      return nil
    }

    if kind != nil || publicKey != nil || !relayHints.isEmpty {
      var tlv: [UInt8] = [0, UInt8(bytes.count)] + bytes
      for relayHint in relayHints.prefix(3) {
        let relayBytes = Array(relayHint.utf8.prefix(255))
        tlv.append(contentsOf: [1, UInt8(relayBytes.count)] + relayBytes)
      }
      if let publicKey, let publicKeyBytes = hex_decode(publicKey), publicKeyBytes.count == 32 {
        tlv.append(contentsOf: [2, 32] + publicKeyBytes)
      }
      if let kind {
        let value = UInt32(clamping: kind)
        tlv.append(contentsOf: [
          3, 4,
          UInt8((value >> 24) & 0xff),
          UInt8((value >> 16) & 0xff),
          UInt8((value >> 8) & 0xff),
          UInt8(value & 0xff),
        ])
      }
      return try? NIP19Codec.encode(.event, bytes: tlv)
    }

    return noteIdentifier
  }

  var url: URL? {
    URL(string: canonicalLink)
  }

  private static func decodeNEvent(
    _ data: Data
  ) -> (id: String, relayHints: [String], kind: Int?, publicKey: String?)? {
    var index = 0
    var eventID: String?
    var relayHints: [String] = []
    var eventKind: Int?
    var publicKey: String?

    while index + 2 <= data.count {
      let type = data[index]
      let length = Int(data[index + 1])
      index += 2

      guard index + length <= data.count else { break }

      let value = Data(data[index..<index + length])
      index += length

      switch type {
      case 0 where length == 32:
        eventID = hex_encode(value)
      case 1:
        if let relayHint = String(data: value, encoding: .utf8),
          !relayHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          relayHints.append(relayHint)
        }
      case 2 where length == 32:
        publicKey = hex_encode(value)
      case 3 where length == 4:
        eventKind = value.reduce(0) { partial, byte in
          (partial << 8) | Int(byte)
        }
      default:
        break
      }
    }

    guard let eventID else { return nil }
    return (eventID, relayHints, eventKind, publicKey)
  }
}

struct NostrEventLinkMatch {
  let range: Range<String.Index>
  let reference: NostrEventReference
  let url: URL?
}

enum NostrEventLinks {
  private static let bech32Characters = "023456789acdefghjklmnpqrstuvwxyz"
  private static let regex = try? NSRegularExpression(
    pattern: "(?<![A-Za-z0-9_/:])(?:nostr:)?((?:note|nevent)1[\(bech32Characters)]+)",
    options: [.caseInsensitive]
  )

  static func matches(in content: String) -> [NostrEventLinkMatch] {
    guard let regex else { return [] }

    let source = content as NSString
    let matches = regex.matches(
      in: content,
      range: NSRange(location: 0, length: source.length)
    )
    return WebURLRanges.excludingURLs(matches, in: content)
      .compactMap { result in
        guard let range = Range(result.range, in: content) else { return nil }

        let rawText = String(content[range])
        guard let reference = NostrEventReference(rawValue: rawText) else {
          return nil
        }

        let normalizedLink = rawText.lowercased().hasPrefix("nostr:")
          ? rawText
          : "nostr:\(rawText)"
        return NostrEventLinkMatch(
          range: range,
          reference: reference,
          url: URL(string: normalizedLink) ?? reference.url
        )
      }
  }

  static func firstReference(in content: String) -> NostrEventReference? {
    matches(in: content).first?.reference
  }

  static func references(in content: String, limit: Int) -> [NostrEventReference] {
    guard limit > 0 else { return [] }
    var seen = Set<String>()
    var references: [NostrEventReference] = []

    for match in matches(in: content) where references.count < limit {
      guard seen.insert(match.reference.id).inserted else { continue }
      references.append(match.reference)
    }
    return references
  }

  static func removing(
    _ references: [NostrEventReference],
    from content: String
  ) -> String {
    let eventIDs = Set(references.map(\.id))
    guard !eventIDs.isEmpty else { return content }

    var result = content
    for match in matches(in: content).reversed()
    where eventIDs.contains(match.reference.id) {
      result.removeSubrange(match.range)
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func isOnlyEventLink(_ content: String) -> Bool {
    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let match = matches(in: trimmed).first else { return false }
    return match.range.lowerBound == trimmed.startIndex
      && match.range.upperBound == trimmed.endIndex
  }

  static func removingFirstReference(from content: String) -> String {
    guard let match = matches(in: content).first else { return content }

    var result = content
    result.removeSubrange(match.range)
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct NostrTag: Hashable, Sendable {
  let id: String
  let values: [String]

  init(id: String, values: [String]) {
    self.id = id
    self.values = values
  }

  init(eventTag: EventTag) {
    self.id = eventTag.id
    self.values = eventTag.otherInformation
  }
}

struct FeedItem: Identifiable, Hashable, Sendable {
  let id: String
  let eventId: String
  let pubkey: String
  let createdAt: Date
  let eventCreatedAt: Date
  let createdAtTimestamp: Int64
  let content: String
  let tags: [NostrTag]
  let replyTo: String?
  let rootEventId: String?
  let hashtags: [String]
  let isSensitiveContent: Bool
  let sensitiveContentReason: String
  let repost: FeedRepost?
  let unresolvedRepostReference: NostrEventReference?

  var actorPublicKey: String {
    repost?.publicKey ?? pubkey
  }

  var isEligibleForFeed: Bool {
    TextNoteFeedPolicy.accepts(content: content)
      && (repost != nil || !isReply)
  }

  var isReply: Bool {
    guard repost == nil else { return false }
    return replyTo?.isEmpty == false || rootEventId?.isEmpty == false
  }

  init(
    id: String,
    eventId: String? = nil,
    pubkey: String,
    createdAt: Date,
    eventCreatedAt: Date? = nil,
    createdAtTimestamp: Int64,
    content: String,
    tags: [NostrTag],
    replyTo: String?,
    rootEventId: String?,
    hashtags: [String],
    isSensitiveContent: Bool,
    sensitiveContentReason: String,
    repost: FeedRepost? = nil,
    unresolvedRepostReference: NostrEventReference? = nil
  ) {
    self.id = id
    self.eventId = eventId ?? id
    self.pubkey = pubkey
    self.createdAt = createdAt
    self.eventCreatedAt = eventCreatedAt ?? createdAt
    self.createdAtTimestamp = createdAtTimestamp
    self.content = content
    self.tags = tags
    self.replyTo = replyTo
    self.rootEventId = rootEventId
    self.hashtags = hashtags
    self.isSensitiveContent = isSensitiveContent
      || ContentSafetyPolicy.hasSensitiveHashtag(hashtags)
    self.sensitiveContentReason = sensitiveContentReason
    self.repost = repost
    self.unresolvedRepostReference = unresolvedRepostReference
  }

  init(event: Event) {
    self.init(textNoteEvent: event)
  }

  init(textNoteEvent event: Event) {
    let tags = event.tags.map(NostrTag.init(eventTag:))
    let replyTags = tags.filter {
      $0.id.lowercased() == "e" && !Self.hasMarker("mention", in: $0)
    }
    let parsedRootEventID =
      Self.eventID(in: replyTags, marker: "root") ?? replyTags.first?.values.first
    let parsedReplyEventID =
      Self.eventID(in: replyTags, marker: "reply") ?? replyTags.last?.values.first
    let rootEventId = parsedRootEventID == event.id ? nil : parsedRootEventID
    let replyTo = parsedReplyEventID == event.id ? rootEventId : parsedReplyEventID
    let sensitiveWarning = Self.contentWarning(from: tags)
    let hashtags = Self.hashtags(from: tags)
    let timestamp = Int64(event.createdAt.timestamp)

    self.init(
      id: event.id,
      pubkey: event.publicKey,
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      createdAtTimestamp: timestamp,
      content: event.content,
      tags: tags,
      replyTo: replyTo,
      rootEventId: rootEventId,
      hashtags: hashtags,
      isSensitiveContent: sensitiveWarning.isSensitive,
      sensitiveContentReason: sensitiveWarning.reason
    )
  }

  init?(networkEvent event: Event, includeReplies: Bool = false) {
    switch event.kind {
    case .textNote:
      guard TextNoteFeedPolicy.accepts(content: event.content) else { return nil }
      self.init(textNoteEvent: event)
      guard includeReplies || isEligibleForFeed else { return nil }
    case .custom(let kind) where kind == 6:
      if let originalEvent = RRepost.embeddedTextNoteEvent(from: event) {
        guard TextNoteFeedPolicy.accepts(content: originalEvent.content) else { return nil }
        self.init(repostEvent: event, originalEvent: originalEvent)
      } else {
        guard let reference = RRepost.originalReference(from: event) else { return nil }
        let timestamp = Int64(event.createdAt.timestamp)
        self.init(
          id: event.id,
          eventId: reference.id,
          pubkey: reference.publicKey ?? "",
          createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
          eventCreatedAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
          createdAtTimestamp: timestamp,
          content: "",
          tags: [],
          replyTo: nil,
          rootEventId: nil,
          hashtags: [],
          isSensitiveContent: false,
          sensitiveContentReason: "",
          repost: FeedRepost(repostEvent: event),
          unresolvedRepostReference: reference
        )
      }
    default:
      return nil
    }
  }

  /// This repost row with its note in place of the unresolved reference:
  /// the same id, time and reposter, so it replaces the row without adding
  /// a second one. Nil when the row is not waiting for that note.
  func resolvingRepost(with original: FeedItem) -> FeedItem? {
    guard let repost,
      unresolvedRepostReference?.id == original.eventId,
      original.repost == nil
    else {
      return nil
    }
    return FeedItem(
      id: id,
      eventId: original.eventId,
      pubkey: original.pubkey,
      createdAt: createdAt,
      eventCreatedAt: original.eventCreatedAt,
      createdAtTimestamp: createdAtTimestamp,
      content: original.content,
      tags: original.tags,
      replyTo: original.replyTo,
      rootEventId: original.rootEventId,
      hashtags: original.hashtags,
      isSensitiveContent: original.isSensitiveContent,
      sensitiveContentReason: original.sensitiveContentReason,
      repost: repost
    )
  }

  init(repostEvent: Event, originalEvent: Event) {
    let originalItem = FeedItem(textNoteEvent: originalEvent)
    let timestamp = Int64(repostEvent.createdAt.timestamp)
    self.init(
      id: repostEvent.id,
      eventId: originalItem.eventId,
      pubkey: originalItem.pubkey,
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      eventCreatedAt: originalItem.eventCreatedAt,
      createdAtTimestamp: timestamp,
      content: originalItem.content,
      tags: originalItem.tags,
      replyTo: originalItem.replyTo,
      rootEventId: originalItem.rootEventId,
      hashtags: originalItem.hashtags,
      isSensitiveContent: originalItem.isSensitiveContent,
      sensitiveContentReason: originalItem.sensitiveContentReason,
      repost: FeedRepost(repostEvent: repostEvent)
    )
  }

  init(textNote: RTextNote) {
    self.init(
      id: textNote.eventId,
      eventId: textNote.eventId,
      pubkey: textNote.publicKey,
      createdAt: textNote.createdAt,
      eventCreatedAt: textNote.createdAt,
      createdAtTimestamp: Int64(textNote.createdAt.timeIntervalSince1970),
      content: textNote.content,
      tags: textNote.taggedHashtags.map { NostrTag(id: "t", values: [$0]) } + textNote.eventTags,
      replyTo: textNote.replyEventId.isEmpty ? textNote.reply?.eventId : textNote.replyEventId,
      rootEventId: textNote.rootEventId.isEmpty ? textNote.rootReply?.eventId : textNote.rootEventId,
      hashtags: textNote.taggedHashtags,
      isSensitiveContent: textNote.isSensitiveContent,
      sensitiveContentReason: textNote.sensitiveContentReason
    )
  }

  init?(repost: RRepost) {
    guard let textNote = repost.targetTextNote else {
      guard !repost.targetEventId.isEmpty, !repost.targetPublicKey.isEmpty else { return nil }
      let timestamp = Int64(repost.createdAt.timeIntervalSince1970)
      self.init(
        id: repost.eventId,
        eventId: repost.targetEventId,
        pubkey: repost.targetPublicKey,
        createdAt: repost.createdAt,
        eventCreatedAt: repost.createdAt,
        createdAtTimestamp: timestamp,
        content: "",
        tags: [],
        replyTo: nil,
        rootEventId: nil,
        hashtags: [],
        isSensitiveContent: false,
        sensitiveContentReason: "",
        repost: FeedRepost(repost: repost),
        unresolvedRepostReference: NostrEventReference(
          id: repost.targetEventId,
          kind: 1,
          publicKey: repost.targetPublicKey
        )
      )
      return
    }
    guard TextNoteFeedPolicy.accepts(content: textNote.content) else {
      return nil
    }
    self.init(
      id: repost.eventId,
      eventId: textNote.eventId,
      pubkey: textNote.publicKey,
      createdAt: repost.createdAt,
      eventCreatedAt: textNote.createdAt,
      createdAtTimestamp: Int64(repost.createdAt.timeIntervalSince1970),
      content: textNote.content,
      tags: textNote.taggedHashtags.map { NostrTag(id: "t", values: [$0]) } + textNote.eventTags,
      replyTo: textNote.replyEventId.isEmpty ? textNote.reply?.eventId : textNote.replyEventId,
      rootEventId: textNote.rootEventId.isEmpty ? textNote.rootReply?.eventId : textNote.rootEventId,
      hashtags: textNote.taggedHashtags,
      isSensitiveContent: textNote.isSensitiveContent,
      sensitiveContentReason: textNote.sensitiveContentReason,
      repost: FeedRepost(repost: repost)
    )
  }

  init(summary: PersistedTextNoteSummary) {
    self.init(
      id: summary.id,
      eventId: summary.eventId,
      pubkey: summary.publicKey,
      createdAt: summary.createdAt,
      eventCreatedAt: summary.eventCreatedAt,
      createdAtTimestamp: Int64(summary.createdAt.timeIntervalSince1970),
      content: summary.content,
      tags: summary.hashtags.map { NostrTag(id: "t", values: [$0]) } + summary.eventTags,
      replyTo: summary.replyEventId,
      rootEventId: nil,
      hashtags: summary.hashtags,
      isSensitiveContent: summary.isSensitiveContent,
      sensitiveContentReason: summary.sensitiveContentReason,
      repost: summary.repost,
      unresolvedRepostReference: summary.unresolvedRepostReference
    )
  }

  var sensitiveContentLabel: String {
    let trimmedReason = sensitiveContentReason.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedReason.isEmpty ? "Sensitive content" : trimmedReason
  }

  private static func eventID(in tags: [NostrTag], marker: String) -> String? {
    tags.first {
      $0.values.dropFirst().contains { $0.lowercased() == marker }
    }?.values.first
  }

  private static func hasMarker(_ marker: String, in tag: NostrTag) -> Bool {
    tag.values.dropFirst().contains { $0.lowercased() == marker }
  }

  private static func hashtags(from tags: [NostrTag]) -> [String] {
    tags
      .filter { $0.id.lowercased() == "t" }
      .compactMap { $0.values.first?.lowercased() }
      .map { String($0.drop(while: { $0 == "#" })) }
      .filter { !$0.isEmpty }
      .uniqued()
  }

  private static func contentWarning(from tags: [NostrTag]) -> (isSensitive: Bool, reason: String) {
    ContentSafetyPolicy.contentWarning(from: tags)
  }
}

struct FeedRepost: Hashable, Sendable {
  let eventId: String
  let publicKey: String
  let createdAt: Date
  let createdAtTimestamp: Int64

  init(eventId: String, publicKey: String, createdAt: Date, createdAtTimestamp: Int64) {
    self.eventId = eventId
    self.publicKey = publicKey
    self.createdAt = createdAt
    self.createdAtTimestamp = createdAtTimestamp
  }

  init(repostEvent event: Event) {
    let timestamp = Int64(event.createdAt.timestamp)
    self.init(
      eventId: event.id,
      publicKey: event.publicKey,
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      createdAtTimestamp: timestamp
    )
  }

  init(repost: RRepost) {
    self.init(
      eventId: repost.eventId,
      publicKey: repost.publicKey,
      createdAt: repost.createdAt,
      createdAtTimestamp: Int64(repost.createdAt.timeIntervalSince1970)
    )
  }
}

extension TextNoteFeedScope {
  func matches(_ item: FeedItem) -> Bool {
    matches(actorPublicKey: item.actorPublicKey, contentPublicKey: item.pubkey, content: item.content)
      || matchesFeedHashtags(item.hashtags)
  }

  private func matchesFeedHashtags(_ hashtags: [String]) -> Bool {
    let normalizedHashtags = Set(Self.normalizedTerms(hashtags))
    guard !normalizedHashtags.isEmpty else { return false }

    switch self {
    case .global:
      return true
    case .authors:
      return false
    case .terms, .verse:
      return !normalizedHashtags.isDisjoint(with: Set(relayHashtags))
    }
  }
}

// MARK: Event data module (temporal text note)
@Model
class RTextNote {
  @Attribute(.unique) var eventId: String
  var publicKey: String
  var content: String
  var createdAt: Date
  var userProfile: RUserProfile?
  var rootReply: RTextNote?
  var reply: RTextNote?
  var rootEventId: String = ""
  var replyEventId: String = ""
  var isSensitiveContent: Bool = false
  var sensitiveContentReason: String = ""
  var lastProfileFetchDate: Date?
  var taggedHashtagsText: String = ""
  /// The note's `e` tags as JSON (`[[name, value...]]`): the reply context of a
  /// row read from the cache needs the answered note's author and relay hint,
  /// which the ids above do not keep. Empty for rows stored before it existed,
  /// until the note arrives again (`backfillEventTags`).
  var eventTagsJSON: String = ""

  init(
    eventId: String,
    publicKey: String,
    content: String,
    createdAt: Date,
    userProfile: RUserProfile? = nil,
    rootReply: RTextNote? = nil,
    reply: RTextNote? = nil,
    rootEventId: String = "",
    replyEventId: String = "",
    isSensitiveContent: Bool = false,
    sensitiveContentReason: String = "",
    lastProfileFetchDate: Date? = nil,
    taggedHashtagsText: String = "",
    eventTagsJSON: String = ""
  ) {
    self.eventId = eventId
    self.publicKey = publicKey
    self.content = content
    self.createdAt = createdAt
    self.userProfile = userProfile
    self.rootReply = rootReply
    self.reply = reply
    self.rootEventId = rootEventId
    self.replyEventId = replyEventId
    self.isSensitiveContent = isSensitiveContent
    self.sensitiveContentReason = sensitiveContentReason
    self.lastProfileFetchDate = lastProfileFetchDate
    self.taggedHashtagsText = taggedHashtagsText
    self.eventTagsJSON = eventTagsJSON
  }

  /// The `e` tags stored with the note, in their original order.
  var eventTags: [NostrTag] {
    guard !eventTagsJSON.isEmpty,
      let data = eventTagsJSON.data(using: .utf8),
      let arrays = try? JSONDecoder().decode([[String]].self, from: data)
    else {
      return []
    }
    return arrays.compactMap { array in
      guard let name = array.first else { return nil }
      return NostrTag(id: name, values: Array(array.dropFirst()))
    }
  }

  /// Stores the `e` tags of a note saved before they were kept.
  func backfillEventTags(from event: Event) {
    guard eventTagsJSON.isEmpty else { return }
    eventTagsJSON = Self.eventTagsJSON(from: event)
  }

  var taggedHashtags: [String] {
    taggedHashtagsText
      .components(separatedBy: " ")
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
  }

  var sensitiveContentLabel: String {
    let trimmedReason = sensitiveContentReason.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedReason.isEmpty ? "Sensitive content" : trimmedReason
  }

  var contentFormatted: AttributedString? {
    let displayContent = NostrInlineText.displayContent(content)
    guard !displayContent.isEmpty else { return nil }
    return try? AttributedString(
      markdown: displayContent,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )
  }

  // First image URL (kept for backwards compatibility)
  var imageUrl: URL? {
    imageUrls.first
  }

  // All image URLs detected in content
  var imageUrls: [URL] {
    guard let content = contentFormatted else { return [] }
    var urls: [URL] = []
    for run in content.runs {
      if let link = run.link {
        let absolute = link.absoluteURL
        if absolute.isImageType() {
          urls.append(absolute)
        }
      }
    }
    return urls
  }

  // First video URL (kept as-is)
  var videoUrl: URL? {
    guard let content = contentFormatted else { return nil }
    for run in content.runs {
      if let link = run.link, link.absoluteURL.isVideoType() {
        return link.absoluteURL
      }
    }
    return nil
  }

  // Content with image links removed, preserving other text/links
  var contentWithoutImageLinks: AttributedString? {
    guard let attributed = contentFormatted else { return nil }
    var result = AttributedString()
    for run in attributed.runs {
      // Each run represents a contiguous range of attributes and characters
      let slice = attributed[run.range]
      if let link = run.link, link.absoluteURL.isImageType() {
        // Skip runs that are image links
        continue
      } else {
        result.append(slice)
      }
    }
    return result
  }
}

@Model
class RRepost {
  @Attribute(.unique) var eventId: String
  var publicKey: String
  var createdAt: Date
  var targetEventId: String
  var targetPublicKey: String
  var userProfile: RUserProfile?
  var targetTextNote: RTextNote?

  init(
    eventId: String,
    publicKey: String,
    createdAt: Date,
    targetEventId: String,
    targetPublicKey: String,
    userProfile: RUserProfile? = nil,
    targetTextNote: RTextNote? = nil
  ) {
    self.eventId = eventId
    self.publicKey = publicKey
    self.createdAt = createdAt
    self.targetEventId = targetEventId
    self.targetPublicKey = targetPublicKey
    self.userProfile = userProfile
    self.targetTextNote = targetTextNote
  }
}

// MARK: Event data module
class TextNoteVM: ObservableObject {
  @Published var publicKey: String
  @Published var content: String
  @Published var createdAt: Date
  @Published var userProfile: RUserProfile?
  @Published var rootReply: RTextNote?
  @Published var reply: RTextNote?
  @Published var isSensitiveContent: Bool
  @Published var sensitiveContentReason: String

  init(from textNote: RTextNote) {
    self.publicKey = textNote.publicKey
    self.content = textNote.content
    self.createdAt = textNote.createdAt
    self.userProfile = textNote.userProfile
    self.rootReply = textNote.rootReply
    self.reply = textNote.reply
    self.isSensitiveContent = textNote.isSensitiveContent
    self.sensitiveContentReason = textNote.sensitiveContentReason
  }
}

extension RTextNote {
  static func create(with event: Event) -> RTextNote {
    let sensitiveWarning = contentWarning(from: event)
    let replyTargets = replyTargets(from: event)
    return RTextNote(
      eventId: event.id,
      publicKey: event.publicKey,
      content: event.content,
      createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
      rootEventId: replyTargets.root,
      replyEventId: replyTargets.reply,
      isSensitiveContent: sensitiveWarning.isSensitive,
      sensitiveContentReason: sensitiveWarning.reason,
      taggedHashtagsText: hashtags(from: event).joined(separator: " "),
      eventTagsJSON: eventTagsJSON(from: event)
    )
  }

  static func eventTagsJSON(from event: Event) -> String {
    let arrays = event.tags
      .filter { $0.id.lowercased() == "e" }
      .map { [$0.id] + $0.otherInformation }
    guard !arrays.isEmpty,
      let data = try? JSONEncoder().encode(arrays),
      let json = String(data: data, encoding: .utf8)
    else {
      return ""
    }
    return json
  }

  static func hashtags(from event: Event) -> [String] {
    event.tags
      .filter { $0.id.lowercased() == "t" }
      .compactMap { $0.otherInformation.first?.lowercased() }
      .map { String($0.drop(while: { $0 == "#" })) }
      .filter { !$0.isEmpty }
      .uniqued()
  }

  private static func contentWarning(from event: Event) -> (isSensitive: Bool, reason: String) {
    ContentSafetyPolicy.contentWarning(from: event.tags.map(NostrTag.init(eventTag:)))
  }

  /// The note an event answers directly and the root of its thread (NIP-10
  /// markers, positional `e` tags otherwise); empty when it answers nothing.
  static func replyTargets(from event: Event) -> (root: String, reply: String) {
    let eventTags = event.tags.filter { $0.id.lowercased() == "e" }
    guard !eventTags.isEmpty else { return ("", "") }

    let replyCandidateTags = eventTags.filter { !hasMarker("mention", in: $0) }
    guard !replyCandidateTags.isEmpty else { return ("", "") }

    let root = eventID(in: replyCandidateTags, marker: "root")
      ?? replyCandidateTags.first?.otherInformation.first ?? ""
    let reply = eventID(in: replyCandidateTags, marker: "reply")
      ?? replyCandidateTags.last?.otherInformation.first ?? root

    let normalizedRoot = root == event.id ? "" : root
    let normalizedReply = reply == event.id ? normalizedRoot : reply
    return (normalizedRoot, normalizedReply)
  }

  private static func eventID(in tags: [EventTag], marker: String) -> String? {
    tags.first {
      $0.otherInformation.dropFirst().contains { $0.lowercased() == marker }
    }?.otherInformation.first
  }

  private static func hasMarker(_ marker: String, in tag: EventTag) -> Bool {
    tag.otherInformation.dropFirst().contains { $0.lowercased() == marker }
  }
}

extension RRepost {
  static func create(with event: Event, targetTextNote: RTextNote? = nil) -> RRepost? {
    guard let targetEventId = targetEventID(from: event) else { return nil }
    let targetPublicKey = targetPublicKey(from: event) ?? targetTextNote?.publicKey ?? ""
    guard !targetPublicKey.isEmpty else { return nil }

    return RRepost(
      eventId: event.id,
      publicKey: event.publicKey,
      createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
      targetEventId: targetEventId,
      targetPublicKey: targetPublicKey,
      targetTextNote: targetTextNote
    )
  }

  static func targetEventID(from event: Event) -> String? {
    event.tags.first { $0.id.lowercased() == "e" }?.otherInformation.first
  }

  static func targetPublicKey(from event: Event) -> String? {
    event.tags.first { $0.id.lowercased() == "p" }?.otherInformation.first
  }

  static func originalReference(from event: Event) -> NostrEventReference? {
    guard let eventID = targetEventID(from: event),
      let publicKey = targetPublicKey(from: event),
      !eventID.isEmpty,
      !publicKey.isEmpty
    else {
      return nil
    }

    let relayHints = event.tags
      .filter { $0.id.lowercased() == "e" && $0.otherInformation.first == eventID }
      .compactMap { tag -> String? in
        guard tag.otherInformation.count > 1 else { return nil }
        let hint = tag.otherInformation[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return hint.isEmpty ? nil : hint
      }
      .uniqued()

    return NostrEventReference(
      id: eventID,
      relayHints: relayHints,
      kind: 1,
      publicKey: publicKey
    )
  }

  /// The note a repost embeds, only when its id and signature verify. The
  /// reposter writes the content, so an unverified copy could put any words
  /// in the original author's name; without it the repost stays a reference
  /// and the note is looked up like any other.
  static func embeddedTextNoteEvent(from repostEvent: Event) -> Event? {
    guard let data = repostEvent.content.data(using: .utf8),
      let event = try? JSONDecoder().decode(Event.self, from: data),
      event.kind == .textNote,
      NostrEventVerifier.shared.isValid(event)
    else {
      return nil
    }

    return event
  }
}
