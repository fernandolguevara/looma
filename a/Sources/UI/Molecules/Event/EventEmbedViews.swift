// a

import Kingfisher
import SwiftData
import SwiftUI
import UIKit

// Renderers for the embeds that are not notes: an article card (NIP-23), the
// card for events the app cannot read, a poll with its results
// (NIP-88) and a voice message (NIP-A0). They render the typed values of
// `NostrArticle`, `NostrPoll` and `NostrVoiceMessage`;
// relay lookups and tag parsing live below, in `EmbeddedEventLookup` and the
// models.

// MARK: - Author

/// The avatar and name of an embed's author. Reads the stored profile and
/// asks relays for it when it is not stored yet.
struct EmbeddedAuthorLabel: View {
  static let defaultAvatarSize: CGFloat = 24
  static let avatarSpacing: CGFloat = 8

  let publicKey: String
  let avatarSize: CGFloat
  var allowsExternalRelayReads: Bool = false
  /// The header of an embed card: the name stands out and carries its badge.
  var isProminent = false

  @EnvironmentObject private var nostrData: NostrData
  @Query private var profiles: [RUserProfile]

  init(
    publicKey: String,
    avatarSize: CGFloat = EmbeddedAuthorLabel.defaultAvatarSize,
    allowsExternalRelayReads: Bool = false,
    isProminent: Bool = false
  ) {
    let key = publicKey.lowercased()
    self.isProminent = isProminent
    self.publicKey = key
    self.avatarSize = avatarSize
    self.allowsExternalRelayReads = allowsExternalRelayReads
    var descriptor = FetchDescriptor<RUserProfile>(predicate: #Predicate { $0.publicKey == key })
    descriptor.fetchLimit = 1
    _profiles = Query(descriptor)
  }

  var body: some View {
    HStack(spacing: Self.avatarSpacing) {
      AvatarView(
        publicKey: publicKey, url: profiles.first?.avatarUrl,
        size: isProminent ? EmbedCardLayout.avatarSize : avatarSize
      )
      Text(displayName)
        .font(isProminent ? .subheadline.weight(.semibold) : .footnote)
        .foregroundStyle(isProminent ? .primary : .secondary)
        .lineLimit(1)
      if isProminent, profiles.first?.verifiedNIP05 != nil {
        Image(systemName: "checkmark.seal.fill")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.tint)
          .accessibilityLabel("Verified")
      }
    }
    .task(id: "\(profiles.first?.hasFeedDisplayMetadata == true)|\(allowsExternalRelayReads)") {
      requestProfileIfNeeded()
    }
  }

  private var displayName: String {
    if let name = profiles.first?.name, name.isValidName() { return name }
    return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 6)
  }

  /// The stored profile reaches `profiles` through SwiftData once it lands.
  @MainActor
  private func requestProfileIfNeeded() {
    guard profiles.first?.hasFeedDisplayMetadata != true else { return }
    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: [publicKey],
      nostrData: nostrData,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
  }
}

// MARK: - Zap receipt

/// A zap receipt: amount, who to whom, comment, and how far it can be trusted.
/// Embedded content, so it has no action row. Tapping it opens what was zapped.
struct ZapReferenceCard: View {
  let zap: ReferencedZap

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @State private var checked: ReferencedZap?

  private var shown: ReferencedZap {
    checked.flatMap { $0.eventID == zap.eventID ? $0 : nil } ?? zap
  }

  private var allowsExternalRelayReads: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
  }

  var body: some View {
    Group {
      if shown.verification != .invalid, let contents = shown.contents {
        Button {
          if let target = contents.targetEventID {
            navigation.push(.event(reference: NostrEventReference(id: target)))
          } else {
            navigation.push(.profile(publicKey: contents.targetPublicKey))
          }
        } label: {
          receipt(contents)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      } else {
        invalidReceipt
      }
    }
    .task(id: zap.eventID) {
      guard shown.verification == .pending || shown.verification == .unverified else { return }
      checked = await nostrData.verify(shown, allowsExternalRelayReads: allowsExternalRelayReads)
    }
  }

  private func receipt(_ contents: ZapReceiptContents) -> some View {
    let isVerified = shown.verification == .verified
    let sats = contents.amountMillisatoshis / 1_000
    return VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      header("\(sats.formatted()) \(sats == 1 ? "sat" : "sats")", isVerified: isVerified)
      HStack(spacing: EmbeddedAuthorLabel.avatarSpacing) {
        if contents.isAnonymous {
          Label("Anonymous", systemImage: "person.crop.circle")
            .font(.subheadline.weight(.semibold))
        } else {
          author(contents.senderPublicKey)
        }
        Image(systemName: "arrow.right")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .accessibilityLabel("to")
        author(contents.targetPublicKey)
      }
      if !contents.comment.isEmpty {
        Text(contents.comment)
          .font(.subheadline)
          .lineLimit(6)
          .multilineTextAlignment(.leading)
      }
      EmbedCardFooter(systemImage: nil, kind: status, action: nil)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private var invalidReceipt: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.summarySpacing) {
      header("Zap receipt", isVerified: false)
      EmbedCardFooter(systemImage: nil, kind: "Invalid receipt", action: nil)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private func author(_ publicKey: String) -> some View {
    EmbeddedAuthorLabel(
      publicKey: publicKey, allowsExternalRelayReads: allowsExternalRelayReads, isProminent: true)
  }

  private func header(_ title: String, isVerified: Bool) -> some View {
    HStack(spacing: AddressableEmbedLayout.footerSpacing) {
      Image(systemName: isVerified ? "bolt.fill" : "bolt")
        .foregroundStyle(isVerified ? Color.yellow : Color.secondary)
      Text(title)
        .font(.headline)
      Spacer(minLength: AddressableEmbedLayout.footerSpacing)
      Image(systemName: statusSymbol)
        .foregroundStyle(isVerified ? Color.green : Color.secondary)
    }
    .accessibilityElement(children: .combine)
  }

  private var status: String {
    switch shown.verification {
    case .pending: "Zap receipt · Checking amount"
    case .verified: "Zap receipt · Verified"
    case .unverified: "Zap receipt · Unverified amount"
    case .invalid: "Invalid receipt"
    }
  }

  private var statusSymbol: String {
    switch shown.verification {
    case .pending: "clock"
    case .verified: "checkmark.shield"
    case .unverified: "questionmark.circle"
    case .invalid: "exclamationmark.shield"
    }
  }
}

struct ExternalRelayApprovalCard: View {
  /// What the lookup would load, named in the explanation.
  enum Subject {
    case event
    case profile
  }

  let relayURLs: [URL]
  let isAuthenticating: Bool
  var subject: Subject = .event

  private var relaySummary: String {
    let hosts = relayURLs.compactMap(\.host)
    guard !hosts.isEmpty else { return "an external relay" }
    if hosts.count == 1 { return hosts[0] }
    return "\(hosts[0]) and \(hosts.count - 1) more"
  }

  private var explanation: LocalizedStringKey {
    switch subject {
    case .event:
      "Loading this post may contact \(relaySummary) or other external relays, including public caches. They can see your IP address and what you request."
    case .profile:
      "Loading this profile's posts and details from its own relays would contact \(relaySummary). That relay can see your IP address and the profile you request."
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label("External Relay", systemImage: "hand.raised")
        .font(.headline)

      Text(explanation)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      if isAuthenticating {
        ProgressView("Authenticating")
          .controlSize(.small)
      } else {
        Label("Authenticate and Load", systemImage: "lock.shield")
          .font(.subheadline.bold())
          .foregroundStyle(.tint)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .contain)
  }
}

// MARK: - Article

/// A linked NIP-23 article. A repost preview can open the wrapper instead.
struct ArticleReferencePreview: View {
  private enum Phase: Equatable {
    case loading
    case resolved(ReferencedArticle)
    case externalRelayAuthorization([URL])
    case notFound
    case couldNotLoad
  }

  let reference: NostrAddressReference
  private let isFramed: Bool
  private let onOpenRepost: (() -> Void)?
  private let showsActions: Bool

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var phase: Phase
  @State private var externalRelayApprovalPublicKey: String?
  @State private var isAuthorizingExternalRelay = false
  @State private var attempt = 0

  init(
    reference: NostrAddressReference,
    isFramed: Bool = true,
    onOpenRepost: (() -> Void)? = nil,
    showsActions: Bool = false
  ) {
    self.reference = reference
    self.isFramed = isFramed
    self.onOpenRepost = onOpenRepost
    self.showsActions = showsActions
    _phase = State(
      initialValue: EmbeddedEventLookup.cachedArticle(for: reference).map(Phase.resolved)
        ?? .loading
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.footerSpacing) {
      if case .couldNotLoad = phase {
        UnloadableReferenceCard(title: "Couldn’t load the linked article.", isFramed: isFramed) {
          attempt += 1
        }
      } else {
        Button(action: performPrimaryAction) {
          label
        }
        .buttonStyle(.plain)
        .disabled(isResolvedArticleHidden)
        .accessibilityHint(accessibilityHint)
      }
      if showsActions, case .resolved(let found) = phase, !isResolvedArticleHidden {
        ArticleActionBar(article: found)
      }
    }
    .task(id: lookupTaskID) {
      await resolve()
    }
    .task(id: expiration) {
      guard let expiration else { return }
      do {
        try await NIP40.waitUntilExpiration(expiration)
        phase = .notFound
      } catch {}
    }
  }

  @ViewBuilder
  private var label: some View {
    switch phase {
    case .loading:
      framed(
        AddressableEmbedSkeleton(
          accessibilityLabel: "Loading article",
          showsSummary: false
        ))
    case .resolved(let found):
      if isResolvedArticleHidden {
        framed(
          EventReferenceStatus(
            title: "Shared article unavailable.", systemImage: "eye.slash", alignsWithPost: false
          ))
      } else {
        ArticleCard(article: found.article, isFramed: isFramed) {
          EmbeddedAuthorLabel(
            publicKey: found.article.publicKey,
            allowsExternalRelayReads: externalRelayReadsAreAllowed,
            isProminent: true
          )
        }
      }
    case .externalRelayAuthorization(let relayURLs):
      framed(
        ExternalRelayApprovalCard(
          relayURLs: relayURLs,
          isAuthenticating: isAuthorizingExternalRelay
        ))
    case .notFound:
      framed(ArticleUnavailableCard())
    case .couldNotLoad:
      EmptyView()
    }
  }

  @ViewBuilder
  private func framed(_ content: some View) -> some View {
    if isFramed {
      content.embedCard()
    } else {
      content
    }
  }

  private var accessibilityHint: LocalizedStringKey {
    if isResolvedArticleHidden { return "" }
    if case .externalRelayAuthorization = phase { return "Authenticates and loads the article" }
    return onOpenRepost == nil ? "Opens the article" : "Opens the repost"
  }

  private var expiration: Date? {
    guard case .resolved(let article) = phase else { return nil }
    return article.expiresAt
  }

  private var isResolvedArticleHidden: Bool {
    guard case .resolved(let found) = phase else { return false }
    return NIP40.hasExpired(found.expiresAt)
      || found.contentPresentation(hideGeneralWarnings: coordinator.hideGeneralContentWarnings) == .sensitiveUnavailable
      || contentSafety.shouldHide(eventID: found.reference.id, authorPublicKey: found.article.publicKey)
  }

  @MainActor
  private func resolve() async {
    if case .resolved = phase { return }
    let requestID = lookupTaskID
    phase = .loading
    let allowsExternalRelayReads = externalRelayReadsAreAllowed
    // The device's own copy shows at once; relays may hold a newer one.
    let stored = await EmbeddedEventLookup.storedArticle(for: reference)
    guard !Task.isCancelled, lookupTaskID == requestID else { return }
    if let stored { phase = .resolved(stored) }
    let result = await EmbeddedEventLookup.article(
      for: reference,
      activeRelayURLs: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard !Task.isCancelled, lookupTaskID == requestID else { return }
    if let article = result.value {
      phase = .resolved(article)
      return
    }
    if case .resolved = phase { return }
    if !allowsExternalRelayReads, await requireExternalRelayAuthorizationIfNeeded() { return }
    guard !Task.isCancelled, lookupTaskID == requestID else { return }
    if case .couldNotLoad = result {
      phase = .couldNotLoad
    } else {
      phase = .notFound
    }
  }

  private var lookupTaskID: String {
    "\(reference.coordinate):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthenticationForExternalRelayReads):\(attempt)"
  }

  private var externalRelayReadsAreAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || (externalRelayApprovalPublicKey != nil && externalRelayApprovalPublicKey == keyManager.selectedPublicKeyHex)
  }

  @MainActor
  private func requireExternalRelayAuthorizationIfNeeded() async -> Bool {
    let requestID = lookupTaskID
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    guard !Task.isCancelled, lookupTaskID == requestID, !plan.externalRelayURLs.isEmpty else { return false }
    phase = .externalRelayAuthorization(plan.externalRelayURLs)
    return true
  }

  private func performPrimaryAction() {
    if case .externalRelayAuthorization = phase {
      authorizeExternalRelayRead()
    } else if let onOpenRepost {
      onOpenRepost()
    } else {
      navigation.push(.article(.address(reference)))
    }
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay, let account = keyManager.selectedPublicKeyHex else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead(),
        keyManager.selectedPublicKeyHex == account
      else { return }
      externalRelayApprovalPublicKey = account
      await resolve()
    }
  }
}

/// The article of a thread screen as the card the feed uses; the reader
/// opens from it.
struct ThreadArticleCard: View {
  let address: NostrAddressReference
  let article: NostrArticle

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager

  var body: some View {
    Button {
      navigation.push(.article(.address(address)))
    } label: {
      ArticleCard(article: article) {
        EmbeddedAuthorLabel(
          publicKey: article.publicKey,
          allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
          isProminent: true
        )
      }
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the article")
  }
}

/// The action row under a reposted article's card. It acts on the original
/// article; a quoted article has none.
struct ArticleActionBar: View {
  let article: ReferencedArticle

  @Query private var profiles: [RUserProfile]

  init(article: ReferencedArticle) {
    self.article = article
    let key = article.article.publicKey.lowercased()
    var descriptor = FetchDescriptor<RUserProfile>(predicate: #Predicate { $0.publicKey == key })
    descriptor.fetchLimit = 1
    _profiles = Query(descriptor)
  }

  var body: some View {
    let publicKey = article.article.publicKey
    let name = profiles.first?.name ?? ""
    EventActionBar(
      event: EventViewModel(
        id: article.reference.id, pubkey: publicKey, createdAt: article.createdAt, content: "",
        tags: article.tags, kind: NostrAddressReference.articleKind,
        isSensitiveContent: false, sensitiveContentReason: "",
        threadTarget: article.threadTarget),
      authorDisplayName: name.isValidName()
        ? name : (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8),
      authorAvatarURL: profiles.first?.avatarUrl
    )
  }
}

struct RepostedArticlePreview: View {
  let article: RepostedArticle
  var isFramed = true
  /// The repost's own edition, when this row already holds it with its tags.
  var actionableVersion: ReferencedArticle?
  /// Set for a repost, which has no card of its own to carry the actions.
  var showsActions = false
  var onOpenRepost: (() -> Void)?

  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var navigation: AppNavigation

  var body: some View {
    switch article {
    case .address(let reference):
      ArticleReferencePreview(
        reference: reference, isFramed: isFramed, onOpenRepost: onOpenRepost,
        showsActions: showsActions
      )
    case .version(let reference, let version):
      VStack(alignment: .leading, spacing: AddressableEmbedLayout.footerSpacing) {
      Button {
        if let onOpenRepost {
          onOpenRepost()
        } else {
          navigation.push(.article(.version(reference)))
        }
      } label: {
        ArticleCard(article: version, isFramed: isFramed) {
          EmbeddedAuthorLabel(
            publicKey: version.publicKey,
            allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
            isProminent: true
          )
        }
      }
      .buttonStyle(.plain)
      .accessibilityHint(onOpenRepost == nil ? "Opens the article" : "Opens the repost")
      if showsActions, let actionableVersion {
        ArticleActionBar(article: actionableVersion)
      }
      }
    }
  }
}

/// The rounded, bordered surface every embed card shares: a quoted note, a
/// quoted poll or voice message, and an article. One style, so they read as the
/// same kind of thing in a post.
struct EmbedCardChrome: ViewModifier {
  /// Matches the inset grouped list, which shapes the card in Search.
  static let cornerRadius: CGFloat = 26
  /// Small square thumbnails: the full radius would turn them into circles.
  static let thumbnailCornerRadius: CGFloat = 16
  static let padding: CGFloat = 14
  /// Zero for a card that pads its own text under an edge-to-edge picture.
  var contentPadding = Self.padding

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    content
      .frame(maxWidth: .infinity, alignment: .leading)
      // A card has no avatar column of its own beside its content.
      .environment(\.carouselRowInset, 0)
      .padding(contentPadding)
      .background(
        Color.secondary.opacity(0.08),
        in: shape
      )
      // A carousel scrolls past its frame; inside a card it ends at the border.
      .clipShape(shape)
      .overlay {
        shape
          .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
      }
      .contentShape(shape)
  }
}

extension View {
  /// The hairline around pictures, videos, thumbnails and link previews, so a
  /// white one still has an edge on a white page. Apply after clipping.
  func mediaBorder(cornerRadius: CGFloat) -> some View {
    overlay {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
        .allowsHitTesting(false)
    }
  }

  /// Draws the shared embed card surface around this view.
  func embedCard(contentPadding: CGFloat = EmbedCardChrome.padding) -> some View {
    modifier(EmbedCardChrome(contentPadding: contentPadding))
  }
}

private enum EmbedCardLayout {
  static let avatarSize: CGFloat = 30
}

/// The top line of an embed card: who published it and when.
private struct EmbedCardHeader<Author: View>: View {
  let date: Date
  @ViewBuilder let author: Author

  var body: some View {
    HStack(spacing: 8) {
      author
      Spacer(minLength: 8)
      Text(EventDateFormatting.calendarDate(for: date))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }
}

/// Copies the identifier of an event the app cannot open itself.
@MainActor
enum EventIDClipboard {
  static func copy(_ identifier: String) {
    UIPasteboard.general.string = identifier
    EfimerousManager.shared.showMessage("Copied")
  }
}

/// The bottom line of an embed card: what it is, and what tapping it does.
private struct EmbedCardFooter: View {
  /// Nil when the card already leads with its symbol.
  let systemImage: String?
  let kind: String
  /// Nil when tapping the card does nothing.
  let action: LocalizedStringKey?

  var body: some View {
    HStack(spacing: AddressableEmbedLayout.footerSpacing) {
      HStack(spacing: 6) {
        if let systemImage {
          Image(systemName: systemImage)
            .accessibilityHidden(true)
        }
        Text(kind)
      }
      .font(.footnote)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      Spacer(minLength: 8)
      if let action {
        Text(action)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.tint)
          .lineLimit(1)
      }
    }
    .padding(.top, AddressableEmbedLayout.footerTopPadding)
  }
}

private enum AddressableEmbedLayout {
  static let spacing: CGFloat = 10
  static let summarySpacing: CGFloat = 4
  static let footerSpacing: CGFloat = 8
  static let footerTopPadding: CGFloat = 4
}

private struct AddressableEmbedSkeleton: View {
  let accessibilityLabel: String
  var showsSummary = true

  @ScaledMetric(relativeTo: .footnote) private var metadataHeight: CGFloat = 16
  @ScaledMetric(relativeTo: .headline) private var titleHeight: CGFloat = 21
  @ScaledMetric(relativeTo: .subheadline) private var summaryHeight: CGFloat = 18

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      HStack(spacing: EmbeddedAuthorLabel.avatarSpacing) {
        Circle()
          .fill(SkeletonTone.strong)
          .frame(width: EmbedCardLayout.avatarSize, height: EmbedCardLayout.avatarSize)
        Capsule().fill(SkeletonTone.medium).frame(width: 88, height: 10)
        Spacer()
        Capsule().fill(SkeletonTone.soft).frame(width: 44, height: 10)
      }

      VStack(alignment: .leading, spacing: AddressableEmbedLayout.summarySpacing) {
        Capsule()
          .fill(SkeletonTone.strong)
          .frame(maxWidth: 192)
          .frame(height: 13)
          .frame(height: titleHeight)
        if showsSummary {
          Capsule()
            .fill(SkeletonTone.medium)
            .frame(maxWidth: 230)
            .frame(height: 10)
            .frame(height: summaryHeight)
        }
      }

      HStack {
        Capsule().fill(SkeletonTone.medium).frame(width: 120, height: 10)
        Spacer()
        Capsule().fill(SkeletonTone.soft).frame(width: 72, height: 10)
      }
      .frame(height: metadataHeight)
      .padding(.top, AddressableEmbedLayout.footerTopPadding)
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }
}

struct ArticleCard<Author: View>: View {
  let article: NostrArticle
  /// False where the row around it already is the card.
  var isFramed = true
  @ViewBuilder let author: Author

  @EnvironmentObject private var coordinator: Coordinator

  /// The banner waits for the reader when attachments load only on request.
  private var bannerURL: URL? {
    coordinator.selectedAttachmentLoadingMode == .automatically ? article.imageURL : nil
  }

  var body: some View {
    if isFramed {
      VStack(alignment: .leading, spacing: 0) {
        EmbedCardHeader(date: article.publishedAt) { author }
          .padding(.horizontal, EmbedCardChrome.padding)
          .padding(.top, EmbedCardChrome.padding)
          .padding(
            .bottom,
            bannerURL == nil ? AddressableEmbedLayout.spacing : EmbedCardChrome.padding
          )

        if let bannerURL {
          ArticleCardBanner(url: bannerURL)
        }

        VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
          summaryAndFooter
        }
        .padding(.horizontal, EmbedCardChrome.padding)
        .padding(.top, bannerURL == nil ? 0 : EmbedCardChrome.padding)
        .padding(.bottom, EmbedCardChrome.padding)
      }
      .embedCard(contentPadding: 0)
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isLink)
    } else {
      VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
        EmbedCardHeader(date: article.publishedAt) { author }

        if let bannerURL {
          let shape = RoundedRectangle(
            cornerRadius: EmbedCardChrome.thumbnailCornerRadius,
            style: .continuous
          )
          ArticleCardBanner(url: bannerURL)
            .clipShape(shape)
            .mediaBorder(cornerRadius: EmbedCardChrome.thumbnailCornerRadius)
        }

        summaryAndFooter
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isLink)
    }
  }

  @ViewBuilder
  private var summaryAndFooter: some View {
    // The reader's serif, so the card reads as the same page.
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.summarySpacing) {
      Text(article.title)
        .font(ArticlePaper.font(.headline, weight: .bold))
        .foregroundStyle(.primary)
        .lineLimit(3)
        .fixedSize(horizontal: false, vertical: true)

      if !article.excerpt.isEmpty {
        Text(article.excerpt)
          .font(ArticlePaper.font(.subheadline))
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .multilineTextAlignment(.leading)
    .frame(maxWidth: .infinity, alignment: .leading)

    EmbedCardFooter(
      systemImage: "doc.text",
      kind: "Article · \(article.readingMinutes) min read",
      action: "Read Article"
    )
  }
}

/// An article's picture across the top of its card. Its shape is fixed by the
/// address alone, so loading or failing never moves the text under it.
private struct ArticleCardBanner: View {
  let url: URL

  var body: some View {
    Color.secondary.opacity(0.08)
      .mediaShape(EventMediaLayout.bannerAspectRatio)
      .overlay {
        KFImage(url)
          .setProcessor(EventStillImageLoader.processor)
          .placeholder {
            Image(systemName: "photo")
              .font(.title2)
              .foregroundStyle(.tertiary)
          }
          .resizable()
          .cancelOnDisappear(true)
          .scaledToFill()
      }
      .clipped()
      .accessibilityHidden(true)
  }
}

struct ArticleUnavailableCard: View {
  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      Text("Article details aren't on your relays.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      EmbedCardFooter(systemImage: "doc.text", kind: "Article", action: "Read Article")
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isLink)
  }
}

/// A linked event no asked relay finished answering for: it may exist.
private struct UnloadableReferenceCard: View {
  let title: String
  let isFramed: Bool
  let onRetry: () -> Void

  var body: some View {
    let status = EventReferenceStatus(
      title: title,
      systemImage: "exclamationmark.arrow.triangle.2.circlepath",
      alignsWithPost: false,
      onRetry: onRetry
    )
    if isFramed {
      status.embedCard()
    } else {
      status
    }
  }
}

// MARK: - Addressable event

/// A linked or reposted addressable event other than an article. A video plays
/// from its newest edition. For any other kind, the kind is all the card needs,
/// so nothing is fetched.
struct AddressableReferencePreview: View {
  private let address: RepostedAddress
  private let isFramed: Bool
  private let onOpenRepost: (() -> Void)?

  init(
    reference: NostrAddressReference,
    isFramed: Bool = true,
    onOpenRepost: (() -> Void)? = nil
  ) {
    self.init(address: .address(reference), isFramed: isFramed, onOpenRepost: onOpenRepost)
  }

  init(address: RepostedAddress, isFramed: Bool = true, onOpenRepost: (() -> Void)? = nil) {
    self.address = address
    self.isFramed = isFramed
    self.onOpenRepost = onOpenRepost
  }

  var body: some View {
    if case .address(let reference) = address, reference.isVideo {
      AddressableVideoPreview(
        address: reference, role: isFramed ? .quote : .messageRepostOriginal, onOpenRepost: onOpenRepost)
    } else {
      unsupportedCard
    }
  }

  private var unsupportedCard: some View {
    Button {
      if let onOpenRepost {
        onOpenRepost()
      } else if let identifier = address.encodedIdentifier {
        EventIDClipboard.copy(identifier)
      }
    } label: {
      let card = UnsupportedEventCard(
        kind: address.kind, action: onOpenRepost == nil ? "Copy ID" : "Open Repost"
      )
      if isFramed {
        card.embedCard()
      } else {
        card
      }
    }
    .buttonStyle(.plain)
    .accessibilityHint(onOpenRepost == nil ? "Copies the event ID" : "Opens the repost")
  }
}

// MARK: - Addressable video

/// A NIP-71 video named by its address. Finds the newest edition, then hands
/// it to the card or post an exact link to that event uses.
struct AddressableVideoPreview: View {
  let address: NostrAddressReference
  var role: EventReferencePreview.Role = .quote
  /// The repost this is the content of, for `.repostOriginal`.
  var repostEventID = ""
  var onOpenRepost: (() -> Void)?

  @EnvironmentObject private var keyManager: KeyManager

  private struct Identity: Hashable {
    let address: NostrAddressReference
    let account: String?
    let protectsExternalReads: Bool
  }

  var body: some View {
    // An approval to read other relays belongs to one address and account.
    AddressableVideoCard(configuration: self)
      .id(Identity(
        address: address, account: keyManager.selectedPublicKeyHex,
        protectsExternalReads: keyManager.requiresAuthenticationForExternalRelayReads))
  }
}

private struct AddressableVideoCard: View {
  private enum Phase: Equatable {
    case loading
    case resolved(NostrEventReference)
    case externalRelayAuthorization([URL])
    case notFound
    case couldNotLoad
  }

  private struct LookupRequest: Equatable {
    let allowsExternalRelayReads: Bool
    let attempt: Int
  }

  let configuration: AddressableVideoPreview

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var phase: Phase
  @State private var isExternalRelayApproved = false
  @State private var isAuthorizingExternalRelay = false
  /// Bumped by Try Again, which restarts the lookup.
  @State private var attempt = 0

  private var address: NostrAddressReference { configuration.address }
  private var role: EventReferencePreview.Role { configuration.role }

  init(configuration: AddressableVideoPreview) {
    self.configuration = configuration
    _phase = State(
      initialValue: EmbeddedEventLookup.cachedVideo(for: configuration.address).map(Phase.resolved) ?? .loading)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.footerSpacing) {
      content
      if let onOpenRepost = configuration.onOpenRepost {
        Button("Open Repost", action: onOpenRepost)
          .buttonStyle(.inlineAction)
      }
    }
    .task(id: lookupRequest) { await resolve(lookupRequest) }
  }

  @ViewBuilder
  private var content: some View {
    if contentSafety.isBlocked(address.publicKey) {
      status("Video unavailable.", systemImage: "eye.slash")
    } else {
      switch phase {
      case .loading where role.usesPostLayout:
        EventCardSkeleton(
          showsActions: true, accessibilityLabel: "Loading video", appliesVerticalPadding: false)
      case .loading:
        surface(AddressableEmbedSkeleton(accessibilityLabel: "Loading video", showsSummary: false))
      case .resolved(let edition):
        EventReferencePreview(
          reference: edition, sourceEventID: configuration.repostEventID,
          missingTitle: "Video not found.", unloadableTitle: "Couldn’t load the video.",
          unavailableTitle: "Video unavailable.", loadingTitle: "Loading video",
          accessibilityNoun: "video", role: role)
      case .externalRelayAuthorization(let relayURLs):
        Button(action: authorizeExternalRelayRead) {
          surface(ExternalRelayApprovalCard(
            relayURLs: relayURLs, isAuthenticating: isAuthorizingExternalRelay))
        }
        .buttonStyle(.plain)
        .disabled(isAuthorizingExternalRelay)
      case .notFound:
        status("Video not found.", systemImage: "play.rectangle", actionTitle: "Copy ID") {
          EventIDClipboard.copy(address.encoded)
        }
      case .couldNotLoad:
        status(
          "Couldn’t load the video.", systemImage: "exclamationmark.arrow.triangle.2.circlepath"
        ) {
          attempt += 1
        }
      }
    }
  }

  private func status(
    _ title: String, systemImage: String, actionTitle: String = "Try Again",
    onAction: (() -> Void)? = nil
  ) -> some View {
    surface(EventReferenceStatus(
      title: title, systemImage: systemImage, alignsWithPost: false, actionTitle: actionTitle,
      onRetry: onAction))
  }

  /// The card surface of a quote, or the post's own column in a repost.
  @ViewBuilder
  private func surface(_ content: some View) -> some View {
    if role.framesPreview {
      content.embedCard()
    } else {
      content.padding(.leading, role.usesPostLayout ? EventCardLayoutMetrics.contentLeadingInset : 0)
    }
  }

  private var lookupRequest: LookupRequest {
    LookupRequest(
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
        || isExternalRelayApproved,
      attempt: attempt)
  }

  private func resolve(_ request: LookupRequest) async {
    if EmbeddedEventLookup.cachedVideo(for: address) == nil {
      // The device's own copy shows at once; relays may hold a newer one.
      let stored = await EmbeddedEventLookup.storedVideo(for: address)
      guard !Task.isCancelled else { return }
      if let stored {
        phase = .resolved(stored)
      } else if case .resolved = phase {
        // Keep the post on screen while it is asked for again.
      } else {
        phase = .loading
      }
    }
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let result = await EmbeddedEventLookup.video(
      for: address, activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: request.allowsExternalRelayReads)
    guard !Task.isCancelled else { return }
    if let edition = result.value {
      phase = .resolved(edition)
      return
    }
    if !request.allowsExternalRelayReads {
      let plan = await EmbeddedEventLookup.relayReadPlan(
        hints: address.relayHints, authorPublicKey: address.publicKey,
        activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer)
      guard !Task.isCancelled else { return }
      if !plan.externalRelayURLs.isEmpty {
        phase = .externalRelayAuthorization(plan.externalRelayURLs)
        return
      }
    }
    if case .couldNotLoad = result {
      phase = .couldNotLoad
    } else {
      phase = .notFound
    }
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay, let account = keyManager.selectedPublicKeyHex else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead(), keyManager.selectedPublicKeyHex == account
      else { return }
      isExternalRelayApproved = true
    }
  }
}

// MARK: - Unsupported event

/// An event of a kind the app cannot read. `action` names what a tap does; nil
/// when there is nothing to tap for.
struct UnsupportedEventCard: View {
  let kind: Int
  let action: LocalizedStringKey?

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      Text("This event isn't supported yet.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      EmbedCardFooter(
        systemImage: "questionmark.square.dashed",
        kind: "Event kind \(kind)",
        action: action
      )
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}

/// The body of a quoted or searched note that has no text; tapping its card
/// copies the event ID.
struct BlankNoteNotice: View {
  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      Text("This note has no text.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      EmbedCardFooter(systemImage: "text.bubble", kind: "Note", action: "Copy ID")
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

// MARK: - Poll

/// A NIP-88 poll's choices with live results. The question is shown above by
/// the caller. Tapping a choice votes (single choice); multiple-choice polls
/// collect choices and send them with Vote.
struct NostrPollView: View {
  let poll: NostrPoll

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var loadedTally: NostrPollTally?
  @State private var pendingChoices = Set<String>()
  @State private var isPublishing = false

  /// Results live in a session cache as well as in state: feed rows are torn
  /// down when scrolled away, and a re-created row should show the results it
  /// already had instead of empty bars and another round of requests.
  private var tally: NostrPollTally? {
    loadedTally ?? NostrPollTallyCache.tally(forKey: tallyCacheKey)
  }

  private func store(_ tally: NostrPollTally) {
    loadedTally = tally
    NostrPollTallyCache.store(tally, forKey: tallyCacheKey)
  }

  /// Per viewer, since the tally records which choices are theirs.
  private var tallyCacheKey: String {
    "\(poll.id)|\(keyManager.selectedPublicKeyHex ?? "")"
  }

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }

  /// Open, not yet answered by the active key, and the key can sign.
  private var canVote: Bool {
    !poll.isEnded()
      && keyManager.selectedPrivateKeyHex != nil
      && (tally?.viewerChoices.isEmpty ?? true)
  }

  var body: some View {
    NostrPollResultsView(
      poll: poll,
      tally: tally,
      pendingChoices: pendingChoices,
      canVote: canVote,
      isPublishing: isPublishing,
      onSelect: select,
      onVote: { vote(for: Array(pendingChoices)) }
    )
    .task(id: poll.id) {
      await loadResponses()
    }
  }

  private func select(_ option: NostrPoll.Option) {
    guard canVote else { return }
    if poll.isMultipleChoice {
      if pendingChoices.contains(option.id) {
        pendingChoices.remove(option.id)
      } else {
        pendingChoices.insert(option.id)
      }
    } else {
      vote(for: [option.id])
    }
  }

  @MainActor
  private func loadResponses() async {
    let cached = tally
    // A closed poll cannot change; an open one refreshes behind its cached results.
    if cached != nil, poll.isEnded() { return }

    // The stored votes show at once. They stay out of the session cache, so a
    // closed poll still asks relays.
    if cached == nil {
      let stored = await EmbeddedEventLookup.storedPollResponses(to: poll)
      if !stored.isEmpty {
        loadedTally = NostrPollTally(
          poll: poll, events: stored, viewerPublicKey: keyManager.selectedPublicKeyHex
        )
      }
    }

    let events = await EmbeddedEventLookup.pollResponses(
      to: poll,
      activeRelayURLs: activeRelayURLs,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
    guard !Task.isCancelled else { return }

    let viewerPublicKey = keyManager.selectedPublicKeyHex
    let fetched = NostrPollTally(poll: poll, events: events, viewerPublicKey: viewerPublicKey)
    // Keep a vote just cast here until relays return it.
    if let cached, !cached.viewerChoices.isEmpty, fetched.viewerChoices.isEmpty { return }
    // A failed refresh (no events at all) must not wipe known results.
    if let cached, cached.voterCount > 0, fetched.voterCount == 0 { return }
    store(fetched)
  }

  private func vote(for optionIDs: [String]) {
    guard keyManager.selectedPrivateKeyHex != nil, !optionIDs.isEmpty else {
      EfimerousManager.shared.showMessage("Add a private key to vote")
      return
    }
    guard !isPublishing else { return }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .pollVote) else {
        return
      }
      publishVote(optionIDs: optionIDs, privateKeyHex: privateKeyHex)
    }
  }

  private func publishVote(optionIDs: [String], privateKeyHex: String) {
    // NIP-88: responses go to the poll's relays as well as the voter's.
    let relayURLs = PublishedRelayListPolicy.uniqueURLs(
      poll.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL) + activeRelayURLs
    )
    guard !relayURLs.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let draft = NIP88.response(to: poll, optionIDs: optionIDs, relayHint: poll.relayHints.first)
      let response = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
      isPublishing = true
      UIImpactFeedbackGenerator(style: .light).impactOccurred()

      var completed = 0
      var failed = 0
      for relayURL in relayURLs {
        response.sendToNostr(relayUrl: relayURL, contentSafety: contentSafety) { result in
          DispatchQueue.main.async {
            completed += 1
            if case .failure = result { failed += 1 }
            guard completed == relayURLs.count else { return }

            isPublishing = false
            pendingChoices = []
            guard failed < relayURLs.count else {
              EfimerousManager.shared.showMessage("Could not send your vote")
              return
            }
            // Count the vote now instead of waiting for relays to echo it.
            store(
              NostrPollTally(
                merging: tally,
                viewerResponse: NostrPollTally.Response(
                  publicKey: response.event.publicKey,
                  createdAt: Date(),
                  optionIDs: optionIDs
                ),
                poll: poll
              )
            )
          }
        }
      }
    } catch {
      EfimerousManager.shared.showMessage("Could not create your vote")
    }
  }
}

struct PollOptionRowStyle: ViewModifier {
  var share: Double = 0
  var isChosen = false

  func body(content: Content) -> some View {
    content
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(alignment: .leading) {
        GeometryReader { proxy in
          Rectangle()
            .fill(.tint)
            .opacity(isChosen ? 0.45 : 0.3)
            .frame(width: proxy.size.width * share)
        }
        .accessibilityHidden(true)
      }
      .background(Color(uiColor: .tertiarySystemFill))
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .animation(.easeOut(duration: 0.25), value: share)
  }
}

/// A poll's choices, results and footer, from plain values.
struct NostrPollResultsView: View {
  let poll: NostrPoll
  /// `nil` while the votes are still loading.
  let tally: NostrPollTally?
  let pendingChoices: Set<String>
  let canVote: Bool
  let isPublishing: Bool
  let onSelect: (NostrPoll.Option) -> Void
  let onVote: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(poll.options) { option in
        // Closed or already answered: plain rows, so results keep full
        // contrast instead of the dimmed look of disabled buttons.
        if canVote {
          Button {
            onSelect(option)
          } label: {
            optionRow(option)
          }
          .buttonStyle(.plain)
          .disabled(isPublishing)
          .accessibilityLabel(option.label)
          .accessibilityValue(accessibilityValue(for: option))
          .accessibilityAddTraits(isChosen(option) ? .isSelected : [])
          .accessibilityHint(poll.isMultipleChoice ? "Selects this choice" : "Votes for this choice")
        } else {
          optionRow(option)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(option.label)
            .accessibilityValue(accessibilityValue(for: option))
            .accessibilityAddTraits(isChosen(option) ? .isSelected : [])
        }
      }

      HStack(spacing: 8) {
        Text(footerText)
          .font(.footnote)
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        if poll.isMultipleChoice, canVote {
          Button("Vote", action: onVote)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(pendingChoices.isEmpty || isPublishing)
        }
      }
    }
  }

  private func optionRow(_ option: NostrPoll.Option) -> some View {
    let share = tally?.share(of: option.id) ?? 0
    let showsResults = tally.map { $0.voterCount > 0 } ?? false
    return HStack(spacing: 8) {
      if isChosen(option) {
        Image(systemName: poll.isMultipleChoice ? "checkmark.square.fill" : "checkmark.circle.fill")
          .foregroundStyle(.tint)
      } else if canVote {
        Image(systemName: poll.isMultipleChoice ? "square" : "circle")
          .foregroundStyle(.secondary)
      }
      Text(option.label)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .multilineTextAlignment(.leading)
      Spacer(minLength: 8)
      if showsResults {
        Text(share, format: .percent.precision(.fractionLength(0)))
          .font(.subheadline.monospacedDigit())
          .foregroundStyle(.secondary)
      }
    }
    .modifier(PollOptionRowStyle(share: share, isChosen: isChosen(option)))
  }

  private func isChosen(_ option: NostrPoll.Option) -> Bool {
    pendingChoices.contains(option.id) || tally?.viewerChoices.contains(option.id) == true
  }

  private var footerText: String {
    var parts: [String] = []
    if let tally {
      parts.append(tally.voterCount == 1 ? "1 vote" : "\(tally.voterCount) votes")
    } else {
      parts.append("Loading votes")
    }
    if let endsAt = poll.endsAt {
      parts.append(
        poll.isEnded()
          ? "Final results"
          : "Ends \(endsAt.formatted(.relative(presentation: .named)))"
      )
    }
    return parts.joined(separator: " · ")
  }

  private func accessibilityValue(for option: NostrPoll.Option) -> String {
    let votes = tally?.votesByOption[option.id] ?? 0
    let share = (tally?.share(of: option.id) ?? 0).formatted(.percent.precision(.fractionLength(0)))
    return "\(votes) \(votes == 1 ? "vote" : "votes"), \(share)"
  }
}

/// Poll results already loaded this session, keyed by poll and viewer.
@MainActor
enum NostrPollTallyCache {
  private final class Box {
    let tally: NostrPollTally
    init(_ tally: NostrPollTally) { self.tally = tally }
  }

  private static let cache: NSCache<NSString, Box> = {
    let cache = NSCache<NSString, Box>()
    cache.countLimit = 200
    return cache
  }()

  static func tally(forKey key: String) -> NostrPollTally? {
    cache.object(forKey: key as NSString)?.tally
  }

  static func store(_ tally: NostrPollTally, forKey key: String) {
    cache.setObject(Box(tally), forKey: key as NSString)
  }
}

// MARK: - Typed post bodies & interactions

struct TypedPostBody: View {
  let content: LookupOnlyEvent.Content?
  let sourceEventID: String
  var descriptionLineLimit: Int? = nil
  var showsSourceCard = true
  var showsSourceEventActions = true

  var body: some View {
    switch content {
    case .picture(let post):
      PicturePostCaption(
        post: post,
        sourceEventID: sourceEventID,
        descriptionLineLimit: descriptionLineLimit
      )
    case .video(let post):
      MediaPostCaption(
        title: post.title,
        description: post.description,
        sourceEventID: sourceEventID,
        descriptionLineLimit: descriptionLineLimit
      )
    case .fileMetadata(let file):
      if !file.description.isEmpty {
        TypedPostText(
          content: file.description,
          sourceEventID: sourceEventID,
          lineLimit: descriptionLineLimit
        )
      }
    case .highlight(let highlight):
      NostrHighlightView(
        highlight: highlight,
        sourceEventID: sourceEventID,
        lineLimit: descriptionLineLimit,
        showsSourceCard: showsSourceCard,
        showsSourceEventActions: showsSourceEventActions
      )
    case .poll, .voiceMessage, nil:
      EmptyView()
    }
  }
}

/// Interactive controls for typed post kinds: polls, voice/audio playback and non-media files.
struct TypedPostInteraction: View {
  let content: LookupOnlyEvent.Content?
  var isAudioFramed = true

  var body: some View {
    switch content {
    case .poll(let poll):
      NostrPollView(poll: poll)
    case .voiceMessage(let message):
      VoiceMessageEmbed(message: message, isFramed: isAudioFramed)
    case .fileMetadata(let file):
      switch file.mediaKind {
      case .audio:
        VoiceMessageEmbed(message: NostrVoiceMessage(url: file.url), isFramed: isAudioFramed)
      case .file:
        FileMetadataCard(file: file)
      case .image, .video:
        EmptyView()
      }
    case .picture, .video, .highlight, nil:
      EmptyView()
    }
  }
}

struct MediaPostCaption: View {
  let title: String
  let description: String
  let sourceEventID: String
  var descriptionLineLimit: Int? = nil

  var body: some View {
    if !title.isEmpty {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    if !description.isEmpty {
      TypedPostText(
        content: description,
        sourceEventID: sourceEventID,
        lineLimit: descriptionLineLimit
      )
    }
  }
}

struct PicturePostCaption: View {
  let post: NostrPicturePost
  let sourceEventID: String
  var descriptionLineLimit: Int? = nil

  var body: some View {
    MediaPostCaption(
      title: post.title,
      description: post.description,
      sourceEventID: sourceEventID,
      descriptionLineLimit: descriptionLineLimit
    )
  }
}

/// The highlighted fragment in bold inside its context. Collapsed, it keeps the
/// fragment in view: context that would push it past the limit is left out.
private struct HighlightPassageText: View {
  private static let collapsedLineLimit = 6

  let passage: HighlightPassage
  let sourceEventID: String
  /// Set by compact previews, which truncate and offer no expansion.
  let lineLimit: Int?

  /// Keyed by event, so a reused row does not inherit another one's expansion.
  @State private var expandedEventID: String?
  @State private var fullHeight: CGFloat = 0
  @State private var limitHeight: CGFloat = 0
  @State private var leadHeight: CGFloat = 0

  private var isExpanded: Bool { expandedEventID == sourceEventID }
  private var visibleLineLimit: Int { lineLimit ?? Self.collapsedLineLimit }

  private var hidesLeadingContext: Bool {
    !passage.before.isEmpty && limitHeight > 0
      && EventTextExpansionPolicy.isTruncated(fullHeight: leadHeight, collapsedHeight: limitHeight)
  }

  private var canToggleExpansion: Bool {
    lineLimit == nil && limitHeight > 0
      && EventTextExpansionPolicy.isTruncated(fullHeight: fullHeight, collapsedHeight: limitHeight)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      styledText(
        text(
          before: !isExpanded && hidesLeadingContext ? "… " : passage.before,
          after: passage.after
        )
      )
      .lineLimit(isExpanded ? nil : visibleLineLimit)
      .fixedSize(horizontal: false, vertical: true)
      .background(alignment: .topLeading) { measurements }

      if canToggleExpansion {
        Button {
          withAnimation(.easeOut(duration: 0.16)) {
            expandedEventID = isExpanded ? nil : sourceEventID
          }
        } label: {
          Text(isExpanded ? "Show Less" : "Read More")
        }
        .buttonStyle(.expandText)
        .accessibilityLabel(isExpanded ? "Collapse highlight" : "Read full highlight")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func text(before: String, after: String) -> AttributedString {
    var leading = AttributedString(before)
    leading.font = .subheadline
    leading.foregroundColor = .secondary
    var fragment = AttributedString(passage.fragment)
    fragment.font = .subheadline.weight(.semibold)
    fragment.foregroundColor = .primary
    var trailing = AttributedString(after)
    trailing.font = .subheadline
    trailing.foregroundColor = .secondary
    return leading + fragment + trailing
  }

  private func styledText(_ content: AttributedString) -> some View {
    Text(content)
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  /// Hidden copies laid out at the visible width: the whole passage, the passage
  /// at the line limit, and everything up to the end of the fragment.
  private var measurements: some View {
    ZStack(alignment: .topLeading) {
      measured(text(before: passage.before, after: passage.after), lineLimit: nil) {
        fullHeight = $0
      }
      measured(text(before: passage.before, after: passage.after), lineLimit: visibleLineLimit) {
        limitHeight = $0
      }
      measured(text(before: passage.before, after: ""), lineLimit: nil) {
        leadHeight = $0
      }
    }
    .hidden()
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  private func measured(
    _ content: AttributedString,
    lineLimit: Int?,
    onHeight: @escaping (CGFloat) -> Void
  ) -> some View {
    styledText(content)
      .lineLimit(lineLimit)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self) { proxy in
        proxy.size.height
      } action: { height in
        onHeight(height)
      }
  }
}

/// What the person wrote in a typed post: a video, picture or file caption, or
/// the comment on a highlight. Names, hashtags and addresses open as they do in
/// a post's own text.
private struct TypedPostText: View {
  private let text: AttributedString
  private let mentionedPublicKeys: [String]
  private let lineLimit: Int?

  init(content: String, sourceEventID: String, lineLimit: Int?) {
    text = EventRenderCache.shared.inlineText(id: sourceEventID, content: content)
    mentionedPublicKeys = Array(NostrInlineText.profileMentionPublicKeys(in: content).prefix(8))
    self.lineLimit = lineLimit
  }

  var body: some View {
    // Most captions name nobody and need no profile query of their own.
    if mentionedPublicKeys.isEmpty {
      TypedPostLinkedText(text: text, lineLimit: lineLimit)
    } else {
      TypedPostMentionText(text: text, publicKeys: mentionedPublicKeys, lineLimit: lineLimit)
    }
  }
}

private struct TypedPostMentionText: View {
  let text: AttributedString
  let mentionedPublicKeys: [String]
  let lineLimit: Int?

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @Query private var profiles: [RUserProfile]

  init(text: AttributedString, publicKeys: [String], lineLimit: Int?) {
    self.text = text
    mentionedPublicKeys = publicKeys
    self.lineLimit = lineLimit
    _profiles = Query(
      FetchDescriptor<RUserProfile>(predicate: #Predicate { publicKeys.contains($0.publicKey) })
    )
  }

  private var names: [String: String] {
    Dictionary(profiles.map { ($0.publicKey, $0.name) }, uniquingKeysWith: { first, _ in first })
  }

  private var missingPublicKeys: [String] {
    let names = names
    return mentionedPublicKeys.filter {
      (names[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
  }

  var body: some View {
    TypedPostLinkedText(
      text: NostrInlineText.resolvingProfileMentions(in: text, displayNamesByPublicKey: names),
      lineLimit: lineLimit
    )
    .task(id: missingPublicKeys) { requestMissingProfiles() }
  }

  /// A stored profile reaches `profiles` through SwiftData once it lands.
  @MainActor
  private func requestMissingProfiles() {
    guard !missingPublicKeys.isEmpty else { return }
    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: missingPublicKeys,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }
}

private struct TypedPostLinkedText: View {
  let text: AttributedString
  let lineLimit: Int?

  @EnvironmentObject private var navigation: AppNavigation

  var body: some View {
    Text(text)
      .font(.subheadline)
      .foregroundStyle(.primary)
      .lineLimit(lineLimit)
      .multilineTextAlignment(.leading)
      .frame(maxWidth: .infinity, alignment: .leading)
      .environment(\.openURL, OpenURLAction { open($0) })
  }

  private func open(_ url: URL) -> OpenURLAction.Result {
    if let publicKey = NostrInlineText.profilePublicKey(from: url) {
      navigation.push(.profile(publicKey: publicKey))
    } else if let reference = NostrEventReference(url: url) {
      navigation.push(.event(reference: reference))
    } else if let hashtag = NostrInlineText.hashtag(from: url) {
      navigation.push(.hashtag(hashtag: hashtag))
    } else {
      return .systemAction
    }
    return .handled
  }
}

struct NostrHighlightView: View {
  let highlight: NostrHighlight
  let sourceEventID: String
  var lineLimit: Int? = nil
  var showsSourceCard = true
  var showsSourceEventActions = true

  @EnvironmentObject private var navigation: AppNavigation
  @Environment(\.openURL) private var openURL

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !highlight.comment.isEmpty {
        TypedPostText(
          content: highlight.comment,
          sourceEventID: sourceEventID,
          lineLimit: lineLimit
        )
      }

      if !highlight.quote.isEmpty {
        // The bar is drawn over the text's own height. As a sibling it would
        // take any spare height and stretch the card below the passage.
        HighlightPassageText(
          passage: HighlightPassage(quote: highlight.quote, context: highlight.context),
          sourceEventID: sourceEventID,
          lineLimit: lineLimit
        )
        .padding(.leading, 13)
        .overlay(alignment: .leading) {
          RoundedRectangle(cornerRadius: 2, style: .continuous)
            .fill(.tint)
            .frame(width: 3)
        }
        .embedCard()
      }

      if let source = highlight.source {
        sourceView(for: source)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func sourceView(for source: NostrHighlight.Source) -> some View {
    if showsSourceCard {
      switch source {
      case .address(let address):
        if address.isArticle {
          ArticleReferencePreview(reference: address)
        } else {
          AddressableReferencePreview(reference: address)
        }
      case .event(let reference):
        EventReferencePreview(
          reference: reference,
          sourceEventID: sourceEventID,
          showsEventActions: showsSourceEventActions
        )
      case .web(let url):
        webSourceButton(url: url)
          .embedCard()
      }
    } else {
      compactSourceLabel(for: source)
    }
  }

  @ViewBuilder
  private func compactSourceLabel(for source: NostrHighlight.Source) -> some View {
    switch source {
    case .address(let address):
      let label = address.isArticle ? "Highlighted from article" : "Highlighted from \(NostrKindName.label(kind: address.kind).title.lowercased())"
      Label(label, systemImage: address.isArticle ? "doc.text" : NostrKindName.label(kind: address.kind).systemImage)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    case .event:
      Label("Highlighted from post", systemImage: "quote.opening")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    case .web(let url):
      Label(url.host ?? url.absoluteString, systemImage: "safari")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }

  private func webSourceButton(url: URL) -> some View {
    Button {
      openURL(url)
    } label: {
      HStack(spacing: 10) {
        Image(systemName: "safari")
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(url.host ?? "Web page")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
          Text(url.absoluteString)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        Image(systemName: "arrow.up.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(.isLink)
  }
}

struct FileMetadataCard: View {
  let file: NostrFileMetadata

  @Environment(\.openURL) private var openURL

  private var subtitle: String {
    var parts: [String] = []
    if let mime = file.mimeType {
      parts.append(mime)
    }
    if let byteCount = file.byteCount {
      parts.append(ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
    }
    if parts.isEmpty, let host = file.url.host {
      parts.append(host)
    }
    return parts.joined(separator: " · ")
  }

  var body: some View {
    Button {
      openURL(file.url)
    } label: {
      HStack(spacing: 12) {
        Image(systemName: "doc")
          .font(.title3)
          .foregroundStyle(.secondary)
          .accessibilityHidden(true)

        VStack(alignment: .leading, spacing: 2) {
          Text(file.displayName)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if !subtitle.isEmpty {
            Text(subtitle)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        Image(systemName: "arrow.up.right")
          .font(.footnote.weight(.semibold))
          .foregroundStyle(.tint)
          .accessibilityHidden(true)
      }
      .embedCard()
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(.isLink)
    .accessibilityLabel(file.altText ?? file.displayName)
  }
}

struct VoiceMessageEmbed: View {
  let message: NostrVoiceMessage
  var isFramed = true

  @EnvironmentObject private var coordinator: Coordinator

  var body: some View {
    let player = VoiceMessagePlayer(
      url: message.url,
      knownWaveform: message.samples.isEmpty && message.duration == 0
        ? nil
        : VoiceMessageWaveform(samples: message.samples, duration: message.duration),
      controlColor: coordinator.accentColorSwitcher
    )
    // A new message gets a new player, never the previous one's state.
    .id(message.url)

    if isFramed {
      player.embedCard()
    } else {
      player
    }
  }
}

// MARK: - Previews

#if DEBUG
  private enum EmbedFixtures {
    static let author = String(repeating: "a", count: 64)

    static let article = NostrArticle(
      title: "Why relays should be boring",
      summary: "A short argument for small, dependable relays and clients that do the clever work.",
      publishedAt: Date(timeIntervalSince1970: 1_760_000_000),
      publicKey: author,
      wordCount: 640
    )

    static let poll = NostrPoll(
      id: String(repeating: "b", count: 64),
      publicKey: author,
      question: "Which relay setup do you run?",
      options: [
        .init(id: "one", label: "One big relay"),
        .init(id: "few", label: "A handful of small ones"),
        .init(id: "many", label: "As many as I can find"),
      ],
      endsAt: Date(timeIntervalSince1970: 1_760_000_000)
    )

    static let tally = NostrPollTally(
      votesByOption: ["one": 1, "few": 3, "many": 0],
      voterCount: 4,
      viewerChoices: []
    )

    static let voice = NostrVoiceMessage(
      url: URL(string: "https://media.example/voice.ogg")!,
      samples: NostrVoiceMessage.bars(from: [0, 22, 9, 32, 5, 21, 3]),
      duration: 14
    )

    static let picture = NostrPicturePost(
      title: "A morning walk",
      description: "The coast before the rain.",
      pictures: [.init(url: URL(string: "https://media.example/coast.jpg")!, altText: "A coastal path")]
    )

    static let highlight = NostrHighlight(
      quote: "Psychopath-proof, so nobody has to defend against parasites.",
      comment: "Key takeaway from Nostrocket:",
      context: "Psychopath-proof, so nobody has to defend against parasites. "
        + "That is the whole design goal.",
      source: .web(URL(string: "https://nostrocket.org/overview")!)
    )

    static let file = NostrFileMetadata(
      url: URL(string: "https://files.example/nostr-spec.pdf")!,
      mimeType: "application/pdf",
      description: "Full protocol specification PDF.",
      byteCount: 1_420_000
    )
  }

  #Preview("Voice, picture, highlight and file content") {
    VStack(alignment: .leading, spacing: 20) {
      TypedPostInteraction(content: .voiceMessage(EmbedFixtures.voice))
      TypedPostBody(content: .highlight(EmbedFixtures.highlight), sourceEventID: "")
      TypedPostBody(content: .fileMetadata(EmbedFixtures.file), sourceEventID: "")
      TypedPostInteraction(content: .fileMetadata(EmbedFixtures.file))
      PicturePostCaption(post: EmbedFixtures.picture, sourceEventID: "")
    }
    .padding()
    .environmentObject(Coordinator())
    .environmentObject(AppNavigation())
    .environmentObject(KeyManager())
    .environmentObject(NostrData.shared.initPreview())
    .modelContainer(NostrData.shared.modelContainer)
  }

  #Preview("Article card") {
    VStack(spacing: 12) {
      ArticleCard(article: EmbedFixtures.article) {
        Label("Alice", systemImage: "person.crop.circle")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }

      ArticleUnavailableCard()
        .embedCard()
    }
    .padding()
    .environmentObject(Coordinator())
  }

  #Preview("Unsupported event") {
    UnsupportedEventCard(kind: 99999, action: "Copy ID")
      .embedCard()
      .padding()
  }

  #Preview("Poll states") {
    ScrollView {
      VStack(spacing: 24) {
        // Votes still loading.
        NostrPollResultsView(
          poll: EmbedFixtures.poll, tally: nil, pendingChoices: [], canVote: false,
          isPublishing: false, onSelect: { _ in }, onVote: {})
        // Closed, with results.
        NostrPollResultsView(
          poll: EmbedFixtures.poll, tally: EmbedFixtures.tally, pendingChoices: [],
          canVote: false, isPublishing: false, onSelect: { _ in }, onVote: {})
        // Open and answerable.
        NostrPollResultsView(
          poll: NostrPoll(
            id: EmbedFixtures.poll.id, publicKey: EmbedFixtures.author,
            question: EmbedFixtures.poll.question, options: EmbedFixtures.poll.options),
          tally: EmbedFixtures.tally, pendingChoices: ["few"], canVote: true,
          isPublishing: false, onSelect: { _ in }, onVote: {})
      }
      .padding()
    }
  }
#endif
