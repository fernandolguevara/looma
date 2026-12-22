// a

import Kingfisher
import SwiftData
import SwiftUI
import UIKit

// Renderers for the embeds that are not notes: an article card (NIP-23), a
// generic card for any other addressable event, a poll with its results
// (NIP-88) and a voice message (NIP-A0). They render the typed values of
// `NostrArticle`, `NostrAddressableSummary`, `NostrPoll` and `NostrVoiceMessage`;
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

  @EnvironmentObject private var nostrData: NostrData
  @Query private var profiles: [RUserProfile]

  init(
    publicKey: String,
    avatarSize: CGFloat = EmbeddedAuthorLabel.defaultAvatarSize,
    allowsExternalRelayReads: Bool = false
  ) {
    let key = publicKey.lowercased()
    self.publicKey = key
    self.avatarSize = avatarSize
    self.allowsExternalRelayReads = allowsExternalRelayReads
    var descriptor = FetchDescriptor<RUserProfile>(predicate: #Predicate { $0.publicKey == key })
    descriptor.fetchLimit = 1
    _profiles = Query(descriptor)
  }

  var body: some View {
    HStack(spacing: Self.avatarSpacing) {
      AvatarView(publicKey: publicKey, url: profiles.first?.avatarUrl, size: avatarSize)
      Text(displayName)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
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
    case resolved(NostrArticle)
    case externalRelayAuthorization([URL])
    case notFound
  }

  let reference: NostrAddressReference
  private let isFramed: Bool
  private let onOpenRepost: (() -> Void)?

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @Environment(\.openURL) private var openURL

  @State private var phase: Phase
  @State private var externalRelayApprovalPublicKey: String?
  @State private var isAuthorizingExternalRelay = false

  init(
    reference: NostrAddressReference,
    isFramed: Bool = true,
    onOpenRepost: (() -> Void)? = nil
  ) {
    self.reference = reference
    self.isFramed = isFramed
    self.onOpenRepost = onOpenRepost
    _phase = State(
      initialValue: EmbeddedEventLookup.cachedArticle(for: reference).map(Phase.resolved)
        ?? .loading
    )
  }

  var body: some View {
    Button(action: performPrimaryAction) {
      if isFramed {
        label.embedCard()
      } else {
        label
      }
    }
    .buttonStyle(.plain)
    .accessibilityHint(accessibilityHint)
    .task(id: lookupTaskID) {
      await resolve()
    }
  }

  @ViewBuilder
  private var label: some View {
    switch phase {
    case .loading:
      AddressableEmbedSkeleton(
        accessibilityLabel: "Loading article",
        textSpacing: AddressableEmbedLayout.spacing
      )
    case .resolved(let article):
      ArticleCard(article: article) {
        EmbeddedAuthorLabel(
          publicKey: article.publicKey,
          allowsExternalRelayReads: externalRelayReadsAreAllowed
        )
      }
    case .externalRelayAuthorization(let relayURLs):
      ExternalRelayApprovalCard(
        relayURLs: relayURLs,
        isAuthenticating: isAuthorizingExternalRelay
      )
    case .notFound:
      ArticleUnavailableCard()
    }
  }

  private var accessibilityHint: LocalizedStringKey {
    if case .externalRelayAuthorization = phase { return "Authenticates and loads the article" }
    return onOpenRepost == nil ? "Opens the article" : "Opens the repost"
  }

  @MainActor
  private func resolve() async {
    if case .resolved = phase { return }
    phase = .loading
    let allowsExternalRelayReads = externalRelayReadsAreAllowed
    let article = await EmbeddedEventLookup.article(
      for: reference,
      activeRelayURLs: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard !Task.isCancelled else { return }
    if let article {
      phase = .resolved(article)
    } else if !allowsExternalRelayReads, await requireExternalRelayAuthorizationIfNeeded() {
      return
    } else {
      phase = .notFound
    }
  }

  private var lookupTaskID: String {
    "\(reference.coordinate):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthenticationForExternalRelayReads)"
  }

  private var externalRelayReadsAreAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || externalRelayApprovalPublicKey == keyManager.selectedPublicKeyHex
  }

  @MainActor
  private func requireExternalRelayAuthorizationIfNeeded() async -> Bool {
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    guard !plan.externalRelayURLs.isEmpty else { return false }
    phase = .externalRelayAuthorization(plan.externalRelayURLs)
    return true
  }

  private func performPrimaryAction() {
    if case .externalRelayAuthorization = phase {
      authorizeExternalRelayRead()
    } else if let onOpenRepost {
      onOpenRepost()
    } else if let url = reference.webURL {
      openURL(url)
    }
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead() else { return }
      externalRelayApprovalPublicKey = keyManager.selectedPublicKeyHex
      await resolve()
    }
  }
}

struct RepostedArticlePreview: View {
  let article: RepostedArticle
  var isFramed = true
  var onOpenRepost: (() -> Void)?

  @EnvironmentObject private var keyManager: KeyManager
  @Environment(\.openURL) private var openURL

  var body: some View {
    switch article {
    case .address(let reference):
      ArticleReferencePreview(
        reference: reference, isFramed: isFramed, onOpenRepost: onOpenRepost
      )
    case .version(_, let version):
      Button {
        if let onOpenRepost {
          onOpenRepost()
        } else if let url = article.webURL {
          openURL(url)
        }
      } label: {
        let card = ArticleCard(article: version) {
          EmbeddedAuthorLabel(
            publicKey: version.publicKey,
            allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
          )
        }
        if isFramed {
          card.embedCard()
        } else {
          card
        }
      }
      .buttonStyle(.plain)
      .accessibilityHint(onOpenRepost == nil ? "Opens the article" : "Opens the repost")
    }
  }
}

/// The rounded, bordered surface every embed card shares: a quoted note, a
/// quoted poll or voice message, and an article. One style, so they read as the
/// same kind of thing in a post.
struct EmbedCardChrome: ViewModifier {
  static let cornerRadius: CGFloat = 14
  static let padding: CGFloat = 14

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    content
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(Self.padding)
      .background(
        Color.secondary.opacity(0.08),
        in: shape
      )
      .overlay {
        shape
          .stroke(Color.secondary.opacity(0.16), lineWidth: 1)
      }
      .contentShape(shape)
  }
}

extension View {
  /// Draws the shared embed card surface around this view.
  func embedCard() -> some View {
    modifier(EmbedCardChrome())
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
  var textSpacing = AddressableEmbedLayout.summarySpacing

  @ScaledMetric(relativeTo: .footnote) private var metadataHeight: CGFloat = 16
  @ScaledMetric(relativeTo: .headline) private var titleHeight: CGFloat = 21
  @ScaledMetric(relativeTo: .subheadline) private var summaryHeight: CGFloat = 18

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      HStack {
        Capsule().fill(SkeletonTone.strong).frame(width: 64, height: 10)
        Spacer()
        Capsule().fill(SkeletonTone.soft).frame(width: 44, height: 10)
      }
      .frame(height: metadataHeight)

      VStack(alignment: .leading, spacing: textSpacing) {
        Capsule()
          .fill(SkeletonTone.strong)
          .frame(maxWidth: 192)
          .frame(height: 13)
          .frame(height: titleHeight)
        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: 230)
          .frame(height: 10)
          .frame(height: summaryHeight)
      }

      HStack(spacing: EmbeddedAuthorLabel.avatarSpacing) {
        Circle()
          .fill(SkeletonTone.strong)
          .frame(
            width: EmbeddedAuthorLabel.defaultAvatarSize,
            height: EmbeddedAuthorLabel.defaultAvatarSize
          )
        Capsule().fill(SkeletonTone.medium).frame(width: 88, height: 10)
        Spacer()
        Capsule().fill(SkeletonTone.soft).frame(width: 48, height: 10)
      }
      .padding(.top, AddressableEmbedLayout.footerTopPadding)
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }
}

struct ArticleCard<Author: View>: View {
  let article: NostrArticle
  @ViewBuilder let author: Author

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Label("Article", systemImage: "doc.text")
          .font(.footnote.weight(.semibold))
        Text("· \(article.readingMinutes) min read")
          .font(.footnote)
          .foregroundStyle(.secondary)
        Spacer(minLength: 8)
        Text(EventDateFormatting.calendarDate(for: article.publishedAt))
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .lineLimit(1)

      Text(article.title)
        .font(.headline)
        .foregroundStyle(.primary)
        .lineLimit(3)
        .multilineTextAlignment(.leading)

      if !article.summary.isEmpty {
        Text(article.summary)
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .lineLimit(3)
          .multilineTextAlignment(.leading)
      }

      HStack(spacing: AddressableEmbedLayout.footerSpacing) {
        author
        Spacer(minLength: 8)
        HStack(spacing: 4) {
          Text("Read article")
          Image(systemName: "arrow.right")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.primary)
      }
      .padding(.top, AddressableEmbedLayout.footerTopPadding)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isLink)
  }
}

struct ArticleUnavailableCard: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Article", systemImage: "doc.text")
        .font(.footnote.weight(.semibold))
      Text("Article details aren't on your relays. Open it on the web.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isLink)
  }
}

// MARK: - Addressable event

/// A linked replaceable or addressable event with no card of its own (an app,
/// a listing, a live event, ...) as a generic summary card. The app has no
/// reader for these kinds, so the card opens the event's public page.
struct AddressableReferencePreview: View {
  private enum Phase: Equatable {
    case loading
    case resolved(NostrAddressableSummary)
    case externalRelayAuthorization([URL])
    case notFound
  }

  let reference: NostrAddressReference

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.openURL) private var openURL

  @State private var phase: Phase
  @State private var externalRelayApprovalPublicKey: String?
  @State private var isAuthorizingExternalRelay = false

  init(reference: NostrAddressReference) {
    self.reference = reference
    _phase = State(
      initialValue: EmbeddedEventLookup.cachedAddressable(for: reference).map(Phase.resolved)
        ?? .loading
    )
  }

  var body: some View {
    Button(action: performPrimaryAction) {
      Group {
        switch phase {
        case .loading:
          AddressableEmbedSkeleton(accessibilityLabel: "Loading linked event")
        case .resolved(let summary):
          AddressableCard(
            summary: summary,
            loadsImage: coordinator.selectedAttachmentLoadingMode == .automatically
          ) {
            EmbeddedAuthorLabel(
              publicKey: reference.publicKey,
              allowsExternalRelayReads: externalRelayReadsAreAllowed
            )
          }
        case .externalRelayAuthorization(let relayURLs):
          ExternalRelayApprovalCard(
            relayURLs: relayURLs,
            isAuthenticating: isAuthorizingExternalRelay
          )
        case .notFound:
          AddressableUnavailableCard()
        }
      }
      .embedCard()
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the event on the web")
    .task(id: lookupTaskID) {
      await resolve()
    }
  }

  @MainActor
  private func resolve() async {
    if case .resolved = phase { return }
    phase = .loading
    let allowsExternalRelayReads = externalRelayReadsAreAllowed
    let summary = await EmbeddedEventLookup.addressable(
      for: reference,
      activeRelayURLs: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard !Task.isCancelled else { return }
    if let summary {
      phase = .resolved(summary)
    } else if !allowsExternalRelayReads, await requireExternalRelayAuthorizationIfNeeded() {
      return
    } else {
      phase = .notFound
    }
  }

  private var lookupTaskID: String {
    "\(reference.coordinate):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthenticationForExternalRelayReads)"
  }

  private var externalRelayReadsAreAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || externalRelayApprovalPublicKey == keyManager.selectedPublicKeyHex
  }

  @MainActor
  private func requireExternalRelayAuthorizationIfNeeded() async -> Bool {
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    guard !plan.externalRelayURLs.isEmpty else { return false }
    phase = .externalRelayAuthorization(plan.externalRelayURLs)
    return true
  }

  private func performPrimaryAction() {
    if case .externalRelayAuthorization = phase {
      authorizeExternalRelayRead()
    } else if let url = reference.webURL {
      openURL(url)
    }
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead() else { return }
      externalRelayApprovalPublicKey = keyManager.selectedPublicKeyHex
      await resolve()
    }
  }
}

struct AddressableCard<Author: View>: View {
  let summary: NostrAddressableSummary
  /// Whether the picture may be fetched: the attachment-loading setting.
  let loadsImage: Bool
  @ViewBuilder let author: Author

  var body: some View {
    VStack(alignment: .leading, spacing: AddressableEmbedLayout.spacing) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Label(summary.kindLabel, systemImage: summary.systemImage)
          .font(.footnote.weight(.semibold))
        Spacer(minLength: 8)
        Text(EventDateFormatting.calendarDate(for: summary.updatedAt))
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .lineLimit(1)

      HStack(alignment: .top, spacing: 12) {
        if let imageURL = summary.imageURL {
          AddressableThumbnail(
            url: imageURL,
            systemImage: summary.systemImage,
            loadsImage: loadsImage
          )
        }

        VStack(alignment: .leading, spacing: AddressableEmbedLayout.summarySpacing) {
          Text(summary.title)
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)

          if !summary.summary.isEmpty {
            Text(summary.summary)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(3)
              .multilineTextAlignment(.leading)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

      HStack(spacing: AddressableEmbedLayout.footerSpacing) {
        author
        Spacer(minLength: 8)
        HStack(spacing: 4) {
          Text("Open")
          Image(systemName: "arrow.right")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.primary)
      }
      .padding(.top, AddressableEmbedLayout.footerTopPadding)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isLink)
  }
}

/// The picture an addressable event publishes (an app icon, a cover). Without
/// permission to load attachments, or while it loads, the kind's symbol
/// stands in, so the card keeps its shape.
private struct AddressableThumbnail: View {
  static let size: CGFloat = 56

  let url: URL
  let systemImage: String
  let loadsImage: Bool

  var body: some View {
    RoundedRectangle(cornerRadius: 12, style: .continuous)
      .fill(SkeletonTone.soft)
      .frame(width: Self.size, height: Self.size)
      .overlay {
        if loadsImage {
          KFImage(url)
            .setProcessor(
              DownsamplingImageProcessor(
                size: CGSize(width: Self.size * 3, height: Self.size * 3)
              )
            )
            .resizable()
            .cancelOnDisappear(true)
            .coveringMediaFrame()
        } else {
          Image(systemName: systemImage)
            .font(.title3)
            .foregroundStyle(.secondary)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .accessibilityHidden(true)
  }
}

struct AddressableUnavailableCard: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Linked event", systemImage: "square.stack")
        .font(.footnote.weight(.semibold))
      Text("Event details aren't on your relays. Open it on the web.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(.isLink)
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

// MARK: - Voice message

/// A NIP-A0 voice message in a post: the chat's player, fed by the remote file
/// and the waveform the event carries.
struct TypedPostInteraction: View {
  let content: LookupOnlyEvent.Content?
  var onOpenPost: (() -> Void)? = nil

  var body: some View {
    switch content {
    case .poll(let poll):
      NostrPollView(poll: poll)
    case .voiceMessage(let message):
      VoiceMessageEmbed(message: message)
    case .highlight(let highlight):
      HighlightPostContent(highlight: highlight, onOpenPost: onOpenPost)
    case .picture, nil:
      EmptyView()
    }
  }
}

struct HighlightPostContent: View {
  let highlight: NostrHighlight
  var onOpenPost: (() -> Void)? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if !highlight.comment.isEmpty {
        Text(verbatim: highlight.comment)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      VStack(alignment: .leading, spacing: 6) {
        if let onOpenPost {
          Button(action: onOpenPost) { excerpt }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the highlight")
        } else {
          excerpt
        }
        if !highlight.context.isEmpty && highlight.context != highlight.text {
          DisclosureGroup("Context") {
            Text(verbatim: highlight.context)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          .font(.subheadline)
        }
      }
      .embedCard()
      switch highlight.source {
      case .address(let reference):
        if reference.isArticle {
          ArticleReferencePreview(reference: reference)
        } else {
          AddressableReferencePreview(reference: reference)
        }
      case .event(let reference):
        EventReferencePreview(reference: reference, sourceEventID: highlight.eventID)
      case .web(let url):
        Link(destination: url) {
          Label(url.host ?? url.absoluteString, systemImage: "link")
            .font(.subheadline)
        }
        .accessibilityHint("Opens the highlighted source")
      case .identifier(let value):
        Text(verbatim: value)
          .font(.caption)
          .foregroundStyle(.secondary)
      case nil:
        EmptyView()
      }
    }
  }

  private var excerpt: some View {
    VStack(alignment: .leading, spacing: 6) {
      Label("Highlight", systemImage: "highlighter")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      if !highlight.text.isEmpty {
        Text(verbatim: highlight.text)
          .font(.body)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .contentShape(Rectangle())
  }
}

struct PicturePostCaption: View {
  let post: NostrPicturePost
  var descriptionLineLimit: Int? = nil

  var body: some View {
    if !post.title.isEmpty {
      Text(post.title)
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    if !post.description.isEmpty {
      Text(post.description)
        .font(.subheadline)
        .lineLimit(descriptionLineLimit)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

struct VoiceMessageEmbed: View {
  let message: NostrVoiceMessage

  @EnvironmentObject private var coordinator: Coordinator

  var body: some View {
    VoiceMessagePlayer(
      url: message.url,
      knownWaveform: message.samples.isEmpty && message.duration == 0
        ? nil
        : VoiceMessageWaveform(samples: message.samples, duration: message.duration),
      controlColor: coordinator.accentColorSwitcher
    )
    // A new message gets a new player, never the previous one's state.
    .id(message.url)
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

    static let app = NostrAddressableSummary(
      kind: 35129,
      kindLabel: "App",
      systemImage: "app.badge",
      title: "Letter Forge",
      summary: "Write and design self-folding letters, then print them",
      imageURL: URL(string: "https://example.com/icon.png"),
      publicKey: author,
      updatedAt: Date(timeIntervalSince1970: 1_760_000_000)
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

    static let highlight = NostrHighlight(
      eventID: String(repeating: "c", count: 64),
      text: "Independent relays make shared conversations possible.",
      comment: "This is a useful explanation.",
      context: "Independent relays make shared conversations possible. Clients choose which relays to read and write.",
      source: .web(URL(string: "https://example.com/relays")!)
    )

    static let picture = NostrPicturePost(
      title: "A morning walk",
      description: "The coast before the rain.",
      pictures: [.init(url: URL(string: "https://media.example/coast.jpg")!, altText: "A coastal path")]
    )
  }

  #Preview("Voice and picture post content") {
    VStack(alignment: .leading, spacing: 20) {
      TypedPostInteraction(content: .voiceMessage(EmbedFixtures.voice))
      TypedPostInteraction(content: .voiceMessage(EmbedFixtures.voice))
        .embedCard()
      PicturePostCaption(post: EmbedFixtures.picture)
    }
    .padding()
    .environmentObject(Coordinator())
  }

  #Preview("Highlight") {
    HighlightPostContent(highlight: EmbedFixtures.highlight)
      .padding()
  }

  #Preview("Article card") {
    VStack(spacing: 12) {
      ArticleCard(article: EmbedFixtures.article) {
        Label("Alice", systemImage: "person.crop.circle")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .embedCard()

      ArticleUnavailableCard()
        .embedCard()
    }
    .padding()
  }

  #Preview("Address cards") {
    VStack(spacing: 12) {
      AddressableCard(summary: EmbedFixtures.app, loadsImage: false) {
        Label("Alice", systemImage: "person.crop.circle")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .embedCard()

      AddressableUnavailableCard()
        .embedCard()
    }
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
