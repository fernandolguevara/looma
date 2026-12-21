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
  let artwork: UIImage?
}

private struct LinkPreviewUnavailableError: Error {}

/// Reads previews over plain HTTP. `LPMetadataProvider` loads every page in
/// WebKit, which launches the Networking, WebContent and GPU processes and
/// stalls the app while the first feed rows appear; a preview only needs the
/// page's `<head>`.
enum LinkPreviewFetcher {
  private static let maximumHeadBytes = 512 * 1_024
  private static let maximumImageBytes = 8 * 1_024 * 1_024
  static let artworkPixelSize: CGFloat = 264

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
        artwork: downsampledImage(data: data)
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

    var artwork: UIImage?
    for imageURL in [metadata.imageURL, metadata.iconURL].compactMap(\.self) {
      artwork = await image(at: imageURL)
      if artwork != nil { break }
    }

    return ResolvedLinkPreview(
      title: metadata.title ?? fallbackTitle(for: pageURL),
      displayURL: displayURL(for: pageURL),
      destinationURL: pageURL,
      artwork: artwork
    )
  }

  private static func image(at url: URL) async -> UIImage? {
    guard let (data, response) = try? await session.data(from: url),
      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true,
      data.count <= maximumImageBytes
    else {
      return nil
    }
    return downsampledImage(data: data)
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

  static func downsampledImage(data: Data) -> UIImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceShouldCacheImmediately: true,
      kCGImageSourceThumbnailMaxPixelSize: artworkPixelSize,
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
    .appendingPathComponent("LinkPreviews", isDirectory: true)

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
      .flatMap(LinkPreviewFetcher.downsampledImage(data:))
    return .preview(
      ResolvedLinkPreview(
        title: title,
        displayURL: displayURL,
        destinationURL: destinationURL,
        artwork: artwork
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
      for: key
    )
  }

  func storeUnavailable(for key: String) {
    write(Record(fetchedAt: Date()), artwork: nil, for: key)
  }

  private func write(_ record: Record, artwork: Data?, for key: String) {
    guard let directory,
      let recordURL = fileURL(for: key, pathExtension: "json"),
      let artworkURL = fileURL(for: key, pathExtension: "jpg"),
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
    try? data.write(to: recordURL, options: .atomic)
  }

  private func fileURL(for key: String, pathExtension: String) -> URL? {
    let name = SHA256.hash(data: Data(key.utf8))
      .map { String(format: "%02x", $0) }
      .joined()
    return directory?.appendingPathComponent(name).appendingPathExtension(pathExtension)
  }
}

private actor LinkPreviewRequestGate {
  private let limit: Int
  private var activeCount = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(limit: Int) {
    self.limit = limit
  }

  func acquire() async {
    if activeCount < limit {
      activeCount += 1
      return
    }

    await withCheckedContinuation { continuation in
      waiters.append(continuation)
    }
  }

  func release() {
    if waiters.isEmpty {
      activeCount = max(0, activeCount - 1)
    } else {
      waiters.removeFirst().resume()
    }
  }
}

@MainActor
final class LinkPreviewMetadataRepository {
  static let shared = LinkPreviewMetadataRepository()

  private static let maximumCacheCost = 8 * 1_024 * 1_024
  private let cache = NSCache<NSString, LinkPreviewCacheEntry>()
  private let diskStore = LinkPreviewDiskStore()
  private let requestGate = LinkPreviewRequestGate(limit: 4)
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
  @State private var preview: ResolvedLinkPreview?
  @State private var didFail = false

  init(descriptor: LinkPreviewDescriptor) {
    self.descriptor = descriptor
    _preview = State(initialValue: LinkPreviewMetadataRepository.shared.cachedMetadata(for: descriptor))
  }

  var body: some View {
    Group {
      if let preview {
        resolvedCard(preview)
      } else if didFail {
        fallbackCard
      } else {
        loadingCard
      }
    }
    .frame(maxWidth: .infinity, minHeight: 104, maxHeight: 104, alignment: .leading)
    .background(Color(uiColor: .secondarySystemBackground))
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay {
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
    }
    .task(id: descriptor.id) {
      await loadMetadata()
    }
  }

  private func resolvedCard(_ preview: ResolvedLinkPreview) -> some View {
    Button {
      openURL(preview.destinationURL)
    } label: {
      HStack(spacing: 12) {
        previewArtwork(preview.artwork)

        VStack(alignment: .leading, spacing: 5) {
          Text(preview.title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)

          Text(preview.displayURL)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        Image(systemName: "arrow.up.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
          .padding(.trailing, 12)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open \(preview.title)")
  }

  private func previewArtwork(_ artwork: UIImage?) -> some View {
    Group {
      if let artwork {
        Image(uiImage: artwork)
          .resizable()
          .scaledToFill()
      } else {
        Image(systemName: "link")
          .font(.title3)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color.secondary.opacity(0.08))
      }
    }
    .frame(width: 104, height: 104)
    .clipped()
  }

  private var loadingCard: some View {
    HStack(spacing: 12) {
      Rectangle()
        .fill(SkeletonTone.soft)
        .frame(width: 104, height: 104)

      VStack(alignment: .leading, spacing: 8) {
        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: 190, minHeight: 12, maxHeight: 12)
        Capsule()
          .fill(SkeletonTone.soft)
          .frame(maxWidth: 120, minHeight: 10, maxHeight: 10)
      }

      Spacer(minLength: 0)
    }
    .skeletonShimmer()
    .accessibilityLabel("Loading link preview")
  }

  private var fallbackCard: some View {
    Button {
      openURL(descriptor.sourceURL)
    } label: {
      HStack(spacing: 12) {
        Image(systemName: "link")
          .font(.title3)
          .frame(width: 104, height: 104)
          .background(Color.secondary.opacity(0.12))

        VStack(alignment: .leading, spacing: 2) {
          Text(descriptor.sourceURL.host ?? "Link")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          Text(descriptor.sourceURL.absoluteString)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        Spacer(minLength: 0)

        Image(systemName: "arrow.up.right")
          .foregroundStyle(.secondary)
          .padding(.trailing, 12)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open \(descriptor.sourceURL.host ?? "link")")
  }

  private func loadMetadata() async {
    let repository = LinkPreviewMetadataRepository.shared
    if let cached = repository.cachedMetadata(for: descriptor) {
      preview = cached
      didFail = false
      return
    }

    preview = nil
    didFail = false

    do {
      let resolvedMetadata = try await repository.metadata(for: descriptor)
      guard !Task.isCancelled else { return }
      preview = resolvedMetadata
    } catch is CancellationError {
      return
    } catch {
      guard !Task.isCancelled else { return }
      didFail = true
    }
  }
}
