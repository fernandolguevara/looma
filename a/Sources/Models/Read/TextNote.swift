// a

import Foundation
import NostrKit
import SwiftData

enum NIP40 {
  private struct RelayInformation: Decodable {
    let supported_nips: [Int]
  }

  private static func timestamp(_ value: String?) -> Int64? {
    guard let value, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return Int64(value)
  }

  static func timestamp(of event: Event) -> Int64? {
    event.tags.lazy.filter { $0.id == "expiration" }
      .compactMap { timestamp($0.otherInformation.first) }.min()
  }

  static func expiration(in tags: [NostrTag]) -> Date? {
    date(tags.lazy.filter { $0.id == "expiration" }
      .compactMap { timestamp($0.values.first) }.min())
  }

  static func expiration(of event: Event) -> Date? {
    date(timestamp(of: event))
  }

  private static func date(_ timestamp: Int64?) -> Date? {
    timestamp.map { min(Date(timeIntervalSince1970: TimeInterval($0)), .distantFuture) }
  }

  static func hasExpired(_ date: Date?, now: Date = Date()) -> Bool {
    date.map { $0 <= now } ?? false
  }

  static func waitUntilExpiration(_ date: Date) async throws {
    var remaining = date.timeIntervalSinceNow
    while remaining > 0 {
      try await Task.sleep(for: .seconds(min(remaining, 86_400)))
      remaining = date.timeIntervalSinceNow
    }
    try Task.checkCancellation()
  }

  static func relaySupportsExpiration(_ relayURL: URL) async -> Bool {
    guard var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "wss"
    else { return false }
    components.scheme = "https"
    guard let url = components.url else { return false }
    var request = URLRequest(url: url, timeoutInterval: 4)
    request.setValue("application/nostr+json", forHTTPHeaderField: "Accept")
    guard let (data, response) = try? await URLSession.shared.data(for: request),
      (response as? HTTPURLResponse)?.statusCode == 200,
      let information = try? JSONDecoder().decode(RelayInformation.self, from: data)
    else { return false }
    return information.supported_nips.contains(40)
  }
}

enum TextNoteFeedPolicy {
  static let maximumFutureSkew: TimeInterval = 5 * 60
  static let typedPostKinds = LookupOnlyEventKind.all
  static let originalPostKinds = [1] + typedPostKinds
  static let repostableKinds = originalPostKinds + [1111]
  static let eventKinds: [EventKind] = [.textNote] + (NIP18.repostKinds + typedPostKinds).map(EventKind.custom)
  static let rawEventKinds = eventKinds.map(\.integerValue)
  static let homeEventKinds = eventKinds.filter { $0.integerValue != LookupOnlyEventKind.voiceReply }
  static let homeRawEventKinds = homeEventKinds.map(\.integerValue)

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
    guard content.hasPrefix(technicalRosterHeader) else { return false }
    let lines = content.split(
      maxSplits: 2,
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

      // Only a whole written tag counts: `#ai` must not select "again".
      guard content.contains(where: { $0 == "#" || $0 == "$" }) else { return false }
      return !Set(terms).isDisjoint(with: NIP24.hashtagNames(in: content))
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
  /// `repostsOnly` asks the store and the relays for reposts alone. A profile
  /// may have hundreds of notes between two reposts.
  case profile(pubkey: String, repostsOnly: Bool = false)

  /// The kinds this scope requests, when they are not its usual ones.
  var requestedEventKinds: [EventKind]? {
    guard case .profile(_, repostsOnly: true) = self else { return nil }
    return NIP18.repostKinds.map(EventKind.custom)
  }

  var textNoteFeedScope: TextNoteFeedScope {
    switch self {
    case .global:
      return .global
    case .verse(let authors, let hashtags):
      return .verse(authors: authors, hashtags: Array(hashtags).sorted())
    case .crew(let pubkeys):
      return .authors(pubkeys)
    case .profile(let pubkey, _):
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
    if case .profile(_, repostsOnly: true) = self, item.repost == nil { return false }
    return !item.isBlankNote
      && TextNoteFeedPolicy.accepts(content: item.content)
      && (includesReplies || item.repost != nil || !item.isReply)
  }

  func shows(_ item: FeedItem) -> Bool {
    accepts(item) && textNoteFeedScope.matches(item)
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
  var hasUnansweredSources = false
  var answeredCoverage: FeedAnsweredCoverage? = nil

  var completedCoverage: FeedAnsweredCoverage {
    answeredCoverage ?? (hasUnansweredSources ? .none : exhausted ? .exhausted : .page)
  }

  /// The answering relays ran out of rows for this range. With partial
  /// coverage the other relays still own their original cursors.
  var hasCompletedEmptyHistory: Bool {
    items.isEmpty && cursor == nil && completedCoverage == .exhausted
  }
}

enum FeedAnsweredCoverage: Equatable, Sendable {
  case none, exhausted, page

  mutating func merge(_ other: Self) {
    if self == .none || other == .page { self = other }
  }
}

struct NostrEventReference: Hashable, Sendable, Identifiable {
  let id: String
  let relayHints: [String]
  let kind: Int?
  let publicKey: String?

  var isRepost: Bool { kind.map(NIP18.repostKinds.contains) == true }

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

  /// Event kinds asked of relays when resolving a note or NIP-22 comment by id.
  var lookupTextNoteKinds: [EventKind] {
    switch kind {
    case 1: return [.textNote]
    case 1111: return [.custom(1111)]
    default: return [.textNote, .custom(1111)]
    }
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

  var webURL: URL? {
    encodedIdentifier.flatMap { URL(string: "https://njump.me/\($0)") }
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

/// The app an event says it was published from (NIP-89's `client` tag).
enum NIP89 {
  static let maximumClientNameLength = 40

  /// The name in the first `client` tag, on one line. Nil without one, or when
  /// the tag only holds the address of a handler event, which names nothing.
  static func clientName(in tags: [NostrTag]) -> String? {
    guard let value = tags.first(where: { $0.id == "client" })?.values.first else { return nil }
    let name = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard !name.isEmpty, !name.hasPrefix("31990:") else { return nil }
    return String(name.prefix(maximumClientNameLength))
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
  /// The address or signed edition of the article in a kind 16 repost.
  let repostedArticle: RepostedArticle?
  /// The address or signed edition of a non-article addressable event in a kind 16 repost.
  let repostedAddress: RepostedAddress?
  let typedContent: LookupOnlyEvent.Content?
  let nativeThreadTarget: ThreadTarget?
  let nativeReplyContext: ThreadReplyContext?

  var kind: Int {
    if repostedArticle != nil { return NostrAddressReference.articleKind }
    if let repostedAddress { return repostedAddress.kind }
    if let unresolvedRepostReference {
      return unresolvedRepostReference.kind ?? repost?.kind ?? 1
    }
    return typedContent?.eventKind ?? nativeThreadTarget?.focused.nostrKind ?? 1
  }

  var poll: NostrPoll? { typedContent?.poll }
  var expiresAt: Date? {
    let originalExpiration = NIP40.expiration(in: tags)
    if let repostExpiration = repost?.expiresAt {
      return min(originalExpiration ?? repostExpiration, repostExpiration)
    }
    return originalExpiration
  }

  var actorPublicKey: String {
    repost?.publicKey ?? pubkey
  }

  var isEligibleForFeed: Bool {
    let acceptsContent = typedContent?.isHighlight == true
      ? !TextNoteFeedPolicy.isTechnicalTransportEnvelope(content)
      : TextNoteFeedPolicy.accepts(content: content)
    return !isBlankNote && acceptsContent && (repost != nil || !isReply)
  }

  /// A plain note with nothing to show, such as the empty `kind: 1` events that
  /// software publishes to announce itself in tags. Typed posts, reposts still
  /// being resolved, quotes and attached media are not blank.
  var isBlankNote: Bool {
    typedContent == nil && unresolvedRepostReference == nil
      && repostedArticle == nil && repostedAddress == nil
      && !content.isValidName()
      && !tags.contains { $0.id == "q" || $0.id == "imeta" }
  }

  var isReply: Bool {
    guard repost == nil else { return false }
    return nativeReplyContext != nil || replyTo?.isEmpty == false || rootEventId?.isEmpty == false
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
    unresolvedRepostReference: NostrEventReference? = nil,
    repostedArticle: RepostedArticle? = nil,
    repostedAddress: RepostedAddress? = nil,
    poll: NostrPoll? = nil,
    typedContent: LookupOnlyEvent.Content? = nil,
    nativeThreadTarget: ThreadTarget? = nil,
    nativeReplyContext: ThreadReplyContext? = nil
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
    self.repostedArticle = repostedArticle
    self.repostedAddress = repostedAddress
    self.typedContent = typedContent ?? poll.map(LookupOnlyEvent.Content.poll)
    self.nativeThreadTarget = nativeThreadTarget
    self.nativeReplyContext = nativeReplyContext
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
    guard !NIP40.hasExpired(NIP40.expiration(of: event)) else { return nil }
    switch event.kind {
    case .textNote:
      guard TextNoteFeedPolicy.accepts(content: event.content) else { return nil }
      self.init(textNoteEvent: event)
      guard includeReplies || isEligibleForFeed else { return nil }
    case .custom(let kind) where TextNoteFeedPolicy.typedPostKinds.contains(kind):
      let acceptsContent = kind == LookupOnlyEventKind.highlight
        ? !TextNoteFeedPolicy.isTechnicalTransportEnvelope(event.content)
        : TextNoteFeedPolicy.accepts(content: event.content)
      guard acceptsContent,
        let thread = ThreadItem(event: event), let typedContent = thread.typedContent
      else { return nil }
      let timestamp = Int64(event.createdAt.timestamp)
      self.init(
        id: event.id, pubkey: event.publicKey,
        createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)), createdAtTimestamp: timestamp,
        content: event.content, tags: thread.tags,
        replyTo: thread.parent?.eventID, rootEventId: thread.isRoot ? nil : thread.root.eventID,
        hashtags: Self.hashtags(from: thread.tags), isSensitiveContent: thread.isSensitiveContent,
        sensitiveContentReason: thread.sensitiveContentReason, typedContent: typedContent,
        nativeThreadTarget: thread.target, nativeReplyContext: ThreadReplyContext(threadItem: thread)
      )
      guard includeReplies || isEligibleForFeed else { return nil }
    case .custom(let kind) where NIP18.repostKinds.contains(kind):
      self.init(repostEvent: event, originalEvent: NIP18.embeddedRepostEvent(from: event))
    default:
      return nil
    }
  }

  /// A NIP-22 comment (`kind: 1111`) resolved when an `nevent` or `note`
  /// reference points directly to it. Comments remain outside timeline feeds.
  init?(commentEvent event: Event) {
    guard event.kind.integerValue == 1111,
      !NIP40.hasExpired(NIP40.expiration(of: event)),
      TextNoteFeedPolicy.accepts(content: event.content),
      let thread = ThreadItem(event: event)
    else { return nil }
    let timestamp = Int64(event.createdAt.timestamp)
    let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
    self.init(
      id: event.id,
      pubkey: event.publicKey,
      createdAt: date,
      createdAtTimestamp: timestamp,
      content: event.content,
      tags: thread.tags,
      replyTo: thread.parent?.eventID,
      rootEventId: thread.isRoot ? nil : thread.root.eventID,
      hashtags: Self.hashtags(from: thread.tags),
      isSensitiveContent: thread.isSensitiveContent,
      sensitiveContentReason: thread.sensitiveContentReason,
      nativeThreadTarget: thread.target,
      nativeReplyContext: ThreadReplyContext(threadItem: thread)
    )
  }

  /// This repost row with its note in place of the unresolved reference:
  /// the same id, time and reposter, so it replaces the row without adding
  /// a second one. Nil when the row is not waiting for that note.
  func resolvingRepost(with original: FeedItem) -> FeedItem? {
    guard let repost, let reference = unresolvedRepostReference,
      reference.id == original.eventId,
      reference.publicKey == nil || reference.publicKey == original.pubkey.lowercased(),
      TextNoteFeedPolicy.repostableKinds.contains(original.kind),
      original.repost == nil
    else {
      return nil
    }
    let resolvedRepost = FeedRepost(
      eventId: repost.eventId, publicKey: repost.publicKey,
      createdAt: repost.createdAt, createdAtTimestamp: repost.createdAtTimestamp,
      kind: repost.kind, originalReference: NostrEventReference(
        id: original.eventId, relayHints: reference.relayHints,
        kind: original.kind, publicKey: original.pubkey
      ), expiresAt: repost.expiresAt
    )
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
      repost: resolvedRepost,
      typedContent: original.typedContent,
      nativeThreadTarget: original.nativeThreadTarget,
      nativeReplyContext: original.nativeReplyContext
    )
  }

  /// The standalone note this row carries (directly or as a resolved repost),
  /// without repost wrapper metadata, so reply-parent and quote cards can reuse
  /// notes already visible in the same feed or profile.
  var standaloneNoteItem: FeedItem? {
    guard typedContent == nil, unresolvedRepostReference == nil, repostedArticle == nil, repostedAddress == nil else {
      return nil
    }
    if repost == nil { return self }
    return FeedItem(
      id: eventId,
      eventId: eventId,
      pubkey: pubkey,
      createdAt: eventCreatedAt,
      eventCreatedAt: eventCreatedAt,
      createdAtTimestamp: Int64(eventCreatedAt.timeIntervalSince1970),
      content: content,
      tags: tags,
      replyTo: replyTo,
      rootEventId: rootEventId,
      hashtags: hashtags,
      isSensitiveContent: isSensitiveContent,
      sensitiveContentReason: sensitiveContentReason,
      nativeThreadTarget: nativeThreadTarget,
      nativeReplyContext: nativeReplyContext
    )
  }

  init?(repostEvent: Event, originalEvent: Event?) {
    guard !NIP40.hasExpired(NIP40.expiration(of: repostEvent)) else { return nil }
    let timestamp = Int64(repostEvent.createdAt.timestamp)
    let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
    if let article = NIP18.repostedArticle(from: repostEvent) {
      let eventID = NIP18.repostTargetEventID(from: repostEvent)
        .flatMap { hex_decode($0)?.count == 32 ? $0.lowercased() : nil }
      let originalReference = NostrEventReference(
        id: eventID ?? article.coordinate, relayHints: article.relayHints,
        kind: article.kind, publicKey: article.publicKey
      )
      self.init(
        id: repostEvent.id, eventId: eventID ?? article.coordinate, pubkey: article.publicKey,
        createdAt: date, eventCreatedAt: date, createdAtTimestamp: timestamp,
        content: "", tags: [], replyTo: nil, rootEventId: nil, hashtags: [],
        isSensitiveContent: false, sensitiveContentReason: "",
        repost: FeedRepost(repostEvent: repostEvent, originalReference: originalReference),
        repostedArticle: .address(article)
      )
      return
    }
    if let address = NIP18.repostedAddress(from: repostEvent) {
      let eventID = NIP18.repostTargetEventID(from: repostEvent)
        .flatMap { hex_decode($0)?.count == 32 ? $0.lowercased() : nil }
      let originalReference = NostrEventReference(
        id: eventID ?? address.coordinate, relayHints: address.relayHints,
        kind: address.kind, publicKey: address.publicKey
      )
      self.init(
        id: repostEvent.id, eventId: eventID ?? address.coordinate, pubkey: address.publicKey,
        createdAt: date, eventCreatedAt: date, createdAtTimestamp: timestamp,
        content: "", tags: [], replyTo: nil, rootEventId: nil, hashtags: [],
        isSensitiveContent: false, sensitiveContentReason: "",
        repost: FeedRepost(repostEvent: repostEvent, originalReference: originalReference),
        repostedAddress: .address(address)
      )
      return
    }
    guard let reference = NIP18.repostOriginalReference(from: repostEvent) else { return nil }
    if let originalEvent,
      NIP18.targetsArticleVersion(repostEvent, original: originalEvent),
      let article = NostrArticle(event: originalEvent)
    {
      guard !NIP40.hasExpired(NIP40.expiration(of: originalEvent)) else { return nil }
      let tags = originalEvent.tags.map(NostrTag.init(eventTag:))
      let warning = Self.contentWarning(from: tags)
      let version = NostrEventReference(
        id: originalEvent.id, relayHints: reference.relayHints,
        kind: originalEvent.kind.integerValue, publicKey: originalEvent.publicKey
      )
      self.init(
        id: repostEvent.id, eventId: originalEvent.id, pubkey: originalEvent.publicKey,
        createdAt: date,
        eventCreatedAt: Date(timeIntervalSince1970: TimeInterval(originalEvent.createdAt.timestamp)),
        createdAtTimestamp: timestamp, content: "", tags: tags, replyTo: nil, rootEventId: nil,
        hashtags: Self.hashtags(from: tags),
        isSensitiveContent: warning.isSensitive, sensitiveContentReason: warning.reason,
        repost: FeedRepost(repostEvent: repostEvent, originalReference: version),
        repostedArticle: .version(version, article)
      )
      return
    }
    if let originalEvent,
      NIP18.targetsAddressableVersion(repostEvent, original: originalEvent)
    {
      guard !NIP40.hasExpired(NIP40.expiration(of: originalEvent)) else { return nil }
      let tags = originalEvent.tags.map(NostrTag.init(eventTag:))
      let warning = Self.contentWarning(from: tags)
      let version = NostrEventReference(
        id: originalEvent.id, relayHints: reference.relayHints,
        kind: originalEvent.kind.integerValue, publicKey: originalEvent.publicKey
      )
      self.init(
        id: repostEvent.id, eventId: originalEvent.id, pubkey: originalEvent.publicKey,
        createdAt: date,
        eventCreatedAt: Date(timeIntervalSince1970: TimeInterval(originalEvent.createdAt.timestamp)),
        createdAtTimestamp: timestamp, content: "", tags: tags, replyTo: nil, rootEventId: nil,
        hashtags: Self.hashtags(from: tags),
        isSensitiveContent: warning.isSensitive, sensitiveContentReason: warning.reason,
        repost: FeedRepost(repostEvent: repostEvent, originalReference: version),
        repostedAddress: .version(version, kind: originalEvent.kind.integerValue)
      )
      return
    }
    let unresolved = FeedItem(
      id: repostEvent.id, eventId: reference.id, pubkey: reference.publicKey ?? "",
      createdAt: date, eventCreatedAt: date, createdAtTimestamp: timestamp,
      content: "", tags: [], replyTo: nil, rootEventId: nil, hashtags: [],
      isSensitiveContent: false, sensitiveContentReason: "",
      repost: FeedRepost(repostEvent: repostEvent, originalReference: reference),
      unresolvedRepostReference: reference
    )
    guard let originalEvent else {
      self = unresolved
      return
    }
    let original = originalEvent.kind.integerValue == 1111
      ? FeedItem(commentEvent: originalEvent)
      : FeedItem(networkEvent: originalEvent, includeReplies: true)
    guard let original, let row = unresolved.resolvingRepost(with: original) else {
      self = unresolved
      return
    }
    self = row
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
  let kind: Int
  let createdAt: Date
  let createdAtTimestamp: Int64
  let originalReference: NostrEventReference?
  let expiresAt: Date?

  var reference: NostrEventReference {
    NostrEventReference(id: eventId, kind: kind, publicKey: publicKey)
  }

  init(
    eventId: String, publicKey: String, createdAt: Date, createdAtTimestamp: Int64,
    kind: Int = 6, originalReference: NostrEventReference? = nil, expiresAt: Date? = nil
  ) {
    self.eventId = eventId
    self.publicKey = publicKey
    self.kind = kind
    self.createdAt = createdAt
    self.createdAtTimestamp = createdAtTimestamp
    self.originalReference = originalReference
    self.expiresAt = expiresAt
  }

  init(repostEvent event: Event, originalReference: NostrEventReference) {
    let timestamp = Int64(event.createdAt.timestamp)
    self.init(
      eventId: event.id,
      publicKey: event.publicKey,
      createdAt: Date(timeIntervalSince1970: TimeInterval(timestamp)),
      createdAtTimestamp: timestamp,
      kind: event.kind.integerValue,
      originalReference: originalReference,
      expiresAt: NIP40.expiration(of: event)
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

extension NIP10 {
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

extension NIP18 {
  static let repostKinds = [6, 16]

  /// The note a repost points at, from its first `e` tag.
  static func repostTargetEventID(from event: Event) -> String? {
    event.tags.first { $0.id.lowercased() == "e" }?.otherInformation.first
  }

  /// The author's hint from the target e tag, or an unambiguous p tag.
  /// Reposts of replies can also carry the conversation's participants.
  static func repostTargetPublicKey(from event: Event) -> String? {
    let authors = repostTaggedPublicKeys(from: event)
    let targetTag = event.tags.first { $0.id.lowercased() == "e" }
    let eventAuthor = targetTag?.otherInformation.dropFirst(2).prefix(2)
      .first { hex_decode($0)?.count == 32 }?.lowercased()
    if let eventAuthor, authors.isEmpty || authors.contains(eventAuthor) {
      return eventAuthor
    }
    return authors.count == 1 ? authors.first : nil
  }

  private static func repostTaggedPublicKeys(from event: Event) -> Set<String> {
    Set(event.tags.filter { $0.id.lowercased() == "p" }
      .compactMap { $0.otherInformation.first?.lowercased() }
      .filter { !$0.isEmpty })
  }

  private static func matchesRepostAuthor(_ original: Event, repost: Event) -> Bool {
    let author = original.publicKey.lowercased()
    let authors = repostTaggedPublicKeys(from: repost)
    guard authors.isEmpty || authors.contains(author) else { return false }
    return repostTargetPublicKey(from: repost).map { $0 == author } ?? true
  }

  /// The long-form article a generic repost (kind 16) points at, from its
  /// first `a` tag naming a kind 30023 coordinate, with that tag's relay hint.
  /// Nil for kind 6, for a malformed or non-article coordinate, and when a
  /// `k` tag names another kind. The coordinate, not the `e` tag, identifies
  /// the article: an `e` id names only one version of it.
  static func repostedArticle(from event: Event) -> NostrAddressReference? {
    guard event.kind.integerValue == 16,
      let tag = event.tags.first(where: { $0.id == "a" }),
      let coordinate = tag.otherInformation.first,
      let article = NostrAddressReference(
        coordinate: coordinate.trimmingCharacters(in: .whitespacesAndNewlines),
        relayHint: tag.otherInformation.dropFirst().first
      ),
      article.isArticle
    else { return nil }
    if let kindTag = event.tags.first(where: { $0.id == "k" })?.otherInformation.first,
      Int(kindTag) != article.kind
    {
      return nil
    }
    return article
  }

  /// A non-article replaceable or addressable coordinate (`10000..<20000` or
  /// `30000..<40000`, excluding `30023`) targeted by a generic repost (`kind: 16`).
  /// Nil for `kind: 6`, malformed coordinates, or when a `k` tag names a different kind.
  static func repostedAddress(from event: Event) -> NostrAddressReference? {
    guard event.kind.integerValue == 16,
      let tag = event.tags.first(where: { $0.id == "a" }),
      let coordinate = tag.otherInformation.first,
      let address = NostrAddressReference(
        coordinate: coordinate.trimmingCharacters(in: .whitespacesAndNewlines),
        relayHint: tag.otherInformation.dropFirst().first
      ),
      address.isUnsupported
    else { return nil }
    if let kindTag = event.tags.first(where: { $0.id == "k" })?.otherInformation.first,
      Int(kindTag) != address.kind
    {
      return nil
    }
    return address
  }

  /// The reposted note as a reference with the repost's relay hints, to be
  /// looked up when the repost does not embed it.
  static func repostOriginalReference(from event: Event) -> NostrEventReference? {
    guard repostKinds.contains(event.kind.integerValue),
      let eventID = repostTargetEventID(from: event), !eventID.isEmpty, eventID != event.id
    else {
      return nil
    }
    let publicKey = repostTargetPublicKey(from: event)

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
      kind: originalKind(of: event),
      publicKey: publicKey
    )
  }

  /// A wrapper hint is provisional until a verified event supplies its actual kind.
  private static func originalKind(of event: Event) -> Int? {
    switch event.kind.integerValue {
    case 6:
      return 1
    case 16:
      return event.tags.first { $0.id == "k" }?.otherInformation.first.flatMap(Int.init)
    default:
      return nil
    }
  }

  static func targetsArticleVersion(_ repost: Event, original: Event) -> Bool {
    repost.kind.integerValue == 16
      && original.kind.integerValue == NostrAddressReference.articleKind
      && !repost.tags.contains { $0.id == "a" }
      && repostTargetEventID(from: repost) == original.id
      && matchesRepostAuthor(original, repost: repost)
      && (originalKind(of: repost).map { $0 == NostrAddressReference.articleKind } ?? true)
  }

  static func targetsAddressableVersion(_ repost: Event, original: Event) -> Bool {
    let kind = original.kind.integerValue
    let isNonArticleAddressable =
      kind != NostrAddressReference.articleKind
      && ((10_000..<20_000).contains(kind) || (30_000..<40_000).contains(kind))
    return repost.kind.integerValue == 16
      && isNonArticleAddressable
      && !repost.tags.contains { $0.id == "a" }
      && repostTargetEventID(from: repost) == original.id
      && matchesRepostAuthor(original, repost: repost)
      && (originalKind(of: repost).map { $0 == kind } ?? true)
  }

  /// Cryptographically valid signed original embedded in a repost's content,
  /// bound to its `e` target ID and tagged author, before kind filtering.
  static func verifiedEmbeddedEvent(from repostEvent: Event) -> Event? {
    guard !repostEvent.content.isEmpty, let data = repostEvent.content.data(using: .utf8),
      let event = try? JSONDecoder().decode(Event.self, from: data),
      repostKinds.contains(repostEvent.kind.integerValue),
      event.id == repostTargetEventID(from: repostEvent),
      matchesRepostAuthor(event, repost: repostEvent),
      !event.tags.contains(where: { $0.id == "-" }),
      NostrEventVerifier.shared.isValid(event)
    else {
      return nil
    }
    return event
  }

  /// The signed original in a repost, bound to its target ID and tagged author,
  /// when its kind can be rendered as a reposted post or addressable card.
  static func embeddedRepostEvent(from repostEvent: Event) -> Event? {
    guard let event = verifiedEmbeddedEvent(from: repostEvent),
      TextNoteFeedPolicy.repostableKinds.contains(event.kind.integerValue)
        || targetsArticleVersion(repostEvent, original: event)
        || targetsAddressableVersion(repostEvent, original: event)
    else {
      return nil
    }

    return event
  }

  static func recoveredOriginal(from repost: Event, matching reference: NostrEventReference) -> Event? {
    guard repostKinds.contains(repost.kind.integerValue),
      repostTargetEventID(from: repost) == reference.id,
      let original = embeddedRepostEvent(from: repost),
      EmbeddedEventLookup.matches(original, reference)
    else { return nil }
    return original
  }
}
