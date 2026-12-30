// a

import Kingfisher
import SwiftUI

/// The reading surface of a NIP-23 article: serif type on a quiet gray page,
/// like a printed paper. Comments are the article's own thread, pushed from
/// here, so reading and replying use the same screens as every other post.
enum ArticlePaper {
  static let background = Color(
    uiColor: UIColor { traits in
      traits.userInterfaceStyle == .dark
        ? UIColor(red: 0.105, green: 0.105, blue: 0.115, alpha: 1)
        : UIColor(red: 0.953, green: 0.953, blue: 0.953, alpha: 1)
    })

  static func font(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
    .system(style, design: .serif, weight: weight)
  }
}

struct ArticleReaderView: View {
  private enum Phase {
    case loading
    case loaded(NostrArticleDocument)
    case notFound
    case couldNotLoad
  }

  let target: ArticleReaderTarget

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var phase: Phase = .loading
  @State private var attempt = 0
  @State private var hasRevealedContentWarning = false

  var body: some View {
    ScrollView {
      switch phase {
      case .loading:
        ProgressView()
          .frame(maxWidth: .infinity, minHeight: 240)
          .accessibilityLabel("Loading article")
      case .loaded(let document):
        content(for: document)
      case .notFound:
        status("This article isn’t on your relays.", systemImage: "doc.text", retry: false)
      case .couldNotLoad:
        status("Couldn’t load the article.", systemImage: "exclamationmark.arrow.triangle.2.circlepath", retry: true)
      }
    }
    .background(ArticlePaper.background.ignoresSafeArea())
    .navigationTitle("Article")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { toolbar }
    .task(id: taskID) { await load() }
  }

  // MARK: Content

  @ViewBuilder
  private func content(for document: NostrArticleDocument) -> some View {
    let warning = document.contentWarning
    let decision = ContentSafetyPolicy.presentationDecision(
      isSensitive: warning.isSensitive, reason: warning.reason, tags: document.tags,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings && !hasRevealedContentWarning
    )
    if decision == .sensitiveUnavailable
      || contentSafety.shouldHide(eventID: document.eventID, authorPublicKey: document.publicKey)
    {
      SensitiveContentUnavailableView(
        reason: warning.reason.isEmpty ? "Sensitive content" : warning.reason,
        onViewAnyway: ContentSafetyPolicy.presentationDecision(
          isSensitive: warning.isSensitive, reason: warning.reason, tags: document.tags,
          hideGeneralWarnings: false
        ) == .display ? { hasRevealedContentWarning = true } : nil
      )
      .padding(20)
    } else {
      ArticleDocumentView(
        document: document,
        loadsImages: coordinator.selectedAttachmentLoadingMode == .automatically,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
        onOpenAuthor: { navigation.push(.profile(publicKey: document.publicKey)) },
        onOpenComments: { openComments(for: document) }
      )
    }
  }

  private func status(_ title: String, systemImage: String, retry: Bool) -> some View {
    ContentUnavailableView {
      Label(title, systemImage: systemImage)
    } actions: {
      if retry {
        Button("Try Again") { attempt += 1 }
          .buttonStyle(.bordered)
      }
    }
    .frame(maxWidth: .infinity, minHeight: 320)
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItemGroup(placement: .primaryAction) {
      if case .loaded(let document) = phase {
        Button {
          openComments(for: document)
        } label: {
          Image(systemName: "bubble.left")
        }
        .accessibilityLabel("Comments")
      }

      Menu {
        if let identifier = target.encodedIdentifier {
          Button {
            UIPasteboard.general.string = "nostr:\(identifier)"
            EfimerousManager.shared.showMessage("Copied")
          } label: {
            Label("Copy Article Link", systemImage: "link")
          }
        }
      } label: {
        Image(systemName: "ellipsis")
      }
      .accessibilityLabel("More")
    }
  }

  private func openComments(for document: NostrArticleDocument) {
    navigation.push(.thread(target: ThreadTarget(focused: document.threadReference)))
  }

  // MARK: Loading

  private var taskID: String {
    "\(target.hashValue):\(attempt):\(keyManager.requiresAuthenticationForExternalRelayReads)"
  }

  @MainActor
  private func load() async {
    // What the device already holds opens at once; a relay then supplies a
    // newer edition for an address.
    if case .loaded = phase {} else if let stored = await EmbeddedEventLookup.storedArticleEvent(for: target),
      let document = NostrArticleDocument(event: stored)
    {
      phase = .loaded(document)
    }

    let event = await EmbeddedEventLookup.articleEvent(
      for: target,
      activeRelayURLs: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
    guard !Task.isCancelled else { return }
    if let event, let document = NostrArticleDocument(event: event) {
      if case .loaded(let current) = phase, current.eventID == document.eventID { return }
      phase = .loaded(document)
    } else if case .loaded = phase {
      return
    } else {
      phase = nostrData.isNetworkEnabled ? .notFound : .couldNotLoad
    }
  }
}

// MARK: - Document

struct ArticleDocumentView: View {
  let document: NostrArticleDocument
  let loadsImages: Bool
  let allowsExternalRelayReads: Bool
  let onOpenAuthor: () -> Void
  let onOpenComments: () -> Void
  var isPreview = false
  var localCover: UIImage?

  private static let readingWidth: CGFloat = 680

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      if let localCover {
        Image(uiImage: localCover)
          .resizable()
          .scaledToFit()
          .accessibilityLabel(document.title)
      } else if let imageURL = document.imageURL {
        ArticleImageView(url: imageURL, alt: document.title, loadsImage: loadsImages)
      }

      VStack(alignment: .leading, spacing: 10) {
        Text(document.title)
          .font(ArticlePaper.font(.largeTitle, weight: .bold))
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityAddTraits(.isHeader)

        if !document.summary.isEmpty {
          Text(document.summary)
            .font(ArticlePaper.font(.title3).italic())
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if !isPreview { byline }

      Divider()

      ForEach(Array(document.blocks.enumerated()), id: \.offset) { _, block in
        ArticleBlockView(block: block, loadsImages: loadsImages)
      }

      if !isPreview {
        Divider().padding(.top, 8)
        Button(action: onOpenComments) {
          Label("Comments", systemImage: "bubble.left")
            .font(.headline)
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
      }
    }
    .frame(maxWidth: Self.readingWidth, alignment: .leading)
    .padding(.horizontal, 20)
    .padding(.vertical, 20)
    .frame(maxWidth: .infinity)
    .textSelection(.enabled)
  }

  private var byline: some View {
    HStack(spacing: 8) {
      Button(action: onOpenAuthor) {
        EmbeddedAuthorLabel(
          publicKey: document.publicKey, allowsExternalRelayReads: allowsExternalRelayReads
        )
      }
      .buttonStyle(.plain)

      Text("·")
        .foregroundStyle(.secondary)
      Text(EventDateFormatting.calendarDate(for: document.publishedAt))
        .foregroundStyle(.secondary)
      Text("· \(document.readingMinutes) min read")
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .font(.footnote)
    .lineLimit(1)
  }
}

private struct ArticleBlockView: View {
  let block: NostrArticleDocument.Block
  let loadsImages: Bool

  private static let bodyLineSpacing: CGFloat = 7

  var body: some View {
    switch block {
    case .heading(let level, let text):
      Text(ArticleInline.attributed(text))
        .font(ArticlePaper.font(Self.headingStyle(level), weight: .bold))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, level <= 2 ? 8 : 2)
        .accessibilityAddTraits(.isHeader)

    case .paragraph(let text):
      Text(ArticleInline.attributed(text))
        .font(ArticlePaper.font(.body))
        .lineSpacing(Self.bodyLineSpacing)
        .fixedSize(horizontal: false, vertical: true)

    case .quote(let text):
      HStack(alignment: .top, spacing: 12) {
        RoundedRectangle(cornerRadius: 2, style: .continuous)
          .fill(Color.secondary.opacity(0.5))
          .frame(width: 3)
        Text(ArticleInline.attributed(text))
          .font(ArticlePaper.font(.body).italic())
          .foregroundStyle(.secondary)
          .lineSpacing(Self.bodyLineSpacing)
          .fixedSize(horizontal: false, vertical: true)
      }

    case .list(let ordered, let items):
      VStack(alignment: .leading, spacing: 8) {
        ForEach(Array(items.enumerated()), id: \.offset) { index, item in
          HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(ordered ? "\(index + 1)." : "•")
              .font(ArticlePaper.font(.body))
              .foregroundStyle(.secondary)
              .frame(minWidth: 18, alignment: .trailing)
            Text(ArticleInline.attributed(item))
              .font(ArticlePaper.font(.body))
              .lineSpacing(Self.bodyLineSpacing)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }

    case .code(let text):
      ScrollView(.horizontal, showsIndicators: false) {
        Text(text)
          .font(.system(.footnote, design: .monospaced))
          .padding(12)
      }
      .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

    case .image(let url, let alt):
      if url.isFileURL, let image = UIImage(contentsOfFile: url.path) {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
          .accessibilityLabel(alt)
      } else {
        ArticleImageView(url: url, alt: alt, loadsImage: loadsImages)
      }

    case .rule:
      Divider()
    }
  }

  private static func headingStyle(_ level: Int) -> Font.TextStyle {
    switch level {
    case 1: .title
    case 2: .title2
    case 3: .title3
    default: .headline
    }
  }
}

/// Inline Markdown (emphasis, code, links) of one block.
enum ArticleInline {
  static func attributed(_ text: String) -> AttributedString {
    let options = AttributedString.MarkdownParsingOptions(
      allowsExtendedAttributes: false,
      interpretedSyntax: .inlineOnlyPreservingWhitespace,
      failurePolicy: .returnPartiallyParsedIfPossible
    )
    return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
  }
}

/// A picture of the article. It loads only when attachment loading is
/// automatic; otherwise the reader chooses to load each one.
struct ArticleImageView: View {
  let url: URL
  let alt: String
  let loadsImage: Bool

  @State private var isRevealed = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous)
    Group {
      if loadsImage || isRevealed {
        KFImage(url)
          .setProcessor(EventStillImageLoader.processor)
          .resizable()
          .cancelOnDisappear(true)
          .scaledToFit()
          .frame(maxWidth: .infinity)
      } else {
        Button {
          isRevealed = true
        } label: {
          VStack(spacing: 6) {
            Image(systemName: "photo")
              .font(.title2)
            Text("Load Image")
              .font(.footnote.weight(.semibold))
          }
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, minHeight: 140)
        }
        .buttonStyle(.plain)
      }
    }
    .background(Color.secondary.opacity(0.08), in: shape)
    .clipShape(shape)
    .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
    .accessibilityLabel(alt.isEmpty ? "Article image" : alt)
  }
}
