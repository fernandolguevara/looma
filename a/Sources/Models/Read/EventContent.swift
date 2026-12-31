// a

import Foundation

/// A typed attachment extracted from an event's content.
///
/// Parsing owns protocol and URL recognition. Views render these values but do
/// not reinterpret raw event text or guess Nostr kinds.
enum EventContentEmbed: Hashable, Sendable {
  case event(NostrEventReference)
  /// A NIP-23 long-form article (`naddr`), shown as a card.
  case article(NostrAddressReference)
  /// Any other replaceable or addressable event (`naddr`): an app, a listing, a
  /// live event, ... shown as not supported yet.
  case address(NostrAddressReference)
  case youTube(YouTubeEmbed)
  case image(URL)
  case video(URL)
}

struct LinkPreviewDescriptor: Identifiable, Hashable, Sendable {
  let sourceURL: URL

  var id: String { sourceURL.absoluteString }

  static func detect(url: URL) -> LinkPreviewDescriptor? {
    guard let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      url.host != nil
    else {
      return nil
    }
    return LinkPreviewDescriptor(sourceURL: url)
  }
}

struct ParsedEventReferences: Hashable, Sendable {
  let displayContent: String
  let embeds: [EventContentEmbed]
}

enum EventContentParser {
  /// A presentation budget, not a relay or persistence limit. References past
  /// this count stay in visible text so content is never silently discarded.
  static let maximumEventReferences = 3
  /// Same budget for article cards, counted separately from event cards.
  static let maximumArticleReferences = 3
  /// And for the generic address cards.
  static let maximumAddressReferences = 3

  /// Extracts NIP-19 references that deserve their own card and removes only
  /// those extracted tokens from visible text. Tokens inside ordinary web URLs
  /// remain part of the URL. Event cards come first, then article cards, then
  /// address cards, each in source order.
  static func references(in content: String) -> ParsedEventReferences {
    let eventReferences = NostrEventLinks.references(
      in: content,
      limit: maximumEventReferences
    )
    let withoutEvents = NostrEventLinks.removing(eventReferences, from: content)

    let articleReferences = NostrAddressLinks.articleReferences(
      in: withoutEvents,
      limit: maximumArticleReferences
    )
    let withoutArticles = NostrAddressLinks.removing(articleReferences, from: withoutEvents)

    let addressReferences = NostrAddressLinks.unsupportedReferences(
      in: withoutArticles,
      limit: maximumAddressReferences
    )
    let displayContent = NostrAddressLinks.removing(addressReferences, from: withoutArticles)

    return ParsedEventReferences(
      displayContent: displayContent,
      embeds: eventReferences.map(EventContentEmbed.event)
        + articleReferences.map(EventContentEmbed.article)
        + addressReferences.map(EventContentEmbed.address)
    )
  }
}

/// Ranges occupied by web links. Nostr identifiers and hashtags inside these
/// ranges belong to the URL and must not be parsed as standalone content.
enum WebURLRanges {
  private static let regex = try? NSRegularExpression(
    pattern: #"(?i)(?<![A-Za-z0-9_@.])(?:https?://|www\.)[^\s<>\"]+"#
  )

  static func ranges(in content: String) -> [NSRange] {
    guard let regex else { return [] }
    let source = content as NSString
    return regex
      .matches(in: content, range: NSRange(location: 0, length: source.length))
      .map(\.range)
  }

  static func excludingURLs(
    _ matches: [NSTextCheckingResult],
    in content: String
  ) -> [NSTextCheckingResult] {
    let urlRanges = ranges(in: content)
    guard !urlRanges.isEmpty else { return matches }

    // Both regex results are in source order. Visit each URL at most once.
    var urls = urlRanges[...]
    return matches.filter { match in
      let location = match.range.location
      while let url = urls.first, NSMaxRange(url) <= location {
        urls.removeFirst()
      }
      return urls.first.map { location < $0.location } ?? true
    }
  }
}

/// A validated YouTube link. Recognition is independent from the web player,
/// which keeps URL parsing testable without constructing SwiftUI or WKWebView.
struct YouTubeEmbed: Hashable, Sendable {
  let videoID: String
  let startSeconds: Int?
  let isShort: Bool
  let sourceURL: URL

  init?(url: URL) {
    guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
      var host = url.host?.lowercased()
    else {
      return nil
    }

    for prefix in ["www.", "m.", "music."] where host.hasPrefix(prefix) {
      host.removeFirst(prefix.count)
    }

    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let query = components?.queryItems ?? []
    let path = url.pathComponents.filter { $0 != "/" }
    var candidate: String?
    var isShort = false

    switch host {
    case "youtu.be":
      candidate = path.first
    case "youtube.com", "youtube-nocookie.com":
      if path.first == "watch" {
        candidate = query.first { $0.name == "v" }?.value
      } else if path.count >= 2, ["shorts", "live", "embed", "v"].contains(path[0]) {
        candidate = path[1]
        isShort = path[0] == "shorts"
      }
    default:
      return nil
    }

    guard let videoID = candidate, Self.isValidVideoID(videoID) else { return nil }
    self.videoID = videoID
    self.isShort = isShort
    self.sourceURL = url
    self.startSeconds = query.first { ["t", "start"].contains($0.name) }?.value
      .flatMap(Self.seconds(fromTimestamp:))
  }

  static func isValidVideoID(_ value: String) -> Bool {
    value.count == 11
      && value.allSatisfy {
        $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
      }
  }

  static func seconds(fromTimestamp value: String) -> Int? {
    if let seconds = Int(value) { return seconds > 0 ? seconds : nil }

    var total = 0
    var number = ""
    for character in value.lowercased() {
      if character.isNumber {
        number.append(character)
        continue
      }

      guard let component = Int(number) else { return nil }
      switch character {
      case "h": total += component * 3_600
      case "m": total += component * 60
      case "s": total += component
      default: return nil
      }
      number = ""
    }

    guard number.isEmpty, total > 0 else { return nil }
    return total
  }

  var thumbnailURL: URL {
    URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg")!
  }

  var playerURL: URL {
    var components = URLComponents(
      string: "https://www.youtube-nocookie.com/embed/\(videoID)"
    )!
    var query = [
      URLQueryItem(name: "playsinline", value: "1"),
      URLQueryItem(name: "autoplay", value: "1"),
      URLQueryItem(name: "rel", value: "0"),
    ]
    if let startSeconds {
      query.append(URLQueryItem(name: "start", value: String(startSeconds)))
    }
    components.queryItems = query
    return components.url!
  }

  var aspectRatio: CGFloat {
    isShort ? 9 / 16 : 16 / 9
  }
}
