// a

import Kingfisher
import SDWebImageSVGCoder
import SDWebImageSwiftUI
import SwiftUI

// AVATAR VIEW
struct AvatarView: View {
  // The stable public identity used to derive the fallback when an image isn't available
  let publicKey: String

  // Optional avatar image URL
  let url: URL?

  // Render size
  let size: CGFloat

  // Compact administrative lists do not need a task per fallback avatar.
  let animatesFallbackEyes: Bool

  // MARK: - Initializers

  // Preferred initializer: pass the public key and optional URL
  init(
    publicKey: String,
    url: URL? = nil,
    size: CGFloat,
    animatesFallbackEyes: Bool = true
  ) {
    self.publicKey = PublicKeyIdentity.avatarKey(from: publicKey)
    self.url = url
    self.size = size
    self.animatesFallbackEyes = animatesFallbackEyes
  }

  // Backwards-compat convenience: if only size is provided, no URL, empty publicKey
  init(size: CGFloat) {
    self.publicKey = ""
    self.url = nil
    self.size = size
    self.animatesFallbackEyes = true
  }

  init(size: CGFloat, border: CGFloat) {
    self.publicKey = ""
    self.url = nil
    self.size = size
    self.animatesFallbackEyes = true
  }

  // Backwards-compat convenience: legacy call sites may still pass a URL alone
  init(url: URL?, size: CGFloat) {
    self.publicKey = url?.absoluteString ?? ""
    self.url = url
    self.size = size
    self.animatesFallbackEyes = true
  }

  // MARK: - Body

  var body: some View {
    Group {
      if let url = url {
        renderForURL(url)
      } else {
        identityFaceAvatarView(for: fallbackIdentityKey)
      }
    }
    .frame(width: size, height: size)
    .clipShape(Circle())
    .onAppear {
      ProfileAccessTracker.shared.record(publicKey)
    }
  }

  // MARK: - Helpers

  // Main router for URL cases
  @ViewBuilder
  private func renderForURL(_ url: URL) -> some View {
    let absolute = url.absoluteString
    let fallbackKey = PublicKeyIdentity.avatarKey(from: publicKey.isEmpty ? absolute : publicKey)

    if isDataURI(absolute) {
      if let img = imageFromDataURI(absolute) {
        Image(uiImage: img)
          .resizable()
          .aspectRatio(contentMode: .fill)
      } else {
        identityFaceAvatarView(for: fallbackKey)
      }
    } else if !isRenderableRemoteImageURL(url) {
      identityFaceAvatarView(for: fallbackKey)
    } else {
      let tier = AvatarImageTier(pointSize: size)
      switch url.pathExtension.lowercased() {
      case "jpg", "jpeg", "png":
        if let cachedImage = tier.memoryCachedImage(for: url) {
          Image(uiImage: cachedImage)
            .resizable()
            .aspectRatio(contentMode: .fill)
        } else {
          KFImage(url)
            .setProcessor(tier.processor)
            .placeholder {
              // A smaller copy loaded elsewhere (a feed row) stands in while
              // this size decodes, instead of flashing the fallback face.
              if let smallerImage = tier.smallerMemoryCachedImage(for: url) {
                Image(uiImage: smallerImage)
                  .resizable()
                  .aspectRatio(contentMode: .fill)
              } else {
                identityFaceAvatarView(for: fallbackKey)
              }
            }
            .onFailure { _ in }
            .resizable()
            .cancelOnDisappear(true)
            .aspectRatio(contentMode: .fill)
        }

      default:
        AnimatedImage(url: url, context: animatedImageContext(for: url, tier: tier))
          .placeholder {
            IdentityFaceAvatarView(identity: fallbackKey, animatesEyes: false)
          }
          .resizable()
          .aspectRatio(contentMode: .fill)
          .id(url)
      }
    }
  }

  private func animatedImageContext(for url: URL, tier: AvatarImageTier) -> [SDWebImageContextOption: Any] {
    var context: [SDWebImageContextOption: Any] = [
      .imageThumbnailPixelSize: CGSize(width: tier.pixelSize, height: tier.pixelSize),
    ]
    if url.pathExtension.lowercased() == "svg" { context[.imageCoder] = SDImageSVGCoder.shared }
    return context
  }

  @ViewBuilder
  private func identityFaceAvatarView(for key: String) -> some View {
    IdentityFaceAvatarView(identity: key, animatesEyes: animatesFallbackEyes)
  }

  private var fallbackIdentityKey: String {
    PublicKeyIdentity.avatarKey(from: publicKey)
  }

  // Detect data URI
  private func isDataURI(_ stringUrl: String) -> Bool {
    let pattern =
      "^data:[^;]+;base64,([a-zA-Z0-9+/]{4})*([a-zA-Z0-9+/]{2}==|[a-zA-Z0-9+/]{3}=)?$"
    return stringUrl.range(of: pattern, options: .regularExpression) != nil
  }

  private func isRenderableRemoteImageURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return scheme == "http" || scheme == "https" || scheme == "file"
  }

  // Decode data URI into UIImage, no View return here
  private func imageFromDataURI(_ stringUrl: String) -> UIImage? {
    guard let range = stringUrl.range(of: ",") else { return nil }
    let base64String = String(stringUrl[range.upperBound...])
    guard let data = Data(base64Encoded: base64String) else { return nil }
    return UIImage(data: data)
  }
}

/// Avatars decode at one of two pixel sizes rather than at every point size
/// they are drawn at, so the same picture shown in a feed row, a toolbar and a
/// profile header shares cache entries instead of being fetched once per size.
enum AvatarImageTier {
  case small
  case large

  init(pointSize: CGFloat) {
    self = pointSize <= 56 ? .small : .large
  }

  var pixelSize: CGFloat {
    switch self {
    case .small: 168
    case .large: 336
    }
  }

  var processor: DownsamplingImageProcessor {
    switch self {
    case .small: Self.smallProcessor
    case .large: Self.largeProcessor
    }
  }

  private static let smallProcessor = DownsamplingImageProcessor(size: CGSize(width: 168, height: 168))
  private static let largeProcessor = DownsamplingImageProcessor(size: CGSize(width: 336, height: 336))

  func memoryCachedImage(for url: URL) -> UIImage? {
    ImageCache.default.retrieveImageInMemoryCache(forKey: url.cacheKey, options: [.processor(processor)])
  }

  func smallerMemoryCachedImage(for url: URL) -> UIImage? {
    guard self == .large else { return nil }
    return AvatarImageTier.small.memoryCachedImage(for: url)
  }
}

struct AvatarView_Previews: PreviewProvider {
  static var previews: some View {
    VStack(spacing: 20) {
      // Deterministic fallback (no URL)
      AvatarView(publicKey: "npub1example...", size: 90)

      // With URL (static)
      AvatarView(publicKey: "npub1example...", url: URL(string: "https://example.com/a.png"), size: 90)

      // With URL (animated)
      AvatarView(publicKey: "npub1example...", url: URL(string: "https://example.com/a.gif"), size: 90)

      // Data URI
      AvatarView(publicKey: "npub1example...", url: URL(string: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAUA..."), size: 90)
    }
  }
}
