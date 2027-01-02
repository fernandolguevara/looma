// a

import CryptoKit
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Title and artwork a page declares in its `<head>`: Open Graph first, then
/// Twitter cards, then the plain HTML title and icons.
struct LinkPreviewPageMetadata: Equatable, Sendable {
  var title: String?
  var imageURL: URL?
  var iconURL: URL?

  private static let headEnd = try! NSRegularExpression(pattern: "</head\\s*>", options: .caseInsensitive)
  private static let metaTag = try! NSRegularExpression(pattern: "<meta\\b[^>]*>", options: .caseInsensitive)
  private static let linkTag = try! NSRegularExpression(pattern: "<link\\b[^>]*>", options: .caseInsensitive)
  private static let titleTag = try! NSRegularExpression(
    pattern: "<title\\b[^>]*>([\\s\\S]*?)</title\\s*>",
    options: .caseInsensitive
  )
  private static let attribute = try! NSRegularExpression(
    pattern: #"([a-zA-Z_:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))"#
  )

  static func parse(html: String, baseURL: URL) -> LinkPreviewPageMetadata {
    let fullRange = NSRange(html.startIndex..., in: html)
    let headRange = headEnd.firstMatch(in: html, range: fullRange)
      .map { NSRange(location: 0, length: $0.range.location) } ?? fullRange

    var meta: [String: String] = [:]
    for match in metaTag.matches(in: html, range: headRange) {
      let attributes = attributes(in: html, range: match.range)
      guard let key = (attributes["property"] ?? attributes["name"])?.lowercased(),
        let content = attributes["content"],
        meta[key] == nil
      else {
        continue
      }
      meta[key] = content
    }

    var touchIcon: String?
    var icon: String?
    for match in linkTag.matches(in: html, range: headRange) {
      let attributes = attributes(in: html, range: match.range)
      guard let relation = attributes["rel"]?.lowercased(),
        let href = attributes["href"]
      else {
        continue
      }
      let relations = relation.split(separator: " ")
      if touchIcon == nil, relations.contains(where: { $0.hasPrefix("apple-touch-icon") }) {
        touchIcon = href
      } else if icon == nil, relations.contains("icon") {
        icon = href
      }
    }

    let documentTitle = titleTag.firstMatch(in: html, range: headRange)
      .flatMap { Range($0.range(at: 1), in: html) }
      .map { String(html[$0]) }

    let title = [meta["og:title"], meta["twitter:title"], documentTitle]
      .lazy
      .compactMap { $0.map(decodeEntities)?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first { !$0.isEmpty }
    let image = [
      meta["og:image:secure_url"], meta["og:image"], meta["og:image:url"],
      meta["twitter:image"], meta["twitter:image:src"],
    ]
    .lazy
    .compactMap { resolvedWebURL($0, baseURL: baseURL) }
    .first

    return LinkPreviewPageMetadata(
      title: title,
      imageURL: image,
      iconURL: resolvedWebURL(touchIcon ?? icon, baseURL: baseURL)
    )
  }

  private static func attributes(in html: String, range: NSRange) -> [String: String] {
    var attributes: [String: String] = [:]
    for match in attribute.matches(in: html, range: range) {
      guard let nameRange = Range(match.range(at: 1), in: html) else { continue }
      let valueRange = (2...4).lazy
        .compactMap { Range(match.range(at: $0), in: html) }
        .first
      let name = html[nameRange].lowercased()
      guard attributes[name] == nil else { continue }
      attributes[name] = valueRange.map { String(html[$0]) } ?? ""
    }
    return attributes
  }

  private static func resolvedWebURL(_ value: String?, baseURL: URL) -> URL? {
    guard let value = value.map(decodeEntities)?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty,
      let url = URL(string: value, relativeTo: baseURL)?.absoluteURL,
      let scheme = url.scheme?.lowercased(),
      ["http", "https"].contains(scheme)
    else {
      return nil
    }
    return url
  }

  private static let namedEntities: [Substring: String] = [
    "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
  ]

  static func decodeEntities(_ value: String) -> String {
    guard value.contains("&") else { return value }

    var result = ""
    var remainder = value[...]
    while let ampersand = remainder.firstIndex(of: "&") {
      result += remainder[..<ampersand]
      let afterAmpersand = remainder.index(after: ampersand)
      guard let semicolon = remainder[afterAmpersand...].prefix(10).firstIndex(of: ";") else {
        result += "&"
        remainder = remainder[afterAmpersand...]
        continue
      }

      let entity = remainder[afterAmpersand..<semicolon]
      if let decoded = decodeEntity(entity) {
        result += decoded
      } else {
        result += remainder[ampersand...semicolon]
      }
      remainder = remainder[remainder.index(after: semicolon)...]
    }
    return result + remainder
  }

  private static func decodeEntity(_ entity: Substring) -> String? {
    if let named = namedEntities[entity] {
      return named
    }
    guard entity.first == "#" else { return nil }

    let number = entity.dropFirst()
    let scalarValue = if number.first == "x" || number.first == "X" {
      UInt32(number.dropFirst(), radix: 16)
    } else {
      UInt32(number)
    }
    return scalarValue.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
  }
}

struct ResolvedLinkPreview: Sendable {
  let title: String
  let displayURL: String
  let destinationURL: URL
  /// The page's own picture. A page without one gets a card without one.
  let artwork: UIImage?
  let icon: UIImage?

  var domain: String { LinkPreviewFetcher.fallbackTitle(for: destinationURL) }
}

private struct LinkPreviewUnavailableError: Error {}

/// Reads previews over plain HTTP. `LPMetadataProvider` loads every page in
/// WebKit, which launches the Networking, WebContent and GPU processes and
/// stalls the app while the first feed rows appear; a preview only needs the
/// page's `<head>`.
enum LinkPreviewFetcher {
  private static let maximumHeadBytes = 512 * 1_024
  private static let maximumImageBytes = 8 * 1_024 * 1_024
  static let artworkPixelSize: CGFloat = 1_080
  static let iconPixelSize: CGFloat = 64

  private static let session: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 12
    configuration.timeoutIntervalForResource = 20
    configuration.httpAdditionalHeaders = [
      "User-Agent":
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
      "Accept": "text/html,application/xhtml+xml;q=0.9,image/*;q=0.8,*/*;q=0.5",
    ]
    return URLSession(configuration: configuration)
  }()

  static func fetch(_ sourceURL: URL) async throws -> ResolvedLinkPreview {
    let (bytes, response) = try await session.bytes(from: sourceURL)
    guard let httpResponse = response as? HTTPURLResponse,
      (200..<300).contains(httpResponse.statusCode)
    else {
      throw LinkPreviewUnavailableError()
    }

    let pageURL = response.url ?? sourceURL
    let contentType = response.mimeType.flatMap { UTType(mimeType: $0) }

    if contentType?.conforms(to: .image) == true {
      let data = try await read(bytes, limit: maximumImageBytes)
      return ResolvedLinkPreview(
        title: fallbackTitle(for: pageURL),
        displayURL: displayURL(for: pageURL),
        destinationURL: pageURL,
        artwork: downsampledImage(data: data),
        icon: nil
      )
    }

    guard contentType == nil || contentType?.conforms(to: .html) == true
      || response.mimeType == "application/xhtml+xml"
    else {
      throw LinkPreviewUnavailableError()
    }

    let data = try await read(bytes, limit: maximumHeadBytes, stoppingAfter: "</head")
    let html = decodeHTML(data, textEncodingName: response.textEncodingName)
    let metadata = LinkPreviewPageMetadata.parse(html: html, baseURL: pageURL)

    async let artwork = image(at: metadata.imageURL, maxPixelSize: artworkPixelSize)
    async let icon = image(at: metadata.iconURL, maxPixelSize: iconPixelSize)

    return ResolvedLinkPreview(
      title: metadata.title ?? fallbackTitle(for: pageURL),
      displayURL: displayURL(for: pageURL),
      destinationURL: pageURL,
      artwork: await artwork,
      icon: await icon
    )
  }

  private static func image(at url: URL?, maxPixelSize: CGFloat) async -> UIImage? {
    guard let url, let (data, response) = try? await session.data(from: url),
      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
      data.count <= maximumImageBytes
    else {
      return nil
    }
    return downsampledImage(data: data, maxPixelSize: maxPixelSize)
  }

  private static func read(
    _ bytes: URLSession.AsyncBytes,
    limit: Int,
    stoppingAfter marker: String? = nil
  ) async throws -> Data {
    let markerBytes = marker.map { Array($0.utf8) }
    var data = Data()
    var matchedMarkerBytes = 0

    for try await byte in bytes {
      data.append(byte)
      if data.count >= limit { break }

      guard let markerBytes else { continue }
      let lowercased = (65...90).contains(byte) ? byte + 32 : byte
      matchedMarkerBytes = lowercased == markerBytes[matchedMarkerBytes]
        ? matchedMarkerBytes + 1
        : (lowercased == markerBytes[0] ? 1 : 0)
      if matchedMarkerBytes == markerBytes.count { break }
    }
    bytes.task.cancel()
    return data
  }

  private static func decodeHTML(_ data: Data, textEncodingName: String?) -> String {
    if let textEncodingName {
      let encoding = CFStringConvertIANACharSetNameToEncoding(textEncodingName as CFString)
      if encoding != kCFStringEncodingInvalidId,
        let html = String(
          data: data,
          encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
        )
      {
        return html
      }
    }
    return String(data: data, encoding: .utf8)
      ?? String(data: data, encoding: .isoLatin1)
      ?? ""
  }

  static func downsampledImage(
    data: Data,
    maxPixelSize: CGFloat = artworkPixelSize
  ) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    else {
      return nil
    }
    return UIImage(cgImage: image)
  }

  static func fallbackTitle(for url: URL) -> String {
    url.host?.replacingOccurrences(of: "www.", with: "") ?? "Link"
  }

  static func displayURL(for url: URL) -> String {
    var displayValue = url.absoluteString
    if let scheme = url.scheme {
      displayValue.removeFirst(min(displayValue.count, scheme.count + 3))
    }
    if displayValue.hasSuffix("/") {
      displayValue.removeLast()
    }
    return displayValue
  }
}

/// Previews survive relaunches so a cold start renders cards from disk instead
/// of refetching every page. Pages without a usable response are remembered
/// for a shorter time so dead links are not retried on every appearance.
private actor LinkPreviewDiskStore {
  enum Entry {
    case preview(ResolvedLinkPreview)
    case unavailable
  }

  private struct Record: Codable {
    var title: String?
    var displayURL: String?
    var destinationURL: URL?
    var fetchedAt: Date
  }

  private static let previewLifetime: TimeInterval = 7 * 24 * 60 * 60
  private static let unavailableLifetime: TimeInterval = 24 * 60 * 60

  private let directory: URL? = FileManager.default
    .urls(for: .cachesDirectory, in: .userDomainMask)
    .first?
    .appendingPathComponent("LinkPreviews2", isDirectory: true)

  func entry(for key: String) -> Entry? {
    guard let recordURL = fileURL(for: key, pathExtension: "json"),
      let data = try? Data(contentsOf: recordURL),
      let record = try? JSONDecoder().decode(Record.self, from: data)
    else {
      return nil
    }

    guard let title = record.title,
      let displayURL = record.displayURL,
      let destinationURL = record.destinationURL
    else {
      return Date().timeIntervalSince(record.fetchedAt) < Self.unavailableLifetime
        ? .unavailable
        : nil
    }
    guard Date().timeIntervalSince(record.fetchedAt) < Self.previewLifetime else { return nil }

    let artwork = fileURL(for: key, pathExtension: "jpg")
      .flatMap { try? Data(contentsOf: $0) }
      .flatMap { LinkPreviewFetcher.downsampledImage(data: $0) }
    let icon = fileURL(for: key, pathExtension: "png")
      .flatMap { try? Data(contentsOf: $0) }
      .flatMap { LinkPreviewFetcher.downsampledImage(data: $0) }
    return .preview(
      ResolvedLinkPreview(
        title: title,
        displayURL: displayURL,
        destinationURL: destinationURL,
        artwork: artwork,
        icon: icon
      )
    )
  }

  func store(_ preview: ResolvedLinkPreview, for key: String) {
    write(
      Record(
        title: preview.title,
        displayURL: preview.displayURL,
        destinationURL: preview.destinationURL,
        fetchedAt: Date()
      ),
      artwork: preview.artwork?.jpegData(compressionQuality: 0.8),
      icon: preview.icon?.pngData(),
      for: key
    )
  }

  func storeUnavailable(for key: String) {
    write(Record(fetchedAt: Date()), artwork: nil, icon: nil, for: key)
  }

  private func write(_ record: Record, artwork: Data?, icon: Data?, for key: String) {
    guard let directory,
      let recordURL = fileURL(for: key, pathExtension: "json"),
      let artworkURL = fileURL(for: key, pathExtension: "jpg"),
      let iconURL = fileURL(for: key, pathExtension: "png"),
      let data = try? JSONEncoder().encode(record)
    else {
      return
    }

    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if let artwork {
      try? artwork.write(to: artworkURL, options: .atomic)
    } else {
      try? FileManager.default.removeItem(at: artworkURL)
    }
    if let icon {
      try? icon.write(to: iconURL, options: .atomic)
    } else {
      try? FileManager.default.removeItem(at: iconURL)
    }
    try? data.write(to: recordURL, options: .atomic)
  }

  private func fileURL(for key: String, pathExtension: String) -> URL? {
    let name = SHA256.hash(data: Data(key.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
    return directory?.appendingPathComponent(name).appendingPathExtension(pathExtension)
  }
}

@MainActor
final class LinkPreviewMetadataRepository {
  static let shared = LinkPreviewMetadataRepository()

  private static let maximumCacheCost = 24 * 1_024 * 1_024
  private let cache = NSCache<NSString, LinkPreviewCacheEntry>()
  private let diskStore = LinkPreviewDiskStore()
  private let requestGate = RequestGate(limit: 4)
  private var inFlight: [String: Task<ResolvedLinkPreview, Error>] = [:]

  private init() {
    cache.countLimit = 64
    cache.totalCostLimit = Self.maximumCacheCost
  }

  func cancelInFlightRequests() {
    inFlight.values.forEach { $0.cancel() }
    inFlight.removeAll(keepingCapacity: false)
  }

  /// Releases memory only; previews on disk stay for the next appearance.
  func removeAll() {
    cancelInFlightRequests()
    cache.removeAllObjects()
  }

  func cachedMetadata(for descriptor: LinkPreviewDescriptor) -> ResolvedLinkPreview? {
    cache.object(forKey: descriptor.id as NSString)?.preview
  }

  func metadata(for descriptor: LinkPreviewDescriptor) async throws -> ResolvedLinkPreview {
    let key = descriptor.id
    if let cached = cachedMetadata(for: descriptor) {
      return cached
    }

    if let request = inFlight[key] {
      return try await request.value
    }

    let sourceURL = descriptor.sourceURL
    let diskStore = diskStore
    let requestGate = requestGate
    let request = Task.detached(priority: .utility) {
      switch await diskStore.entry(for: key) {
      case .preview(let preview):
        return preview
      case .unavailable:
        throw LinkPreviewUnavailableError()
      case nil:
        break
      }

      await requestGate.acquire()
      do {
        try Task.checkCancellation()
        let preview = try await LinkPreviewFetcher.fetch(sourceURL)
        await requestGate.release()
        await diskStore.store(preview, for: key)
        return preview
      } catch {
        await requestGate.release()
        if error is LinkPreviewUnavailableError {
          await diskStore.storeUnavailable(for: key)
        }
        throw error
      }
    }
    inFlight[key] = request

    do {
      let metadata = try await request.value
      inFlight[key] = nil
      cache.setObject(
        LinkPreviewCacheEntry(preview: metadata),
        forKey: key as NSString,
        cost: Self.memoryCost(of: metadata.artwork)
      )
      return metadata
    } catch {
      inFlight[key] = nil
      throw error
    }
  }

  nonisolated private static func memoryCost(of image: UIImage?) -> Int {
    guard let cgImage = image?.cgImage else { return 1 }
    return max(cgImage.bytesPerRow * cgImage.height, 1)
  }
}

private final class LinkPreviewCacheEntry: NSObject {
  let preview: ResolvedLinkPreview

  init(preview: ResolvedLinkPreview) {
    self.preview = preview
  }
}

struct LinkPreviewCard: View {
  let descriptor: LinkPreviewDescriptor

  @Environment(\.openURL) private var openURL
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.feedLinkPreviewResize) private var feedResize
  @State private var preview: ResolvedLinkPreview?
  @State private var didFail = false
  @State private var previewID: String
  private let resolve: @MainActor (LinkPreviewDescriptor) async throws -> ResolvedLinkPreview

  init(
    descriptor: LinkPreviewDescriptor,
    resolve: (@MainActor (LinkPreviewDescriptor) async throws -> ResolvedLinkPreview)? = nil
  ) {
    self.descriptor = descriptor
    self.resolve = resolve ?? { try await LinkPreviewMetadataRepository.shared.metadata(for: $0) }
    _previewID = State(initialValue: descriptor.id)
    _preview = State(initialValue: resolve == nil
      ? LinkPreviewMetadataRepository.shared.cachedMetadata(for: descriptor) : nil)
  }

  var body: some View {
    let displayedPreview = previewID == descriptor.id ? preview : nil
    // A page that can't be read gets no card: its address is already in the text.
    Group {
      if previewID != descriptor.id || !didFail {
        framed(
          LinkPreviewRevealLayout(progress: displayedPreview == nil ? 0 : 1) {
            loadingCard(isLoading: displayedPreview == nil)
              .opacity(displayedPreview == nil ? 1 : 0)
              .accessibilityHidden(displayedPreview != nil)
            if let preview = displayedPreview {
              resolvedCard(preview)
                .transition(.identity)
            }
          }
        )
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .transaction(value: didFail) { $0.animation = nil }
    .task(id: descriptor.id) {
      await loadMetadata()
    }
  }

  private func framed(_ content: some View) -> some View {
    content
      .frame(maxWidth: .infinity, alignment: .leading)
      .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
      .frame(maxWidth: EventMediaLayout.maximumLandscapeWidth, alignment: .leading)
  }

  private func resolvedCard(_ preview: ResolvedLinkPreview) -> some View {
    Button {
      openURL(preview.destinationURL)
    } label: {
      VStack(alignment: .leading, spacing: 0) {
        if let artwork = preview.artwork {
          Color.clear
            .mediaShape(EventMediaLayout.bannerAspectRatio)
            .overlay {
              Image(uiImage: artwork)
                .resizable()
                .scaledToFill()
            }
            .clipped()
        }

        VStack(alignment: .leading, spacing: 4) {
          HStack(spacing: 6) {
            if let icon = preview.icon {
              Image(uiImage: icon)
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
            Text(preview.domain)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }

          Text(preview.title)
            .foregroundStyle(.primary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
        }
        .font(.subheadline)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open \(preview.title)")
  }

  private func loadingCard(isLoading: Bool) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Capsule()
        .fill(SkeletonTone.soft)
        .frame(width: 120, height: 10)
      Capsule()
        .fill(SkeletonTone.medium)
        .frame(width: 220, height: 12)
    }
    .padding(12)
    .skeletonShimmer(isActive: isLoading)
    .accessibilityLabel("Loading link preview")
  }

  private func loadMetadata() async {
    if previewID != descriptor.id {
      previewID = descriptor.id
      preview = nil
    }
    guard preview == nil else { return }
    didFail = false

    do {
      let resolvedMetadata = try await resolve(descriptor)
      guard !Task.isCancelled else { return }
      if let feedResize, !reduceMotion {
        let finishResize = feedResize.begin()
        withAnimation(.contentArrival, completionCriteria: .removed) {
          preview = resolvedMetadata
        } completion: {
          finishResize()
        }
      } else {
        preview = resolvedMetadata
      }
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      didFail = true
    }
  }
}

/// Uses the same interpolated height to lay out the post and reveal the card.
/// The resolved artwork keeps its aspect ratio throughout the transition.
private struct LinkPreviewRevealLayout: Layout {
  var progress: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let widthProposal = ProposedViewSize(width: proposal.width, height: nil)
    let loading = subviews[0].sizeThatFits(widthProposal)
    guard subviews.count == 2 else { return loading }
    let resolved = subviews[1].sizeThatFits(widthProposal)
    let fraction = min(1, max(0, progress))
    return CGSize(
      width: resolved.width,
      height: loading.height + (resolved.height - loading.height) * fraction
    )
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let widthProposal = ProposedViewSize(width: bounds.width, height: nil)
    subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: widthProposal)
    guard subviews.count == 2 else { return }
    let coveredHeight = subviews[0].sizeThatFits(widthProposal).height * (1 - min(1, max(0, progress)))
    subviews[1].place(
      at: CGPoint(x: bounds.minX, y: bounds.minY + coveredHeight),
      anchor: .topLeading,
      proposal: widthProposal
    )
  }
}
