// a

import SwiftUI
import WebKit

struct SoundCloudAttributionLink: Hashable, Sendable {
  let url: URL
  let title: String
}

struct SoundCloudEmbed: Hashable, Sendable {
  let playerURL: URL
  let height: CGFloat
  let attribution: [SoundCloudAttributionLink]

  static let classicHeight: CGFloat = 166
  static let visualHeight: CGFloat = 300
  static let widgetBaseURL = URL(string: "https://w.soundcloud.com")!

  var displayHeight: CGFloat {
    height + (attribution.isEmpty ? 0 : 24)
  }

  var iframeHTML: String {
    let iframeHeight = Int(height)
    let source = Self.escaping(playerURL.absoluteString)
    let credit = attributionCredit
    return """
      <!DOCTYPE html>
      <html>
      <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1">
      <style>
      html, body { margin: 0; padding: 0; background: transparent; }
      iframe { display: block; width: 100%; height: \(iframeHeight)px; border: 0; }
      .credit { margin: 6px 0 0; font: 10px/1.3 -apple-system, sans-serif; color: #cccccc; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
      .credit a { color: #cccccc; text-decoration: none; }
      </style>
      </head>
      <body>
      <iframe width="100%" height="\(iframeHeight)" scrolling="no" frameborder="no" allow="autoplay; encrypted-media" src="\(source)"></iframe>\(credit)
      </body>
      </html>
      """
  }

  private var attributionCredit: String {
    guard !attribution.isEmpty else { return "" }
    let links = attribution.map { link in
      let href = Self.escaping(link.url.absoluteString)
      let title = Self.escaping(link.title)
      return #"<a href="\#(href)" target="_blank">\#(title)</a>"#
    }
    return #"<div class="credit">\#(links.joined(separator: " · "))</div>"#
  }

  private static func escaping(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }

  struct Match: Hashable, Sendable {
    let embed: SoundCloudEmbed
    let displayText: String
  }

  static func match(in content: String) -> Match? {
    if let iframe = firstIframe(in: content) {
      var removal = [iframe.tag]
      var links: [SoundCloudAttributionLink] = []
      if let attribution = attributionDiv(after: iframe.tag, in: content) {
        removal.append(attribution)
        links = attributionLinks(in: String(content[attribution]))
      }
      if let embed = embed(for: iframe.source, attribution: links) {
        return Match(embed: embed, displayText: removing(removal, from: content))
      }
    }

    guard let urlMatch = firstPlayableURL(in: content), let embed = embed(for: urlMatch.url) else {
      return nil
    }
    return Match(embed: embed, displayText: removing([urlMatch.range], from: content))
  }

  private struct IframeHit {
    let tag: Range<String.Index>
    let source: URL
  }

  private struct URLHit {
    let range: Range<String.Index>
    let url: URL
  }

  private static let classicParameters = [
    "color": "#ff5500",
    "hide_related": "false",
    "show_comments": "true",
    "show_user": "true",
    "show_reposts": "false",
    "show_teaser": "true",
  ]

  private static func embed(
    for resource: URL,
    attribution: [SoundCloudAttributionLink] = []
  ) -> SoundCloudEmbed? {
    guard let playerURL = playerURL(for: resource) else { return nil }
    let height = isVisual(resource) ? visualHeight : classicHeight
    return SoundCloudEmbed(playerURL: playerURL, height: height, attribution: attribution)
  }

  private static func isVisual(_ resource: URL) -> Bool {
    guard let components = URLComponents(url: resource, resolvingAgainstBaseURL: false),
      components.host?.lowercased() == "w.soundcloud.com"
    else {
      return false
    }
    return components.queryItems?.contains { $0.name == "visual" && $0.value == "true" } == true
  }

  private static func playerURL(for resource: URL) -> URL? {
    guard let canonical = canonicalResource(resource, unwrappingPlayer: true) else { return nil }
    let incoming = URLComponents(url: resource, resolvingAgainstBaseURL: false)
    let isPlayer = incoming?.host?.lowercased() == "w.soundcloud.com"
    let incomingItems = isPlayer ? (incoming?.queryItems ?? []) : []

    func preserved(_ name: String) -> String {
      if let value = incomingItems.first(where: { $0.name == name })?.value, !value.isEmpty {
        return value
      }
      return classicParameters[name] ?? ""
    }

    var items = [
      URLQueryItem(name: "url", value: canonical.absoluteString),
      URLQueryItem(name: "color", value: preserved("color")),
      URLQueryItem(name: "auto_play", value: "false"),
      URLQueryItem(name: "hide_related", value: preserved("hide_related")),
      URLQueryItem(name: "show_comments", value: preserved("show_comments")),
      URLQueryItem(name: "show_user", value: preserved("show_user")),
      URLQueryItem(name: "show_reposts", value: preserved("show_reposts")),
      URLQueryItem(name: "show_teaser", value: preserved("show_teaser")),
    ]
    if isVisual(resource) {
      items.append(URLQueryItem(name: "visual", value: "true"))
    }

    var components = URLComponents()
    components.scheme = "https"
    components.host = "w.soundcloud.com"
    components.path = "/player/"
    components.queryItems = items
    return components.url
  }

  private static func canonicalResource(_ url: URL, unwrappingPlayer: Bool) -> URL? {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      let scheme = components.scheme?.lowercased(),
      scheme == "https" || scheme == "http",
      let host = components.host?.lowercased()
    else {
      return nil
    }
    components.scheme = "https"
    components.host = host
    components.fragment = nil

    if host == "w.soundcloud.com" {
      guard unwrappingPlayer,
        components.path == "/player" || components.path == "/player/",
        let raw = components.queryItems?.first(where: { $0.name == "url" })?.value,
        let embedded = URL(string: raw)
      else {
        return nil
      }
      return canonicalResource(embedded, unwrappingPlayer: false)
    }

    if host == "api.soundcloud.com" {
      let parts = pathParts(components.path)
      guard parts.count >= 2,
        parts[0] == "tracks" || parts[0] == "playlists",
        !parts[1].isEmpty
      else {
        return nil
      }
      return components.url
    }

    if host == "on.soundcloud.com" {
      let parts = pathParts(components.path)
      guard parts.count == 1, parts[0].count >= 3 else { return nil }
      return components.url
    }

    guard host == "soundcloud.com" || host == "www.soundcloud.com" || host == "m.soundcloud.com" else {
      return nil
    }
    if host == "www.soundcloud.com" || host == "m.soundcloud.com" {
      components.host = "soundcloud.com"
    }

    let parts = pathParts(components.path)
    guard let first = parts.first?.lowercased(), !reservedRoots.contains(first) else { return nil }
    if parts.count >= 3, parts[1].lowercased() == "sets", !parts[2].isEmpty {
      return components.url
    }
    guard parts.count >= 2, !listingSections.contains(parts[1].lowercased()) else { return nil }
    return components.url
  }

  private static func pathParts(_ path: String) -> [String] {
    path.split(separator: "/").map(String.init).filter { !$0.isEmpty }
  }

  private static let reservedRoots: Set<String> = [
    "charts", "discover", "download", "explore", "feed", "imprint", "messages", "mobile",
    "notifications", "pages", "people", "playlists", "popular", "privacy", "search",
    "settings", "stations", "stream", "tags", "terms-of-use", "upload", "you",
  ]

  private static let listingSections: Set<String> = [
    "albums", "comments", "followers", "following", "likes", "popular-tracks", "reposts",
    "sets", "spotlight", "tracks",
  ]

  private static func firstIframe(in content: String) -> IframeHit? {
    guard let expression = try? NSRegularExpression(
      pattern: #"(?is)<iframe\b([^>]*)>\s*(?:</iframe>)?"#
    ) else {
      return nil
    }
    let range = NSRange(content.startIndex..<content.endIndex, in: content)
    for match in expression.matches(in: content, range: range) {
      guard let tag = Range(match.range, in: content),
        match.numberOfRanges > 1,
        let attributeRange = Range(match.range(at: 1), in: content),
        let source = sourceURL(in: String(content[attributeRange])),
        canonicalResource(source, unwrappingPlayer: true) != nil
      else {
        continue
      }
      return IframeHit(tag: tag, source: source)
    }
    return nil
  }

  private static func sourceURL(in attributes: String) -> URL? {
    guard let expression = try? NSRegularExpression(
      pattern: #"(?i)\bsrc\s*=\s*["']([^"']+)["']"#
    ) else {
      return nil
    }
    let range = NSRange(attributes.startIndex..<attributes.endIndex, in: attributes)
    guard let match = expression.firstMatch(in: attributes, range: range),
      match.numberOfRanges > 1,
      let valueRange = Range(match.range(at: 1), in: attributes)
    else {
      return nil
    }
    return URL(string: String(attributes[valueRange]))
  }

  private static func attributionDiv(after tag: Range<String.Index>, in content: String) -> Range<String.Index>? {
    let tail = content[tag.upperBound...]
    let skipped = tail.prefix { $0.isWhitespace }
    let start = content.index(tag.upperBound, offsetBy: skipped.count)
    guard content[start...].lowercased().hasPrefix("<div") else { return nil }
    guard let end = content.range(of: "</div>", options: [.caseInsensitive], range: start..<content.endIndex)
    else {
      return nil
    }
    let div = start..<end.upperBound
    guard content[div].lowercased().contains("soundcloud.com") else { return nil }
    return div
  }

  private static func attributionLinks(in html: String) -> [SoundCloudAttributionLink] {
    guard let expression = try? NSRegularExpression(
      pattern: #"(?is)<a\b[^>]*?\bhref\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#
    ) else {
      return []
    }
    var links: [SoundCloudAttributionLink] = []
    let range = NSRange(html.startIndex..<html.endIndex, in: html)
    for match in expression.matches(in: html, range: range) {
      guard links.count < 2,
        match.numberOfRanges > 2,
        let hrefRange = Range(match.range(at: 1), in: html),
        let titleRange = Range(match.range(at: 2), in: html),
        let url = URL(string: String(html[hrefRange])),
        let host = url.host?.lowercased(),
        host == "soundcloud.com" || host == "www.soundcloud.com" || host == "m.soundcloud.com"
          || host == "on.soundcloud.com"
      else {
        continue
      }
      let title = plainText(String(html[titleRange]))
      guard !title.isEmpty else { continue }
      links.append(SoundCloudAttributionLink(url: url, title: title))
    }
    return links
  }

  private static func plainText(_ html: String) -> String {
    html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
      .replacingOccurrences(of: "&amp;", with: "&")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&#39;", with: "'")
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func firstPlayableURL(in content: String) -> URLHit? {
    guard let expression = try? NSRegularExpression(
      pattern: #"(?i)https?://(?:(?:www|m|on)\.)?soundcloud\.com/[^\s<>"']+|https?://api\.soundcloud\.com/[^\s<>"']+|https?://w\.soundcloud\.com/player/\?[^\s<>"']+"#
    ) else {
      return nil
    }
    let range = NSRange(content.startIndex..<content.endIndex, in: content)
    for match in expression.matches(in: content, range: range) {
      guard let rawRange = Range(match.range, in: content) else { continue }
      var text = String(content[rawRange])
      while let last = text.last, ".,);]".contains(last) {
        text.removeLast()
      }
      guard let url = URL(string: text), canonicalResource(url, unwrappingPlayer: true) != nil else {
        continue
      }
      let end = content.index(rawRange.lowerBound, offsetBy: text.count)
      return URLHit(range: rawRange.lowerBound..<end, url: url)
    }
    return nil
  }

  private static func removing(_ ranges: [Range<String.Index>], from content: String) -> String {
    var result = content
    for range in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) {
      result.removeSubrange(range)
    }
    let collapsed = result.replacingOccurrences(
      of: #"\n{3,}"#,
      with: "\n\n",
      options: .regularExpression
    )
    return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

struct SoundCloudEventPlayer: View {
  let embed: SoundCloudEmbed

  @EnvironmentObject private var coordinator: Coordinator
  @State private var approvedPlayerURL: URL?

  var body: some View {
    if coordinator.selectedAttachmentLoadingMode == .automatically || approvedPlayerURL == embed.playerURL {
      SoundCloudPlayer(embed: embed)
        .frame(maxWidth: .infinity)
        .frame(height: embed.displayHeight)
        .accessibilityLabel("SoundCloud")
        .accessibilityHint("Plays this track")
    } else {
      Button("Load SoundCloud", systemImage: "play.circle") {
        approvedPlayerURL = embed.playerURL
      }
      .buttonStyle(.inlineAction)
      .frame(minHeight: 44)
    }
  }
}

private struct SoundCloudPlayer: UIViewRepresentable {
  let embed: SoundCloudEmbed

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeUIView(context: Context) -> WKWebView {
    let configuration = WKWebViewConfiguration()
    configuration.allowsInlineMediaPlayback = true
    configuration.mediaTypesRequiringUserActionForPlayback = .all
    let webView = WKWebView(frame: .zero, configuration: configuration)
    webView.navigationDelegate = context.coordinator
    webView.scrollView.isScrollEnabled = false
    webView.scrollView.bounces = false
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.isOpaque = false
    webView.backgroundColor = .clear
    webView.scrollView.backgroundColor = .clear
    webView.allowsLinkPreview = false
    return webView
  }

  func updateUIView(_ webView: WKWebView, context: Context) {
    guard context.coordinator.loadedURL != embed.playerURL else { return }
    context.coordinator.loadedURL = embed.playerURL
    webView.loadHTMLString(embed.iframeHTML, baseURL: SoundCloudEmbed.widgetBaseURL)
  }

  final class Coordinator: NSObject, WKNavigationDelegate {
    var loadedURL: URL?

    func webView(
      _ webView: WKWebView,
      decidePolicyFor navigationAction: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
      guard let url = navigationAction.request.url else {
        decisionHandler(.allow)
        return
      }
      let scheme = url.scheme?.lowercased()
      let host = url.host?.lowercased()
      if scheme == "about" || host == "w.soundcloud.com" {
        decisionHandler(.allow)
      } else {
        decisionHandler(.cancel)
      }
    }
  }
}
