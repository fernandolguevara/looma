// a

import AVKit
import Kingfisher
import NostrKit
import SDWebImageSwiftUI
import SwiftData
import SwiftUI
import UIKit

// MARK: - Event View

struct EventViewModel: Identifiable, Hashable {
  let id: String
  let pubkey: String
  let createdAt: Date
  let content: String
  let tags: [NostrTag]
  let kind: Int
  let isSensitiveContent: Bool
  let sensitiveContentReason: String
  let profileName: String?
  let profileAvatarURL: URL?
  let repost: FeedRepost?
  let unresolvedRepostReference: NostrEventReference?
  /// A kind 16 repost of a long-form article: the row shows the article card.
  let repostedArticle: RepostedArticle?
  /// A kind 16 repost of any other addressable event: the row shows the unsupported-event card.
  let repostedAddress: RepostedAddress?
  let threadTarget: ThreadTarget
  /// Set only for rows that show it, the feed and profile lists; thread
  /// screens already show the conversation itself.
  let replyContext: ThreadReplyContext?
  let typedContent: LookupOnlyEvent.Content?
  var poll: NostrPoll? { typedContent?.poll }

  var replyParentReference: NostrEventReference? {
    guard let parent = replyContext?.parentEventReference, parent.id != id else { return nil }
    return parent
  }

  /// This note as a reference other clients can open: its relay hints, kind
  /// and author.
  var eventReference: NostrEventReference {
    NostrEventReference(
      id: id,
      relayHints: threadTarget.focused.relayHints,
      kind: kind,
      publicKey: pubkey
    )
  }

  var originalReference: NostrEventReference {
    repost?.originalReference ?? unresolvedRepostReference ?? eventReference
  }

  var clientName: String? { NIP89.clientName(in: tags) }

  var expiresAt: Date? {
    let expiration = NIP40.expiration(in: tags)
    if let repostExpiration = repost?.expiresAt { return min(expiration ?? repostExpiration, repostExpiration) }
    return expiration
  }

  func contentPresentation(hideGeneralWarnings: Bool) -> ContentPresentationDecision {
    ContentSafetyPolicy.presentationDecision(
      isSensitive: isSensitiveContent,
      reason: sensitiveContentReason,
      tags: tags,
      hideGeneralWarnings: hideGeneralWarnings
    )
  }

  /// A local "View Anyway" may reveal only warning categories the app can
  /// otherwise display. NSFW, unknown and prohibited warnings remain blocked.
  var canRevealContentWarning: Bool {
    contentPresentation(hideGeneralWarnings: false) == .display
  }

  init(
    id: String,
    pubkey: String,
    createdAt: Date,
    content: String,
    tags: [NostrTag] = [],
    kind: Int = 1,
    isSensitiveContent: Bool,
    sensitiveContentReason: String,
    profileName: String? = nil,
    profileAvatarURL: URL? = nil,
    repost: FeedRepost? = nil,
    unresolvedRepostReference: NostrEventReference? = nil,
    repostedArticle: RepostedArticle? = nil,
    repostedAddress: RepostedAddress? = nil,
    threadTarget: ThreadTarget? = nil,
    replyContext: ThreadReplyContext? = nil,
    typedContent: LookupOnlyEvent.Content? = nil
  ) {
    self.id = id
    self.pubkey = pubkey
    self.createdAt = createdAt
    self.content = content
    self.tags = tags
    self.kind = kind
    self.isSensitiveContent = isSensitiveContent
    self.sensitiveContentReason = sensitiveContentReason
    self.profileName = profileName
    self.profileAvatarURL = profileAvatarURL
    self.repost = repost
    self.unresolvedRepostReference = unresolvedRepostReference
    self.repostedArticle = repostedArticle
    self.repostedAddress = repostedAddress
    self.typedContent = typedContent
    let reference = ThreadReference.event(
      id: id,
      kind: kind,
      publicKey: pubkey,
      relayHints: typedContent?.poll?.relayHints ?? []
    )
    self.threadTarget = threadTarget ?? ThreadTarget(focused: reference)
    self.replyContext = replyContext
  }

  init(feedItem: FeedItem) {
    self.init(
      id: feedItem.eventId,
      pubkey: feedItem.pubkey,
      createdAt: feedItem.eventCreatedAt,
      content: feedItem.content,
      tags: feedItem.tags,
      kind: feedItem.kind,
      isSensitiveContent: feedItem.isSensitiveContent,
      sensitiveContentReason: feedItem.sensitiveContentReason,
      repost: feedItem.repost,
      unresolvedRepostReference: feedItem.unresolvedRepostReference,
      repostedArticle: feedItem.repostedArticle,
      repostedAddress: feedItem.repostedAddress,
      threadTarget: feedItem.nativeThreadTarget,
      replyContext: ThreadReplyContext(feedItem: feedItem),
      typedContent: feedItem.typedContent
    )
  }

  init(threadItem: ThreadItem) {
    self.init(
      id: threadItem.id,
      pubkey: threadItem.publicKey,
      createdAt: threadItem.createdAt,
      content: threadItem.content,
      tags: threadItem.tags,
      kind: threadItem.kind,
      isSensitiveContent: threadItem.isSensitiveContent,
      sensitiveContentReason: threadItem.sensitiveContentReason,
      threadTarget: threadItem.target,
      typedContent: threadItem.typedContent
    )
  }

  var sensitiveContentLabel: String {
    let trimmedReason = sensitiveContentReason.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedReason.isEmpty ? "Sensitive content" : trimmedReason
  }
}

private struct EventExpiration: ViewModifier {
  let deadline: Date?
  @State private var expiredDeadline: Date?

  func body(content: Content) -> some View {
    Group {
      if !NIP40.hasExpired(deadline), deadline == nil || expiredDeadline != deadline {
        content
      }
    }
    .task(id: deadline) {
      guard let deadline, !NIP40.hasExpired(deadline) else { return }
      do {
        try await NIP40.waitUntilExpiration(deadline)
        expiredDeadline = deadline
      } catch {}
    }
  }
}

private struct PostDeletionConfirmation: ViewModifier {
  @Binding var target: NostrEventReference?
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  func body(content: Content) -> some View {
    content.confirmationDialog(
      target?.kind.map(NIP18.repostKinds.contains) == true ? "Delete Repost?" : "Delete Post?",
      isPresented: Binding(
        get: { target != nil },
        set: { if !$0 { target = nil } }
      ),
      titleVisibility: .visible,
      presenting: target
    ) { reference in
      Button("Request Deletion", role: .destructive) {
        Task { @MainActor in await submit(reference) }
      }
      Button("Cancel", role: .cancel) {}
    } message: { _ in
      Text("The request goes to the publication relays. Each relay decides whether to remove its copy.")
    }
  }

  @MainActor
  private func submit(_ reference: NostrEventReference) async {
    guard let author = keyManager.selectedPublicKeyHex, NIP09.canDelete(reference, as: author),
      let privateKey = await keyManager.authorizedPrivateKey(for: .deletePost),
      keyManager.selectedPublicKeyHex == author
    else { return }

    do {
      let legacyRelays = PostDeletionPublisher.legacyRelayURLs(for: author, nostrData: nostrData)
      let (_, count) = try await PostDeletionPublisher.queueDeletion(
        of: reference,
        privateKeyHex: privateKey,
        legacyRelayURLs: legacyRelays
      )
      if keyManager.selectedPublicKeyHex == author { contentSafety.hideEvent(reference.id) }
      let sent = nostrData.isNetworkEnabled
        ? await PostDeletionPublisher.sendPending(author: author, targetID: reference.id)
        : 0
      EfimerousManager.shared.showMessage(
        sent == count ? "Deletion request accepted by \(sent) relays" : "Deletion sent to \(sent) of \(count) relays. Pending requests will retry."
      )
    } catch {
      EfimerousManager.shared.showMessage(error.localizedDescription)
    }
  }
}

@MainActor
private enum EventReactionAction {
  static func isVisuallyLiked(
    isLiked: Bool,
    pendingReactionEventID: String?,
    isRemovingReaction: Bool
  ) -> Bool {
    !isRemovingReaction && (isLiked || pendingReactionEventID != nil)
  }

  static func likeCount(
    baseCount: Int,
    isLiked: Bool,
    hasSelectedKey: Bool,
    pendingReactionEventID: String?,
    isRemovingReaction: Bool
  ) -> Int {
    if isRemovingReaction && isLiked {
      return max(0, baseCount - 1)
    }
    guard pendingReactionEventID != nil,
      hasSelectedKey,
      !isLiked
    else {
      return baseCount
    }
    return baseCount + 1
  }

  static func makeLikeEvent(
    for event: EventViewModel,
    eventAddress: String?,
    privateKeyHex: String
  ) throws -> PostEventContent {
    let draft = NIP25.reaction(
      eventID: event.id,
      publicKey: event.pubkey,
      content: "+",
      eventKind: event.kind,
      relayHint: event.threadTarget.focused.primaryRelayHint,
      address: eventAddress
    )
    return try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
  }

  static func queueAndDeliverDeletions(
    for references: [NostrEventReference],
    author: String,
    privateKeyHex: String,
    nostrData: NostrData
  ) async throws {
    let legacyRelays = PostDeletionPublisher.legacyRelayURLs(for: author, nostrData: nostrData)
    for reference in references {
      _ = try await PostDeletionPublisher.queueDeletion(
        of: reference,
        privateKeyHex: privateKeyHex,
        legacyRelayURLs: legacyRelays
      )
    }
    guard nostrData.isNetworkEnabled else { return }
    let targetIDs = references.map(\.id)
    Task { @MainActor in
      for targetID in targetIDs {
        _ = await PostDeletionPublisher.sendPending(author: author, targetID: targetID)
      }
    }
  }
}

enum EventViewLayout {
  /// The avatar in its own column, the text and actions beside it.
  case standard
  /// A direct reply beneath the focused post of a thread, with a slightly
  /// smaller avatar aligned to the focused post's leading edge and column.
  case threadReply
  /// The author above the text, everything at full width; the focused post of
  /// a thread.
  case threadFocus
}

enum EventCardLayoutMetrics {
  /// The column the author's avatar sits in, to the left of the content.
  static let avatarColumnWidth: CGFloat = 48
  static let avatarSize: CGFloat = 44
  static let avatarContentSpacing: CGFloat = 8
  static let contentSpacing: CGFloat = 8
  static let headerSpacing: CGFloat = 4
  static let focusedContentSpacing: CGFloat = 12

  /// Compact avatar metrics for a reply rendered beneath its parent in a feed.
  static let replyAvatarColumnWidth: CGFloat = 36
  static let replyAvatarSize: CGFloat = 26
  static let replyAvatarContentSpacing: CGFloat = 5
  static let replyAvatarFrameHeight: CGFloat = 30

  /// Slightly smaller avatar metrics for replies shown beneath a focused post.
  static let threadReplyAvatarColumnWidth: CGFloat = 40
  static let threadReplyAvatarSize: CGFloat = 36
  static let threadReplyAvatarContentSpacing: CGFloat = 8
  static let threadReplyAvatarFrameHeight: CGFloat = 38

  struct AvatarMetrics {
    let size: CGFloat
    let columnWidth: CGFloat
    let frameHeight: CGFloat
    let contentSpacing: CGFloat
  }

  static func avatarMetrics(
    for layout: EventViewLayout,
    usesCompactReply: Bool = false
  ) -> AvatarMetrics {
    if usesCompactReply {
      return AvatarMetrics(
        size: replyAvatarSize,
        columnWidth: replyAvatarColumnWidth,
        frameHeight: replyAvatarFrameHeight,
        contentSpacing: replyAvatarContentSpacing
      )
    }
    if layout == .threadReply {
      return AvatarMetrics(
        size: threadReplyAvatarSize,
        columnWidth: threadReplyAvatarColumnWidth,
        frameHeight: threadReplyAvatarFrameHeight,
        contentSpacing: threadReplyAvatarContentSpacing
      )
    }
    return AvatarMetrics(
      size: avatarSize,
      columnWidth: avatarColumnWidth,
      frameHeight: avatarFrameHeight,
      contentSpacing: avatarContentSpacing
    )
  }

  /// Where the content column starts: the author's name and the post's text
  /// begin here, and so does the repost line above them.
  static var contentLeadingInset: CGFloat { avatarColumnWidth + avatarContentSpacing }

  /// The space above and below a card, and the height of the avatar's frame.
  static let cardVerticalPadding: CGFloat = 2
  /// Between a post and the divider below it, so the action row has about the
  /// same space under it as above it.
  static let dividerSpacing: CGFloat = 14
  static let avatarFrameHeight: CGFloat = 48
  /// From the card's top: the avatar's center and the bottom of its circle.
  static var avatarCenterY: CGFloat { cardVerticalPadding + avatarFrameHeight / 2 }
  static var avatarCircleBottom: CGFloat { avatarCenterY + avatarSize / 2 }
  /// From the card's leading edge: the avatar's center and its left side.
  static var avatarCenterX: CGFloat { avatarColumnWidth / 2 }
  static var avatarCircleLeading: CGFloat { avatarCenterX - avatarSize / 2 }

  /// Reply card vertical center and leading edge of the smaller avatar circle.
  static var replyAvatarCenterY: CGFloat { cardVerticalPadding + replyAvatarFrameHeight / 2 }
  static var replyAvatarCircleLeading: CGFloat { (replyAvatarColumnWidth - replyAvatarSize) / 2 }
}

/// The line that joins a reply to the post it answers, Threads-style: it leaves
/// the parent's avatar, runs down the avatar column and turns into the avatar of
/// the reply, which sits one column in.
enum ReplyThreadMetrics {
  static let lineWidth: CGFloat = 1.5
  /// The space between the line's ends and an avatar.
  static let avatarGap: CGFloat = 8
  static let turnRadius: CGFloat = 20
  /// How far a turn's control points sit along its sides. About 0.55 draws the
  /// round corner the pictures and cards have.
  static let turnRoundness: CGFloat = 0.55
  /// Between the parent's actions and the reply.
  static let spacing: CGFloat = 10
  static let lineColor = Color(uiColor: .systemGray4)
}

/// The line under the parent's avatar, down to the end of the parent.
private struct ReplyThreadStem: View {
  var body: some View {
    Rectangle()
      .fill(ReplyThreadMetrics.lineColor)
      .frame(width: ReplyThreadMetrics.lineWidth)
      .frame(maxHeight: .infinity)
      // A turn taller than the reply's leading space starts above the reply,
      // so the straight line stops where the curve takes over.
      .padding(
        .bottom,
        max(0, ReplyThreadMetrics.turnRadius - EventCardLayoutMetrics.replyAvatarCenterY)
      )
      .padding(
        .top,
        EventCardLayoutMetrics.avatarCircleBottom + ReplyThreadMetrics.avatarGap
      )
      .padding(
        .leading,
        EventCardLayoutMetrics.avatarCenterX - ReplyThreadMetrics.lineWidth / 2
      )
      .accessibilityHidden(true)
  }
}

/// The rest of the line, over the reply's leading space: down from the top,
/// then a turn into the reply's smaller avatar.
private struct ReplyThreadElbow: Shape {
  /// Where the line ends: just before the indented reply's avatar.
  static var endX: CGFloat {
    EventCardLayoutMetrics.contentLeadingInset + EventCardLayoutMetrics.replyAvatarCircleLeading
      - ReplyThreadMetrics.avatarGap
  }

  func path(in rect: CGRect) -> Path {
    let x = EventCardLayoutMetrics.avatarCenterX
    let y = EventCardLayoutMetrics.replyAvatarCenterY
    let radius = ReplyThreadMetrics.turnRadius
    var path = Path()
    let pull = radius * (1 - ReplyThreadMetrics.turnRoundness)
    path.move(to: CGPoint(x: x, y: min(0, y - radius)))
    path.addLine(to: CGPoint(x: x, y: y - radius))
    path.addCurve(
      to: CGPoint(x: x + radius, y: y),
      control1: CGPoint(x: x, y: y - pull),
      control2: CGPoint(x: x + pull, y: y)
    )
    path.addLine(to: CGPoint(x: Self.endX, y: y))
    return path
  }

  static var line: some View {
    ReplyThreadElbow()
      .stroke(
        ReplyThreadMetrics.lineColor,
        style: StrokeStyle(lineWidth: ReplyThreadMetrics.lineWidth, lineCap: .round)
      )
      .frame(width: endX, height: EventCardLayoutMetrics.replyAvatarCenterY + ReplyThreadMetrics.lineWidth)
      .accessibilityHidden(true)
  }
}

private struct EventReplyContextLine: View {
  let context: ThreadReplyContext
  var parentName: String? = nil

  @EnvironmentObject private var navigation: AppNavigation

  var body: some View {
    Button {
      navigation.push(.thread(target: context.target))
    } label: {
      Label(title, systemImage: "arrow.turn.up.left")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the conversation")
  }

  private var title: String {
    guard let publicKey = context.parentAuthorPublicKey else { return "Replying to a note" }
    if let parentName, parentName.isValidName() {
      return "Replying to \(parentName)"
    }
    let label = (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
    return "Replying to \(label)"
  }
}

private struct EventPublicationTimeView: View {
  let date: Date
  let updatesPeriodically: Bool
  var font: Font = .footnote

  var body: some View {
    Group {
      if updatesPeriodically {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
          label(now: timeline.date)
        }
      } else {
        label(now: Date())
      }
    }
    .accessibilityLabel(EventDateFormatting.fullDateFormatter.string(from: date))
  }

  private func label(now: Date) -> some View {
    Text(EventDateFormatting.publicationLabel(for: date, now: now))
      .font(font.weight(.regular))
      .foregroundColor(.secondary)
      .monospacedDigit()
      .lineLimit(1)
      .fixedSize(horizontal: true, vertical: false)
  }
}

private struct RepostOverflowMenu<OriginalActions: View>: View {
  let repost: FeedRepost
  let original: NostrEventReference
  var article: RepostedArticle? = nil
  var address: RepostedAddress? = nil
  let hasOriginalActions: Bool
  let onDelete: ((NostrEventReference) -> Void)?
  @ViewBuilder let originalActions: () -> OriginalActions

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  var body: some View {
    Menu {
      Button {
        copyLink(to: repost.reference)
      } label: {
        Label("Copy Repost Link", systemImage: "link")
      }

      BugReportLink(postID: repost.eventId)

      if let article {
        Menu {
          Button {
            navigation.push(.article(article.readerTarget))
          } label: {
            Label("Read Article", systemImage: "doc.text")
          }

          if let identifier = article.encodedIdentifier {
            Button {
              UIPasteboard.general.string = "nostr:\(identifier)"
              EfimerousManager.shared.showMessage("Copied")
            } label: {
              Label("Copy Article Link", systemImage: "link")
            }
          }
        } label: {
          Label("Original Article", systemImage: "doc.richtext")
        }
      } else if let address {
        Menu {
          if let identifier = address.encodedIdentifier {
            Button {
              UIPasteboard.general.string = "nostr:\(identifier)"
              EfimerousManager.shared.showMessage("Copied")
            } label: {
              Label("Copy Event Link", systemImage: "link")
            }
          }
        } label: {
          Label("Original Event", systemImage: "square.stack")
        }
      } else {
        Menu {
          Button {
            navigation.push(.event(reference: original))
          } label: {
            Label("Open Original", systemImage: "arrow.up.right.square")
          }

          Button {
            copyLink(to: original)
          } label: {
            Label("Copy Original Link", systemImage: "link")
          }

          if hasOriginalActions {
            Divider()
            originalActions()
          }
        } label: {
          Label("Original Post", systemImage: "doc.text")
        }
      }

      Button {
        contentSafety.hideEvent(repost.eventId)
        EfimerousManager.shared.showMessage("Repost hidden")
      } label: {
        Label("Hide Repost", systemImage: "eye.slash")
      }

      if let onDelete {
        Button(role: .destructive) {
          onDelete(repost.reference)
        } label: {
          Label("Delete Repost", systemImage: "trash")
        }
      }
    } label: {
      EventOverflowIcon()
        .foregroundStyle(.primary)
        .frame(width: 32, height: 32)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Repost actions")
  }

  private func copyLink(to reference: NostrEventReference) {
    UIPasteboard.general.string = reference.canonicalLink
    EfimerousManager.shared.showMessage("Copied")
  }
}

struct EventRepostAttribution: View {
  let displayName: String
  let isVerified: Bool
  var action = "reposted this"

  var body: some View {
    HStack(spacing: 4) {
      Text(displayName)
        .foregroundStyle(.primary)
        .contentTransition(.identity)

      if isVerified {
        Image(systemName: "checkmark.seal.fill")
          .font(.caption2.weight(.semibold))
          .foregroundStyle(.tint)
      }

      Text(action)
        .layoutPriority(1)
    }
    .font(.caption.weight(.semibold))
    .foregroundStyle(.secondary)
    .lineLimit(1)
  }
}

/// What someone did with a post, named above it as a repost is.
struct PostAttribution: Equatable {
  enum Mark: Equatable {
    case symbol(String)
    case emoji(String)

    /// The mark of a NIP-25 reaction's content.
    init(reaction content: String) {
      if NostrReaction.isLike(content) {
        self = .symbol(PostAttribution.likeSymbol)
      } else if content == "-" {
        self = .symbol(PostAttribution.dislikeSymbol)
      } else {
        // Custom emoji arrive as text of any length.
        self = .emoji(String(content.prefix(24)))
      }
    }
  }

  /// Leads the line, before the avatar.
  var mark: Mark? = nil
  let publicKey: String
  let avatarURL: URL?
  let displayName: String
  let isVerified: Bool
  var action: String
  /// What they reacted with, right after the action.
  var reaction: Mark? = nil
  let date: Date
  /// Whether the legend opens the person's profile.
  var opensProfile = false
  /// Words sent along with it, shown under the legend.
  var comment: String? = nil

  var accessibilityLabel: String {
    let name = isVerified ? "\(displayName), verified NIP-05" : displayName
    var emoji = ""
    if case .emoji(let text) = reaction { emoji = " with \(text)" }
    if reaction == .symbol(PostAttribution.dislikeSymbol) { emoji = " with a dislike" }
    return "\(name) \(action)\(emoji), \(EventDateFormatting.fullDateFormatter.string(from: date))"
  }

  static let likeSymbol = "heart.fill"
  static let dislikeSymbol = "hand.thumbsdown.fill"
}

/// One line above a post, on the content column's left edge, the one the
/// author's name and the text share: the mark of what someone did with it,
/// their avatar, who and what, and when, in the card's own time format.
struct EventAttributionLegend: View {
  let attribution: PostAttribution
  var updatesPeriodically = false

  var body: some View {
    HStack(alignment: .center, spacing: 6) {
      if let mark = attribution.mark { markView(mark) }

      AvatarView(publicKey: attribution.publicKey, url: attribution.avatarURL, size: 18)

      HStack(alignment: .center, spacing: 5) {
        EventRepostAttribution(
          displayName: attribution.displayName, isVerified: attribution.isVerified,
          action: attribution.action
        )

        if let reaction = attribution.reaction {
          markView(
            reaction,
            style: reaction == .symbol(PostAttribution.likeSymbol)
              ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
        }

        EventPublicationTimeView(
          date: attribution.date,
          updatesPeriodically: updatesPeriodically,
          font: .caption
        )
      }
    }
    // The legend lines up with the text, wherever the layout puts it.
    .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
    .contentShape(Rectangle())
    // Profile hydration replaces the placeholder key in place, even when
    // the surrounding feed is animating a new row.
    .transaction { $0.animation = nil }
  }

  private func markView(
    _ mark: PostAttribution.Mark, style: AnyShapeStyle = AnyShapeStyle(.secondary)
  ) -> some View {
    Group {
      switch mark {
      case .symbol(let name): Image(systemName: name)
      case .emoji(let emoji): Text(emoji).lineLimit(1)
      }
    }
    .font(.caption.weight(.semibold))
    .foregroundStyle(style)
    .accessibilityHidden(true)
  }
}

/// The legend of a like or zap with the menu a repost's legend holds.
struct PostAttributionHeader<ActionsMenu: View>: View {
  let attribution: PostAttribution
  @ViewBuilder let actionsMenu: () -> ActionsMenu

  @EnvironmentObject private var navigation: AppNavigation

  var body: some View {
    HStack(spacing: 8) {
      if attribution.opensProfile {
        Button {
          navigation.push(.profile(publicKey: attribution.publicKey))
        } label: {
          EventAttributionLegend(attribution: attribution)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(attribution.accessibilityLabel)
        .accessibilityHint("Opens their profile")
      } else {
        EventAttributionLegend(attribution: attribution)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(attribution.accessibilityLabel)
      }
      Spacer(minLength: 0)
      actionsMenu()
        .frame(height: 18)
        .layoutPriority(1)
    }

    if let comment = attribution.comment {
      Text(comment)
        .font(.subheadline)
        .lineLimit(3)
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
    }
  }
}

private struct EventCardSurface<HeaderAccessory: View, ActionsMenu: View, Content: View>: View {
  let event: EventViewModel
  /// Whether the post has words of its own under the author's name.
  let hasText: Bool
  let layout: EventViewLayout
  var replyParent: NostrEventReference? = nil
  let displayName: String
  let profileAvatarURL: URL?
  let isAuthorNIP05Verified: Bool
  let reposterDisplayName: String
  let reposterAvatarURL: URL?
  let isReposterNIP05Verified: Bool
  let updatesTimestampPeriodically: Bool
  /// Off where the post shows its whole date below the text instead.
  var showsHeaderTime = true
  let navigateToProfile: () -> Void
  let navigateToReposterProfile: (() -> Void)?
  var appliesVerticalPadding = true
  var attribution: PostAttribution? = nil
  var followAuthor: (() -> Void)? = nil
  var isPublishingFollow = false
  @ViewBuilder let headerAccessory: () -> HeaderAccessory
  @ViewBuilder let actionsMenu: () -> ActionsMenu
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if let attribution {
        PostAttributionHeader(attribution: attribution) {
          // A repost keeps its own legend, and the menu with it.
          if event.repost == nil { actionsMenu() }
        }
      }
      repostLegend
      if event.unresolvedRepostReference != nil || event.repostedArticle != nil || event.repostedAddress != nil {
        content()
      } else if let replyParent {
        replyConversation(with: replyParent)
      } else {
        eventLayout
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, appliesVerticalPadding ? EventCardLayoutMetrics.cardVerticalPadding : 0)
  }

  private var usesCompactReplyAvatar: Bool { replyParent != nil }

  private func replyConversation(with parent: NostrEventReference) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      EventReferencePreview(
        reference: parent,
        sourceEventID: event.id,
        missingTitle: "Replied note not found.",
        unloadableTitle: "Couldn’t load the replied note.",
        unavailableTitle: "Replied note unavailable.",
        loadingTitle: "Loading replied note",
        accessibilityNoun: "replied note",
        role: .replyParent
      )
      eventLayout
        .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
        .overlay(alignment: .topLeading) { ReplyThreadElbow.line }
    }
  }

  private var avatarMetrics: EventCardLayoutMetrics.AvatarMetrics {
    EventCardLayoutMetrics.avatarMetrics(for: layout, usesCompactReply: usesCompactReplyAvatar)
  }

  @ViewBuilder
  private var eventLayout: some View {
    switch layout {
    case .standard, .threadReply:
      HStack(alignment: .top, spacing: avatarMetrics.contentSpacing) {
        avatarButton

        // The name sits closer to the text than the text's own blocks do.
        VStack(alignment: .leading, spacing: EventCardLayoutMetrics.headerSpacing) {
          // With no text, the name stands beside the middle of the avatar, so
          // that whatever the post shows starts below it. A carousel scrolls
          // over that column.
          authorHeader
            .frame(minHeight: hasText ? nil : avatarMetrics.frameHeight)
          VStack(alignment: .leading, spacing: EventCardLayoutMetrics.contentSpacing) {
            content()
          }
          .environment(
            \.carouselRowInset, avatarMetrics.columnWidth + avatarMetrics.contentSpacing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

    case .threadFocus:
      VStack(alignment: .leading, spacing: EventCardLayoutMetrics.focusedContentSpacing) {
        HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
          avatarButton
          authorHeader
        }

        content()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder
  private var avatarButton: some View {
    if let followAuthor {
      Menu {
        Button(action: followAuthor) {
          Label("Follow", systemImage: "plus.circle")
        }
        .disabled(isPublishingFollow)

        Button(action: navigateToProfile) {
          Label("Visit profile", systemImage: "person")
        }
      } label: {
        avatarLabel
          .overlay(alignment: .bottomTrailing) {
            Group {
              if isPublishingFollow {
                ProgressView()
                  .controlSize(.mini)
                  .frame(width: 17, height: 17)
                  .background(Color(uiColor: .systemBackground), in: Circle())
              } else {
                AvatarCornerSymbolBadge(systemImage: "plus.circle.fill", size: 17)
              }
            }
            .frame(width: 17, height: 17)
            .accessibilityHidden(true)
          }
      }
      .menuIndicator(.hidden)
      .buttonStyle(.plain)
      .accessibilityLabel("Actions for \(displayName)")
    } else {
      Button(action: navigateToProfile) { avatarLabel }
        .buttonStyle(.plain)
        .accessibilityLabel("Profile")
    }
  }

  private var avatarLabel: some View {
    ZStack {
      Circle().fill(Color.primary.opacity(0.001))
      AvatarView(publicKey: event.pubkey, url: profileAvatarURL, size: avatarMetrics.size)
        .allowsHitTesting(false)
    }
    .frame(width: avatarMetrics.columnWidth, height: avatarMetrics.frameHeight)
    .contentShape(Rectangle())
  }

  private var authorHeader: some View {
    HStack(alignment: .top, spacing: 8) {
      Button(action: navigateToProfile) {
        HStack(spacing: 6) {
          Text(displayName)
            .font(.subheadline.weight(.semibold))
            .foregroundColor(.primary)
            .lineLimit(1)

          if isAuthorNIP05Verified {
            Image(systemName: "checkmark.seal.fill")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.tint)
              .accessibilityLabel("Verified NIP-05")
          }

          if showsHeaderTime {
            EventPublicationTimeView(
              date: event.createdAt,
              updatesPeriodically: updatesTimestampPeriodically
            )
          }
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Spacer(minLength: 8)

      HStack(alignment: .center, spacing: 2) {
        headerAccessory()

        if event.repost == nil, attribution == nil {
          actionsMenu()
        }
      }
      // Beside the avatar, the header is one text line tall: the 32 pt menu
      // overflows it instead of pushing the text down.
      .frame(height: layout == .threadFocus ? nil : 18)
      .layoutPriority(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private var repostLegend: some View {
    if let repost = event.repost {
      HStack(spacing: 8) {
        if let navigateToReposterProfile {
          Button(action: navigateToReposterProfile) {
            repostLegendContent(repost)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(repostAccessibilityLabel(repost))
          .accessibilityHint("Opens the reposter's profile")
        } else {
          repostLegendContent(repost)
            .accessibilityLabel(repostAccessibilityLabel(repost))
        }

        Spacer(minLength: 0)
        actionsMenu()
          .frame(height: 18)
          .layoutPriority(1)
      }
    }
  }

  private func repostAccessibilityLabel(_ repost: FeedRepost) -> String {
    let name = isReposterNIP05Verified ? "\(reposterDisplayName), verified NIP-05" : reposterDisplayName
    return "\(name) reposted this, \(EventDateFormatting.fullDateFormatter.string(from: repost.createdAt))"
  }

  private func repostLegendContent(_ repost: FeedRepost) -> some View {
    EventAttributionLegend(
      attribution: PostAttribution(
        mark: .symbol("arrow.2.squarepath"),
        publicKey: repost.publicKey,
        avatarURL: reposterAvatarURL,
        displayName: reposterDisplayName,
        isVerified: isReposterNIP05Verified,
        action: "reposted this",
        date: repost.createdAt
      ),
      updatesPeriodically: updatesTimestampPeriodically
    )
  }
}

enum EventTextExpansionPolicy {
  /// The line limit for a collapsed post: `maximum`, or fewer when the last
  /// lines it would show are the blank ones between paragraphs.
  static func collapsedLineLimit(
    for text: String, width: CGFloat, font: UIFont, maximum: Int
  ) -> Int {
    guard width > 0, maximum > 0, text.contains("\n\n") else { return maximum }
    let storage = NSTextStorage(string: text, attributes: [.font: font])
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
    container.lineFragmentPadding = 0
    // Only the collapsed excerpt matters. Asking an unlimited container for
    // its glyph range would lay out the entire note before enumeration stops.
    container.maximumNumberOfLines = maximum
    container.lineBreakMode = .byWordWrapping
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)

    var isBlank: [Bool] = []
    layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) {
      _, _, _, glyphs, stop in
      let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
      let line = (text as NSString).substring(with: range)
      isBlank.append(line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      stop.pointee = ObjCBool(isBlank.count >= maximum)
    }

    guard isBlank.count >= maximum else { return maximum }
    var limit = maximum
    while limit > 1, isBlank[limit - 1] { limit -= 1 }
    return limit
  }

  static func isTruncated(fullHeight: CGFloat, collapsedHeight: CGFloat) -> Bool {
    fullHeight > collapsedHeight + 0.5
  }
}

private struct EventTextOverflowHeightPreferenceKey: PreferenceKey {
  static var defaultValue: CGFloat = 0

  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

private struct EventTextCollapsedHeightPreferenceKey: PreferenceKey {
  static var defaultValue: CGFloat = 0

  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

/// At most one line beyond the collapsed excerpt. SwiftUI measures the same
/// attributed text and typography as the visible note, without laying out a
/// second, unlimited copy just to decide whether Read More is needed.
struct EventTextOverflowProbe: View {
  let content: AttributedString
  let collapsedLineLimit: Int

  var body: some View {
    Text(content)
      .font(.body)
      .lineSpacing(3)
      .lineLimit(collapsedLineLimit + 1)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct ExpandableEventText: View {
  private static let collapsedLineLimit = 8

  let content: AttributedString
  @Binding var isExpanded: Bool
  @State private var overflowHeight: CGFloat = 0
  @State private var collapsedHeight: CGFloat = 0
  @State private var textWidth: CGFloat = 0
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  private var visibleLineLimit: Int {
    EventTextExpansionPolicy.collapsedLineLimit(
      for: String(content.characters),
      width: textWidth,
      font: .preferredFont(forTextStyle: .body),
      maximum: Self.collapsedLineLimit
    )
  }

  private var canToggleExpansion: Bool {
    // Keep Show Less available while an expanded note is remeasured, for
    // example after rotation or a Dynamic Type change.
    isExpanded || collapsedHeight > 0 && EventTextExpansionPolicy.isTruncated(
      fullHeight: overflowHeight,
      collapsedHeight: collapsedHeight
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: EventCardLayoutMetrics.contentSpacing) {
      Text(content)
        .font(.body)
        .lineSpacing(3)
        .lineLimit(isExpanded ? nil : visibleLineLimit)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visibleHeightReader)
        .background(overflowMeasurement)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }

      if canToggleExpansion {
        Button {
          withAnimation(.easeOut(duration: 0.16)) {
            isExpanded.toggle()
          }
        } label: {
          Text(isExpanded ? "Show Less" : "Read More")
        }
        .buttonStyle(.expandText)
        .accessibilityLabel(isExpanded ? "Collapse post" : "Read full post")
      }
    }
    .onPreferenceChange(EventTextOverflowHeightPreferenceKey.self) { overflowHeight = $0 }
    .onPreferenceChange(EventTextCollapsedHeightPreferenceKey.self) { height in
      guard !isExpanded else { return }
      collapsedHeight = height
    }
  }

  private var visibleHeightReader: some View {
    GeometryReader { proxy in
      Color.clear.preference(
        key: EventTextCollapsedHeightPreferenceKey.self,
        value: proxy.size.height
      )
    }
  }

  private var overflowMeasurement: some View {
    EventTextOverflowProbe(content: content, collapsedLineLimit: Self.collapsedLineLimit)
      .background(
        GeometryReader { proxy in
          Color.clear.preference(
            key: EventTextOverflowHeightPreferenceKey.self,
            value: proxy.size.height
          )
        }
      )
      .hidden()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

struct FeedProfileSnapshot: Hashable {
  let name: String
  let avatarURL: URL?
  let isNIP05Verified: Bool

  init(profile: RUserProfile) {
    self.name = profile.name
    self.avatarURL = profile.avatarUrl
    self.isNIP05Verified = profile.verifiedNIP05 != nil
  }
}

/// How a feed note is laid out: the card of a list, or a full page of the
/// Search reel, where the video fills the page and the same actions stand in a
/// column on the right.
enum FeedEventStyle: Equatable {
  case card
  /// `insets` are the safe-area insets of the page, which runs edge to edge.
  case reel(insets: EdgeInsets)
}

/// Whether an action's count sits beside its icon (cards) or under it (reels).
enum EventActionLabelAxis {
  case horizontal
  case vertical
}

private struct EventActionLabelAxisKey: EnvironmentKey {
  static let defaultValue = EventActionLabelAxis.horizontal
}

extension EnvironmentValues {
  var eventActionLabelAxis: EventActionLabelAxis {
    get { self[EventActionLabelAxisKey.self] }
    set { self[EventActionLabelAxisKey.self] = newValue }
  }
}

extension FeedEventSupplement {
  /// The same supplement with a like count that is at least `count`, for a
  /// screen that knows more likes than the cache (the Search reel).
  func withLikeCount(atLeast count: Int) -> FeedEventSupplement {
    guard count > likeCount else { return self }
    var copy = FeedEventSupplement(
      authorProfile: authorProfile,
      reposterProfile: reposterProfile,
      mentionProfileNames: mentionProfileNames,
      likeCount: count,
      commentCount: commentCount,
      repostCount: repostCount,
      zapCount: zapCount,
      zapAmountMillisatoshis: zapAmountMillisatoshis,
      zapSenders: zapSenders,
      isLikedBySelectedKey: isLikedBySelectedKey,
      isCommentedBySelectedKey: isCommentedBySelectedKey,
      isRepostedBySelectedKey: isRepostedBySelectedKey,
      isZappedBySelectedKey: isZappedBySelectedKey
    )
    copy.replyParentProfile = replyParentProfile
    return copy
  }
}

struct FeedEventSupplement: Hashable {
  let authorProfile: FeedProfileSnapshot?
  let reposterProfile: FeedProfileSnapshot?
  let mentionProfileNames: [String: String]
  let likeCount: Int
  let commentCount: Int
  let repostCount: Int
  let zapCount: Int
  let zapAmountMillisatoshis: Int64
  let zapSenders: [ZapSenderSummary]
  let isLikedBySelectedKey: Bool
  let isCommentedBySelectedKey: Bool
  let isRepostedBySelectedKey: Bool
  let isZappedBySelectedKey: Bool
  /// The author of the note this one answers, when the row says so.
  var replyParentProfile: FeedProfileSnapshot? = nil
}

struct ZapSenderSummary: Hashable, Identifiable {
  let publicKey: String
  let isAnonymous: Bool
  let zapCount: Int
  let amountSatoshis: Int
  let profile: FeedProfileSnapshot?

  var id: String {
    isAnonymous ? "anonymous" : publicKey
  }

  var displayName: String {
    if isAnonymous {
      return "Anonymous"
    }
    if let name = profile?.name, name.isValidName() {
      return name
    }
    return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8)
  }

  static func make(
    totals: [ZapSenderTotals],
    profiles: [String: RUserProfile]
  ) -> [ZapSenderSummary] {
    totals.map { total in
      ZapSenderSummary(
        publicKey: total.publicKey,
        isAnonymous: total.isAnonymous,
        zapCount: total.zapCount,
        amountSatoshis: total.amountSatoshis,
        profile: total.isAnonymous ? nil : profiles[total.publicKey].map(FeedProfileSnapshot.init)
      )
    }
  }
}

struct FeedEventView: View, Equatable {
  private static let mediaAspectRatio = EventMediaLayout.fallbackAspectRatio

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @EnvironmentObject private var eventPresenter: FeedEventPresenter
  @Environment(\.modelContext) private var modelContext

  let event: EventViewModel
  let supplement: FeedEventSupplement?
  let allowsFollow: Bool
  let isFollowedByViewer: Bool
  let style: FeedEventStyle
  let attribution: PostAttribution?
  var onInteractionRequiresKey: (() -> Void)?
  private let onResolvedRepost: ((FeedItem) -> Void)?
  private let initialPresentation: EventPresentationModel
  private let initialPages: PostTextPages
  @Environment(ExpandedPosts.self) private var screenExpansion: ExpandedPosts?
  @State private var ownExpansion = ExpandedPosts()
  private var expansion: ExpandedPosts { screenExpansion ?? ownExpansion }
  private var pages: PostTextPages { expansion.pages(for: event.id) ?? initialPages }
  private var presentation: EventPresentationModel {
    pages.presentation(for: event.id) ?? initialPresentation
  }

  @State private var isPublishingFollow = false
  /// A finger is on the reel's progress bar; its footer steps aside.
  @State private var isScrubbingReel = false
  @State private var justFollowedAuthor = false
  @State private var isPublishingReport = false
  @State private var isPublishingReaction = false
  @State private var isPublishingRepost = false
  @State private var deletionTarget: NostrEventReference?
  @State private var pendingReactionEventID: String?
  @State private var isRemovingReaction = false
  @State private var pendingRepostEventID: String?
  @State private var zapSenderProfileRevision = 0
  @State private var likePopID = UUID()
  @State private var isBlurred = true
  @State private var loadedAttachmentURLs = Set<String>()
  /// Natural shapes (width over height, not clamped) that pictures reported.
  @State private var loadedMediaAspectRatios: [URL: CGFloat] = [:]
  /// The natural shape of each picture as the last layout of this row used it.
  /// A plain reference on purpose: recording into it never invalidates the view,
  /// so a picture can report its size while SwiftUI is still updating the row.
  @State private var renderedMediaShapes = EventRenderedMediaShapes()
  @State private var hasRevealedContentWarning = false

  init(
    feedItem: FeedItem,
    supplement: FeedEventSupplement? = nil,
    allowsFollow: Bool = false,
    isFollowedByViewer: Bool = false,
    style: FeedEventStyle = .card,
    attribution: PostAttribution? = nil,
    onInteractionRequiresKey: (() -> Void)? = nil,
    onResolvedRepost: ((FeedItem) -> Void)? = nil
  ) {
    self.event = EventViewModel(feedItem: feedItem)
    self.supplement = supplement
    self.allowsFollow = allowsFollow
    self.isFollowedByViewer = isFollowedByViewer
    self.style = style
    self.attribution = attribution
    self.onInteractionRequiresKey = onInteractionRequiresKey
    self.onResolvedRepost = onResolvedRepost
    let preparedPages = PostTextPages(event: event)
    self.initialPages = preparedPages
    self.initialPresentation = preparedPages.presentation(for: event.id)
      ?? EventRenderCache.shared.rendered(for: event)
  }

  static func == (lhs: FeedEventView, rhs: FeedEventView) -> Bool {
    lhs.event == rhs.event
      && lhs.supplement == rhs.supplement
      && lhs.allowsFollow == rhs.allowsFollow
      && lhs.isFollowedByViewer == rhs.isFollowedByViewer
      && lhs.style == rhs.style
      && lhs.attribution == rhs.attribution
      && (lhs.onResolvedRepost == nil) == (rhs.onResolvedRepost == nil)
  }

  var body: some View {
    Group {
      switch style {
      case .card:
        cardSurface
      case .reel(let insets):
        reelSurface(insets: insets)
      }
    }
    .onAppear {
      resetBlurState()
    }
    .onChange(of: coordinator.blurredImages) { _, _ in
      resetBlurState()
    }
    .onChange(of: isLiked) { _, newValue in
      if newValue {
        pendingReactionEventID = nil
      } else {
        isRemovingReaction = false
      }
    }
    .onChange(of: isReposted) { _, newValue in
      guard newValue else { return }
      pendingRepostEventID = nil
    }
    .onChange(of: selectedPublicKeyHex) { _, _ in
      justFollowedAuthor = false
      pendingReactionEventID = nil
      isRemovingReaction = false
      isPublishingReaction = false
    }
    .onChange(of: isFollowedByViewer) { _, _ in
      justFollowedAuthor = false
    }
    .onChange(of: event.id) { _, _ in
      justFollowedAuthor = false
      pendingReactionEventID = nil
      isRemovingReaction = false
      isPublishingReaction = false
      hasRevealedContentWarning = false
    }
    .modifier(EventExpiration(deadline: event.expiresAt))
    .modifier(PostDeletionConfirmation(target: $deletionTarget))
  }

  private var contentPresentationDecision: ContentPresentationDecision {
    event.contentPresentation(
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
        && !hasRevealedContentWarning
    )
  }

  /// A reel page centers its action column. Read from the style, not from the
  /// environment: the column's axis is set below this view, not above it.
  private var isReelStyle: Bool {
    if case .reel = style { return true }
    return false
  }

  private var cardSurface: some View {
    let parent = event.replyParentReference
    return EventCardSurface(
      event: event,
      hasText: presentation.hasText,
      layout: .standard,
      replyParent: parent,
      displayName: displayName,
      profileAvatarURL: profileAvatarURL,
      isAuthorNIP05Verified: isAuthorNIP05Verified,
      reposterDisplayName: reposterDisplayName,
      reposterAvatarURL: reposterAvatarURL,
      isReposterNIP05Verified: isReposterNIP05Verified,
      updatesTimestampPeriodically: false,
      navigateToProfile: navigateToProfile,
      navigateToReposterProfile: navigateToReposterProfile,
      appliesVerticalPadding: parent == nil || event.repost != nil || attribution != nil,
      attribution: attribution,
      followAuthor: showsAvatarFollowMenu ? followAuthor : nil,
      isPublishingFollow: isPublishingFollow,
      headerAccessory: { EmptyView() },
      actionsMenu: {
        eventActionsMenu
      },
      content: {
        if parent == nil, let context = event.replyContext {
          EventReplyContextLine(context: context, parentName: supplement?.replyParentProfile?.name)
        }
        eventContentAndActions
      }
    )
  }

  // MARK: Reel

  /// A page of the Search reel: the video is centered edge to edge,
  /// the author and two lines of text sit at the bottom, and the feed's own
  /// actions stand in a column on the right, so publishing, safety and reports
  /// behave exactly as on the card.
  private func reelSurface(insets: EdgeInsets) -> some View {
    ZStack(alignment: .bottom) {
      Color.black

      switch contentPresentationDecision {
      case .display:
        reelMedia(insets: insets)

        VideoReelFooter(insets: insets) {
          reelAuthor
        } caption: {
          reelCaption
        } actions: {
          reelActions
        }
        .opacity(isScrubbingReel ? 0 : 1)
        .allowsHitTesting(!isScrubbingReel)
        .accessibilityHidden(isScrubbingReel)
        .animation(.easeOut(duration: 0.15), value: isScrubbingReel)

      case .sensitiveUnavailable:
        sensitiveContentUnavailableView
          .padding(24)
          .frame(maxHeight: .infinity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .environment(\.colorScheme, .dark)
  }

  @ViewBuilder
  private func reelMedia(insets: EdgeInsets) -> some View {
    if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        EventReelVideo(
          url: videoUrl, insets: insets, aspectRatioHint: presentation.aspectRatio(for: videoUrl),
          onScrubbingChange: { isScrubbingReel = $0 })
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
          .padding(24)
          .frame(maxHeight: .infinity)
          .overlay(alignment: .bottom) { VideoReelShade() }
      }
    } else {
      mediaContent
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) { VideoReelShade() }
    }
  }

  private var reelAuthor: some View {
    Button(action: navigateToProfile) {
      HStack(spacing: 10) {
        AvatarView(publicKey: event.pubkey, url: profileAvatarURL, size: VideoReelFooterMetrics.avatarSize)

        Text(displayName)
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)

        if isAuthorNIP05Verified {
          Image(systemName: "checkmark.seal.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tint)
            .accessibilityLabel("Verified NIP-05")
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the profile")
  }

  @ViewBuilder
  private var reelCaption: some View {
    if let content = reelCaptionContent,
      !content.characters.isEmpty
    {
      Button(action: navigateToOriginalPost) {
        Text(
          NostrInlineText.resolvingProfileMentions(
            in: content,
            displayNamesByPublicKey: supplement?.mentionProfileNames ?? [:]
          )
        )
        .font(.subheadline)
        .lineLimit(2)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityHint("Opens the post")
    }
  }

  private var reelCaptionContent: AttributedString? {
    if case .video(let video) = event.typedContent {
      return EventRenderCache.shared.videoCaption(id: event.id, video: video)
    }
    return presentation.contentWithoutImageLinks ?? presentation.contentFormatted
  }

  private var reelActions: some View {
    VStack(spacing: 10) {
      reactionControl
      commentControl
      repostControl
      if zapCount > 0 {
        zapReceiptIndicator
      }
      shareControl
      eventActionsMenu
    }
    .environment(\.eventActionLabelAxis, .vertical)
  }

  private var reportMenu: some View {
    Menu {
      if ModerationConfiguration.current.isConfigured {
        NavigationLink("Report to a", value: AppNavigation.Route.safetyReport(
          target: .event(id: event.id, authorPublicKey: event.pubkey), threadTarget: event.threadTarget
        ))
      }
      if let reportURL = AppSafetyContact.reportURL(
        target: .event(id: event.id, authorPublicKey: event.pubkey)
      ) {
        Link(destination: reportURL) {
          Label("Email Safety Support", systemImage: "envelope")
        }
      }

      Section(
        ModerationConfiguration.current.isConfigured
          ? "Public Nostr Report. The post is hidden immediately. Your signed report is sent to your active relays and to a's safety team."
          : "Public Nostr Report. The post is hidden immediately. When signing is available, the report is published to your active relays."
      ) {
        Button(NIP56.ReportType.nudity.title, role: .destructive) {
          publishReport(type: .nudity)
        }
        Button(sensitiveReportTitle, role: .destructive) {
          publishReport(
            type: event.isSensitiveContent ? .nudity : .other,
            note: sensitiveReportNote
          )
        }
        Button(NIP56.ReportType.spam.title, role: .destructive) {
          publishReport(type: .spam)
        }
        Button(NIP56.ReportType.illegal.title, role: .destructive) {
          publishReport(type: .illegal)
        }
        Button(NIP56.ReportType.malware.title, role: .destructive) {
          publishReport(type: .malware)
        }
        Button(NIP56.ReportType.impersonation.title, role: .destructive) {
          publishReport(type: .impersonation)
        }
        Button(NIP56.ReportType.profanity.title, role: .destructive) {
          publishReport(type: .profanity)
        }
        Button(NIP56.ReportType.other.title, role: .destructive) {
          publishReport(type: .other)
        }
      }
    } label: {
      Label("Report", systemImage: "exclamationmark.bubble")
    }
  }

  private func requestKey() {
    keyManager.requestSigningKey {
      if let onInteractionRequiresKey {
        onInteractionRequiresKey()
      } else {
        eventPresenter.sheet = .keyGenerator
      }
    }
  }

  private func openQuoteComposer() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    eventPresenter.sheet = .quote(
      QuoteComposerContext(
        event: event,
        authorDisplayName: displayName,
        authorAvatarURL: profileAvatarURL
      )
    )
  }

  @ViewBuilder
  private var eventContentAndActions: some View {
    if let reference = event.unresolvedRepostReference,
      let repostEventID = event.repost?.eventId
    {
      EventReferencePreview(
        reference: reference,
        sourceEventID: repostEventID,
        missingTitle: "Reposted note not found.",
        unloadableTitle: "Couldn’t load the reposted note.",
        unavailableTitle: "Reposted note unavailable.",
        loadingTitle: "Loading reposted note",
        accessibilityNoun: "reposted note",
        role: .repostOriginal,
        onResolvedOriginal: { item in
          nostrData.announceResolvedRepost(eventID: repostEventID, with: item)
          onResolvedRepost?(item)
        }
      )
    } else {
      switch contentPresentationDecision {
      case .display:
        if let article = event.repostedArticle {
          RepostedArticlePreview(
            article: article, actionableVersion: repostedArticleVersion, showsActions: true)
            .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
        } else if let address = event.repostedAddress {
          AddressableReferencePreview(address: address)
            .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
        } else {
          originalPostContent
          eventFooter
        }
      case .sensitiveUnavailable:
        sensitiveContentUnavailableView
      }
    }
  }

  private var sensitiveContentUnavailableView: some View {
    SensitiveContentUnavailableView(
      reason: event.sensitiveContentLabel,
      onViewAnyway: event.canRevealContentWarning
        ? { hasRevealedContentWarning = true }
        : nil
    )
  }

  private var repostedArticleVersion: ReferencedArticle? {
    guard case .version(let reference, let article) = event.repostedArticle else { return nil }
    return ReferencedArticle(
      reference: reference, article: article, tags: event.tags, createdAt: event.createdAt)
  }

  private var originalPostContent: some View {
    VStack(alignment: .leading, spacing: 8) {
      VStack(alignment: .leading, spacing: 8) {
        if event.usesPagedText || presentation.hasText {
          PostBodyText(
            event: event,
            content: event.usesPagedText ? nil : presentation.contentWithoutImageLinks ?? presentation.contentFormatted,
            names: supplement?.mentionProfileNames ?? [:], initialPages: initialPages, expansion: expansion
          )
        }

        EventEmbeddedReferences(
          presentation: presentation,
          sourceEventID: event.id
        )

        TypedPostBody(
          content: event.typedContent,
          sourceEventID: event.id
        )
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .onTapGesture(perform: navigateToOriginalPost)

      TypedPostInteraction(content: event.typedContent)

      if let soundCloud = presentation.soundCloud {
        SoundCloudEventPlayer(embed: soundCloud)
      }

      mediaContent
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityAction(named: "Open post", navigateToOriginalPost)
  }

  private var profileAvatarURL: URL? {
    supplement?.authorProfile?.avatarURL ?? event.profileAvatarURL
  }

  private var displayName: String {
    let name = supplement?.authorProfile?.name ?? event.profileName ?? ""
    return name.isValidName()
      ? name : (bech32_pubkey(event.pubkey) ?? event.pubkey).accordionString(index: 8)
  }

  private var isAuthorNIP05Verified: Bool {
    supplement?.authorProfile?.isNIP05Verified ?? false
  }

  private var reposterAvatarURL: URL? {
    supplement?.reposterProfile?.avatarURL
  }

  private var reposterDisplayName: String {
    let name = supplement?.reposterProfile?.name ?? ""
    if name.isValidName() {
      return name
    }

    guard let publicKey = event.repost?.publicKey else {
      return "Someone"
    }

    return bech32_pubkey(publicKey)?.accordionString(index: 8)
      ?? publicKey.accordionString(index: 8)
  }

  private var isReposterNIP05Verified: Bool {
    supplement?.reposterProfile?.isNIP05Verified ?? false
  }

  private var selectedPublicKeyHex: String? {
    keyManager.selectedPublicKeyHex
  }

  private var isLiked: Bool {
    supplement?.isLikedBySelectedKey ?? false
  }

  private var isVisuallyLiked: Bool {
    EventReactionAction.isVisuallyLiked(
      isLiked: isLiked,
      pendingReactionEventID: pendingReactionEventID,
      isRemovingReaction: isRemovingReaction
    )
  }

  private var isReposted: Bool {
    supplement?.isRepostedBySelectedKey ?? false
  }

  private var isVisuallyReposted: Bool {
    isReposted || pendingRepostEventID != nil
  }

  private var isCommentedByCurrentUser: Bool {
    supplement?.isCommentedBySelectedKey ?? false
  }

  private var isZappedByCurrentUser: Bool {
    supplement?.isZappedBySelectedKey ?? false
  }

  private var likeCount: Int {
    EventReactionAction.likeCount(
      baseCount: supplement?.likeCount ?? 0,
      isLiked: isLiked,
      hasSelectedKey: selectedPublicKeyHex != nil,
      pendingReactionEventID: pendingReactionEventID,
      isRemovingReaction: isRemovingReaction
    )
  }

  private var commentCount: Int {
    supplement?.commentCount ?? 0
  }

  private var repostCount: Int {
    let baseCount = supplement?.repostCount ?? 0
    guard pendingRepostEventID != nil,
      selectedPublicKeyHex != nil,
      !isReposted
    else {
      return baseCount
    }

    return baseCount + 1
  }

  private var zapCount: Int {
    supplement?.zapCount ?? 0
  }

  private var zapAmountSatoshis: Int {
    let sats = max(0, (supplement?.zapAmountMillisatoshis ?? 0) / 1_000)
    return Int(min(sats, Int64(Int.max)))
  }

  private var zapSenders: [ZapSenderSummary] {
    supplement?.zapSenders ?? []
  }

  private func openZappersSheet() {
    eventPresenter.sheet = .zappers(eventID: event.id, senders: zapSenders)
  }

  private func navigateToProfile() {
    navigation.push(.profile(publicKey: event.pubkey))
  }

  private func navigateToReposterProfile() {
    guard let publicKey = event.repost?.publicKey else { return }
    navigation.push(.profile(publicKey: publicKey))
  }

  private func navigateToOriginalPost() {
    // From a reel page the post's own screen continues the same video, on the
    // same frame, playing or paused as it was.
    if isReelStyle, let videoUrl = presentation.videoUrl {
      EventVideoSessionStore.shared.handOff(videoUrl)
    }
    navigation.push(.thread(target: event.threadTarget))
  }

  @ViewBuilder
  private var eventFooter: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: EventActionMetrics.rowSpacing) {
        reactionControl
        commentControl
        repostControl
        if zapCount > 0 {
          zapReceiptIndicator
        }
        shareControl
        Spacer(minLength: 0)
      }
      // The row is taller than its icons so it is easy to tap. As the last
      // line of a card, that slack must not add to the space below it.
      .padding(.bottom, zapSenders.isEmpty ? -EventActionMetrics.rowSlack : 0)

      if !zapSenders.isEmpty {
        Button(action: openZappersSheet) {
          ZapSenderStack(senders: zapSenders)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows everyone who zapped this post")
      }
    }
  }

  @ViewBuilder
  private var reactionControl: some View {
    Button {
      toggleLike()
    } label: {
      LikeControlLabel(
        isLiked: isVisuallyLiked,
        isPublishing: isPublishingReaction,
        popID: likePopID,
        count: likeCount
      )
    }
    .buttonStyle(ReactionButtonStyle())
    .disabled(isPublishingReaction)
    .accessibilityLabel(isVisuallyLiked ? "Liked" : "Like")
    .accessibilityValue("\(likeCount) likes")
  }

  @ViewBuilder
  private var commentControl: some View {
    Button(action: navigateToOriginalPost) {
      EventCountIconLabel(
        systemImage: "bubble.left",
        activeSystemImage: "bubble.left",
        count: commentCount,
        isActive: false,
        activeColor: .primary
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel(isCommentedByCurrentUser ? "Commented" : "Comments")
    .accessibilityValue("\(commentCount) comments")
  }

  @ViewBuilder
  private var repostControl: some View {
    Menu {
      Button {
        publishRepost()
      } label: {
        Label("Repost", systemImage: "arrow.2.squarepath")
      }
      .disabled(isReposted)

      Button {
        openQuoteComposer()
      } label: {
        Label("Quote", systemImage: "square.and.pencil")
      }
    } label: {
      EventCountIconLabel(
        systemImage: "arrow.2.squarepath",
        activeSystemImage: "arrow.2.squarepath",
        count: repostCount,
        isActive: false,
        activeColor: .primary,
        showsCheck: isVisuallyReposted
      )
    }
    .buttonStyle(.plain)
    .disabled(isPublishingRepost)
    .accessibilityLabel(isVisuallyReposted ? "Reposted" : "Repost")
    .accessibilityValue("\(repostCount) reposts")
  }

  private var zapReceiptIndicator: some View {
    Button(action: openZappersSheet) {
      EventCountIconLabel(
        systemImage: "bolt",
        activeSystemImage: "bolt.fill",
        count: zapAmountSatoshis,
        isActive: isZappedByCurrentUser,
        activeColor: .orange
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Zaps received")
    .accessibilityValue("\(zapAmountSatoshis) satoshis in \(zapCount) zaps")
    .accessibilityHint("Shows everyone who zapped this post")
  }

  @ViewBuilder
  private var shareControl: some View {
    Button(action: openShareSheet) {
      EventShareIconLabel()
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Share")
  }

  @ViewBuilder
  private var eventActionsMenu: some View {
    if let repost = event.repost {
      RepostOverflowMenu(
        repost: repost,
        original: event.originalReference,
        article: event.repostedArticle,
        address: event.repostedAddress,
        hasOriginalActions: event.unresolvedRepostReference == nil
          && event.repostedArticle == nil
          && event.repostedAddress == nil
          && contentPresentationDecision == .display,
        onDelete: keyManager.canSignWithSelectedIdentity && NIP09.canDelete(repost.reference, as: selectedPublicKeyHex)
          ? { deletionTarget = $0 } : nil
      ) {
        eventActionItems
      }
    } else {
      Menu {
        eventActionItems
      } label: {
        Group {
          if isPublishingReport {
            ProgressView()
              .controlSize(.small)
          } else {
            EventOverflowIcon()
          }
        }
        .foregroundColor(.primary)
        .frame(width: 32, height: 32)
        .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .disabled(isPublishingReport)
      .accessibilityLabel("More")
    }
  }

  @ViewBuilder
  private var eventActionItems: some View {
    if !navigation.isShowingProfile(event.pubkey) {
      Button {
        navigateToProfile()
      } label: {
        Label("Open Profile", systemImage: "person.crop.circle")
      }
    }

    Button {
      copyEventContent()
    } label: {
      Label("Copy Content", systemImage: "doc.on.doc")
    }

    CopyEventIdentifierMenu(event: event)

    Button {
      copyUserPublicKey()
    } label: {
      Label("Copy npub", systemImage: "key.horizontal")
    }

    Button {
      copyProfileURL()
    } label: {
      Label("Copy Profile Link", systemImage: "link")
    }

    Button {
      navigation.push(.qr(publicKey: event.pubkey))
    } label: {
      Label("QR Code", systemImage: "qrcode")
    }

    BugReportLink(postID: event.id)

    Divider()

    if keyManager.canSignWithSelectedIdentity && NIP09.canDelete(event.eventReference, as: selectedPublicKeyHex) {
      Button(role: .destructive) {
        deletionTarget = event.eventReference
      } label: {
        Label("Delete Post", systemImage: "trash")
      }
    }

    Button {
      contentSafety.hideEvent(event.id)
      EfimerousManager.shared.showMessage("Post hidden")
    } label: {
      Label("Hide Post", systemImage: "eye.slash")
    }

    if event.pubkey != selectedPublicKeyHex {
      Button(role: .destructive) {
        blockEventAuthor()
      } label: {
        Label("Block Account", systemImage: "hand.raised")
      }
    }

    reportMenu
  }

  @ViewBuilder
  private var mediaContent: some View {
    if let youTube = presentation.youTube {
      YouTubeEventPlayer(embed: youTube)
    }

    if let linkPreview = presentation.linkPreview {
      LinkPreviewCard(descriptor: linkPreview)
    }

    if let inlineImage = presentation.inlineImage {
      EventDecodedImageAttachment(image: inlineImage, isBlurred: $isBlurred)
    }

    if presentation.mediaItems.count > 1 {
      mediaCarousel
    } else if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        videoView(for: videoUrl)
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else if let imageUrl = presentation.imageUrls.first {
      if shouldLoadAttachment(imageUrl) {
        imageView(for: imageUrl)
      } else {
        attachmentPlaceholder(for: [imageUrl])
      }
    }
  }

  @ViewBuilder
  private var mediaCarousel: some View {
    let items = presentation.mediaItems
    if items.map(\.url).allSatisfy(shouldLoadAttachment) {
      EventMediaCarousel(
        items: items,
        aspectRatio: { mediaAspectRatio(for: $0.url) }
      ) { item in
        switch item {
        case .image(let url):
          imageView(for: url, fillsFrame: true)
        case .video(let url):
          videoView(for: url, fillsFrame: true)
        }
      }
    } else {
      attachmentPlaceholder(
        for: items.map(\.url),
        includesVideo: presentation.videoUrl != nil
      )
    }
  }

  @ViewBuilder
  private func videoView(for videoUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)

    EventMediaFrame(aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: videoUrl)) {
      EventVideoAttachment(url: videoUrl, hasYouTubeAlternative: presentation.youTube != nil) { posterSize in
        recordMediaAspectRatio(posterSize, for: videoUrl)
      } onOpenFullscreen: {
        openFullscreenMedia(mediaItem)
      }
    }
    .usingYouTubeAlternative(for: videoUrl, available: presentation.youTube != nil)
  }


  @ViewBuilder
  private func imageView(for imageUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    EventMediaFrame(
      aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: imageUrl),
      showsPlaceholder: false
    ) {
      EventImageAttachment(
        url: imageUrl, isBlurred: isBlurred,
        naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
      ) { size in
        recordMediaAspectRatio(size, for: imageUrl)
      }
      .id(imageUrl)
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  private func mediaTapGesture(for mediaItem: EventFullscreenMediaItem) -> some Gesture {
    TapGesture()
      .onEnded {
        guard contentPresentationDecision == .display else {
          return
        }

        if isBlurred {
          withAnimation(.easeOut(duration: 0.16)) {
            isBlurred = false
          }
          return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
      }
  }

  private func openFullscreenMedia(_ mediaItem: EventFullscreenMediaItem) {
    guard contentPresentationDecision == .display else {
      return
    }

    if isBlurred {
      withAnimation(.easeOut(duration: 0.16)) {
        isBlurred = false
      }
      return
    }

    mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
  }

  private var shouldBlurMediaByDefault: Bool {
    coordinator.blurredImages
  }

  private func resetBlurState() {
    isBlurred = shouldBlurMediaByDefault
  }

  private func shouldLoadAttachment(_ url: URL) -> Bool {
    guard contentPresentationDecision == .display else {
      return false
    }

    if loadedAttachmentURLs.contains(url.absoluteString) {
      return true
    }

    switch coordinator.selectedAttachmentLoadingMode {
    case .automatically:
      return true
    case .askFirst:
      return false
    }
  }

  @ViewBuilder
  private func attachmentPlaceholder(for urls: [URL], includesVideo: Bool = false) -> some View {
    EventAttachmentPlaceholder(
      count: urls.count,
      includesVideo: includesVideo,
      aspectRatio: urls.first.map(mediaAspectRatio(for:)) ?? Self.mediaAspectRatio,
      action: {
        loadAttachments(urls)
      }
    )
  }

  /// What the picture's own shape is, if this row or an earlier one learned it.
  /// Reading it for layout also notes it as drawn (see `renderedMediaShapes`).
  private func naturalMediaAspectRatio(for url: URL) -> CGFloat? {
    let ratio =
      loadedMediaAspectRatios[url]
      ?? EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    renderedMediaShapes.naturalAspectRatios[url] = ratio
    return ratio
  }

  private func mediaAspectRatio(for url: URL) -> CGFloat {
    naturalMediaAspectRatio(for: url).map(EventMediaLayout.sanitizedAspectRatio)
      ?? presentation.aspectRatio(for: url)
      ?? Self.mediaAspectRatio
  }

  private func recordMediaAspectRatio(_ size: CGSize, for url: URL) {
    guard EventMediaAspectRatioCache.shared.record(size: size, for: url) != nil,
      let natural = EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    else {
      return
    }
    // A picture that decoded before can report from a cache hit while SwiftUI is
    // still building the row, where state cannot change. The row drew this shape
    // already then, and rows built later read it from the shared cache.
    guard renderedMediaShapes.naturalAspectRatios[url] != natural,
      loadedMediaAspectRatios[url] != natural
    else {
      return
    }

    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      loadedMediaAspectRatios[url] = natural
    }
  }

  private func loadAttachments(_ urls: [URL]) {
    guard contentPresentationDecision == .display else {
      return
    }

    withAnimation(.easeOut(duration: 0.16)) {
      for url in urls {
        loadedAttachmentURLs.insert(url.absoluteString)
      }
      resetBlurState()
    }
  }

  private func openShareSheet() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    eventPresenter.sheet = .share(event: event)
  }

  private func toggleLike() {
    guard !isPublishingReaction, !isRemovingReaction else { return }

    guard keyManager.selectedPrivateKeyHex != nil,
      let author = keyManager.selectedPublicKeyHex
    else {
      requestKey()
      return
    }

    if isLiked {
      removeConfirmedLike(author: author)
      return
    }

    // A pending like has not landed in NostrEventStore yet: do not double-send
    // a second like or queue an unconfirmed deletion.
    guard pendingReactionEventID == nil else { return }

    isPublishingReaction = true
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like),
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }
      publishLike(privateKeyHex: privateKeyHex)
    }
  }

  private func publishLike(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      isPublishingReaction = false
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let reactionEvent = try EventReactionAction.makeLikeEvent(
        for: event,
        eventAddress: eventAddress,
        privateKeyHex: privateKeyHex
      )

      likePopID = UUID()
      withAnimation(.spring(response: 0.16, dampingFraction: 0.62)) {
        pendingReactionEventID = reactionEvent.event.id
        isPublishingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishReaction(reactionEvent, to: relayUrls)
    } catch {
      isPublishingReaction = false
      EfimerousManager.shared.showMessage("Could not create reaction")
    }
  }

  private func removeConfirmedLike(author: String) {
    isPublishingReaction = true
    let targetEventID = event.id
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like),
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }

      let references = await EventEngagementReader.likeReferences(for: targetEventID, by: author)
      guard !references.isEmpty,
        event.id == targetEventID,
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }

      withAnimation(.spring(response: 0.16, dampingFraction: 0.68)) {
        isRemovingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()

      do {
        try await EventReactionAction.queueAndDeliverDeletions(
          for: references,
          author: author,
          privateKeyHex: privateKeyHex,
          nostrData: nostrData
        )
      } catch {
        isRemovingReaction = false
        EfimerousManager.shared.showMessage(error.localizedDescription)
      }
      isPublishingReaction = false
    }
  }

  private func publishRepost() {
    guard !isPublishingRepost else { return }
    guard !isReposted else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    let account = keyManager.selectedPublicKeyHex
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    isPublishingRepost = true
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .repost),
        keyManager.selectedPublicKeyHex == account
      else {
        isPublishingRepost = false
        return
      }

      do {
        let draft = try await NIP18.prepareRepost(
          of: event.eventReference,
          relayURLs: relayUrls,
          allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
          modelContainer: nostrData.modelContainer
        )
        guard keyManager.selectedPublicKeyHex == account else {
          isPublishingRepost = false
          return
        }
        let repostEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
        withAnimation(.spring(response: 0.16, dampingFraction: 0.7)) {
          pendingRepostEventID = repostEvent.event.id
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        publishRepost(repostEvent, to: relayUrls)
      } catch {
        isPublishingRepost = false
        let message = (error as? NIP18.RepostError)?.localizedDescription ?? "Could not create repost"
        EfimerousManager.shared.showMessage(message)
      }
    }
  }

  private func publishRepost(_ repostEvent: PostEventContent, to relayUrls: [URL]) {
    var completedCount = 0
    var failedCount = 0

    for relayUrl in relayUrls {
      repostEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
        DispatchQueue.main.async {
          completedCount += 1

          if case .failure = result {
            failedCount += 1
          }

          guard completedCount == relayUrls.count else { return }
          finishRepostPublishing(repostEvent.event, relayCount: relayUrls.count, failedCount: failedCount)
        }
      }
    }
  }

  private func finishRepostPublishing(_ published: Event, relayCount: Int, failedCount: Int) {
    withAnimation(.spring(response: 0.18, dampingFraction: 0.78)) {
      isPublishingRepost = false
    }

    guard failedCount < relayCount else {
      withAnimation(.easeOut(duration: 0.15)) {
        pendingRepostEventID = nil
      }
      EfimerousManager.shared.showMessage("Could not send repost")
      return
    }

    // The repost stays shown as pending until the event store has it and
    // the card reads it back (`isReposted`).
    nostrData.storeAcceptedEvent(published)
  }

  private func publishReaction(_ reactionEvent: PostEventContent, to relayUrls: [URL]) {
    var completedCount = 0
    var failedCount = 0

    for relayUrl in relayUrls {
      reactionEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
        DispatchQueue.main.async {
          completedCount += 1

          if case .failure = result {
            failedCount += 1
          }

          guard completedCount == relayUrls.count else { return }
          finishReactionPublishing(reactionEvent.event, relayCount: relayUrls.count, failedCount: failedCount)
        }
      }
    }
  }

  private func finishReactionPublishing(_ published: Event, relayCount: Int, failedCount: Int) {
    withAnimation(.spring(response: 0.18, dampingFraction: 0.78)) {
      isPublishingReaction = false
    }

    guard failedCount < relayCount else {
      withAnimation(.easeOut(duration: 0.15)) {
        pendingReactionEventID = nil
      }
      EfimerousManager.shared.showMessage("Could not send reaction")
      return
    }

    // The like stays shown as pending until the event store has it and the
    // card reads it back (`isLiked`).
    nostrData.storeAcceptedEvent(published)
  }

  private func publishReport(type: NIP56.ReportType, note: String = "") {
    guard !isPublishingReport else { return }
    guard keyManager.selectedPrivateKeyHex != nil else {
      performReport(type: type, note: note, privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .publicReport) else {
        return
      }
      performReport(type: type, note: note, privateKeyHex: privateKeyHex)
    }
  }

  private func performReport(
    type: NIP56.ReportType,
    note: String,
    privateKeyHex: String?
  ) {
    contentSafety.hideEvent(event.id)
    isPublishingReport = true

    NostrModerationService().publishReport(
      target: .event(id: event.id, authorPublicKey: event.pubkey),
      type: type,
      note: note.trimmingCharacters(in: .whitespacesAndNewlines),
      privateKeyHex: privateKeyHex,
      relayURLs: selectedRelayURLs()
    ) { result in
      finishReportPublishing(result)
    }
  }

  private func blockEventAuthor() {
    guard event.pubkey != selectedPublicKeyHex else {
      return
    }
    guard keyManager.selectedPrivateKeyHex != nil else {
      performBlockEventAuthor(privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performBlockEventAuthor(privateKeyHex: privateKeyHex)
    }
  }

  private func performBlockEventAuthor(privateKeyHex: String?) {
    guard contentSafety.block(event.pubkey) else { return }

    NostrModerationService().reconcileAndPublishMuteList(
      mutation: .block(event.pubkey),
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: selectedRelayURLs()
    ) { result in
      switch result {
      case .completed(let acceptedRelayCount, _):
        EfimerousManager.shared.showMessage(
          acceptedRelayCount > 0 ? "Account blocked" : "Blocked on this device"
        )
      case .notAttempted, .couldNotCreateEvent, .remoteMuteListUnavailable:
        EfimerousManager.shared.showMessage("Blocked on this device")
      }
    }
  }

  private func selectedRelayURLs() -> [URL] {
    return nostrData.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }

  private var eventAddress: String? {
    guard case .address(let coordinate, _, _, _, _) = event.threadTarget.focused else {
      return nil
    }
    return coordinate
  }

  private func finishReportPublishing(_ result: SafetyReportPublicationResult) {
    isPublishingReport = false
    EfimerousManager.shared.showMessage(result.message(localAction: "Post hidden"))
  }

  private var userPublicKeyBech32: String {
    bech32_pubkey(event.pubkey) ?? event.pubkey
  }

  private var profileURL: String {
    "https://nostr.com/\(userPublicKeyBech32)"
  }

  private var sensitiveReportTitle: String {
    event.isSensitiveContent ? "Sensitive Content Warning" : "Missing Content Warning"
  }

  private var sensitiveReportNote: String {
    if event.isSensitiveContent {
      return "Reported sensitive content warning: \(event.sensitiveContentLabel)"
    }

    return "Reported as sensitive content or missing content warning."
  }

  private func copyEventContent() {
    let content = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !content.isEmpty else {
      EfimerousManager.shared.showMessage("No content to copy")
      return
    }

    UIPasteboard.general.string = content
    EfimerousManager.shared.showMessage("Copied")
  }

  private func copyUserPublicKey() {
    UIPasteboard.general.string = userPublicKeyBech32
    EfimerousManager.shared.showMessage("Copied")
  }

  private func copyProfileURL() {
    UIPasteboard.general.string = profileURL
    EfimerousManager.shared.showMessage("Copied")
  }

  private var showsAvatarFollowMenu: Bool {
    guard allowsFollow, let selectedPublicKeyHex, event.pubkey != selectedPublicKeyHex else {
      return false
    }
    return !isFollowedByViewer && !justFollowedAuthor
  }

  private func followAuthor() {
    guard showsAvatarFollowMenu, !isPublishingFollow, let owner = selectedPublicKeyHex else {
      return
    }
    guard keyManager.canSignWithSelectedIdentity else {
      requestKey()
      return
    }

    isPublishingFollow = true
    Task { @MainActor in
      defer { isPublishingFollow = false }
      guard selectedPublicKeyHex == owner else { return }
      if await FollowListChange.publish(
        targetPublicKey: event.pubkey,
        shouldFollow: true,
        acceptsIncompleteRead: false,
        keyManager: keyManager,
        nostrData: nostrData,
        contentSafety: contentSafety,
        presenter: eventPresenter
      ) == true, selectedPublicKeyHex == owner {
        justFollowedAuthor = true
      }
    }
  }

}

/// Sheets opened from feed rows. Feed rows can be hosted in collection view
/// cells, which are reused and cannot present, so the list's owner presents
/// them with `feedEventPresentations(_:)`.
@MainActor
final class FeedEventPresenter: ObservableObject {
  enum Sheet: Identifiable {
    case share(event: EventViewModel)
    case quote(QuoteComposerContext)
    case keyGenerator
    case zappers(eventID: String, senders: [ZapSenderSummary])
    case participants(
      EventParticipantKind, eventID: String, model: StoredEngagementModel)

    var id: String {
      switch self {
      case .share(let event):
        "share-\(event.id)"
      case .quote(let context):
        "quote-\(context.id)"
      case .keyGenerator:
        "key-generator"
      case .zappers(let eventID, _):
        "zaps-\(eventID)"
      case .participants(let kind, let eventID, _):
        "\(kind)-\(eventID)"
      }
    }
  }

  @Published var sheet: Sheet?
  /// A follow change that waits for the person: some relays did not return
  /// their follow list.
  @Published var followConfirmation: FollowConfirmation?
  /// Accounts whose follow change is being published, so every button for one
  /// shows it, however the publish started (a tap or a confirmation).
  @Published var publishingFollowTargets: Set<String> = []
  let expandedPosts = ExpandedPosts()
}

/// A follow or unfollow to confirm because only some relays returned the
/// account's follow list. One that did not answer may hold a newer list.
struct FollowConfirmation: Identifiable {
  let id = UUID()
  let targetPublicKey: String
  let shouldFollow: Bool
  let answeredRelayCount: Int
  let requestedRelayCount: Int

  var title: String { shouldFollow ? "Follow Anyway?" : "Unfollow Anyway?" }
  var actionTitle: String { shouldFollow ? "Follow Anyway" : "Unfollow Anyway" }
  var message: String {
    let unanswered = requestedRelayCount - answeredRelayCount
    return "\(unanswered) of \(requestedRelayCount) relays didn’t return your follow list. If one of them has a newer list, for example from another app, the changes in it will be lost."
  }
}

/// Follows or unfollows an account from a feed row, post or profile. When only
/// some relays return the follow list, it asks through the presenter before
/// building on what they returned.
@MainActor
enum FollowListChange {
  /// The new follow state, or nil when nothing was published: no key, an
  /// error (already shown), or a confirmation now waiting.
  static func publish(
    targetPublicKey: String,
    shouldFollow: Bool,
    acceptsIncompleteRead: Bool,
    keyManager: KeyManager,
    nostrData: NostrData,
    contentSafety: ContentSafetyStore,
    presenter: FeedEventPresenter
  ) async -> Bool? {
    presenter.publishingFollowTargets.insert(targetPublicKey)
    defer { presenter.publishingFollowTargets.remove(targetPublicKey) }

    let relayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    guard !relayURLs.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return nil
    }
    guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .follow),
      let ownerPublicKey = privkey_to_pubkey(privkey: privateKeyHex),
      ownerPublicKey != targetPublicKey
    else {
      return nil
    }

    do {
      let result = try await NIP02FollowListCoordinator.shared.mutate(
        ownerPublicKey: ownerPublicKey,
        targetPublicKey: targetPublicKey,
        shouldFollow: shouldFollow,
        privateKeyHex: privateKeyHex,
        relayURLs: relayURLs,
        acceptsIncompleteRead: acceptsIncompleteRead,
        modelContainer: nostrData.modelContainer,
        contentSafety: contentSafety
      )
      EfimerousManager.shared.showMessage(result.isFollowing ? "Following" : "Unfollowed")
      return result.isFollowing
    } catch FollowListMutationError.incompleteRead(let answered, let requested) {
      presenter.followConfirmation = FollowConfirmation(
        targetPublicKey: targetPublicKey,
        shouldFollow: shouldFollow,
        answeredRelayCount: answered,
        requestedRelayCount: requested
      )
      return nil
    } catch {
      EfimerousManager.shared.showMessage(error.localizedDescription)
      return nil
    }
  }
}

private struct FeedEventPresentations: ViewModifier {
  @ObservedObject var presenter: FeedEventPresenter
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @State private var shareDetent: PresentationDetent = .medium

  func body(content: Content) -> some View {
    content
      .environmentObject(presenter)
      .environment(presenter.expandedPosts)
      .alert(
        presenter.followConfirmation?.title ?? "",
        isPresented: Binding(
          get: { presenter.followConfirmation != nil },
          set: { if !$0 { presenter.followConfirmation = nil } }
        ),
        presenting: presenter.followConfirmation
      ) { confirmation in
        Button(confirmation.actionTitle, role: confirmation.shouldFollow ? nil : .destructive) {
          Task { @MainActor in
            _ = await FollowListChange.publish(
              targetPublicKey: confirmation.targetPublicKey,
              shouldFollow: confirmation.shouldFollow,
              acceptsIncompleteRead: true,
              keyManager: keyManager,
              nostrData: nostrData,
              contentSafety: contentSafety,
              presenter: presenter
            )
          }
        }
        Button("Cancel", role: .cancel) {}
      } message: { confirmation in
        Text(confirmation.message)
      }
      .onChange(of: presenter.sheet?.id) { _, newID in
        if newID?.hasPrefix("share-") == true {
          shareDetent = .medium
        }
      }
      .sheet(item: $presenter.sheet) { sheet in
        switch sheet {
        case .share(let event):
          EventShareSheet(
            event: event,
            isCompact: shareDetent == .medium,
            onRequestExpand: {
              shareDetent = .large
            },
            onOpenChat: { publicKey in
              navigation.push(.chat(publicKey: publicKey))
            }
          )
          .environmentObject(keyManager)
          .presentationDetents([.medium, .large], selection: $shareDetent)
          .presentationDragIndicator(.visible)
        case .quote(let context):
          NewEventView(quoteContext: context)
            .environmentObject(keyManager)
        case .keyGenerator:
          NavigationStack {
            KeyGen(initialMode: keyManager.keyCreationModeForSigning)
              .environmentObject(keyManager)
          }
        case .zappers(_, let senders):
          ZapSendersSheet(senders: senders) { publicKey in
            presenter.sheet = nil
            navigation.push(.profile(publicKey: publicKey))
          }
        case .participants(let kind, _, let model):
          EventParticipantsSheet(kind: kind, model: model) { publicKey in
            presenter.sheet = nil
            navigation.push(.profile(publicKey: publicKey))
          }
          .environmentObject(nostrData)
          .environmentObject(keyManager)
        }
      }
  }
}

extension View {
  func feedEventPresentations(_ presenter: FeedEventPresenter) -> some View {
    modifier(FeedEventPresentations(presenter: presenter))
  }
}

private struct FocusedPostFollowButton: View {
  let ownerPublicKey: String
  let targetPublicKey: String

  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var eventPresenter: FeedEventPresenter

  @State private var following: AccountFollowing?

  private var isPublishing: Bool {
    eventPresenter.publishingFollowTargets.contains(targetPublicKey)
  }

  var body: some View {
    let isFollowing = following?.follows(targetPublicKey) == true
    Button {
      changeFollow(shouldFollow: !isFollowing)
    } label: {
      Text(isFollowing ? "Following" : "Follow")
        .font(.caption.weight(.semibold))
        .skeletonShimmer(isActive: isPublishing)
    }
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .controlSize(.small)
    .tint(.primary)
    .accessibilityLabel(isFollowing ? "Following" : "Follow")
    .accessibilityValue(isPublishing ? "Updating" : "")
    .accessibilityHint(isFollowing ? "Stops following this account" : "Follows this account")
    .observingFollowing(of: ownerPublicKey, into: $following)
  }

  private func changeFollow(shouldFollow: Bool) {
    guard keyManager.selectedPublicKeyHex == ownerPublicKey, !isPublishing else { return }
    guard keyManager.canSignWithSelectedIdentity else {
      keyManager.requestSigningKey { eventPresenter.sheet = .keyGenerator }
      return
    }

    Task { @MainActor in
      guard keyManager.selectedPublicKeyHex == ownerPublicKey else { return }
      _ = await FollowListChange.publish(
        targetPublicKey: targetPublicKey,
        shouldFollow: shouldFollow,
        acceptsIncompleteRead: false,
        keyManager: keyManager,
        nostrData: nostrData,
        contentSafety: contentSafety,
        presenter: eventPresenter
      )
    }
  }
}

struct EventView: View {

  // MARK: - Properties

  private static let mediaAspectRatio = EventMediaLayout.fallbackAspectRatio

  // ENVIROMENT OBJECTS
  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject var navigation: AppNavigation
  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject var coordinator: Coordinator
  @EnvironmentObject var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter

  // LAUNCH OBJECTS TO OBSERVE
  let event: EventViewModel
  var onInteractionRequiresKey: (() -> Void)?
  /// What the comment button does instead of opening this note's thread, for a
  /// screen that already is that thread and has its own place to reply.
  private let onComment: (() -> Void)?
  private let layout: EventViewLayout
  private let appliesVerticalPadding: Bool
  private let showsActionsMenu: Bool
  private let showsReplyConversation: Bool
  private let initialPresentation: EventPresentationModel
  private let initialPages: PostTextPages
  @Environment(ExpandedPosts.self) private var screenExpansion: ExpandedPosts?
  @State private var ownExpansion = ExpandedPosts()
  private var expansion: ExpandedPosts { screenExpansion ?? ownExpansion }
  private var pages: PostTextPages { expansion.pages(for: event.id) ?? initialPages }
  private var presentation: EventPresentationModel {
    pages.presentation(for: event.id) ?? initialPresentation
  }
  @Query private var userProfiles: [RUserProfile]
  @Query private var reposterProfiles: [RUserProfile]
  @Query private var mentionedProfiles: [RUserProfile]

  // EVENT ACTIONS DIALOG
  @State private var isPublishingReport = false

  // IMAGE BLUR AND FULLSCREEN MODE TOGGLES

  @State private var isBlurred = true
  @State private var loadedAttachmentURLs = Set<String>()
  /// Natural shapes (width over height, not clamped) that pictures reported.
  @State private var loadedMediaAspectRatios: [URL: CGFloat] = [:]
  /// The natural shape of each picture as the last layout of this row used it.
  /// A plain reference on purpose: recording into it never invalidates the view,
  /// so a picture can report its size while SwiftUI is still updating the row.
  @State private var renderedMediaShapes = EventRenderedMediaShapes()
  @State private var hasRevealedContentWarning = false
  @State private var deletionTarget: NostrEventReference?

  init(
    threadItem: ThreadItem,
    layout: EventViewLayout = .standard,
    onInteractionRequiresKey: (() -> Void)? = nil,
    onComment: (() -> Void)? = nil
  ) {
    self.init(
      event: EventViewModel(threadItem: threadItem),
      onInteractionRequiresKey: onInteractionRequiresKey,
      layout: layout,
      onComment: onComment
    )
  }

  /// The full note shown above a reply or below a repost's attribution.
  fileprivate init(
    referencedNote item: FeedItem,
    appliesVerticalPadding: Bool = true,
    showsActionsMenu: Bool = true,
    showsReplyConversation: Bool = false
  ) {
    self.init(
      event: EventViewModel(feedItem: item),
      appliesVerticalPadding: appliesVerticalPadding,
      showsActionsMenu: showsActionsMenu,
      showsReplyConversation: showsReplyConversation
    )
  }

  private init(
    event: EventViewModel,
    onInteractionRequiresKey: (() -> Void)? = nil,
    layout: EventViewLayout = .standard,
    onComment: (() -> Void)? = nil,
    appliesVerticalPadding: Bool = true,
    showsActionsMenu: Bool = true,
    showsReplyConversation: Bool = false
  ) {
    self.event = event
    self.onInteractionRequiresKey = onInteractionRequiresKey
    self.onComment = onComment
    self.layout = layout
    self.appliesVerticalPadding = appliesVerticalPadding
    self.showsActionsMenu = showsActionsMenu
    self.showsReplyConversation = showsReplyConversation
    let preparedPages = PostTextPages(event: event)
    self.initialPages = preparedPages
    self.initialPresentation = preparedPages.presentation(for: event.id)
      ?? EventRenderCache.shared.rendered(for: event)


    let profilePublicKey = event.pubkey
    var profileDescriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == profilePublicKey }
    )
    profileDescriptor.fetchLimit = 1
    _userProfiles = Query(profileDescriptor)

    let reposterPublicKey = event.repost?.publicKey ?? ""
    var reposterDescriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == reposterPublicKey }
    )
    reposterDescriptor.fetchLimit = 1
    _reposterProfiles = Query(reposterDescriptor)

    let mentionedPublicKeys = Set(
      NostrInlineText.profileMentionPublicKeys(in: event.content).prefix(8)
    )
    let mentionedProfileDescriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { mentionedPublicKeys.contains($0.publicKey) }
    )
    _mentionedProfiles = Query(mentionedProfileDescriptor)
  }

  var body: some View {
    let parent = showsReplyConversation ? event.replyParentReference : nil
    EventCardSurface(
      event: event,
      hasText: presentation.hasText,
      layout: layout,
      replyParent: parent,
      displayName: displayName,
      profileAvatarURL: profileAvatarURL,
      isAuthorNIP05Verified: isAuthorNIP05Verified,
      reposterDisplayName: reposterDisplayName,
      reposterAvatarURL: reposterProfiles.first?.avatarUrl,
      isReposterNIP05Verified: isReposterNIP05Verified,
      updatesTimestampPeriodically: true,
      // A hidden post has no action bar, which is where its date would be.
      showsHeaderTime: layout != .threadFocus || contentPresentationDecision != .display,
      navigateToProfile: navigateToProfile,
      navigateToReposterProfile: nil,
      appliesVerticalPadding: appliesVerticalPadding,
      headerAccessory: {
        if layout == .threadFocus, let owner = selectedPublicKeyHex, owner != event.pubkey {
          FocusedPostFollowButton(ownerPublicKey: owner, targetPublicKey: event.pubkey)
            .id(owner)
        }
      },
      actionsMenu: {
        if showsActionsMenu {
          eventActionsMenu
        }
      },
      content: {
        if showsReplyConversation, parent == nil, let context = event.replyContext {
          EventReplyContextLine(context: context)
        }
        eventContentAndActions
      }
    )
    .onAppear {
      resetBlurState()
    }
    .task(id: authorNIP05VerificationTaskID) {
      await verifyAuthorNIP05IfNeeded()
    }
    .task(id: reposterNIP05VerificationTaskID) {
      await verifyReposterNIP05IfNeeded()
    }
    .task(id: mentionProfileResolutionTaskID) {
      requestMissingMentionProfiles()
    }
    .task(id: authorProfileMetadataTaskID) {
      requestAuthorProfileIfNeeded()
    }
    .onChange(of: coordinator.blurredImages) { _, _ in
      resetBlurState()
    }
    .onChange(of: event.id) { _, _ in
      hasRevealedContentWarning = false
    }
    .modifier(EventExpiration(deadline: event.expiresAt))
    .modifier(PostDeletionConfirmation(target: $deletionTarget))
  }

  private var contentPresentationDecision: ContentPresentationDecision {
    event.contentPresentation(
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
        && !hasRevealedContentWarning
    )
  }

  @ViewBuilder
  private var eventContentAndActions: some View {
    switch contentPresentationDecision {
    case .display:
      if event.kind == NostrAddressReference.articleKind,
        let address = NostrArticleDocument.address(tags: event.tags, publicKey: event.pubkey)
      {
        // The article's own body is read in the reader; the thread shows its card.
        ThreadArticleCard(
          address: address,
          article: NostrArticleDocument.card(
            tags: event.tags, content: event.content, createdAt: event.createdAt,
            publicKey: event.pubkey
          )
        )
      } else if event.usesPagedText || presentation.hasText {
        PostBodyText(
          event: event,
          content: event.usesPagedText ? nil : presentation.contentWithoutImageLinks ?? presentation.contentFormatted,
          names: mentionProfileNames, initialPages: initialPages, expansion: expansion
        )
      }

      EventEmbeddedReferences(
        presentation: presentation,
        sourceEventID: event.id
      )

      TypedPostBody(
        content: event.typedContent,
        sourceEventID: event.id
      )

      TypedPostInteraction(content: event.typedContent)

      if let soundCloud = presentation.soundCloud {
        SoundCloudEventPlayer(embed: soundCloud)
      }

      mediaContent
      EventActionBar(
        event: event,
        authorDisplayName: displayName,
        authorAvatarURL: profileAvatarURL,
        showsParticipants: layout == .threadFocus,
        onComment: onComment,
        onInteractionRequiresKey: onInteractionRequiresKey
      )
    case .sensitiveUnavailable:
      sensitiveContentUnavailableView
    }
  }

  private var sensitiveContentUnavailableView: some View {
    SensitiveContentUnavailableView(
      reason: event.sensitiveContentLabel,
      onViewAnyway: event.canRevealContentWarning
        ? { hasRevealedContentWarning = true }
        : nil
    )
  }

  private func navigateToProfile() {
    navigation.push(.profile(publicKey: event.pubkey))
  }

  private var profileAvatarURL: URL? {
    userProfiles.first?.avatarUrl ?? event.profileAvatarURL
  }

  private var displayName: String {
    if let name = userProfiles.first?.name, name.isValidName() {
      return name
    }

    if let name = event.profileName, name.isValidName() {
      return name
    }

    return (bech32_pubkey(event.pubkey) ?? event.pubkey).accordionString(index: 8)
  }

  private var isAuthorNIP05Verified: Bool {
    userProfiles.first?.verifiedNIP05 != nil
  }

  private var authorProfileMetadataTaskID: String {
    let ready = userProfiles.first?.hasFeedDisplayMetadata == true
    return "\(event.pubkey.lowercased())|\(ready)"
  }

  @MainActor
  private func requestAuthorProfileIfNeeded() {
    guard userProfiles.first?.hasFeedDisplayMetadata != true else { return }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: [event.pubkey],
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  private var authorNIP05VerificationTaskID: String {
    let identifier = userProfiles.first?.nip05
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    return "\(event.pubkey.lowercased())|\(identifier)"
  }

  @MainActor
  private func verifyAuthorNIP05IfNeeded() async {
    let identifier = userProfiles.first?.nip05
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard NIP05.parse(identifier) != nil else { return }

    await nostrData.verifyNIP05IfNeeded(
      forPublicKey: event.pubkey,
      identifier: identifier
    )
  }

  private var reposterDisplayName: String {
    if let name = reposterProfiles.first?.name, name.isValidName() {
      return name
    }

    guard let publicKey = event.repost?.publicKey else {
      return "Someone"
    }

    return bech32_pubkey(publicKey)?.accordionString(index: 8)
      ?? publicKey.accordionString(index: 8)
  }

  private var isReposterNIP05Verified: Bool {
    reposterProfiles.first?.verifiedNIP05 != nil
  }

  private var mentionPublicKeys: [String] {
    Array(NostrInlineText.profileMentionPublicKeys(in: event.content).prefix(8))
  }

  private var mentionProfileNames: [String: String] {
    Dictionary(
      mentionedProfiles.map { ($0.publicKey, $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private var mentionProfileResolutionTaskID: String {
    let cachedNames = mentionProfileNames
      .map { "\($0.key):\($0.value)" }
      .sorted()
      .joined(separator: "|")
    return "\(event.id)|\(mentionPublicKeys.joined(separator: ","))|\(cachedNames)"
  }

  @MainActor
  private func requestMissingMentionProfiles() {
    let names = mentionProfileNames
    let missingMentionKeys = mentionPublicKeys.filter { publicKey in
      let cachedName = names[publicKey]?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return cachedName.isEmpty
    }
    guard !missingMentionKeys.isEmpty else { return }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: missingMentionKeys,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  private var reposterNIP05VerificationTaskID: String {
    let publicKey = event.repost?.publicKey.lowercased() ?? ""
    let identifier = reposterProfiles.first?.nip05
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased() ?? ""
    return "\(publicKey)|\(identifier)"
  }

  @MainActor
  private func verifyReposterNIP05IfNeeded() async {
    guard let publicKey = event.repost?.publicKey, publicKey != event.pubkey else { return }
    let identifier = reposterProfiles.first?.nip05
      .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard NIP05.parse(identifier) != nil else { return }

    await nostrData.verifyNIP05IfNeeded(
      forPublicKey: publicKey,
      identifier: identifier
    )
  }

  private var selectedPublicKeyHex: String? {
    keyManager.selectedPublicKeyHex
  }

  @ViewBuilder
  private var eventActionsMenu: some View {
    Menu {
      if !navigation.isShowingProfile(event.pubkey) {
        Button {
          navigateToProfile()
        } label: {
          Label("Open Profile", systemImage: "person.crop.circle")
        }
      }

      Button {
        copyEventContent()
      } label: {
        Label("Copy Content", systemImage: "doc.on.doc")
      }

      CopyEventIdentifierMenu(event: event)

      Button {
        copyUserPublicKey()
      } label: {
        Label("Copy npub", systemImage: "key.horizontal")
      }

      Button {
        copyProfileURL()
      } label: {
        Label("Copy Profile Link", systemImage: "link")
      }

      Button {
        navigation.push(.qr(publicKey: event.pubkey))
      } label: {
        Label("QR Code", systemImage: "qrcode")
      }

      BugReportLink(postID: event.id)

      Divider()

      if keyManager.canSignWithSelectedIdentity && NIP09.canDelete(event.eventReference, as: selectedPublicKeyHex) {
        Button(role: .destructive) {
          deletionTarget = event.eventReference
        } label: {
          Label("Delete Post", systemImage: "trash")
        }
      }

      Button {
        contentSafety.hideEvent(event.id)
        EfimerousManager.shared.showMessage("Post hidden")
      } label: {
        Label("Hide Post", systemImage: "eye.slash")
      }

      if event.pubkey != selectedPublicKeyHex {
        Button(role: .destructive) {
          blockEventAuthor()
        } label: {
          Label("Block Account", systemImage: "hand.raised")
        }
      }

      reportMenu
    } label: {
      Group {
        if isPublishingReport {
          ProgressView()
            .controlSize(.small)
        } else {
          EventOverflowIcon()
        }
      }
      .foregroundColor(.primary)
      .frame(width: 32, height: 32)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(isPublishingReport)
    .accessibilityLabel("More")
  }

  @ViewBuilder
  private var mediaContent: some View {
    if let youTube = presentation.youTube {
      YouTubeEventPlayer(embed: youTube)
    }

    if let linkPreview = presentation.linkPreview {
      LinkPreviewCard(descriptor: linkPreview)
    }

    if let inlineImage = presentation.inlineImage {
      EventDecodedImageAttachment(image: inlineImage, isBlurred: $isBlurred)
    }

    if presentation.mediaItems.count > 1 {
      mediaCarousel
    } else if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        videoView(for: videoUrl)
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else if let imageUrl = presentation.imageUrls.first {
      if shouldLoadAttachment(imageUrl) {
        imageView(for: imageUrl)
      } else {
        attachmentPlaceholder(for: [imageUrl])
      }
    }
  }

  @ViewBuilder
  private var mediaCarousel: some View {
    let items = presentation.mediaItems
    if items.map(\.url).allSatisfy(shouldLoadAttachment) {
      EventMediaCarousel(
        items: items,
        aspectRatio: { mediaAspectRatio(for: $0.url) }
      ) { item in
        switch item {
        case .image(let url):
          imageView(for: url, fillsFrame: true)
        case .video(let url):
          videoView(for: url, fillsFrame: true)
        }
      }
    } else {
      attachmentPlaceholder(
        for: items.map(\.url),
        includesVideo: presentation.videoUrl != nil
      )
    }
  }

  @ViewBuilder
  private func videoView(for videoUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)

    EventMediaFrame(aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: videoUrl)) {
      EventVideoAttachment(url: videoUrl, hasYouTubeAlternative: presentation.youTube != nil) { posterSize in
        recordMediaAspectRatio(posterSize, for: videoUrl)
      } onOpenFullscreen: {
        openFullscreenMedia(mediaItem)
      }
    }
    .usingYouTubeAlternative(for: videoUrl, available: presentation.youTube != nil)
  }


  private var userPublicKeyBech32: String {
    bech32_pubkey(event.pubkey) ?? event.pubkey
  }

  private var profileURL: String {
    "https://nostr.com/\(userPublicKeyBech32)"
  }

  private var sensitiveReportTitle: String {
    event.isSensitiveContent ? "Sensitive Content Warning" : "Missing Content Warning"
  }

  private var sensitiveReportNote: String {
    if event.isSensitiveContent {
      return "Reported sensitive content warning: \(event.sensitiveContentLabel)"
    }

    return "Reported as sensitive content or missing content warning."
  }

  private func copyEventContent() {
    let content = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !content.isEmpty else {
      EfimerousManager.shared.showMessage("No content to copy")
      return
    }

    UIPasteboard.general.string = content
    EfimerousManager.shared.showMessage("Copied")
  }

  private func copyUserPublicKey() {
    UIPasteboard.general.string = userPublicKeyBech32
    EfimerousManager.shared.showMessage("Copied")
  }

  private func copyProfileURL() {
    UIPasteboard.general.string = profileURL
    EfimerousManager.shared.showMessage("Copied")
  }

  private var reportMenu: some View {
    Menu {
      if ModerationConfiguration.current.isConfigured {
        NavigationLink("Report to a", value: AppNavigation.Route.safetyReport(
          target: .event(id: event.id, authorPublicKey: event.pubkey), threadTarget: event.threadTarget
        ))
      }
      if let reportURL = AppSafetyContact.reportURL(
        target: .event(id: event.id, authorPublicKey: event.pubkey)
      ) {
        Link(destination: reportURL) {
          Label("Email Safety Support", systemImage: "envelope")
        }
      }

      Section(
        ModerationConfiguration.current.isConfigured
          ? "Public Nostr Report. The post is hidden immediately. Your signed report is sent to your active relays and to a's safety team."
          : "Public Nostr Report. The post is hidden immediately. When signing is available, the report is published to your active relays."
      ) {
        Button(NIP56.ReportType.nudity.title, role: .destructive) {
          publishReport(type: .nudity)
        }
        Button(sensitiveReportTitle, role: .destructive) {
          publishReport(
            type: event.isSensitiveContent ? .nudity : .other,
            note: sensitiveReportNote
          )
        }
        Button(NIP56.ReportType.spam.title, role: .destructive) {
          publishReport(type: .spam)
        }
        Button(NIP56.ReportType.illegal.title, role: .destructive) {
          publishReport(type: .illegal)
        }
        Button(NIP56.ReportType.malware.title, role: .destructive) {
          publishReport(type: .malware)
        }
        Button(NIP56.ReportType.impersonation.title, role: .destructive) {
          publishReport(type: .impersonation)
        }
        Button(NIP56.ReportType.profanity.title, role: .destructive) {
          publishReport(type: .profanity)
        }
        Button(NIP56.ReportType.other.title, role: .destructive) {
          publishReport(type: .other)
        }
      }
    } label: {
      Label("Report", systemImage: "exclamationmark.bubble")
    }
  }

  private func publishReport(type: NIP56.ReportType, note: String = "") {
    guard !isPublishingReport else { return }
    guard keyManager.selectedPrivateKeyHex != nil else {
      performReport(type: type, note: note, privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .publicReport) else {
        return
      }
      performReport(type: type, note: note, privateKeyHex: privateKeyHex)
    }
  }

  private func performReport(
    type: NIP56.ReportType,
    note: String,
    privateKeyHex: String?
  ) {
    contentSafety.hideEvent(event.id)
    isPublishingReport = true

    NostrModerationService().publishReport(
      target: .event(id: event.id, authorPublicKey: event.pubkey),
      type: type,
      note: note.trimmingCharacters(in: .whitespacesAndNewlines),
      privateKeyHex: privateKeyHex,
      relayURLs: selectedRelayURLs()
    ) { result in
      finishReportPublishing(result)
    }
  }

  private func blockEventAuthor() {
    guard event.pubkey != selectedPublicKeyHex else {
      return
    }
    guard keyManager.selectedPrivateKeyHex != nil else {
      performBlockEventAuthor(privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performBlockEventAuthor(privateKeyHex: privateKeyHex)
    }
  }

  private func performBlockEventAuthor(privateKeyHex: String?) {
    guard contentSafety.block(event.pubkey) else { return }

    NostrModerationService().reconcileAndPublishMuteList(
      mutation: .block(event.pubkey),
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: selectedRelayURLs()
    ) { result in
      switch result {
      case .completed(let acceptedRelayCount, _):
        EfimerousManager.shared.showMessage(
          acceptedRelayCount > 0 ? "Account blocked" : "Blocked on this device"
        )
      case .notAttempted, .couldNotCreateEvent, .remoteMuteListUnavailable:
        EfimerousManager.shared.showMessage("Blocked on this device")
      }
    }
  }

  private func selectedRelayURLs() -> [URL] {
    return nostrData.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }

  private func finishReportPublishing(_ result: SafetyReportPublicationResult) {
    isPublishingReport = false
    EfimerousManager.shared.showMessage(result.message(localAction: "Post hidden"))
  }

  // MARK: - Image renderer honoring your existing handling
  @ViewBuilder
  private func imageView(for imageUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    EventMediaFrame(
      aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: imageUrl),
      showsPlaceholder: false
    ) {
      EventImageAttachment(
        url: imageUrl, isBlurred: isBlurred,
        naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
      ) { size in
        recordMediaAspectRatio(size, for: imageUrl)
      }
      .id(imageUrl)
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  private func mediaTapGesture(for mediaItem: EventFullscreenMediaItem) -> some Gesture {
    TapGesture()
      .onEnded {
        guard contentPresentationDecision == .display else {
          return
        }

        if isBlurred {
          withAnimation(.easeOut(duration: 0.16)) {
            isBlurred = false
          }
          return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
      }
  }

  private func openFullscreenMedia(_ mediaItem: EventFullscreenMediaItem) {
    guard contentPresentationDecision == .display else {
      return
    }

    if isBlurred {
      withAnimation(.easeOut(duration: 0.16)) {
        isBlurred = false
      }
      return
    }

    mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
  }

  private var shouldBlurMediaByDefault: Bool {
    coordinator.blurredImages
  }

  private func resetBlurState() {
    isBlurred = shouldBlurMediaByDefault
  }

  private func shouldLoadAttachment(_ url: URL) -> Bool {
    guard contentPresentationDecision == .display else {
      return false
    }

    if loadedAttachmentURLs.contains(url.absoluteString) {
      return true
    }

    switch coordinator.selectedAttachmentLoadingMode {
    case .automatically:
      return true
    case .askFirst:
      return false
    }
  }

  @ViewBuilder
  private func attachmentPlaceholder(for urls: [URL], includesVideo: Bool = false) -> some View {
    EventAttachmentPlaceholder(
      count: urls.count,
      includesVideo: includesVideo,
      aspectRatio: urls.first.map(mediaAspectRatio(for:)) ?? Self.mediaAspectRatio,
      action: {
        loadAttachments(urls)
      }
    )
  }

  /// What the picture's own shape is, if this row or an earlier one learned it.
  /// Reading it for layout also notes it as drawn (see `renderedMediaShapes`).
  private func naturalMediaAspectRatio(for url: URL) -> CGFloat? {
    let ratio =
      loadedMediaAspectRatios[url]
      ?? EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    renderedMediaShapes.naturalAspectRatios[url] = ratio
    return ratio
  }

  private func mediaAspectRatio(for url: URL) -> CGFloat {
    naturalMediaAspectRatio(for: url).map(EventMediaLayout.sanitizedAspectRatio)
      ?? presentation.aspectRatio(for: url)
      ?? Self.mediaAspectRatio
  }

  private func recordMediaAspectRatio(_ size: CGSize, for url: URL) {
    guard EventMediaAspectRatioCache.shared.record(size: size, for: url) != nil,
      let natural = EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    else {
      return
    }
    // A picture that decoded before can report from a cache hit while SwiftUI is
    // still building the row, where state cannot change. The row drew this shape
    // already then, and rows built later read it from the shared cache.
    guard renderedMediaShapes.naturalAspectRatios[url] != natural,
      loadedMediaAspectRatios[url] != natural
    else {
      return
    }

    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      loadedMediaAspectRatios[url] = natural
    }
  }

  private func loadAttachments(_ urls: [URL]) {
    guard contentPresentationDecision == .display else {
      return
    }

    withAnimation(.easeOut(duration: 0.16)) {
      for url in urls {
        loadedAttachmentURLs.insert(url.absoluteString)
      }
      resetBlurState()
    }
  }

}

/// A post's actions (like, comment, repost or quote, zaps received, share)
/// with everything they need: the counts and the viewer's own state, read from
/// SwiftData and the event store, and the publishing of a like or a repost.
/// A thread post and a feed reply's parent use it, and so does a quoted note's
/// card, whose actions act on the quoted note.
struct EventActionBar: View {
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var eventPresenter: FeedEventPresenter
  @Environment(\.modelContext) private var modelContext

  let event: EventViewModel
  /// For the share sheet and the quote composer.
  private let authorDisplayName: String
  private let authorAvatarURL: URL?
  /// Whether it says how many people reacted and reposted, each opening the
  /// list of them, with its date and the app it came from: on the note's own screen, not on the cards of a list.
  private let showsParticipants: Bool
  /// What the comment button does instead of opening the note's thread.
  private let onComment: (() -> Void)?
  private let onInteractionRequiresKey: (() -> Void)?

  @Query private var zapReceipts: [RZapReceipt]
  /// Reposts, replies and likes from the event store.
  @StateObject private var storedEngagement = StoredEngagementModel()

  @State private var isPublishingReaction = false
  @State private var isPublishingRepost = false
  @State private var pendingReactionEventID: String?
  @State private var isRemovingReaction = false
  @State private var pendingRepostEventID: String?
  @State private var zapSenderProfileRevision = 0
  @State private var likePopID = UUID()

  init(
    event: EventViewModel,
    authorDisplayName: String,
    authorAvatarURL: URL?,
    showsParticipants: Bool = false,
    onComment: (() -> Void)? = nil,
    onInteractionRequiresKey: (() -> Void)? = nil
  ) {
    self.event = event
    self.authorDisplayName = authorDisplayName
    self.authorAvatarURL = authorAvatarURL
    self.showsParticipants = showsParticipants
    self.onComment = onComment
    self.onInteractionRequiresKey = onInteractionRequiresKey

    let zappedEventID = event.id
    var zapDescriptor = FetchDescriptor<RZapReceipt>(
      predicate: #Predicate { $0.targetEventId == zappedEventID },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    zapDescriptor.fetchLimit = 200
    _zapReceipts = Query(zapDescriptor)
  }

  var body: some View {
    eventFooter
      .task(id: event.id) {
        pendingReactionEventID = nil
        isRemovingReaction = false
        isPublishingReaction = false
        storedEngagement.track(event.id)
        nostrData.requestZapReceipts(forEventID: event.id)
      }
      .task(id: event.id) {
        guard showsParticipants else { return }
        let relays = nostrData.isNetworkEnabled
          ? nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)) : []
        await storedEngagement.loadParticipants(for: event.id, relays: relays)
      }
      .task(id: zapSenderProfileHydrationKey) {
        hydrateMissingZapSenderProfilesIfNeeded()
      }
      .onChange(of: selectedPublicKeyHex) { _, _ in
        pendingReactionEventID = nil
        isRemovingReaction = false
        isPublishingReaction = false
      }
      .onChange(of: isLiked) { _, newValue in
        if newValue {
          pendingReactionEventID = nil
        } else {
          isRemovingReaction = false
        }
      }
      .onChange(of: isReposted) { _, newValue in
        guard newValue else { return }
        pendingRepostEventID = nil
      }
  }

  private var selectedPublicKeyHex: String? {
    keyManager.selectedPublicKeyHex
  }

  private var isLiked: Bool {
    guard let selectedPublicKeyHex else { return false }
    return storedEngagement.engagement.likerPublicKeys(of: event.id)
      .contains(selectedPublicKeyHex.lowercased())
  }

  private var isVisuallyLiked: Bool {
    EventReactionAction.isVisuallyLiked(
      isLiked: isLiked,
      pendingReactionEventID: pendingReactionEventID,
      isRemovingReaction: isRemovingReaction
    )
  }

  private var isReposted: Bool {
    guard let selectedPublicKeyHex else { return false }
    return storedEngagement.engagement.reposterPublicKeys(of: event.id)
      .contains(selectedPublicKeyHex.lowercased())
  }

  private var isVisuallyReposted: Bool {
    isReposted || pendingRepostEventID != nil
  }

  private var isCommentedByCurrentUser: Bool {
    guard let selectedPublicKeyHex else { return false }
    return storedEngagement.engagement.hasReply(to: event.id, by: selectedPublicKeyHex)
  }

  private var isZappedByCurrentUser: Bool {
    guard let selectedPublicKeyHex else { return false }
    let key = selectedPublicKeyHex.lowercased()
    return zapReceipts.contains {
      !$0.isAnonymous && $0.senderPublicKey.lowercased() == key
    }
  }

  private var likeCount: Int {
    let baseCount = storedEngagement.engagement.likerPublicKeys(of: event.id).count
    return EventReactionAction.likeCount(
      baseCount: baseCount,
      isLiked: isLiked,
      hasSelectedKey: selectedPublicKeyHex != nil,
      pendingReactionEventID: pendingReactionEventID,
      isRemovingReaction: isRemovingReaction
    )
  }

  private var commentCount: Int {
    storedEngagement.engagement.replyIDs(to: event.id).count
  }

  private var repostCount: Int {
    var keys = storedEngagement.engagement.reposterPublicKeys(of: event.id)
    if let selectedPublicKeyHex, pendingRepostEventID != nil {
      keys.insert(selectedPublicKeyHex.lowercased())
    }
    return keys.count
  }

  private var zapCount: Int {
    zapReceipts.count
  }

  private var zapAmountSatoshis: Int {
    let millisatoshis = zapReceipts.reduce(Int64(0)) { partialResult, receipt in
      let sum = partialResult.addingReportingOverflow(receipt.amountMillisatoshis)
      return sum.overflow ? Int64.max : sum.partialValue
    }
    return Int(min(max(0, millisatoshis / 1_000), Int64(Int.max)))
  }

  private var zapSenders: [ZapSenderSummary] {
    _ = zapSenderProfileRevision
    let totals = ZapSenderAggregation.grouped(receipts: Array(zapReceipts))
    let keys = Set(totals.filter { !$0.isAnonymous }.map(\.publicKey))
    guard !keys.isEmpty else {
      return ZapSenderSummary.make(totals: totals, profiles: [:])
    }

    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    )
    let fetched = (try? modelContext.fetch(descriptor)) ?? []
    let profiles = Dictionary(fetched.map { ($0.publicKey, $0) }, uniquingKeysWith: { first, _ in first })
    return ZapSenderSummary.make(totals: totals, profiles: profiles)
  }

  private var missingZapSenderPublicKeys: [String] {
    zapSenders.compactMap { sender in
      guard !sender.isAnonymous,
        !(sender.profile?.name.isValidName() ?? false)
      else {
        return nil
      }
      return sender.publicKey.lowercased()
    }
  }

  private var zapSenderProfileHydrationKey: String {
    "\(event.id)|\(missingZapSenderPublicKeys.sorted().joined(separator: ","))"
  }

  @MainActor
  private func hydrateMissingZapSenderProfilesIfNeeded() {
    let missingKeys = missingZapSenderPublicKeys
    guard !missingKeys.isEmpty else { return }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: missingKeys,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    ) {
      zapSenderProfileRevision += 1
    }
  }

  private func openZappersSheet() {
    eventPresenter.sheet = .zappers(eventID: event.id, senders: zapSenders)
  }

  @ViewBuilder
  private var eventFooter: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: EventActionMetrics.rowSpacing) {
        reactionControl
        commentControl
        repostControl
        if zapCount > 0 {
          zapReceiptIndicator
        }
        shareControl
        Spacer(minLength: 0)
      }
      // The row is taller than its icons so it is easy to tap. As the last
      // line of a card, that slack must not add to the space below it.
      .padding(
        .bottom, zapSenders.isEmpty && !showsParticipants ? -EventActionMetrics.rowSlack : 0)

      if !zapSenders.isEmpty {
        Button(action: openZappersSheet) {
          ZapSenderStack(senders: zapSenders)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows everyone who zapped this post")
      }

      if showsParticipants {
        EventDetails(
          date: event.createdAt,
          eventID: event.id,
          model: storedEngagement,
          clientName: event.clientName
        ) { kind in
          eventPresenter.sheet = .participants(kind, eventID: event.id, model: storedEngagement)
        }
      }
    }
  }

  @ViewBuilder
  private var reactionControl: some View {
    Button {
      toggleLike()
    } label: {
      LikeControlLabel(
        isLiked: isVisuallyLiked,
        isPublishing: isPublishingReaction,
        popID: likePopID,
        count: likeCount
      )
    }
    .buttonStyle(ReactionButtonStyle())
    .disabled(isPublishingReaction)
    .accessibilityLabel(isVisuallyLiked ? "Liked" : "Like")
    .accessibilityValue("\(likeCount) likes")
  }

  @ViewBuilder
  private var commentControl: some View {
    Button {
      if let onComment {
        onComment()
      } else {
        navigation.push(.thread(target: event.threadTarget))
      }
    } label: {
      EventCountIconLabel(
        systemImage: "bubble.left",
        activeSystemImage: "bubble.left",
        count: commentCount,
        isActive: false,
        activeColor: .primary
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel(isCommentedByCurrentUser ? "Commented" : "Comments")
    .accessibilityValue("\(commentCount) comments")
    .accessibilityHint(onComment == nil ? "Opens the thread" : "Writes a reply")
  }

  @ViewBuilder
  private var repostControl: some View {
    Menu {
      Button {
        publishRepost()
      } label: {
        Label("Repost", systemImage: "arrow.2.squarepath")
      }
      .disabled(isReposted)

      Button {
        openQuoteComposer()
      } label: {
        Label("Quote", systemImage: "square.and.pencil")
      }
    } label: {
      EventCountIconLabel(
        systemImage: "arrow.2.squarepath",
        activeSystemImage: "arrow.2.squarepath",
        count: repostCount,
        isActive: false,
        activeColor: .primary,
        showsCheck: isVisuallyReposted
      )
    }
    .buttonStyle(.plain)
    .disabled(isPublishingRepost)
    .accessibilityLabel(isVisuallyReposted ? "Reposted" : "Repost")
    .accessibilityValue("\(repostCount) reposts")
  }

  private var zapReceiptIndicator: some View {
    Button(action: openZappersSheet) {
      EventCountIconLabel(
        systemImage: "bolt",
        activeSystemImage: "bolt.fill",
        count: zapAmountSatoshis,
        isActive: isZappedByCurrentUser,
        activeColor: .orange
      )
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Zaps received")
    .accessibilityValue("\(zapAmountSatoshis) satoshis in \(zapCount) zaps")
    .accessibilityHint("Shows everyone who zapped this post")
  }

  @ViewBuilder
  private var shareControl: some View {
    Button(action: openShareSheet) {
      EventShareIconLabel()
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Share")
  }

  private func openShareSheet() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    eventPresenter.sheet = .share(event: event)
  }

  private func requestKey() {
    keyManager.requestSigningKey {
      if let onInteractionRequiresKey {
        onInteractionRequiresKey()
      } else {
        eventPresenter.sheet = .keyGenerator
      }
    }
  }

  private func openQuoteComposer() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    eventPresenter.sheet = .quote(
      QuoteComposerContext(
        event: event,
        authorDisplayName: authorDisplayName,
        authorAvatarURL: authorAvatarURL
      )
    )
  }

  private func toggleLike() {
    guard !isPublishingReaction, !isRemovingReaction else { return }

    guard keyManager.selectedPrivateKeyHex != nil,
      let author = keyManager.selectedPublicKeyHex
    else {
      requestKey()
      return
    }

    if isLiked {
      removeConfirmedLike(author: author)
      return
    }

    // A pending like has not landed in NostrEventStore yet: do not double-send
    // a second like or queue an unconfirmed deletion.
    guard pendingReactionEventID == nil else { return }

    isPublishingReaction = true
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like),
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }
      publishLike(privateKeyHex: privateKeyHex)
    }
  }

  private func publishLike(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      isPublishingReaction = false
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let reactionEvent = try EventReactionAction.makeLikeEvent(
        for: event,
        eventAddress: eventAddress,
        privateKeyHex: privateKeyHex
      )

      likePopID = UUID()
      withAnimation(.spring(response: 0.16, dampingFraction: 0.62)) {
        pendingReactionEventID = reactionEvent.event.id
        isPublishingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishReaction(reactionEvent, to: relayUrls)
    } catch {
      isPublishingReaction = false
      EfimerousManager.shared.showMessage("Could not create reaction")
    }
  }

  private func removeConfirmedLike(author: String) {
    isPublishingReaction = true
    let targetEventID = event.id
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like),
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }

      let references = await EventEngagementReader.likeReferences(for: targetEventID, by: author)
      guard !references.isEmpty,
        event.id == targetEventID,
        keyManager.selectedPublicKeyHex == author
      else {
        isPublishingReaction = false
        return
      }

      withAnimation(.spring(response: 0.16, dampingFraction: 0.68)) {
        isRemovingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()

      do {
        try await EventReactionAction.queueAndDeliverDeletions(
          for: references,
          author: author,
          privateKeyHex: privateKeyHex,
          nostrData: nostrData
        )
      } catch {
        isRemovingReaction = false
        EfimerousManager.shared.showMessage(error.localizedDescription)
      }
      isPublishingReaction = false
    }
  }

  private func publishRepost() {
    guard !isPublishingRepost else { return }
    guard !isReposted else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    let account = keyManager.selectedPublicKeyHex
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    isPublishingRepost = true
    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .repost),
        keyManager.selectedPublicKeyHex == account
      else {
        isPublishingRepost = false
        return
      }

      do {
        let draft = try await NIP18.prepareRepost(
          of: event.eventReference,
          relayURLs: relayUrls,
          allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
          modelContainer: nostrData.modelContainer
        )
        guard keyManager.selectedPublicKeyHex == account else {
          isPublishingRepost = false
          return
        }
        let repostEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
        withAnimation(.spring(response: 0.16, dampingFraction: 0.7)) {
          pendingRepostEventID = repostEvent.event.id
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        publishRepost(repostEvent, to: relayUrls)
      } catch {
        isPublishingRepost = false
        let message = (error as? NIP18.RepostError)?.localizedDescription ?? "Could not create repost"
        EfimerousManager.shared.showMessage(message)
      }
    }
  }

  private func publishRepost(_ repostEvent: PostEventContent, to relayUrls: [URL]) {
    var completedCount = 0
    var failedCount = 0

    for relayUrl in relayUrls {
      repostEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
        DispatchQueue.main.async {
          completedCount += 1

          if case .failure = result {
            failedCount += 1
          }

          guard completedCount == relayUrls.count else { return }
          finishRepostPublishing(repostEvent.event, relayCount: relayUrls.count, failedCount: failedCount)
        }
      }
    }
  }

  private func finishRepostPublishing(_ published: Event, relayCount: Int, failedCount: Int) {
    withAnimation(.spring(response: 0.18, dampingFraction: 0.78)) {
      isPublishingRepost = false
    }

    guard failedCount < relayCount else {
      withAnimation(.easeOut(duration: 0.15)) {
        pendingRepostEventID = nil
      }
      EfimerousManager.shared.showMessage("Could not send repost")
      return
    }

    // The repost stays shown as pending until the event store has it and
    // the card reads it back (`isReposted`).
    nostrData.storeAcceptedEvent(published)
  }

  private func publishReaction(_ reactionEvent: PostEventContent, to relayUrls: [URL]) {
    var completedCount = 0
    var failedCount = 0

    for relayUrl in relayUrls {
      reactionEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
        DispatchQueue.main.async {
          completedCount += 1

          if case .failure = result {
            failedCount += 1
          }

          guard completedCount == relayUrls.count else { return }
          finishReactionPublishing(reactionEvent.event, relayCount: relayUrls.count, failedCount: failedCount)
        }
      }
    }
  }

  private func finishReactionPublishing(_ published: Event, relayCount: Int, failedCount: Int) {
    withAnimation(.spring(response: 0.18, dampingFraction: 0.78)) {
      isPublishingReaction = false
    }

    guard failedCount < relayCount else {
      withAnimation(.easeOut(duration: 0.15)) {
        pendingReactionEventID = nil
      }
      EfimerousManager.shared.showMessage("Could not send reaction")
      return
    }

    // The like stays shown as pending until the event store has it and the
    // card reads it back (`isLiked`).
    nostrData.storeAcceptedEvent(published)
  }

  private func selectedRelayURLs() -> [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }

  private var eventAddress: String? {
    guard case .address(let coordinate, _, _, _, _) = event.threadTarget.focused else {
      return nil
    }
    return coordinate
  }
}

/// Who zapped a note, in one line: the avatars of the biggest zappers and the
/// name of the first. The amount is already on the zap button beside it, and
/// the full list opens in the zappers sheet.
private struct ZapSenderStack: View {
  private static let avatarLimit = 5
  private static let avatarSize: CGFloat = 22

  let senders: [ZapSenderSummary]

  var body: some View {
    HStack(spacing: 8) {
      HStack(spacing: -6) {
        ForEach(senders.prefix(Self.avatarLimit)) { sender in
          AvatarView(
            publicKey: sender.isAnonymous ? "" : sender.publicKey,
            url: sender.profile?.avatarURL,
            size: Self.avatarSize,
            animatesFallbackEyes: false
          )
          .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
        }
      }

      Text(title)
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .lineLimit(1)

      Image(systemName: "chevron.right")
        .font(.caption2.weight(.bold))
        .foregroundStyle(.tertiary)
    }
    .padding(.leading, 4)
    .padding(.trailing, 10)
    .padding(.vertical, 4)
    .background(.fill.tertiary, in: Capsule())
    .frame(minHeight: 32, alignment: .leading)
    .contentShape(Capsule())
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(title)
  }

  /// The senders arrive biggest first and capped at the preview limit, so a
  /// full preview may hide more people than it counts.
  private var title: String {
    guard let first = senders.first else { return "" }
    let others = senders.count - 1
    let isCapped = senders.count >= ZapSenderAggregation.previewLimit
    switch others {
    case 0:
      return "Zapped by \(first.displayName)"
    case 1 where !isCapped:
      return "Zapped by \(first.displayName) and 1 other"
    default:
      return "Zapped by \(first.displayName) and \(others)\(isCapped ? "+" : "") others"
    }
  }
}

/// The two lists of people a note's own screen opens besides its zappers.
extension EventParticipantKind {
  var title: String {
    switch self {
    case .reactions: "Reactions"
    case .reposts: "Reposts"
    }
  }

  func countLabel(_ count: Int, status: ParticipantStatus) -> String {
    if count == 0 && status != .complete { return title }
    let noun = count == 1 ? String(title.dropLast()) : title
    let suffix = status == .complete ? "" : "+"
    return "\(count.compactFormatted)\(suffix) \(noun)"
  }

  var emptyTitle: String { "No \(title) Yet" }

  var emptyMessage: String {
    switch self {
    case .reactions: "People who react to this post will appear here."
    case .reposts: "People who repost this post will appear here."
    }
  }

  var systemImage: String {
    switch self {
    case .reactions: "heart"
    case .reposts: "arrow.2.squarepath"
    }
  }

  var hint: String {
    switch self {
    case .reactions: "Shows everyone who reacted to this post"
    case .reposts: "Shows everyone who reposted this post"
    }
  }
}

/// The note's whole date, then "12 Reactions", "3 Reposts" and "via Amethyst",
/// below the zappers. Only completed requests can show a definitive zero.
private struct EventDetails: View {
  let date: Date
  let eventID: String
  @ObservedObject var model: StoredEngagementModel
  let clientName: String?
  let onOpen: (EventParticipantKind) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(EventDateFormatting.detailLabel(for: date))
        .font(.footnote)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .accessibilityLabel("Posted \(EventDateFormatting.fullDateFormatter.string(from: date))")

      ViewThatFits(in: .horizontal) {
        HStack(spacing: 16) { stats }
        VStack(alignment: .leading, spacing: 0) { stats }
      }
    }
  }

  @ViewBuilder
  private var stats: some View {
    countButton(.reactions, count: model.engagement.reactors[eventID]?.count ?? 0)
    countButton(.reposts, count: model.engagement.reposters[eventID]?.count ?? 0)
    if let clientName {
      Text("via \(clientName)")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(minHeight: 32)
        .accessibilityLabel("Posted from \(clientName)")
    }
  }

  private func countButton(_ kind: EventParticipantKind, count: Int) -> some View {
    let status = model.status(for: kind)
    return Button {
      onOpen(kind)
    } label: {
      HStack(spacing: 4) {
        Text(kind.countLabel(count, status: status))
        switch status {
        case .loading: ProgressView().controlSize(.mini)
        case .unavailable, .limited: Image(systemName: "exclamationmark.circle")
        case .complete: EmptyView()
        }
      }
      .font(.footnote.weight(.semibold))
      .foregroundStyle(.secondary)
      .monospacedDigit()
      .lineLimit(1)
      .frame(minHeight: 32)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(kind.countLabel(count, status: status))
    .accessibilityValue(status.description)
    .accessibilityHint(kind.hint)
  }
}

/// The ids of a note in the forms people paste: `nevent1` for other clients
/// (it carries relay hints and the author), the bare `note1`, and the hex id.
private struct CopyEventIdentifierMenu: View {
  let event: EventViewModel

  var body: some View {
    Menu {
      Button {
        copy(event.eventReference.encodedIdentifier)
      } label: {
        Label("Copy nevent", systemImage: "doc.on.doc")
      }

      Button {
        copy(event.eventReference.noteIdentifier)
      } label: {
        Label("Copy note", systemImage: "doc.on.doc")
      }

      Button {
        copy(event.id)
      } label: {
        Label("Copy Hex ID", systemImage: "number")
      }
    } label: {
      Label("Copy Event ID", systemImage: "number")
    }
  }

  private func copy(_ value: String?) {
    guard let value, !value.isEmpty else {
      EfimerousManager.shared.showMessage("Could not encode this event")
      return
    }
    UIPasteboard.general.string = value
    EfimerousManager.shared.showMessage("Copied")
  }
}

/// One person in the lists a note opens: who zapped, reacted or reposted.
private struct EventPersonRow: View {
  let publicKey: String
  let avatarURL: URL?
  let name: String
  let detail: String
  var mark: PostAttribution.Mark? = nil
  var opensProfile = true

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(
        publicKey: publicKey,
        url: avatarURL,
        size: 40,
        animatesFallbackEyes: false
      )

      VStack(alignment: .leading, spacing: 2) {
        Text(name)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)

        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 8)

      if let mark {
        markView(mark)
      }

      if opensProfile {
        Image(systemName: "chevron.right")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
      }
    }
    .contentShape(Rectangle())
  }

  @ViewBuilder
  private func markView(_ mark: PostAttribution.Mark) -> some View {
    switch mark {
    case .symbol(let name):
      Image(systemName: name)
        .font(.subheadline)
        .foregroundStyle(
          name == PostAttribution.likeSymbol ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
    case .emoji(let emoji):
      Text(emoji)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
  }
}

private extension ParticipantStatus {
  var description: String {
    switch self {
    case .loading: "Loading…"
    case .complete: ""
    case .limited: "Showing partial results"
    case .unavailable: "Couldn’t load all results"
    }
  }
}

/// The post and its sheet observe the same reads, including deletions.
private struct EventParticipantsSheet: View {
  let kind: EventParticipantKind
  @ObservedObject var model: StoredEngagementModel
  let onOpenProfile: (String) -> Void

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    let people = model.people(for: kind)
    let status = model.status(for: kind)
    NavigationStack {
      Group {
        if people.isEmpty {
          switch status {
          case .loading:
            ProgressView("Loading \(kind.title)…")
          case .complete:
            ContentUnavailableView(
              kind.emptyTitle, systemImage: kind.systemImage, description: Text(kind.emptyMessage))
          case .limited, .unavailable:
            ContentUnavailableView(status.description, systemImage: "exclamationmark.circle")
          }
        } else {
          VStack(spacing: 0) {
            if status != .complete {
              Text(status.description)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
            }
            EventParticipantsList(people: people, onOpenProfile: onOpenProfile)
          }
        }
      }
      .navigationTitle(kind.title)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
  }
}

/// One row per person, newest first. Names and pictures come from the cached
/// profiles, and fill in as the missing ones arrive.
private struct EventParticipantsList: View {
  let people: [EventEngagementReader.Participant]
  let onOpenProfile: (String) -> Void

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @Query private var profiles: [RUserProfile]

  init(
    people: [EventEngagementReader.Participant],
    onOpenProfile: @escaping (String) -> Void
  ) {
    self.people = people
    self.onOpenProfile = onOpenProfile
    let publicKeys = Set(people.map(\.publicKey))
    _profiles = Query(
      FetchDescriptor<RUserProfile>(predicate: #Predicate { publicKeys.contains($0.publicKey) }))
  }

  var body: some View {
    let profilesByKey = Dictionary(
      profiles.map { ($0.publicKey, $0) }, uniquingKeysWith: { first, _ in first })
    List(people) { person in
      let profile = profilesByKey[person.publicKey]
      let name = displayName(of: person, profile: profile)
      let date = EventDateFormatting.publicationLabel(for: person.date, now: .now)
      Button {
        onOpenProfile(person.publicKey)
      } label: {
        EventPersonRow(
          publicKey: person.publicKey,
          avatarURL: profile?.avatarUrl,
          name: name,
          detail: date,
          mark: person.reaction.map(PostAttribution.Mark.init(reaction:))
        )
      }
      .buttonStyle(.plain)
      .accessibilityLabel(accessibilityLabel(for: person, name: name))
    }
    .listStyle(.plain)
    .task(id: people.map(\.publicKey)) {
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: people.map(\.publicKey),
        nostrData: nostrData,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
      )
    }
  }

  private func displayName(
    of person: EventEngagementReader.Participant, profile: RUserProfile?
  ) -> String {
    if let name = profile?.name, name.isValidName() {
      return name
    }
    return (bech32_pubkey(person.publicKey) ?? person.publicKey).accordionString(index: 8)
  }

  private func accessibilityLabel(
    for person: EventEngagementReader.Participant, name: String
  ) -> String {
    let action: String
    switch person.reaction.map(PostAttribution.Mark.init(reaction:)) {
    case nil: action = "reposted"
    case .symbol(PostAttribution.likeSymbol): action = "liked"
    case .symbol: action = "disliked"
    case .emoji(let emoji): action = "reacted with \(emoji)"
    }
    return "\(name), \(action), \(EventDateFormatting.fullDateFormatter.string(from: person.date))"
  }
}

private struct ZapSendersSheet: View {
  let senders: [ZapSenderSummary]
  let onOpenProfile: (String) -> Void
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List(senders) { sender in
        Button {
          guard !sender.isAnonymous else { return }
          onOpenProfile(sender.publicKey)
        } label: {
          EventPersonRow(
            publicKey: sender.isAnonymous ? "" : sender.publicKey,
            avatarURL: sender.profile?.avatarURL,
            name: sender.displayName,
            detail: detailText(for: sender),
            opensProfile: !sender.isAnonymous
          )
        }
        .buttonStyle(.plain)
        .disabled(sender.isAnonymous)
        .accessibilityLabel(accessibilityLabel(for: sender))
      }
      .listStyle(.plain)
      .navigationTitle("Zaps")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
  }

  private func detailText(for sender: ZapSenderSummary) -> String {
    let zapWord = sender.zapCount == 1 ? "zap" : "zaps"
    if sender.amountSatoshis > 0 {
      return "\(sender.zapCount.compactFormatted) \(zapWord) · \(sender.amountSatoshis.compactFormatted) sats"
    }
    return "\(sender.zapCount.compactFormatted) \(zapWord)"
  }

  private func accessibilityLabel(for sender: ZapSenderSummary) -> String {
    "\(sender.displayName), \(detailText(for: sender))"
  }
}

/// The size and spacing of a post's actions. In a row (feeds, threads) they sit
/// together from the leading edge, Threads-style: a small icon, its count
/// beside it, a fixed gap to the next. In the reel's column they keep their
/// larger, centered form.
enum EventActionMetrics {
  static let rowIconSize: CGFloat = 15
  static let rowIconWeight: Font.Weight = .medium
  static let rowCountFont: Font = .footnote
  static let iconFrame: CGFloat = 22
  static let iconCountSpacing: CGFloat = 4
  /// Between one action and the next in a row.
  static let rowSpacing: CGFloat = 18
  /// The tappable height of an action in a row.
  static let rowHeight: CGFloat = 36
  /// The empty space below an icon inside its row.
  static let rowSlack: CGFloat = (rowHeight - iconFrame) / 2

  static let columnIconSize: CGFloat = 21
  static let columnIconFrame: CGFloat = 28
  static let columnHeight: CGFloat = 44

  static func iconFont(_ axis: EventActionLabelAxis) -> Font {
    axis == .vertical
      ? .system(size: columnIconSize, weight: .semibold)
      : .system(size: rowIconSize, weight: rowIconWeight)
  }

  static func countFont(_ axis: EventActionLabelAxis) -> Font {
    axis == .vertical ? .caption.weight(.semibold) : rowCountFont
  }

  static func iconFrameSize(_ axis: EventActionLabelAxis) -> CGFloat {
    axis == .vertical ? columnIconFrame : iconFrame
  }
}

private extension View {
  /// The tappable frame of one action: its own width in a row, the column's
  /// width in the reel.
  func eventActionFrame(_ axis: EventActionLabelAxis) -> some View {
    frame(
      maxWidth: axis == .vertical ? .infinity : nil,
      minHeight: axis == .vertical ? EventActionMetrics.columnHeight : EventActionMetrics.rowHeight,
      maxHeight: axis == .vertical ? nil : EventActionMetrics.rowHeight,
      alignment: axis == .vertical ? .center : .leading
    )
    .contentShape(Rectangle())
  }
}

/// The ellipsis of an event's menu, sized like the actions it sits with.
private struct EventOverflowIcon: View {
  @Environment(\.eventActionLabelAxis) private var axis

  var body: some View {
    Image(systemName: "ellipsis")
      .font(.system(size: axis == .vertical ? EventActionMetrics.columnIconSize : 17, weight: .semibold))
  }
}

private struct EventShareIconLabel: View {
  @Environment(\.eventActionLabelAxis) private var axis

  var body: some View {
    Image(systemName: "paperplane")
      .font(EventActionMetrics.iconFont(axis))
      .foregroundStyle(Color.primary)
      .frame(
        width: EventActionMetrics.iconFrameSize(axis),
        height: EventActionMetrics.iconFrameSize(axis)
      )
      .offset(y: 1)
      .eventActionFrame(axis)
  }
}

private struct EventCountIconLabel: View {
  let systemImage: String
  let activeSystemImage: String
  let count: Int
  let isActive: Bool
  let activeColor: Color
  var showsCheck: Bool = false

  @Environment(\.eventActionLabelAxis) private var axis

  var body: some View {
    let layout = axis == .vertical
      ? AnyLayout(VStackLayout(spacing: 2))
      : AnyLayout(HStackLayout(spacing: EventActionMetrics.iconCountSpacing))
    return layout {
      ZStack {
        Image(systemName: isActive ? activeSystemImage : systemImage)
          .font(EventActionMetrics.iconFont(axis))

        if showsCheck {
          Image(systemName: "checkmark")
            .font(.system(size: 7, weight: .bold))
        }
      }
      .foregroundStyle(isActive ? activeColor : Color.primary)
      .frame(
        width: EventActionMetrics.iconFrameSize(axis),
        height: EventActionMetrics.iconFrameSize(axis)
      )
      .offset(y: 1)

      if count > 0 {
        Text(compactCount)
          .font(EventActionMetrics.countFont(axis))
          .monospacedDigit()
          .foregroundStyle(isActive ? activeColor : Color.primary)
          .lineLimit(1)
      }
    }
    .eventActionFrame(axis)
  }

  private var compactCount: String {
    count.compactFormatted
  }
}

private struct ShareRecipientItem: Identifiable {
  let publicKey: String
  let profile: ProfileSearchProfile?

  var id: String { publicKey }
}

private struct EventShareSheet: View {
  let event: EventViewModel
  let isCompact: Bool
  let onRequestExpand: () -> Void
  let onOpenChat: (String) -> Void

  @EnvironmentObject private var outbox: DirectMessageOutbox

  @Environment(\.dismiss) private var dismiss
  @Environment(\.modelContext) private var modelContext
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @Query private var verifiedProfiles: [RUserProfile]

  @State private var searchText = ""
  @State private var messageText = ""
  @State private var selectedRecipientPublicKey: String?
  @State private var peopleSearch = ProfileSearchController()
  @State private var recentRecipientPublicKeys: [String] = []
  @State private var followingPublicKeys: [String] = []
  @State private var suggestions: [ProfileSearchProfile] = []
  @State private var sendingPublicKey: String?
  @State private var errorMessage: String?
  @State private var showKeyGenerator = false
  @FocusState private var isSearchFocused: Bool

  init(
    event: EventViewModel,
    isCompact: Bool,
    onRequestExpand: @escaping () -> Void,
    onOpenChat: @escaping (String) -> Void
  ) {
    self.event = event
    self.isCompact = isCompact
    self.onRequestExpand = onRequestExpand
    self.onOpenChat = onOpenChat
    let verifiedRaw = NIP05VerificationStatus.verified.rawValue
    _verifiedProfiles = Query(
      FetchDescriptor<RUserProfile>(
        predicate: #Predicate { $0.nip05VerificationStatusRaw == verifiedRaw }
      )
    )
  }

  private static let gridColumns = Array(
    repeating: GridItem(.flexible(), spacing: 12),
    count: 3
  )

  var body: some View {
    mainContent
      .onAppear {
        refreshSuggestions()
      }
      .onChange(of: searchText) { _, _ in
        scheduleSearch()
      }
      .onChange(of: isSearchFocused) { _, focused in
        if focused && isCompact {
          onRequestExpand()
        }
      }
      .task(id: nip05VerificationTaskID) {
        await verifyDisplayedNIP05Identifiers()
      }
      .onDisappear {
        peopleSearch.cancel()
      }
      .sheet(isPresented: $showKeyGenerator) {
        keyGeneratorSheet
      }
  }

  @ViewBuilder
  private var mainContent: some View {
    if activePublicKey == nil {
      List {
        noKeySection
      }
      .listStyle(.insetGrouped)
    } else {
      VStack(spacing: 0) {
        searchBar
          .padding(.horizontal, 16)
          .padding(.top, 22)
          .padding(.bottom, 12)

        recipientContent
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

        shareFooter
      }
    }
  }

  private var keyGeneratorSheet: some View {
    NavigationStack {
      KeyGen(initialMode: keyManager.keyCreationModeForSigning)
        .environmentObject(keyManager)
    }
  }

  private var activePublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private var trimmedSearchText: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var trimmedMessageText: String {
    messageText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var pastedPublicKey: String? {
    ProfileSearchController.pastedPublicKey(in: trimmedSearchText)
  }

  private var canSend: Bool {
    selectedRecipientPublicKey != nil && sendingPublicKey == nil
  }

  private var shareLink: String {
    NostrEventReference(
      id: event.id,
      relayHints: event.threadTarget.focused.relayHints,
      kind: event.kind,
      publicKey: event.pubkey
    ).canonicalLink
  }

  private var composedShareMessage: String {
    guard !trimmedMessageText.isEmpty else { return shareLink }
    return "\(trimmedMessageText)\n\n\(shareLink)"
  }

  private var searchBar: some View {
    HStack(spacing: 8) {
      Image(systemName: "magnifyingglass")
        .font(.subheadline.weight(.medium))
        .foregroundStyle(.secondary)

      TextField("Search", text: $searchText)
        .focused($isSearchFocused)
        .textFieldStyle(.plain)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .submitLabel(.search)

      if !searchText.isEmpty {
        Button {
          searchText = ""
        } label: {
          Image(systemName: "xmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.horizontal, 14)
    .frame(minHeight: 40)
    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
    .accessibilityElement(children: .contain)
  }

  @ViewBuilder
  private var recipientContent: some View {
    let items = displayedRecipientItems
    if items.isEmpty {
      if trimmedSearchText.isEmpty {
        ContentUnavailableView(
          "No Contacts Yet",
          systemImage: "person.2",
          description: Text("Search by name, NIP-05, or paste an npub to share.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if peopleSearch.isSearchingRelays {
        HStack(spacing: 10) {
          ProgressView()
            .controlSize(.small)
          Text("Searching relays...")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        searchEmptyState
          .padding(.horizontal, 16)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    } else if isCompact {
      ScrollView(.horizontal) {
        LazyHStack(alignment: .top, spacing: 14) {
          ForEach(items) { item in
            recipientAvatarButton(for: item, width: 84)
          }

          if peopleSearch.isSearchingRelays {
            ProgressView()
              .controlSize(.small)
              .frame(width: 64, height: 64)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
      }
      .scrollIndicators(.hidden)
    } else {
      ScrollView(.vertical) {
        LazyVGrid(columns: Self.gridColumns, spacing: 18) {
          ForEach(items) { item in
            recipientAvatarButton(for: item, width: nil)
          }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)

        if peopleSearch.isSearchingRelays {
          HStack(spacing: 10) {
            ProgressView()
              .controlSize(.small)
            Text("Searching relays...")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          .padding(.vertical, 12)
        }
      }
      .scrollDismissesKeyboard(.interactively)
    }
  }

  private func recipientAvatarButton(for item: ShareRecipientItem, width: CGFloat?) -> some View {
    ShareRecipientAvatarCell(
      publicKey: item.publicKey,
      profile: item.profile,
      isVerified: verifiedPublicKeys.contains(item.publicKey.lowercased()),
      isSelected: selectedRecipientPublicKey == item.publicKey,
      fixedWidth: width,
      action: {
        toggleRecipientSelection(item.publicKey)
      }
    )
  }

  private var shareFooter: some View {
    VStack(spacing: 12) {
      if let errorMessage {
        Text(errorMessage)
          .font(.caption)
          .foregroundStyle(.red)
          .frame(maxWidth: .infinity, alignment: .leading)
      }

      TextField("Message...", text: $messageText, axis: .vertical)
        .textFieldStyle(.plain)
        .textInputAutocapitalization(.sentences)
        .lineLimit(1...4)
        .padding(.horizontal, 2)

      Button(action: sendSelectedShare) {
        ZStack {
          Text("Send").opacity(sendingPublicKey != nil ? 0 : 1)
          if sendingPublicKey != nil {
            ProgressView()
              .controlSize(.small)
              .tint(Color(uiColor: .systemBackground))
          }
        }
      }
      .buttonStyle(ComposerPostButtonStyle(fillsWidth: true))
      .disabled(!canSend)
    }
    .padding(.horizontal, 16)
    .padding(.top, 12)
    .padding(.bottom, 12)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
  }

  private var displayedRecipientItems: [ShareRecipientItem] {
    if let pastedPublicKey,
      pastedPublicKey != activePublicKey,
      !contentSafety.isBlocked(pastedPublicKey)
    {
      return [
        ShareRecipientItem(
          publicKey: pastedPublicKey,
          profile: profile(for: pastedPublicKey)
        )
      ]
    }

    guard trimmedSearchText.isEmpty else {
      return displayedRecipients.map {
        ShareRecipientItem(publicKey: $0.publicKey, profile: $0.profile)
      }
    }

    let currentUserPublicKey = activePublicKey
    var seen = Set<String>()
    var items: [ShareRecipientItem] = []

    for publicKey in recentRecipientPublicKeys + followingPublicKeys {
      guard publicKey != currentUserPublicKey,
        !contentSafety.isBlocked(publicKey),
        seen.insert(publicKey).inserted
      else {
        continue
      }
      items.append(ShareRecipientItem(publicKey: publicKey, profile: profile(for: publicKey)))
    }

    for profile in suggestions {
      guard profile.publicKey != currentUserPublicKey,
        !contentSafety.isBlocked(profile.publicKey),
        seen.insert(profile.publicKey).inserted
      else {
        continue
      }
      items.append(ShareRecipientItem(publicKey: profile.publicKey, profile: profile))
    }

    return items
  }

  @ViewBuilder
  private var noKeySection: some View {
    Section {
      VStack(spacing: 14) {
        Image(systemName: "key")
          .font(.system(size: 34, weight: .regular))
          .foregroundColor(.secondary)

        Text("Add a Key")
          .font(.title3.weight(.semibold))

        Text("Save a private key before sharing posts over encrypted messages.")
          .font(.subheadline)
          .foregroundColor(.secondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 280)

        Button("Add Key") {
          showKeyGenerator = true
        }
        .buttonStyle(.inlineAction)
        .padding(.top, 4)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 32)
    }
    .listRowBackground(Color.clear)
  }

  private func toggleRecipientSelection(_ publicKey: String) {
    errorMessage = nil
    let nextSelection: String? = selectedRecipientPublicKey == publicKey ? nil : publicKey
    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
      selectedRecipientPublicKey = nextSelection
    }
    UISelectionFeedbackGenerator().selectionChanged()
  }

  private func sendSelectedShare() {
    guard let selectedRecipientPublicKey else { return }
    sendShare(to: selectedRecipientPublicKey)
  }

  /// Why a search found nobody, the same way Search says it.
  @ViewBuilder
  private var searchEmptyState: some View {
    if ProfileSearchText.normalizedQuery(trimmedSearchText).count
      < ProfileSearchController.minimumQueryLength
    {
      SearchEmptyState(
        systemImage: "text.cursor",
        title: "Keep Typing",
        message: "Enter at least two characters or paste a full npub."
      )
    } else if !NostrData.shared.isNetworkEnabled {
      SearchEmptyState(
        systemImage: "wifi.slash",
        title: "Offline",
        message: "Turn network access on to search for profiles."
      )
    } else if NostrData.shared.storedRelays.activeRelayAddresses.isEmpty {
      SearchEmptyState(
        systemImage: "network.slash",
        title: "No Active Relays",
        message: "Turn on a relay to search for profiles."
      )
    } else {
      SearchEmptyState(
        systemImage: "person.crop.circle.badge.questionmark",
        title: "No Results",
        message: "No profiles were found on your active relays."
      )
    }
  }

  private var displayedRecipients: [ProfileSearchResult] {
    peopleSearch.results.filter {
      $0.publicKey != activePublicKey && !contentSafety.isBlocked($0.publicKey)
    }
  }

  private func scheduleSearch() {
    guard let activePublicKey else {
      peopleSearch.cancel()
      return
    }

    let contentSafety = contentSafety
    peopleSearch.search(
      searchText,
      context: ProfileSearchController.Context(
        modelContext: modelContext,
        nostrData: NostrData.shared,
        activePublicKey: activePublicKey,
        isBlocked: { contentSafety.isBlocked($0) }
      )
    )
  }

  private var verifiedPublicKeys: Set<String> {
    Set(verifiedProfiles.map { $0.publicKey.lowercased() })
  }

  private var nip05VerificationTaskID: [String] {
    guard activePublicKey != nil else { return [] }
    return displayedRecipientItems.prefix(24).compactMap { item in
      let identifier = item.profile?.nip05.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !identifier.isEmpty else { return nil }
      return "\(item.publicKey):\(identifier)"
    }
  }

  private func verifyDisplayedNIP05Identifiers() async {
    let verified = verifiedPublicKeys
    for item in displayedRecipientItems.prefix(24) {
      guard !Task.isCancelled else { return }
      let publicKey = item.publicKey
      guard !verified.contains(publicKey.lowercased()),
        let identifier = item.profile?.nip05.trimmingCharacters(in: .whitespacesAndNewlines),
        !identifier.isEmpty
      else {
        continue
      }
      await NostrData.shared.verifyNIP05IfNeeded(forPublicKey: publicKey, identifier: identifier)
    }
  }

  private func refreshSuggestions() {
    refreshRecentRecipients()
    refreshFollowing()
    refreshCachedSuggestions()
  }

  private func refreshRecentRecipients() {
    guard let activePublicKey else {
      recentRecipientPublicKeys = []
      return
    }

    let currentUserPublicKey = activePublicKey
    var descriptor = FetchDescriptor<RDirectMessage>(
      predicate: #Predicate { message in
        message.senderPublicKey == currentUserPublicKey
      },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = 160

    let messages = (try? modelContext.fetch(descriptor)) ?? []
    var seen = Set<String>()
    var recipients: [String] = []

    for message in messages {
      let recipientPublicKey = message.recipientPublicKey
      guard recipientPublicKey != currentUserPublicKey,
        seen.insert(recipientPublicKey).inserted
      else {
        continue
      }

      recipients.append(recipientPublicKey)
      if recipients.count == 8 { break }
    }

    recentRecipientPublicKeys = recipients
  }

  private func refreshFollowing() {
    guard let activePublicKey else {
      followingPublicKeys = []
      return
    }

    let currentUserPublicKey = activePublicKey
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { contactList in
        contactList.publicKey == currentUserPublicKey
      }
    )
    descriptor.fetchLimit = 1

    guard let contactList = try? modelContext.fetch(descriptor).first else {
      followingPublicKeys = []
      return
    }

    var seen = Set<String>()
    followingPublicKeys = Array(
      contactList.effectiveFollowingPublicKeys
        .filter { publicKey in
          publicKey != currentUserPublicKey && seen.insert(publicKey).inserted
        }
        .prefix(30)
    )
  }

  private func refreshCachedSuggestions() {
    suggestions = ProfileSearchController.cachedProfiles(limit: 120, in: modelContext)
      .filter { profile in
        profile.publicKey != activePublicKey
          && !contentSafety.isBlocked(profile.publicKey)
          && profile.hasMetadata
      }
      .sorted {
        ProfileSearchController.sortTitle($0, publicKey: $0.publicKey)
          .localizedCaseInsensitiveCompare(
            ProfileSearchController.sortTitle($1, publicKey: $1.publicKey)
          ) == .orderedAscending
      }
  }

  private func profile(for publicKey: String) -> ProfileSearchProfile? {
    suggestions.first { $0.publicKey == publicKey }
      ?? peopleSearch.profile(for: publicKey, in: modelContext)
  }

  private func sendShare(to peerPublicKey: String) {
    guard sendingPublicKey == nil else { return }
    guard !contentSafety.isBlocked(peerPublicKey) else {
      errorMessage = "Unblock this account before sending."
      return
    }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    let relayURLs = activeRelayURLs()
    guard !relayURLs.isEmpty else {
      errorMessage = "Enable at least one relay before sending."
      return
    }

    errorMessage = nil
    sendingPublicKey = peerPublicKey

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newMessage) else {
        sendingPublicKey = nil
        return
      }
      performShare(to: peerPublicKey, privateKeyHex: privateKeyHex, relayURLs: relayURLs)
    }
  }

  private func performShare(
    to peerPublicKey: String,
    privateKeyHex: String,
    relayURLs: [URL]
  ) {
    do {
      guard let sender = DirectMessageSender(privateKeyHex: privateKeyHex, relayURLs: relayURLs) else {
        throw NostrEventSigningError.invalidPrivateKey
      }
      try outbox.sendText(composedShareMessage, to: peerPublicKey, from: sender)
    } catch {
      sendingPublicKey = nil
      errorMessage = DirectMessageOutbox.userFacingMessage(for: error)
      return
    }

    dismiss()
    onOpenChat(peerPublicKey)
  }

  private func activeRelayURLs() -> [URL] {
    return NostrData.shared.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }
}

private struct ShareRecipientAvatarCell: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  let publicKey: String
  let profile: ProfileSearchProfile?
  let isVerified: Bool
  let isSelected: Bool
  let fixedWidth: CGFloat?
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      VStack(spacing: 8) {
        ZStack(alignment: .bottomTrailing) {
          AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: 64)

          AvatarCornerSymbolBadge(systemImage: "checkmark.circle.fill", size: 20)
            .scaleEffect(isSelected ? 1 : 0.4)
            .opacity(isSelected ? 1 : 0)
            .animation(
              reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.62),
              value: isSelected
            )
        }

        VStack(spacing: 2) {
          HStack(spacing: 3) {
            Text(primaryLabel)
              .font(.footnote.weight(.medium))
              .foregroundStyle(.primary)
              .lineLimit(1)

            if hasDisplayName && isVerified {
              Image(systemName: "checkmark.seal.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .fixedSize()
                .layoutPriority(1)
                .accessibilityLabel("Verified NIP-05")
            }
          }

          Text(hasDisplayName ? shortPublicKey : " ")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .opacity(hasDisplayName ? 1 : 0)
        }
        .multilineTextAlignment(.center)
      }
      .frame(width: fixedWidth)
      .frame(maxWidth: fixedWidth == nil ? .infinity : nil)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
  }

  private var validName: String? {
    guard let name = profile?.name, name.isValidName() else { return nil }
    return name
  }

  private var hasDisplayName: Bool {
    validName != nil
  }

  private var primaryLabel: String {
    validName ?? shortPublicKey
  }

  private var shortPublicKey: String {
    (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 6)
  }
}

private struct AvatarCornerSymbolBadge: View {
  let systemImage: String
  let size: CGFloat

  var body: some View {
    Image(systemName: systemImage)
      .font(.system(size: size))
      .symbolRenderingMode(.palette)
      .foregroundStyle(Color(uiColor: .systemBackground), Color.primary)
      .frame(width: size, height: size)
      .overlay {
        Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2)
      }
      .accessibilityHidden(true)
  }
}

private struct LikeControlLabel: View {
  private static let likeColor = Color(
    red: 254.0 / 255.0,
    green: 1.0 / 255.0,
    blue: 51.0 / 255.0
  )

  let isLiked: Bool
  let isPublishing: Bool
  let popID: UUID
  let count: Int

  @State private var isPulsing = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.eventActionLabelAxis) private var axis

  var body: some View {
    let layout = axis == .vertical
      ? AnyLayout(VStackLayout(spacing: 2))
      : AnyLayout(HStackLayout(spacing: EventActionMetrics.iconCountSpacing))
    return layout {
      heartIcon

      if count > 0 {
        Text(compactCount)
          .font(EventActionMetrics.countFont(axis))
          .monospacedDigit()
          .foregroundColor(isLiked ? Self.likeColor : .primary)
          .lineLimit(1)
      }
    }
    .eventActionFrame(axis)
    .onAppear {
      updatePulse(isPublishing)
    }
    .onChange(of: isPublishing) { _, newValue in
      updatePulse(newValue)
    }
  }

  private var heartIcon: some View {
    heartGlyph
      .opacity(isPublishing ? (isPulsing ? 0.7 : 1) : 1)
      .symbolEffect(.bounce.up, options: .speed(1.15), value: reduceMotion ? nil : popID)
      .frame(
        width: EventActionMetrics.iconFrameSize(axis),
        height: EventActionMetrics.iconFrameSize(axis)
      )
  }

  private var heartGlyph: some View {
    ZStack {
      if isLiked {
        Image(systemName: "heart.fill")
      }

      Image(systemName: "heart")
    }
    .font(EventActionMetrics.iconFont(axis))
    .foregroundStyle(isLiked ? Self.likeColor : .primary)
  }

  private var compactCount: String {
    count.compactFormatted
  }

  private func updatePulse(_ shouldPulse: Bool) {
    guard shouldPulse else {
      isPulsing = false
      return
    }

    isPulsing = false
    withAnimation(.easeInOut(duration: 0.5).repeatForever(autoreverses: true)) {
      isPulsing = true
    }
  }

}

private struct ReactionButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
  }
}

private struct EventReferencePreviewModel: Equatable {
  let item: FeedItem
  let profile: FeedProfileSnapshot?
  var mentionProfileNames: [String: String] = [:]
  var reposterProfile: FeedProfileSnapshot?
}

/// A quoted poll or voice message: resolved by id only, never a thread.
private struct LookupOnlyPreviewModel: Equatable {
  let event: LookupOnlyEvent
  let profile: FeedProfileSnapshot?
}

private enum QuoteCardLayoutMetrics {
  static let avatarSize: CGFloat = 30
  static let authorSpacing: CGFloat = 8
  static let timestampSpacing: CGFloat = 6
  static let contentSpacing: CGFloat = 8
}

/// The author line of a quoted event: avatar, name, verification and time.
private struct QuotedAuthorHeader: View {
  let publicKey: String
  let profile: FeedProfileSnapshot?
  let date: Date

  var body: some View {
    HStack(spacing: QuoteCardLayoutMetrics.authorSpacing) {
      AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: QuoteCardLayoutMetrics.avatarSize)

      HStack(spacing: 4) {
        Text(displayName)
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)

        if profile?.isNIP05Verified == true {
          Image(systemName: "checkmark.seal.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.tint)
        }
      }

      Spacer(minLength: QuoteCardLayoutMetrics.timestampSpacing)

      EventPublicationTimeView(date: date, updatesPeriodically: false)
    }
  }

  var displayName: String {
    if let name = profile?.name, name.isValidName() {
      return name
    }

    return bech32_pubkey(publicKey)?.accordionString(index: 8)
      ?? publicKey.accordionString(index: 8)
  }
}

private struct EventInlineMedia: View {
  let presentation: EventPresentationModel

  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter

  @State private var isBlurred = true
  @State private var loadedAttachmentURLs = Set<String>()
  /// Natural shapes (width over height, not clamped) that pictures reported.
  @State private var loadedMediaAspectRatios: [URL: CGFloat] = [:]
  /// The natural shape of each picture as the last layout of this row used it.
  /// A plain reference on purpose: recording into it never invalidates the view,
  /// so a picture can report its size while SwiftUI is still updating the row.
  @State private var renderedMediaShapes = EventRenderedMediaShapes()

  var body: some View {
    media
      .onAppear {
        isBlurred = coordinator.blurredImages
      }
      .onChange(of: coordinator.blurredImages) { _, _ in
        isBlurred = coordinator.blurredImages
      }
  }

  @ViewBuilder
  private var media: some View {
    if let inlineImage = presentation.inlineImage {
      EventDecodedImageAttachment(image: inlineImage, isBlurred: $isBlurred)
    }

    if let soundCloud = presentation.soundCloud {
      SoundCloudEventPlayer(embed: soundCloud)
    }

    if let youTube = presentation.youTube {
      YouTubeEventPlayer(embed: youTube)
    }

    if presentation.mediaItems.count > 1 {
      mediaCarousel
    } else if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        videoView(for: videoUrl)
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else if let imageUrl = presentation.imageUrls.first {
      if shouldLoadAttachment(imageUrl) {
        imageView(for: imageUrl)
      } else {
        attachmentPlaceholder(for: [imageUrl])
      }
    }
  }

  @ViewBuilder
  private var mediaCarousel: some View {
    let items = presentation.mediaItems
    if items.map(\.url).allSatisfy(shouldLoadAttachment) {
      EventMediaCarousel(
        items: items,
        aspectRatio: { mediaAspectRatio(for: $0.url) }
      ) { item in
        switch item {
        case .image(let url):
          imageView(for: url, fillsFrame: true)
        case .video(let url):
          videoView(for: url, fillsFrame: true)
        }
      }
    } else {
      attachmentPlaceholder(
        for: items.map(\.url),
        includesVideo: presentation.videoUrl != nil
      )
    }
  }

  @ViewBuilder
  private func videoView(for videoUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)

    EventMediaFrame(aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: videoUrl)) {
      EventVideoAttachment(url: videoUrl, hasYouTubeAlternative: presentation.youTube != nil) { posterSize in
        recordMediaAspectRatio(posterSize, for: videoUrl)
      } onOpenFullscreen: {
        openFullscreenMedia(mediaItem)
      }
    }
    .usingYouTubeAlternative(for: videoUrl, available: presentation.youTube != nil)
  }

  @ViewBuilder
  private func imageView(for imageUrl: URL, fillsFrame: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    EventMediaFrame(
      aspectRatio: fillsFrame ? nil : mediaAspectRatio(for: imageUrl),
      showsPlaceholder: false
    ) {
      EventImageAttachment(
        url: imageUrl, isBlurred: isBlurred,
        naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
      ) { size in
        recordMediaAspectRatio(size, for: imageUrl)
      }
      .id(imageUrl)
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  private func mediaTapGesture(for mediaItem: EventFullscreenMediaItem) -> some Gesture {
    TapGesture()
      .onEnded {
        if isBlurred {
          withAnimation(.easeOut(duration: 0.16)) {
            isBlurred = false
          }
          return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
      }
  }

  private func openFullscreenMedia(_ mediaItem: EventFullscreenMediaItem) {
    if isBlurred {
      withAnimation(.easeOut(duration: 0.16)) {
        isBlurred = false
      }
      return
    }

    mediaPresenter.present(mediaItem, in: presentation.fullscreenItems)
  }

  private func shouldLoadAttachment(_ url: URL) -> Bool {
    if loadedAttachmentURLs.contains(url.absoluteString) {
      return true
    }

    switch coordinator.selectedAttachmentLoadingMode {
    case .automatically:
      return true
    case .askFirst:
      return false
    }
  }

  private func attachmentPlaceholder(for urls: [URL], includesVideo: Bool = false) -> some View {
    EventAttachmentPlaceholder(
      count: urls.count,
      includesVideo: includesVideo,
      aspectRatio: urls.first.map(mediaAspectRatio(for:)) ?? EventMediaLayout.fallbackAspectRatio,
      action: {
        withAnimation(.easeOut(duration: 0.16)) {
          for url in urls {
            loadedAttachmentURLs.insert(url.absoluteString)
          }
          isBlurred = coordinator.blurredImages
        }
      }
    )
  }

  /// What the picture's own shape is, if this row or an earlier one learned it.
  /// Reading it for layout also notes it as drawn (see `renderedMediaShapes`).
  private func naturalMediaAspectRatio(for url: URL) -> CGFloat? {
    let ratio =
      loadedMediaAspectRatios[url]
      ?? EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    renderedMediaShapes.naturalAspectRatios[url] = ratio
    return ratio
  }

  private func mediaAspectRatio(for url: URL) -> CGFloat {
    naturalMediaAspectRatio(for: url).map(EventMediaLayout.sanitizedAspectRatio)
      ?? presentation.aspectRatio(for: url)
      ?? EventMediaLayout.fallbackAspectRatio
  }

  private func recordMediaAspectRatio(_ size: CGSize, for url: URL) {
    guard EventMediaAspectRatioCache.shared.record(size: size, for: url) != nil,
      let natural = EventMediaAspectRatioCache.shared.naturalAspectRatio(for: url)
    else {
      return
    }
    // A picture that decoded before can report from a cache hit while SwiftUI is
    // still building the row, where state cannot change. The row drew this shape
    // already then, and rows built later read it from the shared cache.
    guard renderedMediaShapes.naturalAspectRatios[url] != natural,
      loadedMediaAspectRatios[url] != natural
    else {
      return
    }

    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      loadedMediaAspectRatios[url] = natural
    }
  }
}

/// Uses the same avatar column and content origin as the loaded event card.
struct EventCardSkeleton: View {
  var layout: EventViewLayout = .standard
  var showsActions = false
  var accessibilityLabel = "Loading post"
  var appliesVerticalPadding = true
  var fadesBottom = false

  var body: some View {
    Group {
      switch layout {
      case .standard, .threadReply:
        HStack(alignment: .top, spacing: avatarMetrics.contentSpacing) {
          avatar

          VStack(alignment: .leading, spacing: EventCardLayoutMetrics.contentSpacing) {
            author
            content
          }
        }
      case .threadFocus:
        VStack(alignment: .leading, spacing: EventCardLayoutMetrics.focusedContentSpacing) {
          HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
            avatar
            author
          }
          content
        }
      }
    }
    .padding(.vertical, appliesVerticalPadding ? EventCardLayoutMetrics.cardVerticalPadding : 0)
    .frame(maxWidth: .infinity, alignment: .leading)
    .skeletonShimmer()
    .fadedFromBottom(fadesBottom)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }

  private var avatarMetrics: EventCardLayoutMetrics.AvatarMetrics {
    EventCardLayoutMetrics.avatarMetrics(for: layout)
  }

  private var avatar: some View {
    Circle()
      .fill(SkeletonTone.strong)
      .frame(width: avatarMetrics.size, height: avatarMetrics.size)
      .frame(width: avatarMetrics.columnWidth, height: avatarMetrics.frameHeight)
  }

  private var author: some View {
    Capsule()
      .fill(SkeletonTone.strong)
      .frame(width: 132, height: 12)
      .frame(height: 18)
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: EventCardLayoutMetrics.contentSpacing) {
      Capsule()
        .fill(SkeletonTone.medium)
        .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13)
      Capsule()
        .fill(SkeletonTone.soft)
        .frame(maxWidth: 220, minHeight: 13, maxHeight: 13)

      if showsActions {
        EventActionsSkeleton()
      }
    }
  }
}

private extension View {
  @ViewBuilder
  func fadedFromBottom(_ isEnabled: Bool) -> some View {
    if isEnabled {
      mask {
        LinearGradient(
          stops: [
            .init(color: .black, location: 0),
            .init(color: .black.opacity(0.68), location: 0.35),
            .init(color: .black.opacity(0.24), location: 0.70),
            .init(color: .clear, location: 0.94),
          ],
          startPoint: .top,
          endPoint: .bottom
        )
      }
    } else {
      self
    }
  }
}

private struct EventActionsSkeleton: View {
  var body: some View {
    HStack(spacing: EventActionMetrics.rowSpacing) {
      ForEach(0..<4, id: \.self) { _ in
        Circle()
          .fill(SkeletonTone.soft)
          .frame(width: EventActionMetrics.rowIconSize, height: EventActionMetrics.rowIconSize)
          .frame(width: EventActionMetrics.iconFrame, height: EventActionMetrics.rowHeight)
      }
    }
  }
}

private struct MentionedNoteSkeleton: View {
  var accessibilityLabel = "Loading mentioned note"
  var showsActions = false

  @ScaledMetric(relativeTo: .subheadline) private var textLineHeight: CGFloat = 18

  var body: some View {
    VStack(alignment: .leading, spacing: QuoteCardLayoutMetrics.contentSpacing) {
      HStack(spacing: QuoteCardLayoutMetrics.authorSpacing) {
        Circle()
          .fill(SkeletonTone.strong)
          .frame(width: QuoteCardLayoutMetrics.avatarSize, height: QuoteCardLayoutMetrics.avatarSize)

        Capsule()
          .fill(SkeletonTone.strong)
          .frame(width: 112, height: 12)
          .frame(height: textLineHeight)

        Spacer(minLength: QuoteCardLayoutMetrics.timestampSpacing)

        Capsule()
          .fill(SkeletonTone.soft)
          .frame(width: 28, height: 10)
      }

      VStack(alignment: .leading, spacing: 0) {
        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 12, maxHeight: 12)
          .frame(height: textLineHeight)
        Capsule()
          .fill(SkeletonTone.soft)
          .frame(maxWidth: 210, minHeight: 12, maxHeight: 12)
          .frame(height: textLineHeight)
      }

      if showsActions {
        EventActionsSkeleton()
      }
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }
}

/// The media of a note answered by a reply, reduced to one small square: the
/// first picture, or a symbol where it does not load or the note has a video.
/// A note on its way out, as the quote composer and the share sheet show it:
/// the quoted-note card in its compact form (author, a few lines, a thumbnail
/// of the first picture), drawn from the note already on screen so nothing is
/// looked up again. It is not a button; it only shows what will be sent.
struct OutgoingNotePreview: View {
  let event: EventViewModel
  let authorDisplayName: String
  let authorAvatarURL: URL?

  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.modelContext) private var modelContext

  var body: some View {
    let presentation = EventRenderCache.shared.rendered(for: event)
    let excerpt = resolvedExcerpt(from: presentation)
    let thumbnail = ReplyContextThumbnail.Media(
      presentation: presentation,
      loadsImage: loadsThumbnail
    )

    HStack(alignment: .top, spacing: 10) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 8) {
          AvatarView(publicKey: event.pubkey, url: authorAvatarURL, size: 30)

          Text(authorDisplayName)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)

          Spacer(minLength: 6)

          EventPublicationTimeView(date: event.createdAt, updatesPeriodically: false)
        }

        if let excerpt {
          Text(excerpt)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let summaryText = event.typedContent?.summaryText {
          Text(summaryText)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          Text(thumbnail?.label ?? "Note")
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
      }

      if let thumbnail {
        ReplyContextThumbnail(media: thumbnail, isBlurred: coordinator.blurredImages)
      }
    }
    .embedCard()
    .accessibilityElement(children: .combine)
    .accessibilityLabel("Post by \(authorDisplayName)")
  }

  private func resolvedExcerpt(from presentation: EventPresentationModel) -> AttributedString? {
    let names = EventReferenceExcerpt.cachedMentionNames(
      forContent: event.content,
      in: modelContext
    )
    return EventReferenceExcerpt.attributedString(from: presentation, mentionNames: names)
  }

  /// The thumbnail follows the note's media rules: it loads only when
  /// attachments load automatically and the note shows without a warning.
  private var loadsThumbnail: Bool {
    guard coordinator.selectedAttachmentLoadingMode == .automatically else { return false }
    return event.contentPresentation(hideGeneralWarnings: coordinator.hideGeneralContentWarnings)
      == .display
  }
}

private struct ReplyContextThumbnail: View {
  struct Media {
    enum Source {
      case decoded(UIImage)
      case remote(URL)
      case symbol(String)
    }

    let source: Source
    /// Names the media when the note has no text to show.
    let label: String

    init?(presentation: EventPresentationModel, loadsImage: Bool) {
      let imageCount = presentation.imageUrls.count + (presentation.inlineImage == nil ? 0 : 1)
      if let image = presentation.inlineImage, loadsImage {
        source = .decoded(image)
      } else if let url = presentation.imageUrls.first, loadsImage {
        source = .remote(url)
      } else if imageCount > 0 {
        source = .symbol("photo")
      } else if presentation.videoUrl != nil || presentation.youTube != nil {
        source = .symbol("play.rectangle")
      } else {
        return nil
      }

      if imageCount > 1 {
        label = "\(imageCount) photos"
      } else if imageCount == 1 {
        label = "Photo"
      } else {
        label = "Video"
      }
    }
  }

  static let size: CGFloat = 52

  let media: Media
  let isBlurred: Bool

  var body: some View {
    RoundedRectangle(cornerRadius: EmbedCardChrome.thumbnailCornerRadius, style: .continuous)
      .fill(SkeletonTone.soft)
      .frame(width: Self.size, height: Self.size)
      .overlay {
        switch media.source {
        case .decoded(let image):
          Image(uiImage: image)
            .resizable()
            .scaledToFill()
            .blur(radius: isBlurred ? 8 : 0)
        case .remote(let url):
          KFImage(url)
            .setProcessor(
              DownsamplingImageProcessor(size: CGSize(width: Self.size * 3, height: Self.size * 3))
            )
            .resizable()
            .cancelOnDisappear(true)
            .scaledToFill()
            .blur(radius: isBlurred ? 8 : 0)
        case .symbol(let name):
          Image(systemName: name)
            .font(.title3)
            .foregroundStyle(.secondary)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.thumbnailCornerRadius, style: .continuous))
      .mediaBorder(cornerRadius: EmbedCardChrome.thumbnailCornerRadius)
      .accessibilityHidden(true)
  }
}

struct EventEmbeddedReferences: View {
  enum Style {
    case feed, message, compact
  }

  let presentation: EventPresentationModel
  let sourceEventID: String
  var style: Style = .feed

  var body: some View {
    ForEach(presentation.referenceEmbeds, id: \.self) { embed in
      switch embed {
      case .event(let reference):
        EventReferencePreview(
          reference: reference,
          sourceEventID: sourceEventID,
          missingTitle: style == .message ? "Shared post not found." : "Mentioned note not found.",
          unavailableTitle: style == .message ? "Shared post unavailable." : "Mentioned note unavailable.",
          loadingTitle: style == .message ? "Loading shared post" : "Loading mentioned note",
          accessibilityNoun: style == .message ? "shared post" : "mentioned note",
          role: style == .message ? .message : .quote,
          showsEventActions: style == .feed
        )
      case .article(let reference):
        ArticleReferencePreview(reference: reference)
      case .address(let reference):
        AddressableReferencePreview(reference: reference)
      case .youTube, .image, .video:
        EmptyView()
      }
    }
  }
}

struct EventReferencePreview: View {
  let reference: NostrEventReference
  let sourceEventID: String
  var missingTitle = "Mentioned note not found."
  var unloadableTitle = "Couldn’t load the mentioned note."
  var unavailableTitle = "Mentioned note unavailable."
  var loadingTitle = "Loading mentioned note"
  var accessibilityNoun = "mentioned note"
  var role: Role = .quote
  /// Feed quotes show the original's counters and actions. Compact previews
  /// used by the composer, messages and search omit them.
  var showsEventActions = false
  /// Who liked or zapped the post, for `.attributedPost`.
  var attribution: PostAttribution? = nil
  var onResolvedOriginal: ((FeedItem) -> Void)? = nil

  enum Role {
    /// A note quoted in another one's text: a card inside that note.
    case quote
    /// A post shared into a chat: the compact card, with an embedded repost's
    /// original on the same surface.
    case message
    case messageRepostOriginal
    /// The content of a repost, in the regular post layout under its attribution.
    case repostOriginal
    /// A post someone liked or zapped, in the regular post layout under a
    /// legend that says so. Unlike a repost's original it is looked up as any
    /// post, and may be a repost itself.
    case attributedPost
    /// The repost itself, opened from its share link.
    case repost
    /// The note a feed reply answers: a full post above the reply, with the
    /// thread line down its avatar column. Status and approval controls use
    /// the same columns while the original is unavailable.
    case replyParent

    var rendersReferencedPostInline: Bool {
      usesPostLayout || self == .replyParent
    }

    /// Drawn as a post of its own, with every state on the post's columns.
    var usesPostLayout: Bool {
      self == .repostOriginal || self == .attributedPost
    }

    var usesRepostOriginalLookup: Bool {
      self == .repostOriginal || self == .messageRepostOriginal
    }

    var framesPreview: Bool {
      self == .quote || self == .message
    }

    var showsMessageContent: Bool {
      self == .message || self == .messageRepostOriginal
    }
  }

  @EnvironmentObject private var keyManager: KeyManager

  private struct Identity: Hashable {
    let reference: NostrEventReference
    let source: String
    let account: String?
    let protectsExternalReads: Bool
  }

  var body: some View {
    EventReferenceCard(configuration: self)
      .id(Identity(
        reference: reference, source: sourceEventID, account: keyManager.selectedPublicKeyHex,
        protectsExternalReads: keyManager.requiresAuthenticationForExternalRelayReads
      ))
  }
}

struct RepostDetailView: View {
  let reference: NostrEventReference
  @StateObject private var eventPresenter = FeedEventPresenter()

  var body: some View {
    ScrollView {
      EventReferencePreview(
        reference: reference, sourceEventID: "", missingTitle: "Repost not found.",
        unloadableTitle: "Couldn’t load the repost.", unavailableTitle: "Repost unavailable.",
        loadingTitle: "Loading repost", accessibilityNoun: "repost", role: .repost
      )
      .padding(16)
    }
    .navigationTitle("Repost")
    .navigationBarTitleDisplayMode(.inline)
    .feedEventPresentations(eventPresenter)
  }
}

private struct ReferencedFeedPost: View {
  let item: FeedItem
  let attribution: PostAttribution?
  let onResolvedRepost: (FeedItem) -> Void

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @StateObject private var supplementStore = FeedEventSupplementStore(managesVisibleZapReceiptTargets: false)

  private struct SupplementRequest: Equatable {
    let item: FeedItem
    let account: String?
    let allowsExternalRelayReads: Bool
  }

  var body: some View {
    let request = SupplementRequest(
      item: item, account: keyManager.selectedPublicKeyHex,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
    FeedEventView(
      feedItem: item, supplement: supplementStore.supplement(for: item),
      attribution: attribution, onResolvedRepost: onResolvedRepost
    )
    .task(id: request) {
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      supplementStore.update(
        items: [request.item], selectedPublicKeyHex: request.account,
        allowsExternalRelayReads: request.allowsExternalRelayReads
      )
      if request.item.unresolvedRepostReference == nil {
        nostrData.requestZapReceipts(forEventID: request.item.eventId)
      }
    }
  }
}

struct EventReferenceStatus: View {
  let title: String
  let systemImage: String
  let alignsWithPost: Bool
  var actionTitle: String = "Try Again"
  var onRetry: (() -> Void)? = nil

  var body: some View {
    if alignsWithPost {
      HStack(alignment: .firstTextBaseline, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
        icon.frame(width: EventCardLayoutMetrics.avatarColumnWidth)

        VStack(alignment: .leading, spacing: 6) {
          message
          retryButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else {
      HStack(spacing: 12) {
        HStack(spacing: 10) {
          icon
          message
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)

        retryButton
      }
    }
  }

  private var icon: some View {
    Image(systemName: systemImage)
      .font(.title3)
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
  }

  private var message: some View {
    Text(title)
      .font(.subheadline)
      .foregroundStyle(.primary)
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private var retryButton: some View {
    if let onRetry {
      Button(actionTitle, action: onRetry)
        .buttonStyle(.inlineAction)
        .fixedSize(horizontal: !alignsWithPost, vertical: false)
    }
  }
}

extension Animation {
  /// For content that arrives after its row is on screen and changes its height.
  /// What is already known when a row appears shows without it.
  static let contentArrival = Animation.smooth(duration: 0.25)
}

private struct EventReferenceCard: View {
  private struct LookupScope: Equatable {
    let reference: NostrEventReference
    let account: String?
  }

  private struct LookupRequest: Equatable {
    let scope: LookupScope
    let allowsExternalRelayReads: Bool
    let attempt: Int
  }

  private enum Phase: Equatable {
    case loading
    case resolved(EventReferencePreviewModel)
    case resolvedLookupOnly(LookupOnlyPreviewModel)
    case resolvedArticle(ReferencedArticle)
    case resolvedZap(ReferencedZap)
    case unsupportedKind(Int)
    case externalRelayAuthorization([URL])
    /// Every relay that was asked answered without it.
    case notFound
    case expired
    /// A relay did not answer, so it may exist: offered again with a retry.
    case couldNotLoad
  }

  let configuration: EventReferencePreview
  private var reference: NostrEventReference { configuration.reference }
  private var sourceEventID: String { configuration.sourceEventID }

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator

  @State private var phase: Phase = .loading
  @State private var completedLookup: LookupRequest?
  /// Bumped by Try Again, which restarts the lookup.
  @State private var attempt = 0
  @State private var externalRelayApproval: LookupScope?
  @State private var isAuthorizingExternalRelay = false

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      switch configuration.role {
      case .quote, .message:
        if previewOwnsCardFrame {
          phaseContent
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
          phaseContent
            .frame(maxWidth: .infinity, alignment: .leading)
            .embedCard()
        }
      case .repostOriginal:
        repostOriginalContent
      case .attributedPost:
        attributedPostContent
      case .repost, .messageRepostOriginal:
        phaseContent
      case .replyParent:
        replyParentContent
      }
    }
    .animation(.contentArrival, value: phase)
    .task(id: lookupRequest) {
      await resolveReference(lookupRequest)
    }
    .onChange(of: lookupScope) { previous, current in
      externalRelayApproval = nil
      if previous.reference != current.reference { phase = .loading }
    }
    .task(id: reference.id) {
      await observeArrivalWhileUnresolved()
    }
    .task(id: resolvedProfileObserverTaskID) {
      await observePersistedProfilesWhileMissingMetadata()
    }
    .task(id: originalExpiration) {
      guard let deadline = originalExpiration else { return }
      do {
        try await NIP40.waitUntilExpiration(deadline)
        phase = .expired
      } catch {}
    }
  }

  private var previewOwnsCardFrame: Bool {
    guard configuration.role == .quote || configuration.role == .message else { return false }
    switch displayPhase {
    case .resolvedArticle(let found):
      return !shouldHide(found)
    case .resolved(let preview):
      return !shouldHide(preview.item) && preview.item.repostedArticle != nil && preview.item.repost != nil
    default:
      return false
    }
  }

  private var originalExpiration: Date? {
    switch displayPhase {
    case .resolved(let preview):
      return EventViewModel(feedItem: preview.item).expiresAt
    case .resolvedLookupOnly(let preview): return preview.event.expiresAt
    case .resolvedArticle(let article): return article.expiresAt
    case .resolvedZap(let zap): return zap.expiresAt
    default: return nil
    }
  }

  @ViewBuilder
  private var repostOriginalContent: some View {
    switch displayPhase {
    case .loading:
      EventCardSkeleton(
        showsActions: true,
        accessibilityLabel: configuration.loadingTitle,
        appliesVerticalPadding: false
      )
    case .resolved(let preview) where !shouldHide(preview.item):
      EventView(
        referencedNote: preview.item,
        appliesVerticalPadding: false,
        showsActionsMenu: false,
        showsReplyConversation: true
      )
    case .resolvedLookupOnly(let preview) where !shouldHide(preview.event):
      resolvedLookupOnlyPreview(preview)
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
    case .resolvedArticle, .resolvedZap, .externalRelayAuthorization:
      phaseContent
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
    default:
      phaseContent
    }
  }

  /// The legend shows from the start, and the post keeps the menu in it once
  /// it is there.
  @ViewBuilder
  private var attributedPostContent: some View {
    if case .resolved(let preview) = displayPhase, !shouldHide(preview.item) {
      feedPost(preview)
    } else {
      VStack(alignment: .leading, spacing: 6) {
        if let attribution = configuration.attribution {
          PostAttributionHeader(attribution: attribution) { EmptyView() }
        }
        repostOriginalContent
      }
      .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
    }
  }

  /// The post as feeds show it, opening on tap and with its own controls.
  private func feedPost(_ preview: EventReferencePreviewModel) -> some View {
    ReferencedFeedPost(item: preview.item, attribution: configuration.attribution) { original in
      if let repost = preview.item.resolvingRepost(with: original) {
        applyResolvedOriginal(repost)
      }
    }
  }

  // A new hosting cell measures its content before .task runs. Supply the
  // same view tree on that first pass, including media and safety checks.
  private var displayPhase: Phase {
    guard reference.id != sourceEventID else { return phase }
    switch phase {
    case .loading, .couldNotLoad, .notFound, .externalRelayAuthorization:
      return cachedResolvedPhase ?? phase
    case .resolved, .resolvedLookupOnly, .resolvedArticle, .resolvedZap, .unsupportedKind, .expired:
      return phase
    }
  }

  private var cachedResolvedPhase: Phase? {
    switch nostrData.cachedQuote(for: cachedReference) {
    case .note(let item):
      return .resolved(resolvedPreviewModel(for: item))
    case .lookupOnly(let event):
      return resolvedPhase(for: event)
    case .zap(let zap):
      return .resolvedZap(zap)
    case nil:
      return nil
    }
  }

  /// The answered note as a post, its loading placeholder, or its fallback card
  /// beside a neutral grayscale placeholder avatar so the thread stem always
  /// starts below an avatar.
  @ViewBuilder
  private var replyParentContent: some View {
    let current = displayPhase
    let showsPost = replyParentShowsPost(current)
    Group {
      switch current {
      case .loading:
        EventCardSkeleton(accessibilityLabel: configuration.loadingTitle)
      case .resolved(let preview) where showsPost:
        EventView(referencedNote: preview.item)
      default:
        HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
          IdentityFaceAvatarView(
            identity: "key-manager-placeholder",
            animatesEyes: false,
            isPlaceholder: true
          )
          .frame(width: EventCardLayoutMetrics.avatarSize, height: EventCardLayoutMetrics.avatarSize)
          .frame(
            width: EventCardLayoutMetrics.avatarColumnWidth,
            height: EventCardLayoutMetrics.avatarFrameHeight
          )

          phaseContent
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
      }
    }
    .padding(.bottom, ReplyThreadMetrics.spacing)
    .background(alignment: .topLeading) {
      ReplyThreadStem()
    }
  }

  private func replyParentShowsPost(_ phase: Phase) -> Bool {
    guard case .resolved(let preview) = phase else { return false }
    return !shouldHide(preview.item)
  }

  @ViewBuilder
  private var phaseContent: some View {
    Group {
      switch displayPhase {
      case .loading:
        MentionedNoteSkeleton(
          accessibilityLabel: configuration.loadingTitle,
          showsActions: configuration.showsEventActions
        )
      case .notFound:
        statusLabel(configuration.missingTitle, systemImage: "doc")
      case .unsupportedKind(let kind):
        let identifier = NostrEventReference(
          id: reference.id,
          relayHints: reference.relayHints,
          kind: kind,
          publicKey: reference.publicKey
        ).encodedIdentifier
        Button {
          if let identifier { EventIDClipboard.copy(identifier) }
        } label: {
          // A quote is already drawn on the card surface.
          if configuration.role.framesPreview {
            UnsupportedEventCard(kind: kind, action: identifier == nil ? nil : "Copy ID")
          } else {
            UnsupportedEventCard(kind: kind, action: identifier == nil ? nil : "Copy ID")
              .embedCard()
          }
        }
        .buttonStyle(.plain)
        .disabled(identifier == nil)
        .padding(
          .leading,
          configuration.role.usesPostLayout ? EventCardLayoutMetrics.contentLeadingInset : 0
        )
      case .expired:
        statusLabel(configuration.role == .repostOriginal ? "Original post expired" : "Post expired",
                    systemImage: "clock")
      case .couldNotLoad:
        statusLabel(
          configuration.unloadableTitle,
          systemImage: "exclamationmark.arrow.triangle.2.circlepath"
        ) {
          attempt += 1
        }
      case .externalRelayAuthorization(let relayURLs):
        Button(action: authorizeExternalRelayRead) {
          ExternalRelayApprovalCard(
            relayURLs: relayURLs,
            isAuthenticating: isAuthorizingExternalRelay
          )
        }
        .buttonStyle(.plain)
        .disabled(isAuthorizingExternalRelay)
      case .resolved(let preview):
        if shouldHide(preview.item) {
          statusLabel(configuration.unavailableTitle, systemImage: "eye.slash")
        } else if configuration.role == .repost {
          feedPost(preview)
        } else {
          if configuration.role == .message, let repost = preview.item.repost {
            VStack(alignment: .leading, spacing: QuoteCardLayoutMetrics.contentSpacing) {
              messageRepostAttribution(repost, profile: preview.reposterProfile)
              resolvedPostContent(preview)
            }
          } else {
            resolvedPostContent(preview)
          }
        }
      case .resolvedLookupOnly(let preview):
        if shouldHide(preview.event) {
          statusLabel(configuration.unavailableTitle, systemImage: "eye.slash")
        } else {
          resolvedLookupOnlyPreview(preview)
        }
      case .resolvedZap(let zap):
        if NIP40.hasExpired(zap.expiresAt)
          || contentSafety.shouldHide(
            eventID: zap.eventID,
            authorPublicKey: zap.contents?.senderPublicKey ?? zap.signerPublicKey)
        {
          statusLabel(configuration.unavailableTitle, systemImage: "eye.slash")
        } else if configuration.role.framesPreview || configuration.role == .messageRepostOriginal {
          ZapReferenceCard(zap: zap)
        } else {
          ZapReferenceCard(zap: zap).embedCard()
        }
      case .resolvedArticle(let found):
        if shouldHide(found) {
          statusLabel(configuration.unavailableTitle, systemImage: "eye.slash")
        } else {
          // A quote is already drawn on the card surface.
          RepostedArticlePreview(
            article: .version(found.reference, found.article),
            isFramed: previewOwnsCardFrame || (!configuration.role.framesPreview && configuration.role != .messageRepostOriginal),
            actionableVersion: found,
            showsActions: configuration.role.usesPostLayout
          )
        }
      }
    }
  }

  @ViewBuilder
  private func resolvedPostContent(_ preview: EventReferencePreviewModel) -> some View {
    if let article = preview.item.repostedArticle, let repost = preview.item.repost {
      RepostedArticlePreview(article: article, isFramed: previewOwnsCardFrame || !configuration.role.framesPreview) {
        navigation.push(.event(reference: repost.reference))
      }
    } else if let address = preview.item.repostedAddress, let repost = preview.item.repost {
      AddressableReferencePreview(address: address, isFramed: !configuration.role.framesPreview) {
        navigation.push(.event(reference: repost.reference))
      }
    } else if let original = preview.item.unresolvedRepostReference, let repost = preview.item.repost {
      if configuration.role == .message {
        EventReferencePreview(
          reference: original, sourceEventID: repost.eventId,
          missingTitle: "Reposted note not found.",
          unloadableTitle: "Couldn’t load the reposted note.",
          unavailableTitle: "Reposted note unavailable.",
          loadingTitle: "Loading reposted note", accessibilityNoun: "reposted note",
          role: .messageRepostOriginal
        )
      } else {
        NavigationLink("Open Repost", value: AppNavigation.Route.event(reference: repost.reference))
          .buttonStyle(.inlineAction)
      }
    } else {
      resolvedPreview(preview)
    }
  }

  private func messageRepostAttribution(_ repost: FeedRepost, profile: FeedProfileSnapshot?) -> some View {
    let name = QuotedAuthorHeader(publicKey: repost.publicKey, profile: profile, date: repost.createdAt)
      .displayName
    return Button {
      navigation.push(.event(reference: repost.reference))
    } label: {
      HStack(spacing: 6) {
        Image(systemName: "arrow.2.squarepath")
          .foregroundStyle(.secondary)
        AvatarView(publicKey: repost.publicKey, url: profile?.avatarURL, size: 18)
        EventRepostAttribution(displayName: name, isVerified: profile?.isNIP05Verified == true)
        EventPublicationTimeView(date: repost.createdAt, updatesPeriodically: false, font: .caption)
      }
      .font(.caption)
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Open repost by \(name)")
  }

  private func statusLabel(
    _ title: String,
    systemImage: String,
    actionTitle: String = "Try Again",
    onAction: (() -> Void)? = nil
  ) -> some View {
    EventReferenceStatus(
      title: title,
      systemImage: systemImage,
      alignsWithPost: configuration.role.usesPostLayout,
      actionTitle: actionTitle,
      onRetry: onAction
    )
  }

  private func resolvedPreview(_ preview: EventReferencePreviewModel) -> some View {
    let quotedEvent = EventViewModel(feedItem: preview.item)
    let quotedPresentation = EventRenderCache.shared.rendered(for: quotedEvent)
    let excerpt = resolvedExcerpt(
      from: quotedPresentation,
      mentionNames: preview.mentionProfileNames
    ).map(EventReferenceExcerpt.collapsingBlankLines)

    return VStack(alignment: .leading, spacing: QuoteCardLayoutMetrics.contentSpacing) {
      Button {
        if preview.item.isBlankNote, let identifier = reference.encodedIdentifier {
          EventIDClipboard.copy(identifier)
        } else {
          navigation.push(.event(reference: preview.item.repost?.reference ?? reference))
        }
      } label: {
        VStack(alignment: .leading, spacing: QuoteCardLayoutMetrics.contentSpacing) {
          QuotedAuthorHeader(
            publicKey: preview.item.pubkey,
            profile: preview.profile,
            date: preview.item.eventCreatedAt
          )

          if let typedContent = quotedEvent.typedContent {
            if case .poll(let poll) = typedContent, !poll.question.isEmpty {
              Text(poll.question)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if case .highlight = typedContent, configuration.role.showsMessageContent {
              EmptyView()
            } else {
              TypedPostBody(
                content: typedContent,
                sourceEventID: quotedEvent.id,
                descriptionLineLimit: 4,
                showsSourceCard: false
              )
            }
          } else if let excerpt {
            Text(excerpt)
              .font(.subheadline)
              .foregroundStyle(.primary)
              .lineLimit(configuration.role.showsMessageContent ? 6 : 3)
              .multilineTextAlignment(.leading)
              .frame(maxWidth: .infinity, alignment: .leading)
          } else if preview.item.isBlankNote {
            BlankNoteNotice()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        preview.item.isBlankNote
          ? "Copy the ID of the empty note by \(displayName(for: preview))"
          : preview.item.repost == nil
          ? "Open \(configuration.accessibilityNoun) by \(displayName(for: preview))"
          : "Open repost of \(displayName(for: preview))’s post"
      )

      if configuration.role.showsMessageContent {
        EventEmbeddedReferences(presentation: quotedPresentation, sourceEventID: quotedEvent.id, style: .compact)
        if case .highlight = quotedEvent.typedContent {
          TypedPostBody(
            content: quotedEvent.typedContent, sourceEventID: quotedEvent.id,
            descriptionLineLimit: 4, showsSourceEventActions: false
          )
        }
      }

      EventInlineMedia(presentation: quotedPresentation)

      if configuration.role.showsMessageContent,
        coordinator.selectedAttachmentLoadingMode == .automatically,
        let linkPreview = quotedPresentation.linkPreview
      {
        LinkPreviewCard(descriptor: linkPreview)
      }

      if quotedEvent.typedContent != nil {
        TypedPostInteraction(
          content: quotedEvent.typedContent,
          isAudioFramed: !configuration.role.framesPreview
        )
      }

      if configuration.showsEventActions {
        EventActionBar(
          event: quotedEvent,
          authorDisplayName: displayName(for: preview),
          authorAvatarURL: preview.profile?.avatarURL ?? quotedEvent.profileAvatarURL
        )
      }
    }
  }

  /// A compact typed event with its own counters when used as a feed quote.
  private func resolvedLookupOnlyPreview(_ preview: LookupOnlyPreviewModel) -> some View {
    let event = preview.event.post.map(EventViewModel.init(feedItem:))
    return VStack(alignment: .leading, spacing: QuoteCardLayoutMetrics.contentSpacing) {
      Button {
        if let event {
          navigation.push(.thread(target: event.threadTarget))
        } else {
          navigation.push(.profile(publicKey: preview.event.publicKey))
        }
      } label: {
        QuotedAuthorHeader(
          publicKey: preview.event.publicKey,
          profile: preview.profile,
          date: preview.event.createdAt
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(
        event == nil
          ? "Open profile of \(displayName(for: preview))"
          : "Open \(configuration.accessibilityNoun) by \(displayName(for: preview))"
      )

      switch preview.event.content {
      case .poll(let poll):
        if !poll.question.isEmpty {
          Text(poll.question)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
        }
      case .voiceMessage:
        EmptyView()
      case .picture(let post):
        TypedPostBody(
          content: preview.event.content,
          sourceEventID: preview.event.id,
          descriptionLineLimit: 4,
          showsSourceCard: false
        )
        EventInlineMedia(presentation: EventPresentationModel(picturePost: post, tags: preview.event.tags))
      case .video(let post):
        TypedPostBody(
          content: preview.event.content,
          sourceEventID: preview.event.id,
          descriptionLineLimit: 4,
          showsSourceCard: false
        )
        EventInlineMedia(presentation: EventPresentationModel(videoPost: post, tags: preview.event.tags))
      case .fileMetadata(let file):
        TypedPostBody(
          content: preview.event.content,
          sourceEventID: preview.event.id,
          descriptionLineLimit: 4,
          showsSourceCard: false
        )
        EventInlineMedia(presentation: EventPresentationModel(fileMetadata: file, tags: preview.event.tags))
      case .highlight:
        TypedPostBody(
          content: preview.event.content,
          sourceEventID: preview.event.id,
          descriptionLineLimit: 4,
          showsSourceCard: configuration.role != .quote,
          showsSourceEventActions: !configuration.role.showsMessageContent
        )
      }

      TypedPostInteraction(
        content: preview.event.content,
        isAudioFramed: !configuration.role.framesPreview
      )

      if configuration.showsEventActions, let event {
        EventActionBar(
          event: event,
          authorDisplayName: displayName(for: preview),
          authorAvatarURL: preview.profile?.avatarURL
        )
      }
    }
  }

  @MainActor
  private func resolveReference(_ request: LookupRequest) async {
    // A retained card can reappear after its author request was cancelled.
    // Refresh the author without collapsing the already measured content.
    switch phase {
    case .resolved(let preview):
      guard configuration.role != .repost else { return }
      applyStoredQuotedProfiles(for: preview.item)
      requestQuotedNoteProfilesIfNeeded(for: preview.item)
      return
    case .resolvedLookupOnly(let preview):
      applyStoredQuotedAuthorProfile(for: preview.event.publicKey)
      requestQuotedAuthorProfileIfNeeded(for: preview.event.publicKey)
      return
    case .resolvedArticle, .resolvedZap:
      return
    default:
      guard completedLookup != request else { return }
      phase = .loading
    }
    guard reference.id != sourceEventID else {
      completedLookup = request
      phase = .notFound
      return
    }
    if promoteFromCachedQuoteIfAvailable() { return }

    let resolution = await JobRunner.shared.run(
      EventReferenceLookupJob(
        reference: reference,
        allowsExternalRelayReads: externalRelayReadsAreAllowed,
        nostrData: nostrData,
        repostEventID: configuration.role.usesRepostOriginalLookup ? sourceEventID : nil
      )
    )
    guard !Task.isCancelled, request == lookupRequest else { return }
    completedLookup = request
    if promoteFromCachedQuoteIfAvailable() { return }

    switch resolution {
    case .note(let item):
      applyResolvedOriginal(item)
    case .lookupOnly(let event):
      applyResolvedTypedEvent(event)
    case .article(let article):
      phase = .resolvedArticle(article)
    case .zap(let zap):
      phase = .resolvedZap(zap)
    case .unsupportedKind(let kind):
      phase = .unsupportedKind(kind)
    case .needsExternalRelayApproval(let relayURLs):
      phase = .externalRelayAuthorization(relayURLs)
    case .notFound:
      phase = .notFound
    case .expired:
      phase = .expired
    case .couldNotLoad:
      phase = .couldNotLoad
    }
  }

  private var lookupScope: LookupScope {
    LookupScope(reference: reference, account: keyManager.selectedPublicKeyHex)
  }

  private var lookupRequest: LookupRequest {
    LookupRequest(scope: lookupScope, allowsExternalRelayReads: externalRelayReadsAreAllowed, attempt: attempt)
  }

  private var externalRelayReadsAreAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || externalRelayApproval == lookupScope
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay else { return }
    isAuthorizingExternalRelay = true
    let scope = lookupScope
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead(), scope == lookupScope else { return }
      externalRelayApproval = scope
    }
  }

  private var resolvedProfileObserverTaskID: String {
    guard configuration.role != .repost else { return "complete" }
    switch phase {
    case .resolved(let preview) where hasMissingQuotedProfileMetadata(for: preview.item):
      return "resolved:\(preview.item.eventId):\(preview.profile?.name ?? ""):\(preview.mentionProfileNames.count)"
    case .resolvedLookupOnly(let preview) where preview.profile?.name.isValidName() != true:
      return "lookup-only:\(preview.event.id)"
    default:
      return "complete"
    }
  }

  private func hasMissingQuotedProfileMetadata(for item: FeedItem) -> Bool {
    let keys = quotedProfileKeys(for: item)
    let stored = storedProfilesByPublicKey(for: keys)
    return keys.contains { stored[$0]?.hasFeedDisplayMetadata != true }
  }

  @MainActor
  private func observePersistedProfilesWhileMissingMetadata() async {
    guard configuration.role != .repost else { return }
    let resolvedItem: FeedItem?
    let resolvedLookupKey: String?
    switch phase {
    case .resolved(let preview) where hasMissingQuotedProfileMetadata(for: preview.item):
      resolvedItem = preview.item
      resolvedLookupKey = nil
    case .resolvedLookupOnly(let preview) where preview.profile?.name.isValidName() != true:
      resolvedItem = nil
      resolvedLookupKey = preview.event.publicKey
    default:
      return
    }

    let nostrData = nostrData
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
    let observerID = nostrData.observePersistedProfiles {
      Task { @MainActor in
        if let resolvedItem {
          applyStoredQuotedProfiles(for: resolvedItem)
          if !hasMissingQuotedProfileMetadata(for: resolvedItem) {
            continuation.finish()
          }
        } else if let resolvedLookupKey {
          applyStoredQuotedAuthorProfile(for: resolvedLookupKey)
          if profileSnapshot(for: resolvedLookupKey)?.name.isValidName() == true {
            continuation.finish()
          }
        }
      }
    }
    defer {
      nostrData.removePersistedProfileObserver(observerID)
      continuation.finish()
    }
    for await _ in stream {}
  }

  @MainActor
  private func observeArrivalWhileUnresolved() async {
    guard reference.id != sourceEventID else { return }
    if promoteFromCachedQuoteIfAvailable() {
      return
    }

    let noteID = reference.id
    let targetKind = cachedReference.kind
    let nostrData = nostrData
    let (stream, continuation) = AsyncStream.makeStream(of: Void.self)

    let rememberedObserverID = nostrData.observeRememberedNote(eventID: noteID) {
      if promoteFromCachedQuoteIfAvailable() {
        continuation.finish()
      }
    }
    let storedObserverID = RelayEventIngester.shared.observeStoredEvents { events in
      for event in events where event.id == noteID {
        if let targetKind, event.kind.integerValue != targetKind {
          continue
        }
        if configuration.role != .repostOriginal, NIP18.repostKinds.contains(event.kind.integerValue),
          EmbeddedEventLookup.matches(event, reference),
          let repost = FeedStoreReader.items(from: [event], store: .shared).first
        {
          applyResolvedOriginal(repost)
          continuation.finish()
        } else if event.kind == .textNote || event.kind == .custom(1111),
          EmbeddedEventLookup.matches(event, cachedReference),
          let item = NostrRelay.lookedUpItems([event], eventID: noteID).first
        {
          nostrData.rememberTextNote(item)
        } else if LookupOnlyEventKind.contains(event.kind.integerValue),
          EmbeddedEventLookup.matches(event, cachedReference),
          let lookupOnly = LookupOnlyEvent(event: event)
        {
          EmbeddedEventLookup.remember(lookupOnly)
          if promoteFromCachedQuoteIfAvailable() {
            continuation.finish()
          }
        }
      }
    }

    defer {
      nostrData.removeRememberedNoteObserver(id: rememberedObserverID, eventID: noteID)
      RelayEventIngester.shared.removeObserver(storedObserverID)
      continuation.finish()
    }

    for await _ in stream {}
  }

  @MainActor
  @discardableResult
  private func promoteFromCachedQuoteIfAvailable() -> Bool {
    switch phase {
    case .resolved, .resolvedLookupOnly, .resolvedArticle, .resolvedZap, .unsupportedKind, .expired:
      return true
    case .loading, .couldNotLoad, .notFound, .externalRelayAuthorization:
      break
    }

    switch nostrData.cachedQuote(for: cachedReference) {
    case .note(let item):
      applyResolvedOriginal(item)
      return true
    case .lookupOnly(let event):
      applyResolvedTypedEvent(event)
      return true
    case .zap(let zap):
      phase = .resolvedZap(zap)
      return true
    case nil:
      return false
    }
  }

  private func resolvedPhase(for event: LookupOnlyEvent) -> Phase {
    if configuration.role.rendersReferencedPostInline, let post = event.post {
      return .resolved(resolvedPreviewModel(for: post))
    }
    return .resolvedLookupOnly(
      LookupOnlyPreviewModel(event: event, profile: profileSnapshot(for: event.publicKey))
    )
  }

  @MainActor
  private func applyResolvedOriginal(_ item: FeedItem) {
    phase = .resolved(resolvedPreviewModel(for: item))
    configuration.onResolvedOriginal?(item)
    if configuration.role != .repost { requestQuotedNoteProfilesIfNeeded(for: item) }
  }

  @MainActor
  private func applyResolvedTypedEvent(_ event: LookupOnlyEvent) {
    if configuration.role.rendersReferencedPostInline, let post = event.post {
      applyResolvedOriginal(post)
    } else {
      phase = resolvedPhase(for: event)
      requestQuotedAuthorProfileIfNeeded(for: event.publicKey)
    }
  }

  @MainActor
  private func requestQuotedNoteProfilesIfNeeded(for item: FeedItem) {
    let orderedKeys = quotedProfileKeys(for: item)
    let stored = storedProfilesByPublicKey(for: orderedKeys)
    let missingKeys = orderedKeys.filter { key in
      stored[key]?.hasFeedDisplayMetadata != true
    }
    guard !missingKeys.isEmpty else { return }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: missingKeys,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    ) {
      applyStoredQuotedProfiles(for: item)
    }
  }

  @MainActor
  private func requestQuotedAuthorProfileIfNeeded(for publicKey: String) {
    let key = publicKey.lowercased()
    if storedProfilesByPublicKey(for: [key])[key]?.hasFeedDisplayMetadata == true {
      return
    }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: [key],
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    ) {
      applyStoredQuotedAuthorProfile(for: key)
    }
  }

  @MainActor
  private func applyStoredQuotedProfiles(for item: FeedItem) {
    guard case .resolved(let preview) = phase,
      preview.item.eventId == item.eventId
    else {
      return
    }
    let updated = resolvedPreviewModel(for: preview.item)
    guard updated != preview else { return }
    phase = .resolved(updated)
  }

  @MainActor
  private func applyStoredQuotedAuthorProfile(for publicKey: String) {
    let key = publicKey.lowercased()
    let snapshot = profileSnapshot(for: publicKey)

    switch phase {
    case .resolved(let preview) where preview.item.pubkey.lowercased() == key:
      guard snapshot != preview.profile else { return }
      phase = .resolved(
        EventReferencePreviewModel(
          item: preview.item,
          profile: snapshot,
          mentionProfileNames: preview.mentionProfileNames,
          reposterProfile: preview.reposterProfile
        )
      )
    case .resolvedLookupOnly(let preview) where preview.event.publicKey == key:
      guard snapshot != preview.profile else { return }
      phase = .resolvedLookupOnly(
        LookupOnlyPreviewModel(event: preview.event, profile: snapshot)
      )
    default:
      return
    }
  }

  private func resolvedPreviewModel(for item: FeedItem) -> EventReferencePreviewModel {
    if configuration.role == .repost {
      return EventReferencePreviewModel(item: item, profile: nil)
    }
    let authorKey = item.pubkey.lowercased()
    let mentionKeys = Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8))
    let stored = storedProfilesByPublicKey(for: quotedProfileKeys(for: item, mentionKeys: mentionKeys))
    let authorSnapshot = stored[authorKey].map(FeedProfileSnapshot.init)
    let mentionNames = Dictionary(
      mentionKeys.compactMap { key -> (String, String)? in
        let lowered = key.lowercased()
        guard let name = stored[lowered]?.name else { return nil }
        return (lowered, name)
      },
      uniquingKeysWith: { first, _ in first }
    )
    return EventReferencePreviewModel(
      item: item,
      profile: authorSnapshot,
      mentionProfileNames: mentionNames,
      reposterProfile: item.repost.flatMap { stored[$0.publicKey.lowercased()] }.map(FeedProfileSnapshot.init)
    )
  }

  private func quotedProfileKeys(for item: FeedItem, mentionKeys: [String]? = nil) -> [String] {
    var keys = [item.pubkey]
    if configuration.role == .message, let reposter = item.repost?.publicKey {
      keys.append(reposter)
    }
    keys.append(contentsOf: mentionKeys ?? Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8)))
    var seen = Set<String>()
    return keys.map { $0.lowercased() }.filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  private var cachedReference: NostrEventReference {
    guard configuration.role.usesRepostOriginalLookup else { return reference }
    return NostrEventReference(id: reference.id, publicKey: reference.publicKey)
  }

  private func profileSnapshot(for publicKey: String) -> FeedProfileSnapshot? {
    let key = publicKey.lowercased()
    return storedProfilesByPublicKey(for: [key])[key].map(FeedProfileSnapshot.init)
  }

  private func storedProfilesByPublicKey(for publicKeys: [String]) -> [String: RUserProfile] {
    let keys = Set(publicKeys.map { $0.lowercased() })
    guard !keys.isEmpty else { return [:] }
    let context = ModelContext(nostrData.modelContainer)
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    )
    let profiles = (try? context.fetch(descriptor)) ?? []
    return Dictionary(
      profiles.map { ($0.publicKey.lowercased(), $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private func displayName(for preview: LookupOnlyPreviewModel) -> String {
    QuotedAuthorHeader(
      publicKey: preview.event.publicKey,
      profile: preview.profile,
      date: preview.event.createdAt
    ).displayName
  }

  private func displayName(for preview: EventReferencePreviewModel) -> String {
    QuotedAuthorHeader(
      publicKey: preview.item.pubkey,
      profile: preview.profile,
      date: preview.item.eventCreatedAt
    ).displayName
  }

  private func resolvedExcerpt(
    from presentation: EventPresentationModel,
    mentionNames: [String: String]
  ) -> AttributedString? {
    EventReferenceExcerpt.attributedString(from: presentation, mentionNames: mentionNames)
  }

  /// A quoted poll or voice message follows the rules of a quoted note:
  /// content warnings, blocked authors and hidden events.
  private func shouldHide(_ event: LookupOnlyEvent) -> Bool {
    if let post = event.post { return shouldHide(post) }
    let warning = event.contentWarning
    return ContentSafetyPolicy.presentationDecision(
      isSensitive: warning.isSensitive,
      reason: warning.reason,
      tags: event.tags,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
    ) == .sensitiveUnavailable
      || contentSafety.shouldHide(eventID: event.id, authorPublicKey: event.publicKey)
  }

  private func shouldHide(_ found: ReferencedArticle) -> Bool {
    NIP40.hasExpired(found.expiresAt)
      || found.contentPresentation(hideGeneralWarnings: coordinator.hideGeneralContentWarnings) == .sensitiveUnavailable
      || contentSafety.shouldHide(
        eventID: found.reference.id, authorPublicKey: found.article.publicKey)
  }

  private func shouldHide(_ item: FeedItem) -> Bool {
    ContentSafetyPolicy.presentationDecision(
      isSensitive: item.isSensitiveContent,
      reason: item.sensitiveContentReason,
      hashtags: item.hashtags,
      tags: item.tags,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
    )
      == .sensitiveUnavailable
      || contentSafety.shouldHide(feedItem: item)
  }
}

struct EventPresentationModel {
  let contentFormatted: AttributedString?
  let contentWithoutImageLinks: AttributedString?
  let embeds: [EventContentEmbed]
  let mediaDimensions: [URL: EventMediaDimensions]
  let inlineImage: UIImage?
  let soundCloud: SoundCloudEmbed?

  var eventReferences: [NostrEventReference] {
    embeds.compactMap {
      guard case .event(let reference) = $0 else { return nil }
      return reference
    }
  }

  /// Compatibility for callers that intentionally render only one reference.
  var eventReference: NostrEventReference? { eventReferences.first }

  /// The embeds that render as a card of their own (a quoted event, an
  /// article or another addressable event), in the order the parser found them.
  var referenceEmbeds: [EventContentEmbed] {
    embeds.filter {
      switch $0 {
      case .event, .article, .address: return true
      case .youTube, .image, .video: return false
      }
    }
  }

  var youTube: YouTubeEmbed? {
    embeds.lazy.compactMap {
      guard case .youTube(let embed) = $0 else { return nil }
      return embed
    }.first
  }

  var imageUrls: [URL] {
    embeds.compactMap {
      guard case .image(let url) = $0 else { return nil }
      return url
    }
  }

  /// Pictures and videos in the order the post has them.
  var mediaItems: [EventMediaItem] {
    embeds.compactMap {
      switch $0 {
      case .image(let url): return .image(url)
      case .video(let url): return .video(url)
      case .event, .article, .address, .youTube: return nil
      }
    }
  }

  var hasText: Bool {
    !((contentWithoutImageLinks ?? contentFormatted)?.characters.isEmpty ?? true)
  }

  var fullscreenItems: [EventFullscreenMediaItem] {
    var seen = Set<String>()
    return mediaItems.map {
      switch $0 {
      case .image(let url): return EventFullscreenMediaItem.image(url: url)
      case .video(let url): return EventFullscreenMediaItem.video(url: url)
      }
    }
    .filter { seen.insert($0.id).inserted }
  }

  var videoUrl: URL? {
    embeds.lazy.compactMap {
      guard case .video(let url) = $0 else { return nil }
      return url
    }.first
  }

  /// The first web address in the text gets a preview, unless the post already
  /// shows something of its own: a picture, a video, a player or a quote.
  var linkPreview: LinkPreviewDescriptor? {
    guard embeds.isEmpty, inlineImage == nil, soundCloud == nil,
      let content = contentWithoutImageLinks
    else {
      return nil
    }
    return content.runs.lazy.compactMap { run in
      run.link.flatMap { LinkPreviewDescriptor.detect(url: $0.absoluteURL) }
    }.first
  }

  func aspectRatio(for url: URL) -> CGFloat? {
    mediaDimensions[url]?.aspectRatio
  }
}

enum EventReferenceExcerpt {
  /// A short excerpt shows a few lines only, so none of them is spent on the
  /// blank space between paragraphs.
  static func collapsingBlankLines(_ text: AttributedString) -> AttributedString {
    var result = text
    while let blank = result.range(of: "\n\n") {
      result.characters.remove(at: blank.lowerBound)
    }
    return result
  }

  static func attributedString(
    from presentation: EventPresentationModel,
    mentionNames: [String: String]
  ) -> AttributedString? {
    guard let visible = presentation.contentWithoutImageLinks ?? presentation.contentFormatted else {
      return nil
    }
    let resolved = NostrInlineText.resolvingProfileMentions(
      in: visible,
      displayNamesByPublicKey: mentionNames
    )
    let trimmed = NostrInlineText.trimmingBoundaryWhitespace(from: resolved)
    return trimmed.characters.isEmpty ? nil : trimmed
  }

  static func plainText(
    id: String,
    content: String,
    mentionNames: [String: String]
  ) -> String {
    let presentation = EventRenderCache.shared.rendered(id: id, content: content)
    if let formatted = attributedString(from: presentation, mentionNames: mentionNames) {
      return String(formatted.characters)
    }
    return NostrInlineText.displayContent(content)
  }

  static func cachedMentionNames(
    forContents contents: [String],
    in context: ModelContext
  ) -> [String: String] {
    var keys = Set<String>()
    for content in contents {
      for key in NostrInlineText.profileMentionPublicKeys(in: content).prefix(8) {
        keys.insert(key.lowercased())
      }
    }
    guard !keys.isEmpty else { return [:] }
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    )
    let profiles = (try? context.fetch(descriptor)) ?? []
    return Dictionary(
      profiles.map { ($0.publicKey.lowercased(), $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  static func cachedMentionNames(
    forContent content: String,
    in context: ModelContext
  ) -> [String: String] {
    cachedMentionNames(forContents: [content], in: context)
  }
}

extension EventPresentationModel {
  /// A picture post's pictures as media, shaped by their `imeta` dimensions.
  /// The text is drawn by the card, not here.
  init(picturePost post: NostrPicturePost, tags: [NostrTag]) {
    self.init(
      contentFormatted: nil,
      contentWithoutImageLinks: nil,
      embeds: post.pictures.map { .image($0.url) },
      mediaDimensions: NIP92MediaMetadata.dimensionsByURL(from: tags),
      inlineImage: nil,
      soundCloud: nil
    )
  }

  init(videoPost post: NostrVideoPost, tags: [NostrTag]) {
    var dimensions = NIP92MediaMetadata.dimensionsByURL(from: tags)
    if let width = post.width, let height = post.height, dimensions[post.url] == nil {
      dimensions[post.url] = EventMediaDimensions(width: width, height: height)
    }
    self.init(
      contentFormatted: nil,
      contentWithoutImageLinks: nil,
      embeds: [post.youTube.map { .youTube($0) } ?? .video(post.url)],
      mediaDimensions: dimensions,
      inlineImage: nil,
      soundCloud: nil
    )
  }

  init(fileMetadata file: NostrFileMetadata, tags: [NostrTag]) {
    var dimensions = NIP92MediaMetadata.dimensionsByURL(from: tags)
    if let width = file.width, let height = file.height, dimensions[file.url] == nil {
      dimensions[file.url] = EventMediaDimensions(width: width, height: height)
    }
    let embeds: [EventContentEmbed]
    switch file.mediaKind {
    case .image:
      embeds = [.image(file.url)]
    case .video:
      embeds = [.video(file.url)]
    case .audio, .file:
      embeds = []
    }
    self.init(
      contentFormatted: nil,
      contentWithoutImageLinks: nil,
      embeds: embeds,
      mediaDimensions: dimensions,
      inlineImage: nil,
      soundCloud: nil
    )
  }
}

enum EventMediaItem: Hashable, Sendable {
  case image(URL)
  case video(URL)

  var url: URL {
    switch self {
    case .image(let url), .video(let url): return url
    }
  }
}

struct EventMediaDimensions: Hashable, Sendable {
  let width: Int
  let height: Int

  var aspectRatio: CGFloat {
    EventMediaLayout.sanitizedAspectRatio(CGFloat(width) / CGFloat(height))
  }
}

enum EventMediaLayout {
  static let fallbackAspectRatio: CGFloat = 4 / 3
  /// The shape Open Graph and article banners are made for.
  static let bannerAspectRatio: CGFloat = 1.91
  private static let minimumAspectRatio: CGFloat = 2 / 5
  private static let maximumAspectRatio: CGFloat = 5 / 2

  /// Tall media is shown narrower instead of taller than this.
  /// The iPad, with room to spare, gets a little more.
  static let maximumHeight: CGFloat =
    UITraitCollection.current.userInterfaceIdiom == .pad ? 430 : 400
  /// Wide media and link previews stop here, so on a wide screen they are all
  /// as wide as each other: a 4:3 picture at the full height.
  static let maximumLandscapeWidth = maximumHeight * 4 / 3

  /// The widest a picture or video of this shape can be drawn.
  static func maximumWidth(aspectRatio: CGFloat) -> CGFloat {
    min(maximumHeight * aspectRatio, maximumLandscapeWidth)
  }

  /// On iPad a carousel stops at its row's trailing margin, so no item is cut
  /// at the edge of the reading column. Elsewhere it runs to the screen's edge.
  static let carouselTrailingOverflow: CGFloat =
    UITraitCollection.current.userInterfaceIdiom == .pad ? 0 : 1_000
  /// How far past its own leading edge a carousel can be seen: without limit,
  /// or on the iPad up to the row's margin, the given inset away.
  static func carouselLeadingOverflow(rowInset: CGFloat) -> CGFloat {
    UITraitCollection.current.userInterfaceIdiom == .pad ? rowInset : 1_000
  }

  /// Every item of a carousel is this tall.
  static let carouselHeight: CGFloat = 228
  static let carouselSpacing: CGFloat = 8

  /// Very wide or very narrow items are cropped, so that one always fits
  /// beside the text column and none becomes a sliver.
  static func carouselItemWidth(aspectRatio: CGFloat) -> CGFloat {
    carouselHeight * min(max(aspectRatio, 9 / 16), 4 / 3)
  }

  static func sanitizedAspectRatio(_ value: CGFloat) -> CGFloat {
    guard value.isFinite, value > 0 else { return fallbackAspectRatio }
    return min(max(value, minimumAspectRatio), maximumAspectRatio)
  }
}

extension View {
  /// Fills the frame it is given and crops what overflows, so a picture more
  /// extreme than `EventMediaLayout` allows still covers its frame instead of
  /// sitting in the middle with bars that read as an empty skeleton. Inside the
  /// limits the frame has the picture's own shape and nothing is cropped. The
  /// crop comes before any blur, so a blurred edge still fades into whatever is
  /// behind the picture, the shimmer included. `clipped()` does not clip
  /// touches, so the overflow is kept from answering them.
  ///
  /// With no `naturalAspectRatio` the picture's shape comes from the view
  /// itself. That is wrong for a view that reports a placeholder size until its
  /// image arrives (an `AnimatedImage` does), which stretched the bitmap to a
  /// square; pass the shape whenever it is known.
  func coveringMediaFrame(aspectRatio naturalAspectRatio: CGFloat? = nil) -> some View {
    Color.clear
      .overlay { aspectRatio(naturalAspectRatio, contentMode: .fill) }
      .clipped()
      .contentShape(Rectangle())
  }
}

extension View {
  /// The shape of a picture or video in a list: as wide as it is offered, with
  /// the height that follows from that width alone. A list measuring a row may
  /// offer less height than that, and a plain `.fit` would shrink the media
  /// inside its post. Cap tall media by width (`EventMediaLayout.maximumWidth`).
  func mediaShape(_ aspectRatio: CGFloat) -> some View {
    self.aspectRatio(aspectRatio, contentMode: .fit)
      .fixedSize(horizontal: false, vertical: true)
  }
}

extension View {
  /// `aspectRatio(_:contentMode:)` that leaves the view alone without a ratio.
  /// The system version with `nil` sizes by the view's ideal size, which for a
  /// `GeometryReader` is a fixed square.
  @ViewBuilder
  fileprivate func fittingAspectRatio(_ aspectRatio: CGFloat?) -> some View {
    if let aspectRatio {
      mediaShape(aspectRatio)
    } else {
      self
    }
  }
}

/// Downsampling shared by every still image in a post, so a picture seen in the
/// feed, a profile and a thread resolves to the same memory-cache entry.
enum EventStillImageLoader {
  static let processor = DownsamplingImageProcessor(size: CGSize(width: 1_024, height: 768))

  /// The decoded image when Kingfisher already holds it in memory.
  static func memoryCachedImage(for url: URL) -> UIImage? {
    ImageCache.default.retrieveImageInMemoryCache(
      forKey: url.cacheKey,
      options: [.processor(processor)]
    )
  }
}

/// Photos are drawn inline. A placeholder fills their space while loading or
/// blurred, then leaves the loaded image's transparent areas clear.
private struct EventImageAttachment: View {
  let url: URL
  let isBlurred: Bool
  /// The picture's own shape when it is already known, so it is drawn at that
  /// shape from the first frame instead of one inferred from its loading view.
  let naturalAspectRatio: CGFloat?
  let onImageSize: (CGSize) -> Void

  private let usesAnimatedImage: Bool
  @State private var memoryImage: UIImage?
  @State private var hasLoaded: Bool

  init(
    url: URL, isBlurred: Bool, naturalAspectRatio: CGFloat?,
    onImageSize: @escaping (CGSize) -> Void
  ) {
    self.url = url
    self.isBlurred = isBlurred
    self.naturalAspectRatio = naturalAspectRatio
    self.onImageSize = onImageSize
    let usesAnimatedImage = ["gif", "webp", "svg"].contains(url.pathExtension.lowercased())
    self.usesAnimatedImage = usesAnimatedImage
    // A decoded still image can render on the first frame, without a loading flash.
    let cachedImage = usesAnimatedImage ? nil : EventStillImageLoader.memoryCachedImage(for: url)
    _memoryImage = State(initialValue: cachedImage)
    _hasLoaded = State(initialValue: cachedImage != nil)
  }

  var body: some View {
    let aspectRatio = memoryImage.map { $0.size.width / max($0.size.height, 1) }
      ?? naturalAspectRatio
    image
      .coveringMediaFrame(aspectRatio: aspectRatio)
      .blur(radius: isBlurred ? 40 : 0)
      .background {
        if !hasLoaded || isBlurred {
          EventMediaSkeleton()
        }
      }
  }

  @ViewBuilder
  private var image: some View {
    if let memoryImage {
      Image(uiImage: memoryImage)
        .resizable()
        .onAppear { onImageSize(memoryImage.size) }
    } else if usesAnimatedImage {
      AnimatedImage(
        url: url,
        context: [.imageThumbnailPixelSize: CGSize(width: 1_024, height: 768)]
      )
      .onSuccess { image, _, _ in finishLoading(size: image.size) }
      .resizable()
    } else {
      KFImage(url)
        .setProcessor(EventStillImageLoader.processor)
        .onSuccess { result in finishLoading(size: result.image.size) }
        .resizable()
        .cancelOnDisappear(true)
        .transition(.fade(duration: 0.16))
    }
  }

  private func finishLoading(size: CGSize) {
    onImageSize(size)
    hasLoaded = true
  }
}

extension EnvironmentValues {
  /// How far the content column sits in from its row's leading margin: the
  /// avatar column, where there is one.
  @Entry var carouselRowInset: CGFloat = 0
}

/// Several pictures and videos side by side, all of one height and each as wide
/// as its shape asks. It starts in line with the text and, while scrolling,
/// runs out to the screen's edges over whatever is beside the post. A card that
/// holds it clips it at its own border.
private struct EventMediaCarousel<ItemContent: View>: View {
  let items: [EventMediaItem]
  let aspectRatio: (EventMediaItem) -> CGFloat
  @ViewBuilder let itemContent: (EventMediaItem) -> ItemContent
  @Environment(\.carouselRowInset) private var rowInset

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: EventMediaLayout.carouselSpacing) {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
          itemContent(item)
            .frame(
              width: EventMediaLayout.carouselItemWidth(aspectRatio: aspectRatio(item)),
              height: EventMediaLayout.carouselHeight
            )
        }
      }
    }
    .scrollIndicators(.hidden)
    .scrollClipDisabled()
    .mask {
      // Rounded like the media, so an item cut at either edge keeps its shape.
      UnevenRoundedRectangle(
        topLeadingRadius: EmbedCardChrome.cornerRadius,
        bottomLeadingRadius: EmbedCardChrome.cornerRadius,
        bottomTrailingRadius: EmbedCardChrome.cornerRadius,
        topTrailingRadius: EmbedCardChrome.cornerRadius,
        style: .continuous
      )
      .padding(.leading, -EventMediaLayout.carouselLeadingOverflow(rowInset: rowInset))
      .padding(.trailing, -EventMediaLayout.carouselTrailingOverflow)
    }
    .frame(height: EventMediaLayout.carouselHeight)
  }
}

/// A single size and clipping shape for media in the feed, threads and quotes.
/// A carousel supplies the item size when there is no aspect ratio.
private struct EventMediaFrame<Content: View>: View {
  let aspectRatio: CGFloat?
  var showsPlaceholder = true
  @ViewBuilder let content: () -> Content

  var body: some View {
    GeometryReader { proxy in
      ZStack {
        if showsPlaceholder {
          EventMediaSkeleton()
        }

        content()
          .frame(width: proxy.size.width, height: proxy.size.height)
          .clipped()
      }
    }
    .fittingAspectRatio(aspectRatio)
    .frame(maxWidth: aspectRatio.map(EventMediaLayout.maximumWidth) ?? .infinity)
    .background {
      if showsPlaceholder {
        Color.secondary.opacity(0.08)
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
    .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

final class EventMediaAspectRatioCache: @unchecked Sendable {
  static let shared = EventMediaAspectRatioCache()

  private let values = NSCache<NSURL, NSNumber>()
  private let naturalValues = NSCache<NSURL, NSNumber>()

  private init() {
    values.countLimit = 512
    naturalValues.countLimit = 512
  }

  /// The shape of the frame for the picture, kept inside what the feed allows.
  func aspectRatio(for url: URL) -> CGFloat? {
    values.object(forKey: url as NSURL).map { CGFloat(truncating: $0) }
  }

  /// The picture's own width over height, as it reported it.
  func naturalAspectRatio(for url: URL) -> CGFloat? {
    naturalValues.object(forKey: url as NSURL).map { CGFloat(truncating: $0) }
  }

  @discardableResult
  func record(size: CGSize, for url: URL) -> CGFloat? {
    guard size.width > 0, size.height > 0 else { return nil }
    let natural = size.width / size.height
    guard natural.isFinite else { return nil }
    let aspectRatio = EventMediaLayout.sanitizedAspectRatio(natural)
    values.setObject(NSNumber(value: Double(aspectRatio)), forKey: url as NSURL)
    naturalValues.setObject(NSNumber(value: Double(natural)), forKey: url as NSURL)
    return aspectRatio
  }
}

/// The natural shape of each picture as a row last laid it out. A reference type
/// kept in `@State` so that writing to it, from a body or from an image view that
/// reports its size during an update, does not change the view's state.
final class EventRenderedMediaShapes {
  var naturalAspectRatios: [URL: CGFloat] = [:]
}

enum NIP92MediaMetadata {
  static func mimeTypesByURL(from tags: [NostrTag]) -> [URL: String] {
    var result: [URL: String] = [:]

    for tag in tags where tag.id.lowercased() == "imeta" {
      guard let urlValue = value(named: "url", in: tag.values),
        let url = URL(string: urlValue),
        let mimeType = value(named: "m", in: tag.values)
      else {
        continue
      }

      result[url] = mimeType
    }

    return result
  }

  static func dimensionsByURL(from tags: [NostrTag]) -> [URL: EventMediaDimensions] {
    var result: [URL: EventMediaDimensions] = [:]

    for tag in tags where tag.id.lowercased() == "imeta" {
      guard let urlValue = value(named: "url", in: tag.values),
        let url = URL(string: urlValue),
        let dimensionValue = value(named: "dim", in: tag.values),
        let dimensions = dimensions(from: dimensionValue)
      else {
        continue
      }

      result[url] = dimensions
    }

    return result
  }

  private static func value(named name: String, in values: [String]) -> String? {
    let prefix = "\(name.lowercased()) "
    for value in values {
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      guard trimmed.lowercased().hasPrefix(prefix) else { continue }
      let result = trimmed.dropFirst(prefix.count)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if !result.isEmpty {
        return result
      }
    }
    return nil
  }

  private static func dimensions(from value: String) -> EventMediaDimensions? {
    let components = value.lowercased().split(separator: "x", maxSplits: 1)
    guard components.count == 2,
      let width = Int(components[0]),
      let height = Int(components[1]),
      width > 0,
      height > 0
    else {
      return nil
    }

    return EventMediaDimensions(width: width, height: height)
  }
}

/// Only ordinary long notes use paged text. Typed posts own their own captions and media.
extension EventViewModel {
  var usesPagedText: Bool {
    typedContent == nil && unresolvedRepostReference == nil && repostedArticle == nil
      && repostedAddress == nil && (kind == 1 || kind == 1111) && content.utf8.count > 6_000
  }
}

struct PostTextPage {
  let presentation: EventPresentationModel
  let remainder: Substring

  static func split(_ source: Substring, limit: Int) -> (text: Substring, remainder: Substring) {
    let prefix = source.prefix(limit)
    guard prefix.endIndex != source.endIndex else { return (source, source[source.endIndex...]) }
    // Keep links, hashtags and references whole at normal page boundaries.
    let end = prefix.lastIndex(where: \.isWhitespace).map { source.index(after: $0) } ?? prefix.endIndex
    return (source[..<end], source[end...])
  }
}

/// NSCache supports concurrent reads and writes. Pages are immutable once
/// inserted, so a cell can read a prefetched page before its first layout.
private final class PostTextPreviewCache: @unchecked Sendable {
  private final class Entry {
    let page: PostTextPage
    init(_ page: PostTextPage) { self.page = page }
  }
  private let previews = NSCache<NSString, Entry>()

  init() {
    previews.totalCostLimit = 8 * 1_024 * 1_024
    previews.countLimit = 64
  }

  func removeAll() { previews.removeAllObjects() }

  func preview(for event: EventViewModel) -> PostTextPage {
    let key = event.id as NSString
    if let cached = previews.object(forKey: key) { return cached.page }
    let image = InlineNoteImage.match(in: event.content)
    let source = image?.displayText ?? event.content
    let split = PostTextPage.split(source[...], limit: 1_500)
    let model = EventRenderCache.shared.render(content: String(split.text), tags: event.tags)
    let page = PostTextPage(presentation: EventPresentationModel(
      contentFormatted: model.contentFormatted, contentWithoutImageLinks: model.contentWithoutImageLinks,
      embeds: model.embeds, mediaDimensions: model.mediaDimensions,
      inlineImage: image.flatMap { UIImage(data: $0.data) } ?? model.inlineImage, soundCloud: model.soundCloud
    ), remainder: split.remainder)
    previews.setObject(Entry(page), forKey: key, cost: event.content.utf8.count + model.textCost)
    return page
  }
}

/// Prefetch and subsequent pages run on this actor. First layout reads the
/// shared cache synchronously; a cold miss prepares only the bounded excerpt,
/// never an empty/spinner row that grows after a task starts.
actor PostTextRenderer {
  static let shared = PostTextRenderer()
  private nonisolated let previews = PostTextPreviewCache()

  func removeAll() { previews.removeAll() }

  nonisolated func initialPage(for event: EventViewModel) -> PostTextPage {
    previews.preview(for: event)
  }

  func preview(for event: EventViewModel) -> PostTextPage {
    initialPage(for: event)
  }

  func next(_ source: Substring, tags: [NostrTag]) -> PostTextPage {
    let split = PostTextPage.split(source, limit: 6_000)
    return PostTextPage(
      presentation: EventRenderCache.shared.render(content: String(split.text), tags: tags),
      remainder: split.remainder
    )
  }
}

extension EventPresentationModel {
  fileprivate var textCost: Int {
    let runs = (contentFormatted?.runs.count ?? 0) + (contentWithoutImageLinks?.runs.count ?? 0)
    return runs * 128
  }
}

private struct PostBodyText: View {
  @EnvironmentObject private var navigation: AppNavigation
  let event: EventViewModel
  let content: AttributedString?
  let names: [String: String]
  let initialPages: PostTextPages
  let expansion: ExpandedPosts

  private var isContentExpanded: Binding<Bool> {
    Binding(
      get: { expansion.isExpanded(event.id) },
      set: { expansion.setExpanded($0, for: event.id) }
    )
  }

  private var pages: Binding<PostTextPages> {
    Binding(
      get: { expansion.pages(for: event.id) ?? initialPages },
      set: { expansion.setPages($0, for: event.id) }
    )
  }

  var body: some View {
    Group {
      if let content {
        let resolved = NostrInlineText.resolvingProfileMentions(in: content, displayNamesByPublicKey: names)
        ExpandableEventText(content: resolved, isExpanded: isContentExpanded)
      } else {
        PagedPostText(event: event, names: names, state: pages)
          .id(event.id)
      }
    }
    .padding(.top, 2)
    .opensNostrLinks(with: navigation)
  }
}

extension View {
  /// People, posts and hashtags named in a text open in the app; any other
  /// address opens as usual.
  fileprivate func opensNostrLinks(with navigation: AppNavigation) -> some View {
    environment(\.openURL, OpenURLAction { url in
      if let publicKey = NostrInlineText.profilePublicKey(from: url) {
        navigation.push(.profile(publicKey: publicKey))
        return .handled
      }

      if let reference = NostrEventReference(url: url) {
        navigation.push(.event(reference: reference))
        return .handled
      }

      if let hashtag = NostrInlineText.hashtag(from: url) {
        navigation.push(.hashtag(hashtag: hashtag))
        return .handled
      }

      return .systemAction
    })
  }
}

/// A profile's bio. The people it mentions show by name, and they, its posts
/// and its hashtags open as they do in a post.
struct ProfileBioText: View {
  private static let maximumMentions = 8

  private let content: AttributedString
  private let mentionedPublicKeys: [String]

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @Query private var mentionedProfiles: [RUserProfile]

  init(about: String) {
    content = Self.formatted(about)
    let keys = Array(NostrInlineText.profileMentionPublicKeys(in: about).prefix(Self.maximumMentions))
    mentionedPublicKeys = keys
    _mentionedProfiles = Query(
      filter: #Predicate<RUserProfile> { keys.contains($0.publicKey) })
  }

  static func formatted(_ about: String) -> AttributedString {
    let text = NostrInlineText.displayContent(about)
    let linked = (try? AttributedString(
      markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
      ?? AttributedString(text)
    return EventRenderCache.applyingInlineActionsAndEmphasis(to: linked)
  }

  var body: some View {
    let names = Dictionary(
      mentionedProfiles.filter { $0.name.isValidName() }.map { ($0.publicKey, $0.name) },
      uniquingKeysWith: { first, _ in first })
    Text(NostrInlineText.resolvingProfileMentions(in: content, displayNamesByPublicKey: names))
      .opensNostrLinks(with: navigation)
      .task(id: mentionedPublicKeys) {
        let missing = mentionedPublicKeys.filter { names[$0] == nil }
        guard !missing.isEmpty else { return }
        ProfileMetadataHydrator.shared.requestMissingProfiles(
          publicKeys: missing, nostrData: nostrData,
          allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads)
      }
  }
}

/// The posts opened with Read More on one screen. Rows are recycled as they
/// scroll away and lose their own state, so the screen keeps this instead and
/// a post comes back as the person left it.
@MainActor
@Observable
final class ExpandedPosts {
  private var eventIDs: Set<String> = []
  /// The pages loaded so far of each open long post.
  private var pagesByEventID: [String: PostTextPages] = [:]

  nonisolated init() {}

  func isExpanded(_ id: String) -> Bool { eventIDs.contains(id) }

  func setExpanded(_ isExpanded: Bool, for id: String) {
    if isExpanded { eventIDs.insert(id) } else { eventIDs.remove(id) }
  }

  func pages(for id: String) -> PostTextPages? { pagesByEventID[id] }

  func setPages(_ pages: PostTextPages, for id: String) {
    pagesByEventID[id] = pages.isExpanded ? pages : nil
  }
}

struct PostTextPages {
  private(set) var eventID: String?
  private(set) var pages: [PostTextPage] = []
  private(set) var isExpanded = false
  private var attachments: EventPresentationModel?

  init() {}

  init(event: EventViewModel) {
    guard event.usesPagedText else { return }
    append(PostTextRenderer.shared.initialPage(for: event), for: event.id)
  }

  func presentation(for id: String) -> EventPresentationModel? {
    eventID == id ? attachments : nil
  }

  mutating func append(_ page: PostTextPage, for id: String) {
    if eventID != id {
      eventID = id
      pages = []
      isExpanded = false
    }
    pages.append(page)
    let first = pages[0].presentation
    attachments = EventPresentationModel(
      contentFormatted: first.contentFormatted, contentWithoutImageLinks: first.contentWithoutImageLinks,
      embeds: pages.flatMap { $0.presentation.embeds }, mediaDimensions: first.mediaDimensions,
      inlineImage: first.inlineImage, soundCloud: pages.lazy.compactMap { $0.presentation.soundCloud }.first
    )
  }

  mutating func expand() {
    guard !pages.isEmpty else { return }
    isExpanded = true
  }

  mutating func collapse() {
    pages = Array(pages.prefix(1))
    attachments = pages.first?.presentation
    isExpanded = false
  }
}

struct PagedPostText: View {
  let event: EventViewModel
  let names: [String: String]
  @Binding var state: PostTextPages
  @State private var loadingMore = false

  private var pages: [PostTextPage] {
    state.eventID == event.id ? state.pages : []
  }

  var body: some View {
    VStack(alignment: .leading, spacing: EventCardLayoutMetrics.contentSpacing) {
      ForEach(pages.indices, id: \.self) { index in
        let page = pages[index].presentation
        if let text = page.contentWithoutImageLinks ?? page.contentFormatted, !text.characters.isEmpty {
          Text(NostrInlineText.resolvingProfileMentions(in: text, displayNamesByPublicKey: names))
            .font(.body)
            .lineSpacing(3)
            .lineLimit(state.isExpanded ? nil : 8)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      if loadingMore {
        ProgressView().accessibilityLabel("Loading post")
      } else if let last = pages.last, !state.isExpanded || !last.remainder.isEmpty {
        Button("Read More") {
          state.expand()
          loadingMore = !last.remainder.isEmpty
        }
        .buttonStyle(.expandText)
      }
      if state.isExpanded {
        Button("Show Less") {
          loadingMore = false
          state.collapse()
        }
        .buttonStyle(.expandText)
      }
    }
    .task(id: loadingMore) {
      guard loadingMore, let last = pages.last, !last.remainder.isEmpty else { return }
      let page = await PostTextRenderer.shared.next(last.remainder, tags: event.tags)
      guard !Task.isCancelled else { return }
      state.append(page, for: event.id)
      loadingMore = false
    }
  }
}

private final class EventPresentationBox {
  let value: EventPresentationModel

  init(_ value: EventPresentationModel) {
    self.value = value
  }
}

/// Parsed text and media of events, keyed by event id. `NSCache` is safe from
/// any thread and rendering reads only its arguments, so presentations can be
/// prepared off the main thread before a cell asks for them.
final class EventRenderCache: @unchecked Sendable {
  static let shared = EventRenderCache()

  private static let maximumCost = 12 * 1_024 * 1_024
  private let cache = NSCache<NSString, EventPresentationBox>()
  private let prerenderQueue = DispatchQueue(label: "event.render.prerender", qos: .utility)

  private init() {
    cache.countLimit = 64
    cache.totalCostLimit = Self.maximumCost
  }

  func removeAll() {
    cache.removeAllObjects()
    Task { await PostTextRenderer.shared.removeAll() }
  }

  /// Parses, off the main thread, the events a list is about to show, so their
  /// cells read the cache instead of parsing during layout. Bounded by the
  /// list's prefetch window, which stays well under the cache's count limit.
  func prerender(_ events: [EventViewModel]) {
    let inputs = events.filter { event in
      guard event.unresolvedRepostReference == nil,
        event.repostedArticle == nil,
        event.repostedAddress == nil
      else { return false }
      switch event.typedContent {
      case .voiceMessage, .picture, .video, .fileMetadata, .highlight: return false
      case .poll, nil: return true
      }
    }
    guard !inputs.isEmpty else { return }
    prerenderQueue.async {
      for input in inputs {
        if input.usesPagedText {
          Task(priority: .utility) { _ = await PostTextRenderer.shared.preview(for: input) }
        } else {
          _ = self.rendered(for: input)
        }
      }
    }
  }

  func rendered(for event: EventViewModel) -> EventPresentationModel {
    // An unresolved repost shares the original's ID and has no original content yet;
    // an article or addressable repost shows its reference card, not note content.
    guard event.unresolvedRepostReference == nil,
      event.repostedArticle == nil,
      event.repostedAddress == nil
    else {
      return Self.emptyPresentation
    }
    switch event.typedContent {
    case .voiceMessage, .highlight:
      return Self.emptyPresentation
    case .picture(let post):
      return EventPresentationModel(picturePost: post, tags: event.tags)
    case .video(let post):
      return EventPresentationModel(videoPost: post, tags: event.tags)
    case .fileMetadata(let file):
      return EventPresentationModel(fileMetadata: file, tags: event.tags)
    case .poll, nil:
      return rendered(id: event.id, content: event.content, tags: event.tags)
    }
  }

  fileprivate static let emptyPresentation = EventPresentationModel(
    contentFormatted: nil, contentWithoutImageLinks: nil, embeds: [],
    mediaDimensions: [:], inlineImage: nil, soundCloud: nil
  )

  func rendered(id: String, content: String, tags: [NostrTag] = []) -> EventPresentationModel {
    let metadataKey = tags
      .filter { $0.id.lowercased() == "imeta" }
      .flatMap(\.values)
      .joined(separator: "|")
    let cacheKey = "\(id)|\(metadataKey)" as NSString
    if let cached = cache.object(forKey: cacheKey) {
      return cached.value
    }

    let rendered = render(content: content, tags: tags)
    let contentCost = max(content.utf8.count * 4, 1) + rendered.textCost
    cache.setObject(EventPresentationBox(rendered), forKey: cacheKey, cost: contentCost)
    return rendered
  }

  /// Text with its names, hashtags and addresses made tappable. Nothing is
  /// taken out for a card, so it suits text that shows no embeds of its own.
  func inlineText(id: String, content: String) -> AttributedString {
    let cacheKey = "inline|\(id)" as NSString
    if let cached = cache.object(forKey: cacheKey)?.value.contentFormatted {
      return cached
    }

    let text = NostrInlineText.shorteningAddresses(
      in: Self.applyingInlineActionsAndEmphasis(
        to: NostrInlineText.linkingWebAddresses(in: NostrInlineText.displayContent(content))))
    let presentation = EventPresentationModel(
      contentFormatted: text, contentWithoutImageLinks: nil, embeds: [],
      mediaDimensions: [:], inlineImage: nil, soundCloud: nil
    )
    cache.setObject(
      EventPresentationBox(presentation), forKey: cacheKey, cost: max(content.utf8.count * 4, 1))
    return text
  }

  /// A video post's title and caption as one text, for the Search reel.
  func videoCaption(id: String, video: NostrVideoPost) -> AttributedString {
    guard !video.description.isEmpty else { return AttributedString(video.title) }
    let description = inlineText(id: id, content: video.description)
    guard !video.title.isEmpty else { return description }
    return AttributedString(video.title + "\n") + description
  }

  fileprivate func render(content: String, tags: [NostrTag]) -> EventPresentationModel {
    let mediaDimensions = NIP92MediaMetadata.dimensionsByURL(from: tags)
    let mediaMIMETypes = NIP92MediaMetadata.mimeTypesByURL(from: tags)
    let inlineImageMatch = InlineNoteImage.match(in: content)
    let inlineImage = inlineImageMatch.flatMap { UIImage(data: $0.data) }
    let sourceContent = inlineImage == nil ? content : (inlineImageMatch?.displayText ?? "")
    let soundCloudMatch = SoundCloudEmbed.match(in: sourceContent)
    let textContent = soundCloudMatch?.displayText ?? sourceContent
    guard !textContent.isEmpty else {
      return EventPresentationModel(
        contentFormatted: nil,
        contentWithoutImageLinks: nil,
        embeds: [],
        mediaDimensions: mediaDimensions,
        inlineImage: inlineImage,
        soundCloud: soundCloudMatch?.embed
      )
    }

    let displayContent = NostrInlineText.displayContent(textContent)
    let parsedReferences = EventContentParser.references(in: displayContent)
    let attributed = Self.applyingInlineActionsAndEmphasis(
      to: NostrInlineText.linkingWebAddresses(in: parsedReferences.displayContent))
    var contentWithoutImageLinks = AttributedString()
    var embeds = parsedReferences.embeds

    for run in attributed.runs {
      let slice = attributed[run.range]

      guard let link = run.link else {
        contentWithoutImageLinks.append(slice)
        continue
      }

      let absoluteURL = link.absoluteURL
      let mimeType = mediaMIMETypes[absoluteURL]
      if absoluteURL.isImageType(mimeType: mimeType) {
        embeds.append(.image(absoluteURL))
        continue
      }

      if absoluteURL.isVideoType(mimeType: mimeType) {
        embeds.append(.video(absoluteURL))
        continue
      }

      if !embeds.contains(where: { embed in
        if case .youTube = embed { return true }
        return false
      }),
        let youTube = YouTubeEmbed(url: absoluteURL)
      {
        embeds.append(.youTube(youTube))
        continue
      }

      contentWithoutImageLinks.append(slice)
    }

    contentWithoutImageLinks = NostrInlineText.trimmingBoundaryWhitespace(
      from: NostrInlineText.shorteningAddresses(in: contentWithoutImageLinks)
    )

    return EventPresentationModel(
      contentFormatted: attributed,
      contentWithoutImageLinks: contentWithoutImageLinks,
      embeds: embeds,
      mediaDimensions: mediaDimensions,
      inlineImage: inlineImage,
      soundCloud: soundCloudMatch?.embed
    )
  }

  static func applyingInlineActionsAndEmphasis(to attributed: AttributedString) -> AttributedString {
    let plainText = String(attributed.characters)
    let ranges = NostrInlineText.emphasisRanges(in: plainText)
    let mentionTargets = NostrInlineText.profileMentionTargets(in: plainText)
    let eventLinks = NostrEventLinks.matches(in: plainText)

    guard !ranges.isEmpty || !mentionTargets.isEmpty || !eventLinks.isEmpty else {
      return attributed
    }

    var emphasized = attributed

    for textRange in ranges {
      guard let start = AttributedString.Index(textRange.lowerBound, within: emphasized),
        let end = AttributedString.Index(textRange.upperBound, within: emphasized)
      else {
        continue
      }

      emphasized[start..<end].font = .body.weight(.semibold)

      // Only `#`-marked tags open the hashtag feed; `$` tags stay emphasis.
      guard String(plainText[textRange.lowerBound]) == "#",
        let url = NostrInlineText.hashtagURL(for: String(plainText[textRange]))
      else {
        continue
      }
      emphasized[start..<end].link = url
    }

    for target in mentionTargets {
      guard let start = AttributedString.Index(target.range.lowerBound, within: emphasized),
        let end = AttributedString.Index(target.range.upperBound, within: emphasized),
        let url = NostrInlineText.profileURL(for: target.publicKey)
      else {
        continue
      }

      emphasized[start..<end].link = url
    }

    for eventLink in eventLinks {
      guard let start = AttributedString.Index(eventLink.range.lowerBound, within: emphasized),
        let end = AttributedString.Index(eventLink.range.upperBound, within: emphasized),
        let url = eventLink.url
      else {
        continue
      }

      emphasized[start..<end].link = url
    }

    return emphasized
  }
}

private struct EventDecodedImageAttachment: View {
  let image: UIImage
  @Binding var isBlurred: Bool

  var body: some View {
    let aspectRatio = EventMediaLayout.sanitizedAspectRatio(
      image.size.width / max(image.size.height, 1)
    )

    Image(uiImage: image)
      .resizable()
      .coveringMediaFrame()
      .blur(radius: isBlurred ? 40 : 0)
      .mediaShape(aspectRatio)
      .frame(maxWidth: EventMediaLayout.maximumWidth(aspectRatio: aspectRatio))
      .background {
        if isBlurred {
          EventMediaSkeleton()
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
      .onTapGesture {
        guard isBlurred else { return }
        withAnimation(.easeOut(duration: 0.16)) {
          isBlurred = false
        }
      }
      .accessibilityLabel("Image")
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct EventMediaSkeleton: View {
  /// Follows the media it stands in for: rounded in a post, square in the
  /// full-screen viewer, where pictures reach the screen edges.
  var cornerRadius: CGFloat = EmbedCardChrome.cornerRadius

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(SkeletonTone.soft)

      Image(systemName: "photo")
        .font(.system(size: 24, weight: .regular))
        .foregroundColor(.secondary.opacity(0.45))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .skeletonShimmer()
  }
}

struct SensitiveContentUnavailableView: View {
  var reason: String? = nil
  var onViewAnyway: (() -> Void)? = nil

  private var warningReason: String? {
    guard let reason else { return nil }
    let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        VStack(alignment: .leading, spacing: 3) {
          Text(onViewAnyway == nil ? "Sensitive Content Unavailable" : "Content Warning")
            .font(.subheadline.weight(.semibold))
          if onViewAnyway != nil, let warningReason {
            Text("This post was marked as “\(warningReason)”.")
              .font(.caption)
              .foregroundStyle(.secondary)
          } else {
            Text("This post is hidden by your sensitive-content settings or a's content policy.")
              .font(.caption)
              .foregroundStyle(.secondary)
          }
        }
      } icon: {
        Image(systemName: "eye.slash")
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)

      if let onViewAnyway {
        Button("View Anyway", systemImage: "eye", action: onViewAnyway)
          .buttonStyle(.inlineAction)
          .accessibilityHint("Shows this post without changing sensitive-content settings")
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 8)
  }
}

@MainActor
final class EventMediaPresenter: ObservableObject {
  @Published var item: EventFullscreenMediaItem?
  /// What the viewer can swipe through: the media of the post `item` is from.
  private(set) var gallery: [EventFullscreenMediaItem] = []

  func present(_ item: EventFullscreenMediaItem, in gallery: [EventFullscreenMediaItem] = []) {
    self.gallery = gallery.contains(item) ? gallery : [item]
    self.item = item
  }

  func dismiss() {
    item = nil
  }
}

struct EventFullscreenMediaItem: Identifiable, Equatable {
  enum Kind: Equatable {
    case image
    case video
  }

  let id: String
  let url: URL
  let kind: Kind

  static func image(url: URL) -> EventFullscreenMediaItem {
    EventFullscreenMediaItem(id: "image-\(url.absoluteString)", url: url, kind: .image)
  }

  static func video(url: URL) -> EventFullscreenMediaItem {
    EventFullscreenMediaItem(id: "video-\(url.absoluteString)", url: url, kind: .video)
  }

  var isAnimatedImage: Bool {
    ["gif", "webp", "svg"].contains(url.pathExtension.lowercased())
  }
}

struct EventFullscreenMediaViewer: View {
  private static let spring = Animation.spring(response: 0.28, dampingFraction: 0.86)

  let items: [EventFullscreenMediaItem]
  let onDismiss: () -> Void

  @Environment(\.displayScale) private var displayScale
  @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
  @State private var settledZoomScale: CGFloat = 1
  @State private var settledPanOffset = CGSize.zero
  @State private var screenInsets = EdgeInsets()
  @State private var index: Int
  // The drag springs back with the same motion that changes the page.
  @GestureState(resetTransaction: Transaction(animation: EventFullscreenMediaViewer.spring))
  private var gestureState = EventMediaViewerGestureState()

  init(
    item: EventFullscreenMediaItem,
    gallery: [EventFullscreenMediaItem] = [],
    onDismiss: @escaping () -> Void
  ) {
    let items = gallery.contains(item) ? gallery : [item]
    self.items = items
    self.onDismiss = onDismiss
    _index = State(initialValue: items.firstIndex(of: item) ?? 0)
  }

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Color.black
        .opacity(1 - Double(dismissalProgress * 0.72))
        .ignoresSafeArea()

      GeometryReader { proxy in
        ZStack {
          ForEach(Array(items.enumerated()), id: \.element.id) { position, page in
            // The neighbors stay ready just off screen.
            if abs(position - index) <= 1 {
              let isCurrent = position == index
              mediaContent(page, isCurrent: isCurrent, size: proxy.size)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .offset(x: CGFloat(position - index) * proxy.size.width)
            }
          }
        }
        .frame(width: proxy.size.width, height: proxy.size.height)
        .scaleEffect(dismissalScale, anchor: .center)
        .offset(x: pagingOffset, y: dismissalOffset)
        .contentShape(Rectangle())
        .gesture(viewerGesture(in: proxy.size))
        .onChange(of: proxy.size) { _, newSize in
          settledPanOffset = EventMediaZoomPolicy.clampedOffset(
            settledPanOffset,
            viewportSize: newSize,
            scale: settledZoomScale
          )
        }
      }
      .ignoresSafeArea()

      Button(action: onDismiss) {
        Image(systemName: "xmark")
          .font(.system(size: 15, weight: .semibold))
          .foregroundStyle(.primary)
          .frame(width: 34, height: 34)
          .background(.ultraThinMaterial, in: Circle())
      }
      .buttonStyle(.plain)
      .padding(.top, 12)
      .padding(.trailing, 14)
      .offset(y: dismissalOffset)
      .opacity(1 - Double(dismissalProgress))
      .accessibilityLabel("Close")
    }
    .contentShape(Rectangle())
    .onGeometryChange(for: EdgeInsets.self) { proxy in
      proxy.safeAreaInsets
    } action: { insets in
      screenInsets = insets
    }
    .animation(
      .spring(response: 0.28, dampingFraction: 0.86),
      value: dismissalOffset
    )
    .accessibilityAction(.escape, onDismiss)
    .accessibilityScrollAction { edge in
      if edge == .trailing { showPage(index + 1) }
      if edge == .leading { showPage(index - 1) }
    }
    .presentationBackground(.clear)
    .statusBarHidden(true)
  }

  private func showPage(_ page: Int) {
    guard items.indices.contains(page), page != index else { return }
    withAnimation(Self.spring) {
      index = page
      settledZoomScale = 1
      settledPanOffset = .zero
    }
  }

  private var pagingOffset: CGFloat {
    let drag = gestureState.dragTranslation
    guard items.count > 1, !isZoomed, !gestureState.isMagnifying,
      abs(drag.width) > abs(drag.height)
    else {
      return 0
    }
    // There is nothing past either end, so the drag resists there.
    let isPastAnEnd = (drag.width > 0 && index == 0) || (drag.width < 0 && index == items.count - 1)
    return isPastAnEnd ? drag.width / 3 : drag.width
  }

  @ViewBuilder
  private func mediaContent(
    _ item: EventFullscreenMediaItem, isCurrent: Bool, size: CGSize
  ) -> some View {
    // Zoom moves the picture only, never a video's controls.
    let scale = isCurrent ? zoomScale : 1
    let pan = isCurrent ? panOffset(in: size) : .zero
    switch item.kind {
    case .image:
      if item.isAnimatedImage {
        AnimatedImage(
          url: item.url,
          context: [
            .imageThumbnailPixelSize: CGSize(
              width: size.width * displayScale,
              height: size.height * displayScale
            )
          ]
        )
          .placeholder { EventMediaSkeleton(cornerRadius: 0) }
          .resizable()
          .scaledToFit()
          .frame(width: size.width, height: size.height)
          .scaleEffect(scale)
          .offset(pan)
          .accessibilityHidden(true)
      } else {
        KFImage(item.url)
          .placeholder { EventMediaSkeleton(cornerRadius: 0) }
          .resizable()
          .cacheOriginalImage()
          .transition(.fade(duration: 0.16))
          .scaledToFit()
          .frame(width: size.width, height: size.height)
          .scaleEffect(scale)
          .offset(pan)
          .accessibilityHidden(true)
      }

    case .video:
      // Only the page on screen plays.
      if isCurrent {
        EventFullscreenVideo(url: item.url, insets: screenInsets, scale: scale, pan: pan)
          .frame(width: size.width, height: size.height)
      } else {
        Color.clear
      }
    }
  }

  private var zoomScale: CGFloat {
    EventMediaZoomPolicy.clampedScale(settledZoomScale * gestureState.magnification)
  }

  private var isZoomed: Bool {
    zoomScale > EventMediaZoomPolicy.minimumScale
  }

  private var dismissalOffset: CGFloat {
    guard !isZoomed, !gestureState.isMagnifying else { return 0 }
    return -EventMediaDismissalPolicy.upwardDistance(for: gestureState.dragTranslation)
  }

  private var dismissalProgress: CGFloat {
    min(abs(dismissalOffset) / EventMediaDismissalPolicy.fullProgressDistance, 1)
  }

  private var dismissalScale: CGFloat {
    guard !accessibilityReduceMotion else { return 1 }
    return 1 - (dismissalProgress * 0.06)
  }

  private func viewerGesture(in viewportSize: CGSize) -> some Gesture {
    MagnifyGesture(minimumScaleDelta: 0.01)
      .simultaneously(
        with: DragGesture(minimumDistance: 8, coordinateSpace: .local)
      )
      .updating($gestureState) { value, state, transaction in
        state = EventMediaViewerGestureState(
          magnification: value.first?.magnification ?? 1,
          dragTranslation: value.second?.translation ?? .zero,
          isMagnifying: value.first != nil
        )
        transaction.animation = nil
      }
      .onEnded { value in
        if let magnification = value.first?.magnification {
          let nextScale = EventMediaZoomPolicy.clampedScale(
            settledZoomScale * magnification
          )

          withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            settledZoomScale = nextScale
            settledPanOffset = EventMediaZoomPolicy.clampedOffset(
              settledPanOffset,
              viewportSize: viewportSize,
              scale: nextScale
            )
          }
          return
        }

        guard let drag = value.second else { return }

        if isZoomed {
          let proposedOffset = CGSize(
            width: settledPanOffset.width + drag.translation.width,
            height: settledPanOffset.height + drag.translation.height
          )
          withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            settledPanOffset = EventMediaZoomPolicy.clampedOffset(
              proposedOffset,
              viewportSize: viewportSize,
              scale: zoomScale
            )
          }
          return
        }

        let step = EventMediaPagingPolicy.pageStep(
          translation: drag.translation,
          predictedEndTranslation: drag.predictedEndTranslation,
          width: viewportSize.width
        )
        if step != 0 {
          showPage(index + step)
          return
        }

        guard EventMediaDismissalPolicy.shouldDismiss(
          translation: drag.translation,
          predictedEndTranslation: drag.predictedEndTranslation
        )
        else {
          return
        }

        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        onDismiss()
      }
  }

  private func panOffset(in viewportSize: CGSize) -> CGSize {
    guard isZoomed else { return .zero }
    let dragTranslation = gestureState.isMagnifying ? .zero : gestureState.dragTranslation
    return EventMediaZoomPolicy.clampedOffset(
      CGSize(
        width: settledPanOffset.width + dragTranslation.width,
        height: settledPanOffset.height + dragTranslation.height
      ),
      viewportSize: viewportSize,
      scale: zoomScale
    )
  }
}

private struct EventMediaViewerGestureState {
  var magnification: CGFloat = 1
  var dragTranslation = CGSize.zero
  var isMagnifying = false
}

enum EventMediaPagingPolicy {
  /// 1 for the next item, -1 for the previous one, 0 to stay.
  static func pageStep(
    translation: CGSize,
    predictedEndTranslation: CGSize,
    width: CGFloat
  ) -> Int {
    guard abs(translation.width) > abs(translation.height) else { return 0 }
    if translation.width < -width / 4 || predictedEndTranslation.width < -width / 2 { return 1 }
    if translation.width > width / 4 || predictedEndTranslation.width > width / 2 { return -1 }
    return 0
  }
}

enum EventMediaDismissalPolicy {
  static let fullProgressDistance: CGFloat = 260
  private static let dismissalDistance: CGFloat = 120
  private static let projectedDismissalDistance: CGFloat = 220

  static func upwardDistance(for translation: CGSize) -> CGFloat {
    guard translation.height < 0,
      abs(translation.height) > abs(translation.width)
    else {
      return 0
    }

    return abs(translation.height)
  }

  static func shouldDismiss(
    translation: CGSize,
    predictedEndTranslation: CGSize
  ) -> Bool {
    upwardDistance(for: translation) >= dismissalDistance
      || upwardDistance(for: predictedEndTranslation) >= projectedDismissalDistance
  }
}

enum EventMediaZoomPolicy {
  static let minimumScale: CGFloat = 1
  static let maximumScale: CGFloat = 4

  static func clampedScale(_ scale: CGFloat) -> CGFloat {
    min(max(scale, minimumScale), maximumScale)
  }

  static func clampedOffset(
    _ offset: CGSize,
    viewportSize: CGSize,
    scale: CGFloat
  ) -> CGSize {
    let scale = clampedScale(scale)
    guard scale > minimumScale else { return .zero }

    let maximumX = max(0, viewportSize.width * (scale - 1) / 2)
    let maximumY = max(0, viewportSize.height * (scale - 1) / 2)

    return CGSize(
      width: min(max(offset.width, -maximumX), maximumX),
      height: min(max(offset.height, -maximumY), maximumY)
    )
  }
}

/// A video opened full screen: it plays on opening, a tap shows or hides its
/// controls, and unlike a reel it stops at the end, back at the start.
private struct EventFullscreenVideo: View {
  let url: URL
  let insets: EdgeInsets
  let scale: CGFloat
  let pan: CGSize

  private static let controlsDuration = Duration.seconds(3)

  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
  @StateObject private var controller = EventInlineVideoController()
  @State private var isPlaying = false
  @State private var isFrameReady = false
  @State private var isShowingControls = false
  @State private var isScrubbing = false

  /// A paused video always shows them.
  private var showsControls: Bool { isShowingControls || !isPlaying || isVoiceOverOn }

  private var isSoundOn: Bool { isPlaying ? !controller.isMuted : controller.prefersSound }

  var body: some View {
    ZStack {
      ZStack {
        if let player = controller.player {
          EventInlinePlayerLayer(player: player, videoGravity: .resizeAspect) { ready in
            isFrameReady = ready
          }
        }
        if !isFrameReady, !controller.didFail {
          EventMediaSkeleton(cornerRadius: 0)
        }
      }
      .scaleEffect(scale)
      .offset(pan)
      .contentShape(Rectangle())
      .onTapGesture { isShowingControls.toggle() }
      .accessibilityHidden(true)

      if controller.didFail {
        EventVideoFailureNotice(failureKind: controller.failureKind) {
          controller.retry(url: url)
          isPlaying = true
        }
      } else {
        controls
      }
    }
    .overlay(alignment: .bottom) {
      if let player = controller.player, !controller.didFail {
        VideoScrubber(
          player: player, isPlaying: isPlaying, seeksOnTap: true,
          onScrubbingChange: { isScrubbing = $0 }
        )
        .padding(.bottom, VideoScrubberMetrics.bottomPadding(insets))
        .opacity(showsControls ? 1 : 0)
        .allowsHitTesting(showsControls)
        .accessibilityHidden(!showsControls)
      }
    }
    .onAppear {
      controller.onEnded = {
        controller.player?.seek(to: .zero)
        isPlaying = false
      }
      isPlaying = true
      syncPlayback()
      // The feed may have left a parked player somewhere else.
      controller.continueFromStoredPosition()
    }
    .onDisappear {
      controller.recordPosition()
      controller.suspend()
    }
    .onChange(of: isPlaying) { _, _ in syncPlayback() }
    .animation(.easeOut(duration: 0.18), value: showsControls)
    // Over a playing video they leave on their own, once the finger is off.
    .task(id: [isShowingControls, isPlaying, isScrubbing, controller.isMuted]) {
      guard isShowingControls, isPlaying, !isScrubbing else { return }
      try? await Task.sleep(for: Self.controlsDuration)
      guard !Task.isCancelled else { return }
      isShowingControls = false
    }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { isPlaying = false }
    }
  }

  /// The sound button right above the play button.
  private var controls: some View {
    ZStack {
      Button(action: togglePlayback) {
        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
          .font(.system(size: 30, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 72, height: 72)
          .background(.ultraThinMaterial, in: Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(isPlaying ? "Pause video" : "Play video")

      Button {
        if isPlaying {
          controller.toggleMute(isPlaying: true)
        } else {
          controller.toggleSoundPreference()
        }
      } label: {
        Image(systemName: isSoundOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 44, height: 44)
          .background(.ultraThinMaterial, in: Circle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel(isSoundOn ? "Mute" : "Turn sound on")
      // Half the play button, the gap and half of this one.
      .offset(y: -(36 + 12 + 22))
    }
    .opacity(showsControls ? 1 : 0)
    .allowsHitTesting(showsControls)
    .accessibilityHidden(!showsControls)
  }

  private func togglePlayback() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    isPlaying.toggle()
    // Resuming keeps them a moment, to change one's mind.
    isShowingControls = true
  }

  private func syncPlayback() {
    if isPlaying {
      if !controller.play(url: url) { isPlaying = false }
    } else {
      controller.pause()
    }
  }
}

enum EventVideoAutoplayPolicy {
  struct Candidate: Equatable {
    var id: String
    var frame: CGRect
  }

  static let minimumVisibleFraction: CGFloat = 0.5
  static let manualMinimumVisibleFraction: CGFloat = 0.35
  static let stickiness: CGFloat = 56

  static func visibleFraction(of frame: CGRect, in viewport: CGRect) -> CGFloat {
    guard frame.width > 1, frame.height > 1, viewport.width > 1, viewport.height > 1 else { return 0 }
    let intersection = frame.intersection(viewport)
    guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
    return (intersection.width * intersection.height) / (frame.width * frame.height)
  }

  /// The video closest to the middle of the screen, once at least half of it is visible.
  /// Videos side by side in a carousel are equally close: the leading one wins.
  /// A video the viewer just started keeps playing until it leaves the screen.
  static func winner(
    candidates: [Candidate],
    viewport: CGRect,
    currentID: String?,
    userPausedID: String?,
    manualID: String?
  ) -> String? {
    if let manualID,
      let manual = candidates.first(where: { $0.id == manualID }),
      visibleFraction(of: manual.frame, in: viewport) >= manualMinimumVisibleFraction
    {
      return manualID
    }

    let ranked = candidates.compactMap { candidate -> (id: String, distance: CGFloat, x: CGFloat)? in
      guard visibleFraction(of: candidate.frame, in: viewport) >= minimumVisibleFraction else { return nil }
      return (candidate.id, abs(candidate.frame.midY - viewport.midY), candidate.frame.minX)
    }
    .sorted { ($0.distance, $0.x) < ($1.distance, $1.x) }

    guard let best = ranked.first else { return nil }
    if best.id == userPausedID { return nil }

    if let currentID,
      currentID != userPausedID,
      let current = ranked.first(where: { $0.id == currentID }),
      current.distance <= best.distance + stickiness
    {
      return currentID
    }

    return best.id
  }
}

@MainActor
final class EventVideoPlaybackCenter: ObservableObject {
  static let shared = EventVideoPlaybackCenter()

  @Published private(set) var playingID: String?
  private var frames: [String: CGRect] = [:]
  private var viewport: CGRect = .zero
  private var autoplayEnabled = true
  private var manualID: String?
  private var userPausedID: String?
  private var fullscreenHoldID: String?

  func setAutoplay(_ isEnabled: Bool) {
    guard autoplayEnabled != isEnabled else { return }
    autoplayEnabled = isEnabled
    if !isEnabled, manualID == nil {
      setPlaying(nil)
    }
    reconcile()
  }

  func report(id: String, frame: CGRect, viewport: CGRect, autoplayEnabled: Bool) {
    self.autoplayEnabled = autoplayEnabled
    self.viewport = viewport
    if frame.width < 1 || frame.height < 1 {
      frames.removeValue(forKey: id)
    } else {
      frames[id] = frame
    }
    reconcile()
  }

  func remove(_ id: String) {
    frames.removeValue(forKey: id)
    if manualID == id { manualID = nil }
    if userPausedID == id { userPausedID = nil }
    if fullscreenHoldID == id { fullscreenHoldID = nil }
    if playingID == id { setPlaying(nil) }
    reconcile()
  }

  func toggle(_ id: String) {
    if playingID == id {
      manualID = nil
      userPausedID = id
      setPlaying(nil)
      return
    }

    userPausedID = nil
    fullscreenHoldID = nil
    manualID = id
    setPlaying(id)
  }

  func finished(_ id: String) {
    guard playingID == id else { return }
    manualID = nil
    userPausedID = id
    setPlaying(nil)
  }

  func suspendForFullscreen(_ id: String) {
    fullscreenHoldID = id
    manualID = nil
    if playingID == id { setPlaying(nil) }
  }

  func fullscreenEnded() {
    guard fullscreenHoldID != nil else { return }
    fullscreenHoldID = nil
    reconcile()
  }

  func pauseForBackground() {
    setPlaying(nil)
  }

  func resumeAfterBackground() {
    reconcile()
  }

  private func reconcile() {
    if fullscreenHoldID != nil {
      setPlaying(nil)
      return
    }

    let candidates = frames.map { EventVideoAutoplayPolicy.Candidate(id: $0.key, frame: $0.value) }
    let next: String?
    if autoplayEnabled {
      next = EventVideoAutoplayPolicy.winner(
        candidates: candidates,
        viewport: viewport,
        currentID: playingID,
        userPausedID: userPausedID ?? fullscreenHoldID,
        manualID: manualID
      )
    } else if let manualID,
      let frame = frames[manualID],
      EventVideoAutoplayPolicy.visibleFraction(of: frame, in: viewport)
        >= EventVideoAutoplayPolicy.manualMinimumVisibleFraction
    {
      next = manualID
    } else {
      self.manualID = nil
      next = nil
    }

    if let manualID, next != manualID {
      self.manualID = nil
    }
    if let userPausedID, let next, next != userPausedID {
      self.userPausedID = nil
    }
    setPlaying(next)
  }

  private func setPlaying(_ id: String?) {
    guard playingID != id else { return }
    playingID = id
  }
}

@MainActor
private final class EventInlineVideoController: ObservableObject {
  @Published private(set) var player: AVPlayer?
  @Published private(set) var isMuted = true
  /// The viewer's sound choice. A paused video keeps it though its player is muted.
  @Published private(set) var prefersSound = EventVideoSessionStore.shared.prefersSound
  /// The video could not be played (its item failed). Reported to
  /// `VideoPlayabilityStore`, which hides it when it will not play again.
  @Published private(set) var didFail = false
  /// Why it failed: a transient failure can be tried again, a permanent one
  /// (a dead link, a format this device cannot show) cannot.
  @Published private(set) var failureKind: VideoFailureKind?
  private var loadedURL: URL?
  private var endObserver: NSObjectProtocol?
  private var statusObservation: NSKeyValueObservation?
  private var ownsAudioSession = false
  private let sessions = EventVideoSessionStore.shared
  var onEnded: (() -> Void)?

  /// Shows the player this video was parked with when it last left the screen,
  /// paused on the frame the viewer left it.
  func restore(url: URL) {
    guard player == nil, let parked = sessions.takeParkedPlayer(for: url) else { return }
    adopt(parked, url: url)
  }

  @discardableResult
  func play(url: URL) -> Bool {
    let player = ensurePlayer(url: url)
    if let duration = player.currentItem?.duration.seconds,
      duration.isFinite,
      duration > 0,
      player.currentTime().seconds >= duration - 0.25
    {
      player.seek(to: .zero)
    }

    // A pause mutes the player, so the viewer's sound choice is applied again
    // whenever a video starts.
    if isMuted, sessions.prefersSound, activateAudio() {
      player.isMuted = false
      isMuted = false
    }

    if !isMuted, !activateAudio() { return false }
    if player.rate == 0 { player.play() }
    return true
  }

  func pause() {
    player?.pause()
    releaseAudio()
    player?.isMuted = true
    isMuted = true
    prefersSound = sessions.prefersSound
  }

  /// For a paused video: the next `play` applies the choice.
  func toggleSoundPreference() {
    sessions.prefersSound.toggle()
    prefersSound = sessions.prefersSound
  }

  func toggleMute(isPlaying: Bool) {
    guard let player else { return }
    if isMuted {
      guard !isPlaying || activateAudio() else { return }
      player.isMuted = false
      isMuted = false
    } else {
      player.isMuted = true
      isMuted = true
      releaseAudio()
    }

    sessions.prefersSound = !isMuted
  }

  /// Saves where the viewer is, so another surface (full screen) continues
  /// from the same point.
  func recordPosition() {
    guard let player, let loadedURL else { return }
    sessions.setPosition(EventVideoSessionStore.resumablePosition(of: player), for: loadedURL)
  }

  /// Continues from the position another surface left behind.
  func continueFromStoredPosition() {
    guard let player, let loadedURL else { return }
    // No stored position means the start, or a video watched to its end.
    let position = sessions.position(for: loadedURL) ?? 0
    player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
  }

  private func activateAudio() -> Bool {
    if ownsAudioSession { return true }
    VoiceMessagePlaybackCoordinator.shared.pauseActivePlayback()
    do {
      try ChatMediaAudioSession.activateForPlayback(mode: .moviePlayback)
      ownsAudioSession = true
      return true
    } catch {
      return false
    }
  }

  private func releaseAudio() {
    guard ownsAudioSession else { return }
    ownsAudioSession = false
    ChatMediaAudioSession.deactivate()
  }

  /// The row left the screen. The player is parked rather than thrown away, so
  /// the same video comes back on the same frame, at the same position.
  func suspend() {
    guard let player, let url = loadedURL else { return }
    if didFail {
      // A failed player is not worth parking.
      pause()
      detach()
      player.replaceCurrentItem(with: nil)
      return
    }
    pause()
    let position = EventVideoSessionStore.resumablePosition(of: player)
    detach()
    sessions.park(player, position: position, for: url)
  }

  private func detach() {
    if let endObserver {
      NotificationCenter.default.removeObserver(endObserver)
    }
    endObserver = nil
    statusObservation?.invalidate()
    statusObservation = nil
    player = nil
    loadedURL = nil
    isMuted = true
  }

  /// Drops a failed player and starts again from a new one.
  func retry(url: URL) {
    if let player {
      pause()
      detach()
      player.replaceCurrentItem(with: nil)
    }
    didFail = false
    failureKind = nil
    _ = play(url: url)
  }

  private func ensurePlayer(url: URL) -> AVPlayer {
    if let player, loadedURL == url { return player }
    suspend()
    if let parked = sessions.takeParkedPlayer(for: url) {
      return adopt(parked, url: url)
    }

    let player = RemoteVideoCache.shared.makePlayer(for: url)
    if let position = sessions.position(for: url) {
      player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
    }
    return adopt(player, url: url)
  }

  @discardableResult
  private func adopt(_ player: AVPlayer, url: URL) -> AVPlayer {
    player.isMuted = true
    player.actionAtItemEnd = .pause
    self.player = player
    loadedURL = url
    isMuted = true
    endObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: player.currentItem,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.pause()
        self?.onEnded?()
      }
    }
    didFail = false
    failureKind = nil
    // Initial too: a parked or prepared item may already be ready or failed.
    statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
      switch item.status {
      case .failed:
        let error = item.error
        Task { @MainActor in
          guard let self, self.loadedURL == url else { return }
          self.fail(error ?? URLError(.unknown), url: url)
        }
      case .readyToPlay:
        // Ready means the sound can play; the picture still needs a track
        // this device decodes.
        let asset = item.asset
        Task { [weak self] in
          let pictureFailure = await VideoTrackCheck.failure(in: asset)
          // Its own capture list, so the main-actor hop copies the weak
          // reference instead of sharing the task's captured variable.
          await MainActor.run { [weak self] in
            guard let self, self.loadedURL == url else { return }
            if let pictureFailure {
              self.fail(pictureFailure, url: url)
            } else {
              VideoPlayabilityStore.shared.recordPlayable(url)
            }
          }
        }
      default:
        break
      }
    }
    return player
  }

  /// Stops the sound and reports the failure, so a video that cannot show
  /// never plays as audio under its poster.
  private func fail(_ error: Error, url: URL) {
    RemoteVideoCache.log("player failed \(RemoteVideoCache.describe(error)) \(url.lastPathComponent)")
    failureKind = VideoPlayabilityStore.shared.recordFailure(error, for: url)
    didFail = true
    pause()
  }
}

private struct EventInlinePlayerLayer: UIViewRepresentable {
  let player: AVPlayer
  var videoGravity: AVLayerVideoGravity = .resizeAspectFill
  /// Told whether the layer has a frame to draw, so a surface can keep its
  /// poster until the video actually shows.
  var onReadyForDisplay: ((Bool) -> Void)? = nil

  func makeUIView(context: Context) -> PlayerView {
    let view = PlayerView()
    view.playerLayer.videoGravity = videoGravity
    view.playerLayer.player = player
    view.backgroundColor = .clear
    if let onReadyForDisplay {
      view.observeReadiness(onReadyForDisplay)
    }
    return view
  }

  func updateUIView(_ uiView: PlayerView, context: Context) {
    if uiView.playerLayer.player !== player {
      uiView.playerLayer.player = player
    }
  }

  final class PlayerView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    private var readinessObservation: NSKeyValueObservation?

    func observeReadiness(_ handler: @escaping (Bool) -> Void) {
      readinessObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
        layer, _ in
        let isReady = layer.isReadyForDisplay
        // KVO can report off the main thread; the state it feeds is the view's.
        DispatchQueue.main.async { handler(isReady) }
      }
    }
  }
}

/// The video of a reel page: centered at full width, playing while
/// its page is the one in view. Opening the reel is the request to watch, so it
/// plays even when feed autoplay is off; it starts muted, keeps the viewer's
/// sound choice like every inline video, and loops.
private struct EventReelVideo: View {
  let url: URL
  let insets: EdgeInsets
  let aspectRatioHint: CGFloat?
  let onScrubbingChange: (Bool) -> Void

  @Environment(\.displayScale) private var displayScale
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject private var playback = EventVideoPlaybackCenter.shared
  @StateObject private var controller = EventInlineVideoController()
  @State private var playbackID = UUID().uuidString
  @State private var posterImage: UIImage?
  @State private var sourceAspectRatio: CGFloat?
  /// The player has drawn its first frame. Until then the poster stays.
  @State private var isFrameReady = false
  @State private var handoffToken = UUID()

  init(
    url: URL, insets: EdgeInsets, aspectRatioHint: CGFloat?,
    onScrubbingChange: @escaping (Bool) -> Void
  ) {
    self.onScrubbingChange = onScrubbingChange
    self.url = url
    self.insets = insets
    self.aspectRatioHint = aspectRatioHint
    let storedPoster = ChatMediaDerivativeStore.shared.storedPoster(for: url)
    _posterImage = State(
      initialValue: storedPoster.flatMap {
        ChatAttachmentImageStore.shared.cachedImage(for: $0.url)
      }
    )
    _sourceAspectRatio = State(initialValue: storedPoster.flatMap {
      VideoReelMediaLayout.aspectRatio(of: $0.pixelSize)
    })
  }

  private var isPlaying: Bool {
    playback.playingID == playbackID
  }

  /// Asked to play, but no frame yet: the poster stays under a shimmer, so the
  /// page never goes black while the video starts.
  private var isWaitingForFrame: Bool {
    isPlaying && !isFrameReady && !controller.didFail
  }

  private var media: some View {
    let ratio = sourceAspectRatio ?? posterImage.flatMap { VideoReelMediaLayout.aspectRatio(of: $0.size) }
      ?? aspectRatioHint ?? VideoReelMediaLayout.fallbackAspectRatio
    return VideoReelMediaPlane(aspectRatio: ratio) {
      ZStack {
        if let posterImage {
          Image(uiImage: posterImage)
            .resizable()
            .scaledToFill()
            .overlay {
              if isWaitingForFrame {
                Rectangle()
                  .fill(Color.white.opacity(0.22))
                  .skeletonShimmer()
                  .allowsHitTesting(false)
              }
            }
        }

        if let player = controller.player {
          EventInlinePlayerLayer(
            player: player,
            onReadyForDisplay: { ready in
              if ready, let size = controller.player?.currentItem?.presentationSize,
                let ratio = VideoReelMediaLayout.aspectRatio(of: size)
              {
                sourceAspectRatio = ratio
              }
              isFrameReady = ready
            }
          )
          .opacity(isFrameReady ? 1 : 0)
        }

        if posterImage == nil, !isFrameReady {
          VideoReelMediaSkeleton()
        }
      }
    }
  }

  var body: some View {
    ZStack {
      media

      Image(systemName: "play.fill")
        .font(.system(size: 30, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: 72, height: 72)
        .background(.ultraThinMaterial, in: Circle())
        .opacity(isPlaying || controller.didFail ? 0 : 1)
        .animation(.easeOut(duration: 0.18), value: isPlaying)
        .allowsHitTesting(false)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .contentShape(Rectangle())
    .onChange(of: controller.player == nil) { _, hasNoPlayer in
      if hasNoPlayer { isFrameReady = false }
    }
    .onTapGesture(perform: togglePlayback)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(isPlaying ? "Pause video" : "Play video")
    .accessibilityAddTraits(.isButton)
    .overlay(alignment: .bottom) { VideoReelShade() }
    .overlay {
      if controller.didFail {
        EventVideoFailureNotice(failureKind: controller.failureKind) {
          controller.retry(url: url)
          if !isPlaying { playback.toggle(playbackID) }
        }
      }
    }
    .overlay {
      // Comes and goes with the play button, right above it.
      if controller.player != nil, !controller.didFail {
        Button {
          controller.toggleSoundPreference()
        } label: {
          Image(systemName: controller.prefersSound ? "speaker.wave.2.fill" : "speaker.slash.fill")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(controller.prefersSound ? "Mute" : "Turn sound on")
        // Half the play button, the gap and half of this one.
        .offset(y: -(36 + 12 + 22))
        .opacity(isPlaying ? 0 : 1)
        .allowsHitTesting(!isPlaying)
        .accessibilityHidden(isPlaying)
        .animation(.easeOut(duration: 0.18), value: isPlaying)
      }
    }
    .overlay(alignment: .bottom) {
      if let player = controller.player, !controller.didFail {
        VideoScrubber(player: player, isPlaying: isPlaying, onScrubbingChange: onScrubbingChange)
          .padding(.bottom, VideoScrubberMetrics.bottomPadding(insets))
      }
    }
    .onGeometryChange(for: CGRect.self) { proxy in
      proxy.frame(in: .global)
    } action: { frame in
      playback.report(
        id: playbackID,
        frame: frame,
        viewport: currentViewport(),
        autoplayEnabled: true
      )
    }
    .onAppear {
      controller.onEnded = {
        // Loops while its page is in view: `play` starts over from the end.
        if playback.playingID == playbackID {
          _ = controller.play(url: url)
        }
      }
      controller.restore(url: url)
      syncPlayback()
      EventVideoSessionStore.shared.registerHandoff(for: url, token: handoffToken) {
        let wasPlaying = playback.playingID == playbackID
        playback.remove(playbackID)
        controller.suspend()
        return wasPlaying ? .playing : .paused
      }
    }
    .onDisappear {
      EventVideoSessionStore.shared.unregisterHandoff(for: url, token: handoffToken)
      playback.remove(playbackID)
      controller.suspend()
    }
    .onChange(of: playback.playingID) { _, _ in
      syncPlayback()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        playback.resumeAfterBackground()
      } else {
        playback.pauseForBackground()
      }
    }
    .task(id: url) {
      guard posterImage == nil,
        let derived = await ChatMediaDerivativeStore.shared.poster(
          for: url,
          maxPixelSize: 1_024 * displayScale
        ),
        let image = await ChatAttachmentImageStore.shared.image(
          for: derived.url,
          maxPixelSize: 1_024 * displayScale
        )
      else {
        return
      }
      posterImage = image
    }
  }

  private func togglePlayback() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    playback.toggle(playbackID)
  }

  private func syncPlayback() {
    if isPlaying {
      guard controller.play(url: url) else {
        playback.finished(playbackID)
        return
      }
    } else {
      controller.pause()
    }
  }

  private func currentViewport() -> CGRect {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return scene?.windows.first { $0.isKeyWindow }?.bounds ?? .zero
  }
}

/// Shown over a video that failed. A transient failure (offline, a timeout)
/// can be tried again; a permanent one (a dead link, a format this device
/// cannot show) says so instead of offering a retry that cannot work.
///
/// It covers the video's own surface rather than drawing a card inside it, and
/// takes the fullest layout that fits, so narrow tiles and large type never
/// truncate the message.
private struct EventVideoFailureNotice: View {
  let failureKind: VideoFailureKind?
  let onRetry: () -> Void

  private static let message: LocalizedStringKey = "This video can't be played."
  /// The width the full message wraps at, and the least it is shown in.
  private static let fullWidth: CGFloat = 220

  private var canRetry: Bool { failureKind != .permanent }

  var body: some View {
    ViewThatFits(in: [.horizontal, .vertical]) {
      full
      compact
      minimal
    }
    .foregroundStyle(.white)
    .padding(8)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(.ultraThinMaterial)
    .environment(\.colorScheme, .dark)
  }

  private var icon: some View {
    Image(systemName: "exclamationmark.triangle")
      .font(.title)
  }

  private var full: some View {
    VStack(spacing: 8) {
      icon.accessibilityHidden(true)
      Text(Self.message)
        .font(.headline)
      if canRetry {
        retryButton
      } else {
        Text("Its link no longer works or its format isn't supported on this device.")
          .font(.subheadline)
      }
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
    .frame(idealWidth: Self.fullWidth)
  }

  private var compact: some View {
    VStack(spacing: 8) {
      icon.accessibilityLabel(Self.message)
      if canRetry {
        retryButton
      } else {
        Text("Can't play")
          .font(.subheadline.weight(.semibold))
          .lineLimit(1)
          .accessibilityHidden(true)
      }
    }
    .fixedSize()
  }

  /// For a tile too small even for words.
  @ViewBuilder
  private var minimal: some View {
    if canRetry {
      Button(action: onRetry) {
        Image(systemName: "arrow.clockwise")
          .font(.title3.weight(.semibold))
          .frame(width: 44, height: 44)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Try Again")
      .accessibilityHint(Self.message)
    } else {
      icon.accessibilityLabel(Self.message)
    }
  }

  private var retryButton: some View {
    Button(action: onRetry) {
      Text("Try Again")
        .lineLimit(1)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.inlineAction)
  }
}

#Preview("Video failure") {
  VStack(spacing: 12) {
    EventVideoFailureNotice(failureKind: .transient, onRetry: {})
      .frame(width: 320, height: 200)
    HStack(spacing: 12) {
      EventVideoFailureNotice(failureKind: .transient, onRetry: {})
      EventVideoFailureNotice(failureKind: .permanent, onRetry: {})
    }
    .frame(width: 280, height: 220)
    EventVideoFailureNotice(failureKind: .transient, onRetry: {})
      .frame(width: 140, height: 220)
      .environment(\.dynamicTypeSize, .accessibility3)
  }
}

private extension View {
  @ViewBuilder
  func usingYouTubeAlternative(for url: URL, available: Bool) -> some View {
    if available {
      EventVideoWithYouTubeAlternative(url: url, playability: .shared) { self }
    } else {
      self
    }
  }
}

/// Keeps the source accessible even when this device cannot play the file
/// inline. The YouTube player, rendered by the post, remains available.
struct EventVideoWithYouTubeAlternative<Preview: View>: View {
  let url: URL
  @ObservedObject var playability: VideoPlayabilityStore
  @ViewBuilder let preview: () -> Preview

  var body: some View {
    if LinkPreviewDescriptor.detect(url: url) != nil, playability.isUnplayable(url) {
      Link("Open Video File", destination: url)
        .buttonStyle(.inlineAction)
    } else {
      preview()
    }
  }
}

private struct EventVideoAttachment: View {
  let url: URL
  let hasYouTubeAlternative: Bool
  let onPosterLoaded: (CGSize) -> Void
  let onOpenFullscreen: () -> Void

  @Environment(\.displayScale) private var displayScale
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @ObservedObject private var playback = EventVideoPlaybackCenter.shared
  @StateObject private var controller = EventInlineVideoController()
  @State private var playbackID = UUID().uuidString
  @State private var posterImage: UIImage?
  @State private var returnsFromFullscreen = false

  init(
    url: URL,
    hasYouTubeAlternative: Bool,
    onPosterLoaded: @escaping (CGSize) -> Void,
    onOpenFullscreen: @escaping () -> Void
  ) {
    self.url = url
    self.hasYouTubeAlternative = hasYouTubeAlternative
    self.onPosterLoaded = onPosterLoaded
    self.onOpenFullscreen = onOpenFullscreen
    let storedPoster = ChatMediaDerivativeStore.shared.storedPoster(for: url)
    _posterImage = State(
      initialValue: storedPoster.flatMap {
        ChatAttachmentImageStore.shared.cachedImage(for: $0.url)
      }
    )
  }

  private var isPlaying: Bool {
    playback.playingID == playbackID
  }

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Button(action: togglePlayback) {
        ZStack {
          if let player = controller.player {
            EventInlinePlayerLayer(player: player)
          } else if let posterImage {
            Image(uiImage: posterImage)
              .resizable()
              .scaledToFill()
          } else {
            EventMediaSkeleton()
          }

          playButton
            .opacity(isPlaying || controller.didFail ? 0 : 1)
            .animation(.easeOut(duration: 0.18), value: isPlaying)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(controller.didFail)
      .accessibilityLabel(isPlaying ? "Pause" : "Play")
      .overlay {
        if controller.didFail {
          EventVideoFailureNotice(failureKind: controller.failureKind) {
            controller.retry(url: url)
            if !isPlaying { playback.toggle(playbackID) }
          }
        }
      }

      if !controller.didFail {
        HStack(spacing: 8) {
          if controller.player != nil {
            Button {
              controller.toggleMute(isPlaying: isPlaying)
            } label: {
              Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(controller.isMuted ? "Turn sound on" : "Mute")
          }

          Button(action: openFullscreen) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(.white)
              .frame(width: 44, height: 44)
              .background(.ultraThinMaterial, in: Circle())
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Full screen")
        }
        .padding(8)
      }
    }
    .onGeometryChange(for: CGRect.self) { proxy in
      proxy.frame(in: .global)
    } action: { frame in
      report(frame)
    }
    .onAppear {
      controller.onEnded = { playback.finished(playbackID) }
      controller.restore(url: url)
      // Arriving from a reel page: keep playing if it was playing.
      if EventVideoSessionStore.shared.takeHandoffIntent(for: url) == .playing, !isPlaying {
        playback.toggle(playbackID)
      }
      syncPlayback()
    }
    .onDisappear {
      playback.remove(playbackID)
      controller.suspend()
    }
    .onChange(of: playback.playingID) { _, _ in
      syncPlayback()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active {
        playback.resumeAfterBackground()
      } else {
        playback.pauseForBackground()
      }
    }
    .onChange(of: mediaPresenter.item?.id) { _, _ in
      if mediaPresenter.item == nil {
        if returnsFromFullscreen {
          returnsFromFullscreen = false
          controller.continueFromStoredPosition()
        }
        playback.fullscreenEnded()
      }
    }
    .task(id: url) {
      let result = await ChatMediaDerivativeStore.shared.posterResult(for: url, maxPixelSize: 1_024 * displayScale)
      guard !Task.isCancelled else { return }
      guard case .success(let derived) = result else {
        if hasYouTubeAlternative, case .failure(let error) = result {
          VideoPlayabilityStore.shared.recordFailure(error, for: url)
        }
        return
      }

      onPosterLoaded(derived.pixelSize)

      if let image = await ChatAttachmentImageStore.shared.image(
        for: derived.url,
        maxPixelSize: 1_024 * displayScale
      ), !Task.isCancelled {
        posterImage = image
      }
    }
  }

  private var playButton: some View {
    Image(systemName: "play.fill")
      .font(.system(size: 22, weight: .semibold))
      .foregroundStyle(.white)
      .frame(width: 52, height: 52)
      .background(.ultraThinMaterial, in: Circle())
      .allowsHitTesting(false)
  }

  private func togglePlayback() {
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    playback.toggle(playbackID)
  }

  private func openFullscreen() {
    controller.recordPosition()
    returnsFromFullscreen = true
    controller.pause()
    playback.suspendForFullscreen(playbackID)
    onOpenFullscreen()
  }

  private func report(_ frame: CGRect) {
    playback.report(
      id: playbackID,
      frame: frame,
      viewport: currentViewport(),
      autoplayEnabled: coordinator.autoplayVideos
    )
  }

  private func syncPlayback() {
    if isPlaying {
      guard controller.play(url: url) else {
        playback.finished(playbackID)
        return
      }
    } else {
      controller.pause()
    }
  }

  private func currentViewport() -> CGRect {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
    return scene?.windows.first { $0.isKeyWindow }?.bounds ?? .zero
  }
}

private struct EventAttachmentPlaceholder: View {
  let count: Int
  let includesVideo: Bool
  let aspectRatio: CGFloat
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      ZStack {
        RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous)
          .fill(Color.secondary.opacity(0.12))

        VStack(spacing: 7) {
          Image(systemName: iconName)
            .font(.system(size: 30, weight: .regular))
            .symbolRenderingMode(.hierarchical)
            .foregroundColor(.secondary)
        }

        if count > 1 {
          Text("\(count)")
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundColor(.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(.thinMaterial, in: Capsule())
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
      }
    }
    .buttonStyle(.plain)
    .mediaShape(aspectRatio)
    .frame(maxWidth: EventMediaLayout.maximumWidth(aspectRatio: aspectRatio))
    .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
    .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityHint("Loads hidden media.")
  }

  private var accessibilityLabel: String {
    if includesVideo {
      return "Video attachment hidden"
    }

    return count > 1 ? "\(count) attachments hidden" : "Attachment hidden"
  }

  private var iconName: String {
    includesVideo ? "play.circle" : "arrow.down.circle"
  }
}
