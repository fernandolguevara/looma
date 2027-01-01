// a

import Foundation
import Kingfisher
import SwiftUI
import WebKit

/// A lightweight YouTube card. The WKWebView is created only after the user
/// taps Play; SwiftUI has no native web view, so this bridge is intentionally
/// isolated here instead of leaking into event rendering.
struct YouTubeEventPlayer: View {
  let embed: YouTubeEmbed

  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.openURL) private var openURL
  @State private var isPlaying = false

  var body: some View {
    Color.black
      .mediaShape(embed.aspectRatio)
      .overlay {
        if isPlaying {
          YouTubeInlineWebPlayer(embed: embed)
        } else {
          Button {
            isPlaying = true
          } label: {
            poster
          }
          .buttonStyle(.plain)
          .accessibilityLabel(embed.isShort ? "YouTube Short" : "YouTube video")
          .accessibilityHint("Plays the video")
        }
      }
      .clipped()
      .frame(maxWidth: EventMediaLayout.maximumWidth(aspectRatio: embed.aspectRatio))
      .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
      .contextMenu {
        Button("Open in YouTube", systemImage: "arrow.up.right.square") {
          openURL(embed.sourceURL)
        }
        ShareLink(item: embed.sourceURL)
      }
      .accessibilityAction(named: "Open in YouTube") {
        openURL(embed.sourceURL)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var poster: some View {
    ZStack {
      // An overlay, so a thumbnail of another shape never makes the button larger
      // than the player and takes touches from the text around it.
      Color.black
        .overlay {
          if coordinator.selectedAttachmentLoadingMode == .automatically {
            KFImage(embed.thumbnailURL)
              .resizable()
              .cancelOnDisappear(true)
              .scaledToFill()
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
        .clipped()

      Image(systemName: "play.fill")
        .font(.title2.weight(.semibold))
        .foregroundStyle(.white)
        .frame(width: 64, height: 44)
        .background(Color.red, in: RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
    }
    .overlay(alignment: .bottomLeading) {
      Label("YouTube", systemImage: "play.rectangle.fill")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.black.opacity(0.55), in: Capsule())
        .padding(8)
        .accessibilityHidden(true)
    }
    .contentShape(Rectangle())
  }
}

private extension YouTubeEmbed {
  static var embedderOrigin: URL {
    URL(string: "https://\((Bundle.main.bundleIdentifier ?? "app").lowercased())")!
  }

  var iframeHTML: String {
    """
    <!doctype html>
    <html><head>
    <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1">
    <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}iframe{position:absolute;inset:0;width:100%;height:100%;border:0}</style>
    </head><body>
    <iframe src="\(playerURL.absoluteString)" title="YouTube video player"
      allow="autoplay; encrypted-media; picture-in-picture; fullscreen"
      referrerpolicy="strict-origin-when-cross-origin" allowfullscreen></iframe>
    </body></html>
    """
  }
}

#if os(iOS)
  private struct YouTubeInlineWebPlayer: UIViewRepresentable {
    let embed: YouTubeEmbed

    func makeUIView(context: Context) -> WKWebView {
      let configuration = WKWebViewConfiguration()
      configuration.allowsInlineMediaPlayback = true
      configuration.allowsPictureInPictureMediaPlayback = true
      configuration.mediaTypesRequiringUserActionForPlayback = []
      let webView = WKWebView(frame: .zero, configuration: configuration)
      webView.scrollView.isScrollEnabled = false
      webView.scrollView.bounces = false
      webView.scrollView.contentInsetAdjustmentBehavior = .never
      webView.isOpaque = false
      webView.backgroundColor = .black
      webView.allowsLinkPreview = false
      return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
      guard context.coordinator.loadedVideoID != embed.videoID else { return }
      context.coordinator.loadedVideoID = embed.videoID
      webView.loadHTMLString(embed.iframeHTML, baseURL: YouTubeEmbed.embedderOrigin)
    }

    func makeCoordinator() -> LoadCoordinator { LoadCoordinator() }
  }
#elseif os(macOS)
  private struct YouTubeInlineWebPlayer: NSViewRepresentable {
    let embed: YouTubeEmbed

    func makeNSView(context: Context) -> WKWebView {
      let configuration = WKWebViewConfiguration()
      configuration.mediaTypesRequiringUserActionForPlayback = []
      let webView = WKWebView(frame: .zero, configuration: configuration)
      return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
      guard context.coordinator.loadedVideoID != embed.videoID else { return }
      context.coordinator.loadedVideoID = embed.videoID
      webView.loadHTMLString(embed.iframeHTML, baseURL: YouTubeEmbed.embedderOrigin)
    }

    func makeCoordinator() -> LoadCoordinator { LoadCoordinator() }
  }
#endif

private final class LoadCoordinator {
  var loadedVideoID: String?
}

struct YouTubeEventPlayer_Previews: PreviewProvider {
  static var previews: some View {
    YouTubeEventPlayer(
      embed: YouTubeEmbed(
        url: URL(string: "https://youtu.be/dQw4w9WgXcQ?t=42")!
      )!
    )
    .environmentObject(Coordinator())
    .padding()
    .background(Color.black)
    .preferredColorScheme(.dark)
  }
}

// EMBEDED YOUTUBE VIDEO VIEW
#if os(iOS)
  struct EmbededVideoView: UIViewRepresentable {

    let url: URL

    func makeUIView(context: Context) -> WKWebView {
      let configuration = WKWebViewConfiguration()
      configuration.allowsInlineMediaPlayback = true
      configuration.mediaTypesRequiringUserActionForPlayback = []
      let webview = WKWebView(frame: .zero, configuration: configuration)
      return webview
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
      uiView.scrollView.isScrollEnabled = false
      let urlAutoplay = url.absoluteString + "?autoplay=1&fs=1"
      let embededLink = urlAutoplay.replacingOccurrences(of: "watch?v=", with: "embed/")
      uiView.load(URLRequest(url: URL(string: embededLink)!))
    }
  }
#elseif os(macOS)
  struct EmbededVideoView: NSViewRepresentable {

    let url: URL

    func makeNSView(context: Context) -> WKWebView {
      let view = WKWebView()
      view.autoresizingMask = [.width, .height]
      return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
      guard context.coordinator.needsToLoadURL else { return }
      nsView.load(URLRequest(url: url))
    }

    func makeCoordinator() -> VideoEmbedView.Coordinator {
      Coordinator()
    }

    class Coordinator {
      var needsToLoadURL = true
    }

  }
#endif

struct EmbededVideoView_Previews: PreviewProvider {
  static var previews: some View {
    EmbededVideoView(
      url: URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ&ab_channel=RickAstley")!
    )
    .frame(height: 200)
  }
}
