// a

import Foundation
import NostrKit

/// A NIP-19 `naddr` pointer to an addressable event: its kind, author, `d`
/// identifier and relay hints, decoded once below SwiftUI.
///
/// Long-form articles (NIP-23, kind 30023) and videos (NIP-71, kinds 34235 and
/// 34236) are fetched to show their newest edition. Every other replaceable or
/// addressable kind shows as unsupported, from its kind alone.
/// See `docs/architecture/event-content.md`.
struct NostrAddressReference: Hashable, Sendable, Identifiable {
  static let articleKind = 30023

  let kind: Int
  let publicKey: String
  let identifier: String
  let relayHints: [String]
  /// The `naddr1…` token, lowercased.
  let encoded: String

  var id: String { coordinate }

  /// `kind:pubkey:d`, the coordinate an `a` tag uses.
  var coordinate: String { "\(kind):\(publicKey):\(identifier)" }

  var isArticle: Bool { kind == Self.articleKind }

  /// A replaceable (10000-19999) or addressable (30000-39999) kind: the only
  /// kinds an `naddr` can name. An `naddr` with any other kind is malformed
  /// and stays visible text.
  var isAddressableKind: Bool {
    (10_000..<20_000).contains(kind) || (30_000..<40_000).contains(kind)
  }

  /// A NIP-71 video, played from its newest edition.
  var isVideo: Bool { LookupOnlyEventKind.isAddressableVideoKind(kind) }

  /// Anything but an article. `AddressableReferencePreview` shows these: it
  /// plays videos and offers Copy ID for the kinds the app cannot read yet.
  var isUnsupported: Bool { !isArticle && isAddressableKind }

  /// The address of a signed addressable video. Its `d` value is kept as written.
  static func videoAddress(of event: Event) -> Self? {
    let kind = event.kind.integerValue
    guard LookupOnlyEventKind.isAddressableVideoKind(kind),
      let identifier = event.tags.first(where: { $0.id == "d" })?.otherInformation.first
    else { return nil }
    return Self(coordinate: "\(kind):\(event.publicKey):\(identifier)")
  }

  /// A public page for the event. The app has no article reader, so this is
  /// where "Read article" goes.
  var webURL: URL? { URL(string: "https://njump.me/\(encoded)") }

  /// One relay filter object that selects exactly this addressable event.
  var filterJSON: String? {
    let filter: [String: Any] = [
      "kinds": [kind],
      "authors": [publicKey],
      "#d": [identifier],
      "limit": 1,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Whether `event` is a version of the addressable event this points to.
  func matches(_ event: Event) -> Bool {
    event.kind.integerValue == kind
      && event.publicKey.lowercased() == publicKey
      && (event.tags.first { $0.id == "d" }?.otherInformation.first ?? "") == identifier
  }

  init?(rawValue: String) {
    let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
    let token =
      trimmed.range(of: "nostr:", options: [.anchored, .caseInsensitive]) != nil
      ? String(trimmed.dropFirst("nostr:".count))
      : trimmed

    guard let decoded = try? NIP19Codec.decode(token), decoded.entity == .address else {
      return nil
    }

    var identifier: String?
    var relayHints: [String] = []
    var publicKey: String?
    var kind: Int?
    let data = decoded.data
    var index = 0

    // `NIP19Codec.decode` already rejected truncated TLV records.
    while index + 2 <= data.count {
      let type = data[index]
      let length = Int(data[index + 1])
      index += 2
      guard index + length <= data.count else { return nil }

      let value = Data(data[index..<index + length])
      index += length

      switch type {
      case 0 where identifier == nil:
        identifier = String(data: value, encoding: .utf8)
      case 1:
        if let relay = String(data: value, encoding: .utf8),
          !relay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
          relayHints.append(relay)
        }
      case 2 where length == 32:
        publicKey = hex_encode(value)
      case 3 where length == 4:
        kind = value.reduce(0) { ($0 << 8) | Int($1) }
      default:
        break
      }
    }

    guard let identifier, let publicKey, let kind else { return nil }
    self.kind = kind
    self.publicKey = publicKey.lowercased()
    self.identifier = identifier
    self.relayHints = relayHints
    self.encoded = token.lowercased()
  }

  init?(url: URL) {
    guard url.scheme?.lowercased() == "nostr" else { return nil }
    self.init(rawValue: url.absoluteString)
  }

  /// The address an `a` tag names: its `kind:pubkey:d` coordinate and an
  /// optional relay hint, encoded as the `naddr` other clients would link.
  /// Nil when the coordinate is malformed or names a kind that is neither
  /// replaceable nor addressable.
  init?(coordinate: String, relayHint: String? = nil) {
    let parts = coordinate.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3,
      let kind = Int(parts[0]), kind >= 0, kind <= Int(UInt32.max),
      let publicKeyBytes = hex_decode(String(parts[1])), publicKeyBytes.count == 32
    else { return nil }

    let identifier = String(parts[2])
    let identifierBytes = Array(identifier.utf8)
    guard identifierBytes.count <= 255 else { return nil }

    let relayHints = [relayHint?.trimmingCharacters(in: .whitespacesAndNewlines)]
      .compactMap { $0 }
      .filter { !$0.isEmpty && $0.utf8.count <= 255 }

    var tlv: [UInt8] = [0, UInt8(identifierBytes.count)] + identifierBytes
    for relay in relayHints {
      let relayBytes = Array(relay.utf8)
      tlv.append(contentsOf: [1, UInt8(relayBytes.count)] + relayBytes)
    }
    tlv.append(contentsOf: [2, 32] + publicKeyBytes)
    let value = UInt32(kind)
    tlv.append(contentsOf: [
      3, 4,
      UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff),
      UInt8((value >> 8) & 0xff), UInt8(value & 0xff),
    ])
    guard let encoded = try? NIP19Codec.encode(.address, bytes: tlv) else { return nil }

    self.kind = kind
    self.publicKey = hex_encode(Data(publicKeyBytes))
    self.identifier = identifier
    self.relayHints = relayHints
    self.encoded = encoded
    guard isAddressableKind else { return nil }
  }
}

struct NostrAddressLinkMatch {
  let range: Range<String.Index>
  let reference: NostrAddressReference
}

/// Finds `naddr` tokens in text. Tokens inside ordinary web URLs belong to the
/// URL and are never extracted.
enum NostrAddressLinks {
  private static let bech32Characters = "023456789acdefghjklmnpqrstuvwxyz"
  private static let regex = try? NSRegularExpression(
    pattern: "(?<![A-Za-z0-9_/:])(?:nostr:)?(naddr1[\(bech32Characters)]+)",
    options: [.caseInsensitive]
  )

  static func matches(in content: String) -> [NostrAddressLinkMatch] {
    guard let regex else { return [] }

    let source = content as NSString
    let results = regex.matches(
      in: content,
      range: NSRange(location: 0, length: source.length)
    )
    return WebURLRanges.excludingURLs(results, in: content)
      .compactMap { result in
        guard result.numberOfRanges > 1,
          let range = Range(result.range, in: content),
          let tokenRange = Range(result.range(at: 1), in: content),
          let reference = NostrAddressReference(rawValue: String(content[tokenRange]))
        else {
          return nil
        }
        return NostrAddressLinkMatch(range: range, reference: reference)
      }
  }

  /// Distinct linked articles in order of appearance, up to `limit`.
  static func articleReferences(in content: String, limit: Int) -> [NostrAddressReference] {
    var seen = Set<String>()
    var references: [NostrAddressReference] = []
    for match in matches(in: content) where references.count < limit && match.reference.isArticle {
      guard seen.insert(match.reference.coordinate).inserted else { continue }
      references.append(match.reference)
    }
    return references
  }

  /// Distinct addresses that are unsupported, in order of
  /// appearance, up to `limit`.
  static func unsupportedReferences(in content: String, limit: Int) -> [NostrAddressReference] {
    var seen = Set<String>()
    var references: [NostrAddressReference] = []
    for match in matches(in: content)
    where references.count < limit && match.reference.isUnsupported {
      guard seen.insert(match.reference.coordinate).inserted else { continue }
      references.append(match.reference)
    }
    return references
  }

  /// Removes every link to one of `references`: their cards stand in for them.
  static func removing(_ references: [NostrAddressReference], from content: String) -> String {
    let coordinates = Set(references.map(\.coordinate))
    guard !coordinates.isEmpty else { return content }

    var result = content
    for match in matches(in: content).reversed()
    where coordinates.contains(match.reference.coordinate) {
      result.removeSubrange(match.range)
    }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// NIP-18 distinguishes an article's address from one of its signed editions.
enum RepostedArticle: Hashable, Sendable {
  case address(NostrAddressReference)
  case version(NostrEventReference, NostrArticle)

  var encodedIdentifier: String? {
    switch self {
    case .address(let reference): reference.encoded
    case .version(let reference, _): reference.encodedIdentifier
    }
  }

  var webURL: URL? {
    encodedIdentifier.flatMap { URL(string: "https://njump.me/\($0)") }
  }

  /// What the reader opens for this repost: the address, or the exact edition.
  var readerTarget: ArticleReaderTarget {
    switch self {
    case .address(let reference): .address(reference)
    case .version(let reference, _): .version(reference)
    }
  }
}

/// NIP-18 generic repost of a non-article replaceable or addressable event.
enum RepostedAddress: Hashable, Sendable {
  case address(NostrAddressReference)
  case version(NostrEventReference, kind: Int)

  var kind: Int {
    switch self {
    case .address(let reference): reference.kind
    case .version(_, let kind): kind
    }
  }

  var encodedIdentifier: String? {
    switch self {
    case .address(let reference): reference.encoded
    case .version(let reference, _): reference.encodedIdentifier
    }
  }

  var webURL: URL? {
    encodedIdentifier.flatMap { URL(string: "https://njump.me/\($0)") }
  }
}

/// What an article card shows, read from a NIP-23 event (kind 30023).
struct NostrArticle: Hashable, Sendable {
  static let maximumSummaryLength = 500
  private static let wordsPerMinute = 238.0
  /// A card shows a few lines, so only the start of a body is ever read.
  private static let excerptSourceLength = 4_000

  let title: String
  let summary: String
  /// The plain text a card previews: the author's summary, or else the start
  /// of the article.
  let excerpt: String
  let publishedAt: Date
  let publicKey: String
  let wordCount: Int
  /// The article's `image` tag, when it is a web address.
  let imageURL: URL?

  /// Whole minutes at an average reading speed, never less than one.
  var readingMinutes: Int {
    max(1, Int((Double(wordCount) / Self.wordsPerMinute).rounded(.up)))
  }

  init(
    title: String, summary: String, publishedAt: Date, publicKey: String, wordCount: Int,
    excerpt: String? = nil, imageURL: URL? = nil
  ) {
    self.imageURL = imageURL
    self.excerpt = excerpt ?? Self.excerpt(summary: summary, body: "")
    self.title = title
    self.summary = summary
    self.publishedAt = publishedAt
    self.publicKey = publicKey
    self.wordCount = max(0, wordCount)
  }

  init?(event: Event) {
    guard event.kind.integerValue == NostrAddressReference.articleKind else { return nil }

    func tag(_ name: String) -> String? {
      event.tags.first { $0.id == name }?.otherInformation.first?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let title = tag("title").flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled article"
    let summary = tag("summary") ?? ""
    let published = tag("published_at").flatMap(TimeInterval.init)
    let fallback = TimeInterval(event.createdAt.timestamp)

    self.init(
      title: title,
      summary: String(summary.prefix(Self.maximumSummaryLength)),
      publishedAt: Date(timeIntervalSince1970: published.flatMap { $0 > 0 ? $0 : nil } ?? fallback),
      publicKey: event.publicKey.lowercased(),
      wordCount: event.content.split { $0.isWhitespace || $0.isNewline }.count,
      excerpt: Self.excerpt(summary: summary, body: event.content),
      imageURL: tag("image").flatMap(NostrArticleDocument.webURL)
    )
  }

  static func excerpt(summary: String, body: String) -> String {
    let written = plainText(summary)
    if !written.isEmpty { return String(written.prefix(maximumSummaryLength)) }

    var text = ""
    for block in NostrArticleDocument.blocks(from: String(body.prefix(excerptSourceLength))) {
      // Headings, code and pictures say little on their own.
      let prose: String
      switch block {
      case .paragraph(let value), .quote(let value): prose = value
      case .list(_, let items): prose = items.joined(separator: " ")
      case .heading, .code, .image, .rule: continue
      }
      let plain = plainText(prose)
      guard !plain.isEmpty else { continue }
      text += text.isEmpty ? plain : " " + plain
      if text.count >= maximumSummaryLength { break }
    }
    return String(text.prefix(maximumSummaryLength))
  }

  /// Markdown as it reads: link labels without their addresses, and no
  /// emphasis marks, HTML, pictures or Nostr references.
  private static func plainText(_ markdown: String) -> String {
    let cleaned = markdown.replacingOccurrences(
      of: #"!\[[^\]]*\]\([^)]*\)|<[^>]+>|nostr:[a-z0-9]+|(?<![(<])https?://\S+"#,
      with: "", options: .regularExpression
    )
    let options = AttributedString.MarkdownParsingOptions(
      interpretedSyntax: .inlineOnlyPreservingWhitespace)
    let read = (try? AttributedString(markdown: cleaned, options: options))
      .map { String($0.characters) } ?? cleaned
    return read.split { $0.isWhitespace || $0.isNewline }.joined(separator: " ")
  }
}

/// Names and symbols for addressable kinds, for labels that mention one.
enum NostrKindName {
  /// A name and symbol for well-known kinds, a generic one otherwise.
  static func label(kind: Int) -> (title: String, systemImage: String) {
    switch kind {
    case 30000: return ("Follow set", "person.2")
    case 30003: return ("Bookmarks", "bookmark")
    case 30009: return ("Badge", "rosette")
    case 30024: return ("Draft", "doc.text")
    case 30030: return ("Emoji set", "face.smiling")
    case 30040, 30041: return ("Publication", "books.vertical")
    case 30311: return ("Live event", "dot.radiowaves.left.and.right")
    case 30402, 30403: return ("Listing", "tag")
    case 30617: return ("Repository", "chevron.left.forwardslash.chevron.right")
    case 30818: return ("Wiki", "book")
    case 31922, 31923: return ("Calendar event", "calendar")
    case 31924: return ("Calendar", "calendar")
    case 31990, 35129, 35130: return ("App", "app.badge")
    case 34235: return ("Video", "play.rectangle")
    case 34236: return ("Short video", "play.rectangle")
    case 34550: return ("Community", "person.3")
    case 39000: return ("Group", "person.3")
    default: return ("Event", "square.stack")
    }
  }
}

/// One Nostr identifier pasted or typed on its own (NIP-19, with or without
/// `nostr:` or a leading `@`): a person, a note or event, or an addressable
/// event. Search opens it directly instead of searching for it.
enum NostrPastedIdentifier: Equatable {
  case profile(publicKey: String)
  case event(NostrEventReference)
  case address(NostrAddressReference)

  init?(_ rawText: String) {
    var token = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if token.hasPrefix("@") {
      token.removeFirst()
    }
    guard !token.isEmpty, !token.contains(where: \.isWhitespace) else { return nil }

    if let event = NostrEventReference(rawValue: token) {
      self = .event(event)
      return
    }
    if let address = NostrAddressReference(rawValue: token), address.isAddressableKind {
      self = .address(address)
      return
    }

    if token.hasPrefix("nostr:") {
      token.removeFirst("nostr:".count)
    }
    if let publicKey = NIP27.profilePublicKey(fromToken: token) {
      self = .profile(publicKey: publicKey)
    } else if ProfileSearchProfile.isValidPublicKey(token) {
      self = .profile(publicKey: token)
    } else {
      return nil
    }
  }
}
