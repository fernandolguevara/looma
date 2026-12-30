// a

import Foundation
import NostrKit

/// What the article reader opens: the newest edition of an article by its
/// address, or one signed edition by its event id. A fixed edition never
/// resolves to a newer one.
enum ArticleReaderTarget: Hashable, Sendable {
  case address(NostrAddressReference)
  case version(NostrEventReference)

  var webURL: URL? {
    switch self {
    case .address(let reference): reference.webURL
    case .version(let reference):
      reference.encodedIdentifier.flatMap { URL(string: "https://njump.me/\($0)") }
    }
  }

  var encodedIdentifier: String? {
    switch self {
    case .address(let reference): reference.encoded
    case .version(let reference): reference.encodedIdentifier
    }
  }

  var authorPublicKey: String? {
    switch self {
    case .address(let reference): reference.publicKey
    case .version(let reference): reference.publicKey
    }
  }
}

/// A NIP-23 article with its body read as blocks, decoded once below SwiftUI.
/// The feed card keeps the light `NostrArticle`; only the reader holds this.
struct NostrArticleDocument: Hashable, Sendable {
  /// Bodies beyond these limits are cut: the reader is for reading, not for
  /// holding an arbitrary amount of text in memory.
  static let maximumContentLength = 300_000
  static let maximumBlocks = 4_000

  enum Block: Hashable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case quote(String)
    case list(ordered: Bool, items: [String])
    case code(String)
    case image(url: URL, alt: String)
    case rule
  }

  let eventID: String
  let publicKey: String
  let kind: Int
  /// The article's address, when its `d` tag and author form a valid one.
  let address: NostrAddressReference?
  let title: String
  let summary: String
  let excerpt: String
  let imageURL: URL?
  let publishedAt: Date
  let tags: [NostrTag]
  let blocks: [Block]
  let wordCount: Int

  var article: NostrArticle {
    NostrArticle(
      title: title, summary: summary, publishedAt: publishedAt, publicKey: publicKey,
      wordCount: wordCount, excerpt: excerpt, imageURL: imageURL
    )
  }

  var readingMinutes: Int { article.readingMinutes }

  var contentWarning: (isSensitive: Bool, reason: String) {
    ContentSafetyPolicy.contentWarning(from: tags)
  }

  /// The conversation under the article: NIP-22 comments name its address.
  var threadReference: ThreadReference {
    if let address {
      return .address(
        coordinate: address.coordinate, eventID: eventID, kind: kind,
        publicKey: publicKey, relayHints: address.relayHints
      )
    }
    return .event(id: eventID, kind: kind, publicKey: publicKey, relayHints: [])
  }

  init?(event: Event) {
    self.init(
      id: event.id, publicKey: event.publicKey, kind: event.kind.integerValue,
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp)),
      tags: event.tags.map(NostrTag.init(eventTag:)), content: event.content
    )
  }

  init?(
    id: String, publicKey: String, kind: Int, createdAt: Date, tags: [NostrTag], content: String,
    draftImageURL: ((String) -> URL?)? = nil
  ) {
    guard kind == NostrAddressReference.articleKind else { return nil }

    func tag(_ name: String) -> String? {
      tags.first { $0.id == name }?.values.first?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let author = publicKey.lowercased()
    let identifier = tag("d") ?? ""
    let title = tag("title").flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled article"
    let published = tag("published_at").flatMap(TimeInterval.init)
    let body = String(content.prefix(Self.maximumContentLength))

    self.eventID = id
    self.publicKey = author
    self.kind = kind
    self.address = NostrAddressReference(
      coordinate: "\(kind):\(author):\(identifier)",
      relayHint: nil
    )
    self.title = title
    self.summary = String((tag("summary") ?? "").prefix(NostrArticle.maximumSummaryLength))
    self.excerpt = NostrArticle.excerpt(summary: summary, body: body)
    self.imageURL = tag("image").flatMap(Self.webURL)
    self.publishedAt = Date(
      timeIntervalSince1970: published.flatMap { $0 > 0 ? $0 : nil } ?? createdAt.timeIntervalSince1970
    )
    self.tags = tags
    self.blocks = Self.blocks(from: body, draftImageURL: draftImageURL)
    self.wordCount = content.split { $0.isWhitespace || $0.isNewline }.count
  }

  // MARK: Thread screens

  /// The article's address from its own `d` tag and author.
  static func address(tags: [NostrTag], publicKey: String) -> NostrAddressReference? {
    let identifier = tags.first { $0.id == "d" }?.values.first?
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return NostrAddressReference(
      coordinate: "\(NostrAddressReference.articleKind):\(publicKey.lowercased()):\(identifier)"
    )
  }

  /// The feed card of an article, without reading its body into blocks.
  static func card(
    tags: [NostrTag], content: String, createdAt: Date, publicKey: String
  ) -> NostrArticle {
    func tag(_ name: String) -> String? {
      tags.first { $0.id == name }?.values.first?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let published = tag("published_at").flatMap(TimeInterval.init)
    return NostrArticle(
      title: tag("title").flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled article",
      summary: String((tag("summary") ?? "").prefix(NostrArticle.maximumSummaryLength)),
      publishedAt: Date(
        timeIntervalSince1970: published.flatMap { $0 > 0 ? $0 : nil } ?? createdAt.timeIntervalSince1970
      ),
      publicKey: publicKey.lowercased(),
      wordCount: content.split { $0.isWhitespace || $0.isNewline }.count,
      excerpt: NostrArticle.excerpt(summary: tag("summary") ?? "", body: content),
      imageURL: tag("image").flatMap(Self.webURL)
    )
  }

  // MARK: Markdown

  /// The block structure of CommonMark-style text: headings, paragraphs,
  /// quotes, lists, fenced code, rules and pictures on their own line. Inline
  /// emphasis and links stay in the text for the renderer.
  static func blocks(from markdown: String, draftImageURL: ((String) -> URL?)? = nil) -> [Block] {
    var blocks: [Block] = []
    var paragraph: [String] = []
    var quote: [String] = []
    var list: (ordered: Bool, items: [String])?
    var code: [String]?

    func flushParagraph() {
      if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: " "))) }
      paragraph = []
    }
    func flushQuote() {
      if !quote.isEmpty { blocks.append(.quote(quote.joined(separator: " "))) }
      quote = []
    }
    func flushList() {
      if let list, !list.items.isEmpty { blocks.append(.list(ordered: list.ordered, items: list.items)) }
      list = nil
    }
    func flushAll() {
      flushParagraph()
      flushQuote()
      flushList()
    }

    let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
      .components(separatedBy: "\n")

    for line in lines {
      if blocks.count >= maximumBlocks { break }
      let trimmed = line.trimmingCharacters(in: .whitespaces)

      if code != nil {
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
          blocks.append(.code((code ?? []).joined(separator: "\n")))
          code = nil
        } else {
          code?.append(line)
        }
        continue
      }
      if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
        flushAll()
        code = []
        continue
      }
      if trimmed.isEmpty {
        flushAll()
        continue
      }
      if let heading = Self.heading(in: trimmed) {
        flushAll()
        blocks.append(.heading(level: heading.level, text: heading.text))
        continue
      }
      if Self.isRule(trimmed) {
        flushAll()
        blocks.append(.rule)
        continue
      }
      if let image = Self.image(in: trimmed, draftImageURL: draftImageURL) {
        flushAll()
        blocks.append(.image(url: image.url, alt: image.alt))
        continue
      }
      if trimmed.hasPrefix(">") {
        flushParagraph()
        flushList()
        quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
        continue
      }
      if let item = Self.listItem(in: trimmed) {
        flushParagraph()
        flushQuote()
        if let current = list, current.ordered != item.ordered { flushList() }
        var current = list ?? (ordered: item.ordered, items: [])
        current.items.append(item.text)
        list = current
        continue
      }
      if list != nil, line.first?.isWhitespace == true, var current = list, !current.items.isEmpty {
        current.items[current.items.count - 1] += " " + trimmed
        list = current
        continue
      }
      flushQuote()
      flushList()
      paragraph.append(trimmed)
    }

    if let code { blocks.append(.code(code.joined(separator: "\n"))) }
    flushAll()
    return blocks
  }

  private static func heading(in line: String) -> (level: Int, text: String)? {
    let hashes = line.prefix { $0 == "#" }
    guard (1...6).contains(hashes.count) else { return nil }
    let rest = line.dropFirst(hashes.count)
    guard rest.first == " " else { return nil }
    let text = rest.trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : (hashes.count, text)
  }

  private static func isRule(_ line: String) -> Bool {
    let characters = line.filter { !$0.isWhitespace }
    guard characters.count >= 3, let first = characters.first, "-*_".contains(first) else {
      return false
    }
    return characters.allSatisfy { $0 == first }
  }

  private static func image(in line: String, draftImageURL: ((String) -> URL?)?) -> (alt: String, url: URL)? {
    guard line.hasPrefix("!["), line.hasSuffix(")"),
      let separator = line.range(of: "](")
    else { return nil }
    let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<separator.lowerBound])
    let address = String(line[separator.upperBound..<line.index(before: line.endIndex)])
      .split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
    guard let url = webURL(address) ?? draftImageURL?(address) else { return nil }
    return (alt, url)
  }

  private static func listItem(in line: String) -> (ordered: Bool, text: String)? {
    for marker in ["- ", "* ", "+ "] where line.hasPrefix(marker) {
      let text = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
      return text.isEmpty ? nil : (false, text)
    }
    let digits = line.prefix { $0.isNumber }
    guard !digits.isEmpty, digits.count <= 9 else { return nil }
    let rest = line.dropFirst(digits.count)
    guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
    let text = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : (true, text)
  }

  static func webURL(_ value: String) -> URL? {
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace),
      let url = URL(string: trimmed),
      let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
      url.host?.isEmpty == false
    else { return nil }
    return url
  }
}
