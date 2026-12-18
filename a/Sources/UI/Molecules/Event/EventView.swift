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
  let threadTarget: ThreadTarget
  /// Set only for rows that show it, the feed and profile lists; thread
  /// screens already show the conversation itself.
  let replyContext: ThreadReplyContext?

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
    threadTarget: ThreadTarget? = nil,
    replyContext: ThreadReplyContext? = nil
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
    let reference = ThreadReference.event(
      id: id,
      kind: kind,
      publicKey: pubkey,
      relayHints: []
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
      kind: 1,
      isSensitiveContent: feedItem.isSensitiveContent,
      sensitiveContentReason: feedItem.sensitiveContentReason,
      repost: feedItem.repost,
      unresolvedRepostReference: feedItem.unresolvedRepostReference,
      replyContext: ThreadReplyContext(feedItem: feedItem)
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
      threadTarget: threadItem.target
    )
  }

  var sensitiveContentLabel: String {
    let trimmedReason = sensitiveContentReason.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmedReason.isEmpty ? "Sensitive content" : trimmedReason
  }
}

enum EventViewLayout {
  /// The avatar in its own column, the text and actions beside it.
  case standard
  /// The author above the text, everything at full width; the focused post of
  /// a thread.
  case threadFocus
}

enum EventCardLayoutMetrics {
  /// The column the author's avatar sits in, to the left of the content.
  static let avatarColumnWidth: CGFloat = 48
  static let avatarSize: CGFloat = 44
  static let avatarContentSpacing: CGFloat = 2

  /// Compact avatar metrics for a reply rendered beneath its parent in a feed.
  static let replyAvatarColumnWidth: CGFloat = 36
  static let replyAvatarSize: CGFloat = 26
  static let replyAvatarContentSpacing: CGFloat = 4
  static let replyAvatarFrameHeight: CGFloat = 30

  /// Where the content column starts: the author's name and the post's text
  /// begin here, and so does the repost line above them.
  static var contentLeadingInset: CGFloat { avatarColumnWidth + avatarContentSpacing }

  /// The space above and below a card, and the height of the avatar's frame.
  static let cardVerticalPadding: CGFloat = 2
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
private enum ReplyThreadMetrics {
  static let lineWidth: CGFloat = 2
  /// The space between the line's ends and an avatar.
  static let avatarGap: CGFloat = 8
  static let turnRadius: CGFloat = 14
  /// Between the parent's actions and the reply.
  static let spacing: CGFloat = 16
  static let lineColor = Color(uiColor: .systemGray4)
}

/// The line under the parent's avatar, down to the end of the parent.
private struct ReplyThreadStem: View {
  var body: some View {
    Rectangle()
      .fill(ReplyThreadMetrics.lineColor)
      .frame(width: ReplyThreadMetrics.lineWidth)
      .frame(maxHeight: .infinity)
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
    path.move(to: CGPoint(x: x, y: 0))
    path.addLine(to: CGPoint(x: x, y: y - radius))
    path.addQuadCurve(to: CGPoint(x: x + radius, y: y), control: CGPoint(x: x, y: y))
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

private enum EventPublicationTime {
  static let shortDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.setLocalizedDateFormatFromTemplate("MMM d")
    return formatter
  }()

  static let fullDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter
  }()

  static func label(for date: Date, now: Date = Date()) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(date)))

    if seconds < 60 { return "now" }

    let minutes = seconds / 60
    if minutes < 60 { return "\(minutes)m" }

    let hours = minutes / 60
    if hours < 24 { return "\(hours)h" }

    let days = hours / 24
    if days < 7 { return "\(days)d" }

    return shortDateFormatter.string(from: date)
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
    .accessibilityLabel(EventPublicationTime.fullDateFormatter.string(from: date))
  }

  private func label(now: Date) -> some View {
    Text(EventPublicationTime.label(for: date, now: now))
      .font(font.weight(.regular))
      .foregroundColor(.secondary)
      .monospacedDigit()
      .lineLimit(1)
      .fixedSize(horizontal: true, vertical: false)
  }
}

private struct EventCardSurface<ActionsMenu: View, Content: View>: View {
  let event: EventViewModel
  let layout: EventViewLayout
  var usesCompactReplyAvatar: Bool = false
  let displayName: String
  let profileAvatarURL: URL?
  let isAuthorNIP05Verified: Bool
  let reposterDisplayName: String
  let reposterAvatarURL: URL?
  let isReposterNIP05Verified: Bool
  let updatesTimestampPeriodically: Bool
  let navigateToProfile: () -> Void
  let navigateToReposterProfile: (() -> Void)?
  var headerAccessory: AnyView? = nil
  @ViewBuilder let actionsMenu: () -> ActionsMenu
  @ViewBuilder let content: () -> Content

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      repostLegend
      eventLayout
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
  }

  private var avatarSize: CGFloat {
    usesCompactReplyAvatar ? EventCardLayoutMetrics.replyAvatarSize : EventCardLayoutMetrics.avatarSize
  }

  private var avatarColumnWidth: CGFloat {
    usesCompactReplyAvatar
      ? EventCardLayoutMetrics.replyAvatarColumnWidth
      : EventCardLayoutMetrics.avatarColumnWidth
  }

  private var avatarFrameHeight: CGFloat {
    usesCompactReplyAvatar
      ? EventCardLayoutMetrics.replyAvatarFrameHeight
      : EventCardLayoutMetrics.avatarFrameHeight
  }

  private var avatarContentSpacing: CGFloat {
    usesCompactReplyAvatar
      ? EventCardLayoutMetrics.replyAvatarContentSpacing
      : EventCardLayoutMetrics.avatarContentSpacing
  }

  @ViewBuilder
  private var eventLayout: some View {
    switch layout {
    case .standard:
      HStack(alignment: .top, spacing: avatarContentSpacing) {
        avatarButton

        VStack(alignment: .leading, spacing: 8) {
          authorHeader
          content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }

    case .threadFocus:
      VStack(alignment: .leading, spacing: 12) {
        HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
          avatarButton
          authorHeader
        }

        content()
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var avatarButton: some View {
    Button(action: navigateToProfile) {
      ZStack {
        Circle()
          .fill(Color.primary.opacity(0.001))

        AvatarView(
          publicKey: event.pubkey,
          url: profileAvatarURL,
          size: avatarSize
        )
          .allowsHitTesting(false)
      }
      .frame(
        width: avatarColumnWidth,
        height: avatarFrameHeight
      )
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Profile")
  }

  private var authorHeader: some View {
    HStack(alignment: .top, spacing: 8) {
      Button(action: navigateToProfile) {
        VStack(alignment: .leading, spacing: 2) {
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

            EventPublicationTimeView(
              date: event.createdAt,
              updatesPeriodically: updatesTimestampPeriodically
            )
          }

          Text(authorPublicKeyLabel)
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      Spacer(minLength: 8)

      HStack(alignment: .center, spacing: 2) {
        if let headerAccessory {
          headerAccessory
        }

        actionsMenu()
      }
      .layoutPriority(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private var repostLegend: some View {
    if let repost = event.repost {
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
    }
  }

  private func repostAccessibilityLabel(_ repost: FeedRepost) -> String {
    "\(reposterDisplayName) reposted this, \(EventPublicationTime.fullDateFormatter.string(from: repost.createdAt))"
  }

  /// One line above the card, on the content column's left edge, the one the
  /// author's name and the text share: the repost mark, the reposter's avatar,
  /// who reposted, and when, in the card's own time format.
  private func repostLegendContent(_ repost: FeedRepost) -> some View {
    HStack(alignment: .center, spacing: 6) {
      Image(systemName: "arrow.2.squarepath")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)

      AvatarView(publicKey: repost.publicKey, url: reposterAvatarURL, size: 18)

      HStack(alignment: .center, spacing: 5) {
        HStack(alignment: .center, spacing: 2) {
          Text(reposterDisplayName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          if isReposterNIP05Verified {
            Image(systemName: "checkmark.seal.fill")
              .font(.system(size: 8, weight: .semibold))
              .foregroundStyle(.tint)
              .accessibilityLabel("Verified NIP-05")
          }
        }

        Text("reposted this")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.secondary)
          .lineLimit(1)

        EventPublicationTimeView(
          date: repost.createdAt,
          updatesPeriodically: updatesTimestampPeriodically,
          font: .caption
        )
      }
    }
    // The legend lines up with the text, wherever the layout puts it.
    .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
    .contentShape(Rectangle())
  }

  private var authorPublicKeyLabel: String {
    (bech32_pubkey(event.pubkey) ?? event.pubkey).accordionString(index: 10)
  }
}

enum EventTextExpansionPolicy {
  static func isTruncated(fullHeight: CGFloat, collapsedHeight: CGFloat) -> Bool {
    fullHeight > collapsedHeight + 0.5
  }
}

private struct EventTextFullHeightPreferenceKey: PreferenceKey {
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

private struct ExpandableEventText: View {
  private static let collapsedLineLimit = 8

  let content: AttributedString
  @Binding var isExpanded: Bool
  @State private var fullHeight: CGFloat = 0
  @State private var collapsedHeight: CGFloat = 0

  private var canToggleExpansion: Bool {
    collapsedHeight > 0 && EventTextExpansionPolicy.isTruncated(
      fullHeight: fullHeight,
      collapsedHeight: collapsedHeight
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(content)
        .font(.body)
        .lineSpacing(3)
        .lineLimit(isExpanded ? nil : Self.collapsedLineLimit)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(visibleHeightReader)
        .background(fullTextMeasurement)

      if canToggleExpansion {
        Button {
          withAnimation(.easeOut(duration: 0.16)) {
            isExpanded.toggle()
          }
        } label: {
          Text(isExpanded ? "Show Less" : "Read More")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.tint)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse post" : "Read full post")
      }
    }
    .onPreferenceChange(EventTextFullHeightPreferenceKey.self) { fullHeight = $0 }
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

  private var fullTextMeasurement: some View {
    measuredText
      .background(
        GeometryReader { proxy in
          Color.clear.preference(
            key: EventTextFullHeightPreferenceKey.self,
            value: proxy.size.height
          )
        }
      )
      .hidden()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  private var measuredText: some View {
    Text(content)
      .font(.body)
      .lineSpacing(3)
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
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
  private static let mediaCornerRadius: CGFloat = 14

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
  var onInteractionRequiresKey: (() -> Void)?
  private let presentation: EventPresentationModel

  @State private var isPublishingFollow = false
  @State private var followStateOverride: Bool?
  @State private var didOfferFollow = false
  @State private var isPublishingReport = false
  @State private var isPublishingReaction = false
  @State private var isPublishingRepost = false
  @State private var pendingReactionEventID: String?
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
  @State private var isContentExpanded = false
  @State private var hasRevealedContentWarning = false

  init(
    feedItem: FeedItem,
    supplement: FeedEventSupplement? = nil,
    allowsFollow: Bool = false,
    isFollowedByViewer: Bool = false,
    style: FeedEventStyle = .card,
    onInteractionRequiresKey: (() -> Void)? = nil
  ) {
    self.event = EventViewModel(feedItem: feedItem)
    self.supplement = supplement
    self.allowsFollow = allowsFollow
    self.isFollowedByViewer = isFollowedByViewer
    self.style = style
    self.onInteractionRequiresKey = onInteractionRequiresKey
    self.presentation = event.unresolvedRepostReference == nil
      ? EventRenderCache.shared.rendered(for: event)
      : EventRenderCache.shared.rendered(
        id: "unresolved-repost:\(feedItem.id)",
        content: ""
      )
  }

  /// For a note that answers another, Threads-style: the answered note as a
  /// full post above, this note one column in below it, joined by the thread
  /// line. When the note already quotes its parent, or the parent is not
  /// addressed by event id, a single "Replying to <name>" line stands in
  /// instead, so the parent is never shown twice.
  private var threadedReplyParent: NostrEventReference? {
    guard event.repost == nil,
      let parent = event.replyContext?.parentEventReference,
      !quotesNote(id: parent.id)
    else { return nil }
    return parent
  }

  private func quotesNote(id: String) -> Bool {
    presentation.referenceEmbeds.contains { embed in
      if case .event(let reference) = embed { return reference.id == id }
      return false
    }
  }

  private func replyContextLine(_ context: ThreadReplyContext) -> some View {
    Button {
      navigation.push(.thread(target: context.target))
    } label: {
      Label(replyContextTitle(for: context), systemImage: "arrow.turn.up.left")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityHint("Opens the conversation")
  }

  private func replyContextTitle(for context: ThreadReplyContext) -> String {
    guard let publicKey = context.parentAuthorPublicKey else { return "Replying to a note" }
    if let name = supplement?.replyParentProfile?.name, name.isValidName() {
      return "Replying to \(name)"
    }
    let label = (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
    return "Replying to \(label)"
  }

  static func == (lhs: FeedEventView, rhs: FeedEventView) -> Bool {
    lhs.event == rhs.event
      && lhs.supplement == rhs.supplement
      && lhs.allowsFollow == rhs.allowsFollow
      && lhs.isFollowedByViewer == rhs.isFollowedByViewer
      && lhs.style == rhs.style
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
      guard newValue else { return }
      pendingReactionEventID = nil
    }
    .onChange(of: isReposted) { _, newValue in
      guard newValue else { return }
      pendingRepostEventID = nil
    }
    .onChange(of: event.id) { _, _ in
      isPublishingFollow = false
      followStateOverride = nil
      didOfferFollow = false
      hasRevealedContentWarning = false
    }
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

  @ViewBuilder
  private var cardSurface: some View {
    if let parent = threadedReplyParent {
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
        eventSurface(showsReplyLine: false, usesCompactReplyAvatar: true)
          .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
          .overlay(alignment: .topLeading) { ReplyThreadElbow.line }
      }
    } else {
      eventSurface(showsReplyLine: true, usesCompactReplyAvatar: false)
    }
  }

  private func eventSurface(
    showsReplyLine: Bool,
    usesCompactReplyAvatar: Bool
  ) -> some View {
    EventCardSurface(
      event: event,
      layout: .standard,
      usesCompactReplyAvatar: usesCompactReplyAvatar,
      displayName: displayName,
      profileAvatarURL: profileAvatarURL,
      isAuthorNIP05Verified: isAuthorNIP05Verified,
      reposterDisplayName: reposterDisplayName,
      reposterAvatarURL: reposterAvatarURL,
      isReposterNIP05Verified: isReposterNIP05Verified,
      updatesTimestampPeriodically: false,
      navigateToProfile: navigateToProfile,
      navigateToReposterProfile: navigateToReposterProfile,
      headerAccessory: followHeaderAccessory,
      actionsMenu: {
        eventActionsMenu
      },
      content: {
        if showsReplyLine, let context = event.replyContext {
          replyContextLine(context)
        }
        eventContentAndActions
      }
    )
  }

  // MARK: Reel

  /// A page of the Search reel: the video fills the page (fit, never cropped),
  /// the author and two lines of text sit at the bottom, and the feed's own
  /// actions stand in a column on the right, so publishing, safety and reports
  /// behave exactly as on the card.
  private func reelSurface(insets: EdgeInsets) -> some View {
    ZStack(alignment: .bottom) {
      Color.black

      switch contentPresentationDecision {
      case .display:
        reelMedia
          .padding(.top, insets.top)
          .padding(.bottom, insets.bottom)

        LinearGradient(
          colors: [.clear, .black.opacity(0.7)],
          startPoint: .top,
          endPoint: .bottom
        )
        .frame(height: 280)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)

        HStack(alignment: .bottom, spacing: 12) {
          reelCaption
          reelActions
        }
        .padding(.leading, max(16, insets.leading))
        .padding(.trailing, max(8, insets.trailing))
        .padding(.bottom, insets.bottom + 12)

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
  private var reelMedia: some View {
    if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        EventReelVideo(url: videoUrl)
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
          .padding(24)
          .frame(maxHeight: .infinity)
      }
    } else {
      mediaContent
        .padding(.horizontal, 16)
        .frame(maxHeight: .infinity)
    }
  }

  private var reelCaption: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 10) {
        Button(action: navigateToProfile) {
          HStack(spacing: 10) {
            AvatarView(publicKey: event.pubkey, url: profileAvatarURL, size: 36)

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

        if let followHeaderAccessory {
          followHeaderAccessory
        }
      }

      if let content = presentation.contentWithoutImageLinks ?? presentation.contentFormatted,
        !content.characters.isEmpty
      {
        Button(action: navigateToOriginalPost) {
          Text(
            NostrInlineText.resolvingProfileMentions(
              in: content,
              displayNamesByPublicKey: supplement?.mentionProfileNames ?? [:],
              font: .subheadline.weight(.semibold)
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
    .foregroundStyle(.white)
    .frame(maxWidth: .infinity, alignment: .leading)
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
    .frame(width: 56)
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
        onResolvedTextNote: { item in
          nostrData.announceResolvedRepost(eventID: repostEventID, with: item)
        }
      )
    } else {
      switch contentPresentationDecision {
      case .display:
        originalPostContent
        eventFooter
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

  private var originalPostContent: some View {
    VStack(alignment: .leading, spacing: 8) {
      VStack(alignment: .leading, spacing: 8) {
        if let content = presentation.contentWithoutImageLinks ?? presentation.contentFormatted,
          !content.characters.isEmpty
        {
          contentView(for: content)
        }

        EventEmbeddedReferences(
          presentation: presentation,
          sourceEventID: event.id
        )
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .onTapGesture(perform: navigateToOriginalPost)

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
    return name.isValidName() ? name : "Anonymous"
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
    isLiked || pendingReactionEventID != nil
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
    let baseCount = supplement?.likeCount ?? 0
    guard pendingReactionEventID != nil,
      selectedPublicKeyHex != nil,
      !isLiked
    else {
      return baseCount
    }

    return baseCount + 1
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

      if !zapSenders.isEmpty {
        Button(action: openZappersSheet) {
          ZapSenderStack(senders: zapSenders)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows everyone who zapped this post")
      }
    }
    .padding(.top, 6)
  }

  @ViewBuilder
  private var reactionControl: some View {
    Button {
      publishLike()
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

      Divider()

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
          Image(systemName: "ellipsis")
            .font(.system(size: 17, weight: .semibold))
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

    if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)

        mediaContainer(aspectRatio: mediaAspectRatio(for: videoUrl)) {
          EventVideoAttachment(url: videoUrl) { posterSize in
            recordMediaAspectRatio(posterSize, for: videoUrl)
          } onOpenFullscreen: {
            openFullscreenMedia(mediaItem)
          }
        }
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else {
      let imageUrls = presentation.imageUrls

      if imageUrls.count > 1 {
        if imageUrls.allSatisfy(shouldLoadAttachment) {
          // One frame for every page, shaped by the first picture; each page
          // covers it, as in the other big feeds. Full screen shows each whole.
          TabView {
            ForEach(Array(imageUrls.enumerated()), id: \.offset) { _, imageUrl in
              imageView(for: imageUrl, fillsPage: true)
            }
          }
          .tabViewStyle(.page(indexDisplayMode: .automatic))
          .indexViewStyle(.page(backgroundDisplayMode: .always))
          .aspectRatio(mediaAspectRatio(for: imageUrls[0]), contentMode: .fit)
        } else {
          attachmentPlaceholder(for: imageUrls)
        }
      } else if let imageUrl = imageUrls.first {
        if shouldLoadAttachment(imageUrl) {
          imageView(for: imageUrl)
        } else {
          attachmentPlaceholder(for: [imageUrl])
        }
      }
    }
  }

  @ViewBuilder
  private func contentView(for content: AttributedString) -> some View {
    let resolvedContent = NostrInlineText.resolvingProfileMentions(
      in: content,
      displayNamesByPublicKey: supplement?.mentionProfileNames ?? [:]
    )

    ExpandableEventText(content: resolvedContent, isExpanded: $isContentExpanded)
    .padding(.top, 2)
    .environment(\.openURL, OpenURLAction { url in
      if let publicKey = NostrInlineText.profilePublicKey(from: url) {
        navigation.push(.profile(publicKey: publicKey))
        return .handled
      }

      if let reference = NostrEventReference(url: url) {
        navigation.push(.event(reference: reference))
        return .handled
      }

      return .systemAction
    })
  }

  @ViewBuilder
  private func imageView(for imageUrl: URL, fillsPage: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    mediaContainer(aspectRatio: fillsPage ? nil : mediaAspectRatio(for: imageUrl)) {
      switch imageUrl.pathExtension.lowercased() {
      case "gif", "webp", "svg":
        AnimatedImage(
          url: imageUrl,
          context: [
            .imageThumbnailPixelSize: CGSize(width: 1_024, height: 768)
          ]
        )
          .onSuccess { image, _, _ in
            recordMediaAspectRatio(image.size, for: imageUrl)
          }
          .resizable()
          .coveringMediaFrame(
            aspectRatio: naturalMediaAspectRatio(for: imageUrl) ?? mediaAspectRatio(for: imageUrl))
          .blur(radius: isBlurred ? 40 : 0)

      default:
        EventStillImage(
          url: imageUrl, isBlurred: isBlurred,
          naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
        ) { size in
          recordMediaAspectRatio(size, for: imageUrl)
        }
        .id(imageUrl)
      }
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  /// With no ratio the container takes the size it is offered, which is how a
  /// page of a carousel fills the frame the carousel decided on.
  private func mediaContainer<Content: View>(
    aspectRatio: CGFloat?,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    GeometryReader { proxy in
      ZStack {
        EventMediaSkeleton()

        content()
          .frame(width: proxy.size.width, height: proxy.size.height)
          .clipped()
      }
    }
    .fittingAspectRatio(aspectRatio)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: Self.mediaCornerRadius, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: Self.mediaCornerRadius, style: .continuous))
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
        mediaPresenter.present(mediaItem)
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

    mediaPresenter.present(mediaItem)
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

    eventPresenter.sheet = .share(
      event: event,
      authorDisplayName: displayName,
      authorAvatarURL: profileAvatarURL
    )
  }

  private func publishLike() {
    guard !isPublishingReaction else { return }
    guard !isLiked else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like) else {
        return
      }
      publishLike(privateKeyHex: privateKeyHex)
    }
  }

  private func publishLike(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let draft = NIP25.reaction(
        eventID: event.id,
        publicKey: event.pubkey,
        content: "+",
        eventKind: event.kind,
        relayHint: event.threadTarget.focused.primaryRelayHint,
        address: eventAddress
      )
      let reactionEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)

      likePopID = UUID()
      withAnimation(.spring(response: 0.16, dampingFraction: 0.62)) {
        pendingReactionEventID = reactionEvent.event.id
        isPublishingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishReaction(reactionEvent, to: relayUrls)
    } catch {
      EfimerousManager.shared.showMessage("Could not create reaction")
    }
  }

  private func publishRepost() {
    guard !isPublishingRepost else { return }
    guard !isReposted else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .repost) else {
        return
      }
      publishRepost(privateKeyHex: privateKeyHex)
    }
  }

  private func publishRepost(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let draft = NIP18.repost(
        eventID: event.id,
        publicKey: event.pubkey,
        eventKind: event.kind,
        relayHint: event.threadTarget.focused.primaryRelayHint
      )
      let repostEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)

      withAnimation(.spring(response: 0.16, dampingFraction: 0.7)) {
        pendingRepostEventID = repostEvent.event.id
        isPublishingRepost = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishRepost(repostEvent, to: relayUrls)
    } catch {
      EfimerousManager.shared.showMessage("Could not create repost")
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

  private var isFollowingAuthor: Bool {
    followStateOverride ?? isFollowedByViewer
  }

  private var showsFollowControl: Bool {
    guard allowsFollow, let selectedPublicKeyHex, event.pubkey != selectedPublicKeyHex else {
      return false
    }

    if didOfferFollow {
      return true
    }

    return !isFollowingAuthor
  }

  private var followHeaderAccessory: AnyView? {
    guard showsFollowControl else { return nil }
    return AnyView(followButton)
  }

  private var followButton: some View {
    let title = isFollowingAuthor ? "Following" : "Follow"

    return Button(action: toggleFollow) {
      Group {
        if isPublishingFollow {
          ProgressView()
            .controlSize(.mini)
            .tint(isFollowingAuthor ? Color.primary : Color(uiColor: .systemBackground))
        } else {
          Text(title)
            .font(.caption.weight(.semibold))
        }
      }
      .padding(.horizontal, 10)
      .padding(.vertical, 5)
    }
    .buttonStyle(.plain)
    .foregroundStyle(isFollowingAuthor ? Color.primary : Color(uiColor: .systemBackground))
    .background {
      Capsule(style: .continuous)
        .fill(isFollowingAuthor ? Color.clear : Color.primary)
    }
    .overlay {
      if isFollowingAuthor {
        Capsule(style: .continuous)
          .strokeBorder(Color.secondary.opacity(0.45), lineWidth: 1)
      }
    }
    .disabled(isPublishingFollow)
    .accessibilityLabel(title)
    .accessibilityHint(isFollowingAuthor ? "Stops following this account" : "Follows this account")
  }

  private func toggleFollow() {
    guard !isPublishingFollow else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      onInteractionRequiresKey?()
      return
    }

    let shouldFollow = !isFollowingAuthor
    isPublishingFollow = true
    didOfferFollow = true
    Task { @MainActor in
      defer { isPublishingFollow = false }
      if let isFollowing = await FollowListChange.publish(
        targetPublicKey: event.pubkey,
        shouldFollow: shouldFollow,
        acceptsIncompleteRead: false,
        keyManager: keyManager,
        nostrData: nostrData,
        contentSafety: contentSafety,
        presenter: eventPresenter
      ) {
        followStateOverride = isFollowing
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
    case share(event: EventViewModel, authorDisplayName: String, authorAvatarURL: URL?)
    case quote(QuoteComposerContext)
    case keyGenerator
    case zappers(eventID: String, senders: [ZapSenderSummary])

    var id: String {
      switch self {
      case .share(let event, _, _):
        "share-\(event.id)"
      case .quote(let context):
        "quote-\(context.id)"
      case .keyGenerator:
        "key-generator"
      case .zappers(let eventID, _):
        "zaps-\(eventID)"
      }
    }
  }

  @Published var sheet: Sheet?
  /// A follow change that waits for the person: some relays did not return
  /// their follow list.
  @Published var followConfirmation: FollowConfirmation?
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

/// Follows or unfollows an account from a feed row or a profile. When only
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

  func body(content: Content) -> some View {
    content
      .environmentObject(presenter)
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
      .sheet(item: $presenter.sheet) { sheet in
        switch sheet {
        case .share(let event, let authorDisplayName, let authorAvatarURL):
          EventShareSheet(
            event: event,
            authorDisplayName: authorDisplayName,
            authorAvatarURL: authorAvatarURL,
            onOpenChat: { publicKey in
              navigation.push(.chat(publicKey: publicKey))
            }
          )
          .environmentObject(keyManager)
        case .quote(let context):
          NewEventView(quoteContext: context)
            .environmentObject(keyManager)
            .presentationDetents([.medium, .large])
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
        }
      }
  }
}

extension View {
  func feedEventPresentations(_ presenter: FeedEventPresenter) -> some View {
    modifier(FeedEventPresentations(presenter: presenter))
  }
}

struct EventView: View {

  // MARK: - Properties

  private static let mediaAspectRatio = EventMediaLayout.fallbackAspectRatio
  private static let mediaCornerRadius: CGFloat = 14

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
  private let presentation: EventPresentationModel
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
  @State private var isContentExpanded = false
  @State private var hasRevealedContentWarning = false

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

  /// The note a feed reply answers, shown in full above the reply. Its own
  /// reply context is not shown: only the direct parent appears in a feed.
  init(replyParent item: FeedItem) {
    self.init(event: EventViewModel(feedItem: item))
  }

  private init(
    event: EventViewModel,
    onInteractionRequiresKey: (() -> Void)? = nil,
    layout: EventViewLayout = .standard,
    onComment: (() -> Void)? = nil
  ) {
    self.event = event
    self.onInteractionRequiresKey = onInteractionRequiresKey
    self.onComment = onComment
    self.layout = layout
    self.presentation = EventRenderCache.shared.rendered(for: event)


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
    EventCardSurface(
      event: event,
      layout: layout,
      displayName: displayName,
      profileAvatarURL: profileAvatarURL,
      isAuthorNIP05Verified: isAuthorNIP05Verified,
      reposterDisplayName: reposterDisplayName,
      reposterAvatarURL: reposterProfiles.first?.avatarUrl,
      isReposterNIP05Verified: isReposterNIP05Verified,
      updatesTimestampPeriodically: true,
      navigateToProfile: navigateToProfile,
      navigateToReposterProfile: nil,
      actionsMenu: {
        eventActionsMenu
      },
      content: {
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
      if let content = presentation.contentWithoutImageLinks ?? presentation.contentFormatted,
        !content.characters.isEmpty
      {
        contentView(for: content)
      }

      EventEmbeddedReferences(
        presentation: presentation,
        sourceEventID: event.id
      )

      if let soundCloud = presentation.soundCloud {
        SoundCloudEventPlayer(embed: soundCloud)
      }

      mediaContent
      EventActionBar(
        event: event,
        authorDisplayName: displayName,
        authorAvatarURL: profileAvatarURL,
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

    return "Anonymous"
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

      Divider()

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
          Image(systemName: "ellipsis")
            .font(.system(size: 17, weight: .semibold))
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

    if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)

        mediaContainer(aspectRatio: mediaAspectRatio(for: videoUrl)) {
          EventVideoAttachment(url: videoUrl) { posterSize in
            recordMediaAspectRatio(posterSize, for: videoUrl)
          } onOpenFullscreen: {
            openFullscreenMedia(mediaItem)
          }
        }
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else {
      let imageUrls = presentation.imageUrls

      if imageUrls.count > 1 {
        if imageUrls.allSatisfy(shouldLoadAttachment) {
          // One frame for every page, shaped by the first picture; each page
          // covers it, as in the other big feeds. Full screen shows each whole.
          TabView {
            ForEach(Array(imageUrls.enumerated()), id: \.offset) { _, imageUrl in
              imageView(for: imageUrl, fillsPage: true)
            }
          }
          .tabViewStyle(.page(indexDisplayMode: .automatic))
          .indexViewStyle(.page(backgroundDisplayMode: .always))
          .aspectRatio(mediaAspectRatio(for: imageUrls[0]), contentMode: .fit)
        } else {
          attachmentPlaceholder(for: imageUrls)
        }
      } else if let imageUrl = imageUrls.first {
        if shouldLoadAttachment(imageUrl) {
          imageView(for: imageUrl)
        } else {
          attachmentPlaceholder(for: [imageUrl])
        }
      }
    }
  }

  private var userPublicKeyBech32: String {
    bech32_pubkey(event.pubkey) ?? event.pubkey
  }

  @ViewBuilder
  private func contentView(for content: AttributedString) -> some View {
    let resolvedContent = NostrInlineText.resolvingProfileMentions(
      in: content,
      displayNamesByPublicKey: mentionProfileNames
    )

    ExpandableEventText(content: resolvedContent, isExpanded: $isContentExpanded)
    .padding(.top, 2)
    .environment(\.openURL, OpenURLAction { url in
      if let publicKey = NostrInlineText.profilePublicKey(from: url) {
        navigation.push(.profile(publicKey: publicKey))
        return .handled
      }

      if let reference = NostrEventReference(url: url) {
        navigation.push(.event(reference: reference))
        return .handled
      }

      return .systemAction
    })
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
  private func imageView(for imageUrl: URL, fillsPage: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    mediaContainer(aspectRatio: fillsPage ? nil : mediaAspectRatio(for: imageUrl)) {
      switch imageUrl.pathExtension.lowercased() {
      case "gif", "webp", "svg":
        AnimatedImage(
          url: imageUrl,
          context: [
            .imageThumbnailPixelSize: CGSize(width: 1_024, height: 768)
          ]
        )
          .onSuccess { image, _, _ in
            recordMediaAspectRatio(image.size, for: imageUrl)
          }
          .resizable()
          .coveringMediaFrame(
            aspectRatio: naturalMediaAspectRatio(for: imageUrl) ?? mediaAspectRatio(for: imageUrl))
          .blur(radius: isBlurred ? 40 : 0)

      default:
        EventStillImage(
          url: imageUrl, isBlurred: isBlurred,
          naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
        ) { size in
          recordMediaAspectRatio(size, for: imageUrl)
        }
        .id(imageUrl)
      }
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  /// With no ratio the container takes the size it is offered, which is how a
  /// page of a carousel fills the frame the carousel decided on.
  private func mediaContainer<Content: View>(
    aspectRatio: CGFloat?,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    GeometryReader { proxy in
      ZStack {
        EventMediaSkeleton()

        content()
          .frame(width: proxy.size.width, height: proxy.size.height)
          .clipped()
      }
    }
    .fittingAspectRatio(aspectRatio)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: Self.mediaCornerRadius, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: Self.mediaCornerRadius, style: .continuous))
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
        mediaPresenter.present(mediaItem)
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

    mediaPresenter.present(mediaItem)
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
  /// What the comment button does instead of opening the note's thread.
  private let onComment: (() -> Void)?
  private let onInteractionRequiresKey: (() -> Void)?

  @Query private var zapReceipts: [RZapReceipt]
  /// Reposts, replies and likes from the event store.
  @StateObject private var storedEngagement = StoredEngagementModel()

  @State private var isPublishingReaction = false
  @State private var isPublishingRepost = false
  @State private var pendingReactionEventID: String?
  @State private var pendingRepostEventID: String?
  @State private var zapSenderProfileRevision = 0
  @State private var likePopID = UUID()

  init(
    event: EventViewModel,
    authorDisplayName: String,
    authorAvatarURL: URL?,
    onComment: (() -> Void)? = nil,
    onInteractionRequiresKey: (() -> Void)? = nil
  ) {
    self.event = event
    self.authorDisplayName = authorDisplayName
    self.authorAvatarURL = authorAvatarURL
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
        storedEngagement.track(event.id)
        nostrData.requestZapReceipts(forEventID: event.id)
      }
      .task(id: zapSenderProfileHydrationKey) {
        hydrateMissingZapSenderProfilesIfNeeded()
      }
      .onChange(of: isLiked) { _, newValue in
        guard newValue else { return }
        pendingReactionEventID = nil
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
    isLiked || pendingReactionEventID != nil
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
    var likerPublicKeys = storedEngagement.engagement.likerPublicKeys(of: event.id)
    if let selectedPublicKeyHex, pendingReactionEventID != nil {
      likerPublicKeys.insert(selectedPublicKeyHex.lowercased())
    }
    return likerPublicKeys.count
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

      if !zapSenders.isEmpty {
        Button(action: openZappersSheet) {
          ZapSenderStack(senders: zapSenders)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows everyone who zapped this post")
      }
    }
    .padding(.top, 6)
  }

  @ViewBuilder
  private var reactionControl: some View {
    Button {
      publishLike()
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

    eventPresenter.sheet = .share(
      event: event,
      authorDisplayName: authorDisplayName,
      authorAvatarURL: authorAvatarURL
    )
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

  private func publishLike() {
    guard !isPublishingReaction else { return }
    guard !isLiked else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .like) else {
        return
      }
      publishLike(privateKeyHex: privateKeyHex)
    }
  }

  private func publishLike(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let draft = NIP25.reaction(
        eventID: event.id,
        publicKey: event.pubkey,
        content: "+",
        eventKind: event.kind,
        relayHint: event.threadTarget.focused.primaryRelayHint,
        address: eventAddress
      )
      let reactionEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)

      likePopID = UUID()
      withAnimation(.spring(response: 0.16, dampingFraction: 0.62)) {
        pendingReactionEventID = reactionEvent.event.id
        isPublishingReaction = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishReaction(reactionEvent, to: relayUrls)
    } catch {
      EfimerousManager.shared.showMessage("Could not create reaction")
    }
  }

  private func publishRepost() {
    guard !isPublishingRepost else { return }
    guard !isReposted else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      requestKey()
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .repost) else {
        return
      }
      publishRepost(privateKeyHex: privateKeyHex)
    }
  }

  private func publishRepost(privateKeyHex: String) {
    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let draft = NIP18.repost(
        eventID: event.id,
        publicKey: event.pubkey,
        eventKind: event.kind,
        relayHint: event.threadTarget.focused.primaryRelayHint
      )
      let repostEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)

      withAnimation(.spring(response: 0.16, dampingFraction: 0.7)) {
        pendingRepostEventID = repostEvent.event.id
        isPublishingRepost = true
      }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      publishRepost(repostEvent, to: relayUrls)
    } catch {
      EfimerousManager.shared.showMessage("Could not create repost")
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
          HStack(spacing: 12) {
            AvatarView(
              publicKey: sender.isAnonymous ? "" : sender.publicKey,
              url: sender.profile?.avatarURL,
              size: 40,
              animatesFallbackEyes: false
            )

            VStack(alignment: .leading, spacing: 2) {
              Text(sender.displayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)

              Text(detailText(for: sender))
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if !sender.isAnonymous {
              Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
            }
          }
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

  static let columnIconSize: CGFloat = 17
  static let columnIconFrame: CGFloat = 24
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

private struct EventShareSheet: View {
  let event: EventViewModel
  let authorDisplayName: String
  let authorAvatarURL: URL?
  let onOpenChat: (String) -> Void

  @EnvironmentObject private var outbox: DirectMessageOutbox

  @Environment(\.dismiss) private var dismiss
  @Environment(\.modelContext) private var modelContext
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var searchText = ""
  @State private var peopleSearch = ProfileSearchController()
  @State private var recentRecipientPublicKeys: [String] = []
  @State private var followingPublicKeys: [String] = []
  @State private var suggestions: [ProfileSearchProfile] = []
  @State private var sendingPublicKey: String?
  @State private var errorMessage: String?
  @State private var showKeyGenerator = false

  var body: some View {
    NavigationStack {
      List {
        if activePublicKey == nil {
          noKeySection
        } else {
          eventPreviewSection
          searchSection
          directRecipientSection
          recipientsSection
        }
      }
      .listStyle(.insetGrouped)
      .navigationTitle("Share")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            dismiss()
          }
        }
      }
      .onAppear {
        refreshSuggestions()
      }
      .onChange(of: searchText) { _, _ in
        scheduleSearch()
      }
      .onDisappear {
        peopleSearch.cancel()
      }
      .sheet(isPresented: $showKeyGenerator) {
        NavigationStack {
          KeyGen(initialMode: keyManager.keyCreationModeForSigning)
            .environmentObject(keyManager)
        }
      }
    }
  }

  private var activePublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private var trimmedSearchText: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var pastedPublicKey: String? {
    ProfileSearchController.pastedPublicKey(in: trimmedSearchText)
  }

  private var shareMessage: String {
    NostrEventReference(
      id: event.id,
      relayHints: event.threadTarget.focused.relayHints,
      kind: event.kind,
      publicKey: event.pubkey
    ).canonicalLink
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
        .buttonStyle(.borderedProminent)
        .padding(.top, 4)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 32)
    }
    .listRowBackground(Color.clear)
  }

  /// The note as a quoted note looks, so the person sees what they send.
  private var eventPreviewSection: some View {
    Section {
      OutgoingNotePreview(
        event: event,
        authorDisplayName: authorDisplayName,
        authorAvatarURL: authorAvatarURL
      )
      .listRowInsets(EdgeInsets())
      .listRowBackground(Color.clear)
    }
  }

  private var searchSection: some View {
    Section {
      TextField("Name, NIP-05, or npub", text: $searchText, axis: .vertical)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .lineLimit(1...3)
    } header: {
      Text("Send To")
    } footer: {
      if let errorMessage {
        Text(errorMessage)
          .foregroundColor(.red)
      }
    }
  }

  @ViewBuilder
  private var directRecipientSection: some View {
    if let pastedPublicKey,
      pastedPublicKey != activePublicKey,
      !contentSafety.isBlocked(pastedPublicKey)
    {
      Section {
        ShareRecipientRow(
          publicKey: pastedPublicKey,
          profile: profile(for: pastedPublicKey),
          isSending: sendingPublicKey == pastedPublicKey,
          action: {
            sendShare(to: pastedPublicKey)
          }
        )
      } header: {
        Text("Direct")
      }
    }
  }

  @ViewBuilder
  private var recipientsSection: some View {
    if trimmedSearchText.isEmpty {
      let directKey = pastedPublicKey
      let currentUserPublicKey = activePublicKey
      let recentKeys = recentRecipientPublicKeys.filter {
        $0 != currentUserPublicKey
          && $0 != directKey
          && !contentSafety.isBlocked($0)
      }
      let recentSet = Set(recentKeys)
      let followingKeys = followingPublicKeys.filter {
        $0 != currentUserPublicKey
          && $0 != directKey
          && !recentSet.contains($0)
          && !contentSafety.isBlocked($0)
      }
      let alreadyShown = Set(recentKeys + followingKeys)
      let fallbackProfiles = suggestions.filter {
        $0.publicKey != currentUserPublicKey
          && $0.publicKey != directKey
          && !alreadyShown.contains($0.publicKey)
          && !contentSafety.isBlocked($0.publicKey)
      }

      if !recentKeys.isEmpty {
        Section("Recent Messages") {
          ForEach(recentKeys, id: \.self) { publicKey in
            ShareRecipientRow(
              publicKey: publicKey,
              profile: profile(for: publicKey),
              isSending: sendingPublicKey == publicKey,
              action: {
                sendShare(to: publicKey)
              }
            )
          }
        }
      }

      if !followingKeys.isEmpty {
        Section("Following") {
          ForEach(followingKeys, id: \.self) { publicKey in
            ShareRecipientRow(
              publicKey: publicKey,
              profile: profile(for: publicKey),
              isSending: sendingPublicKey == publicKey,
              action: {
                sendShare(to: publicKey)
              }
            )
          }
        }
      }

      if !fallbackProfiles.isEmpty {
        Section("Suggestions") {
          ForEach(fallbackProfiles, id: \.publicKey) { profile in
            ShareRecipientRow(
              publicKey: profile.publicKey,
              profile: profile,
              isSending: sendingPublicKey == profile.publicKey,
              action: {
                sendShare(to: profile.publicKey)
              }
            )
          }
        }
      }
    } else if pastedPublicKey == nil {
      let results = displayedRecipients

      if !results.isEmpty || peopleSearch.isSearchingRelays {
        Section("Profiles") {
          ForEach(results) { result in
            ShareRecipientRow(
              publicKey: result.publicKey,
              profile: result.profile,
              isSending: sendingPublicKey == result.publicKey,
              action: {
                sendShare(to: result.publicKey)
              }
            )
          }

          if peopleSearch.isSearchingRelays {
            HStack(spacing: 12) {
              ProgressView()
                .controlSize(.small)

              Text("Searching relays...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
          }
        }
      } else {
        Section {
          searchEmptyState
        }
        .listRowBackground(Color.clear)
      }
    }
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
      try outbox.sendText(shareMessage, to: peerPublicKey, from: sender)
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

private struct ShareRecipientRow: View {
  let publicKey: String
  let profile: ProfileSearchProfile?
  let isSending: Bool
  let action: () -> Void

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: 42)

      VStack(alignment: .leading, spacing: 3) {
        Text(displayName)
          .font(.body.weight(.semibold))
          .foregroundColor(.primary)
          .lineLimit(1)

        Text(secondaryText)
          .font(.caption)
          .foregroundColor(.secondary)
          .lineLimit(1)
      }

      Spacer(minLength: 8)

      Button(action: action) {
        if isSending {
          ProgressView()
            .controlSize(.small)
        } else {
          Image(systemName: "paperplane.fill")
            .font(.system(size: 16, weight: .semibold))
        }
      }
      .buttonStyle(.bordered)
      .controlSize(.small)
      .disabled(isSending)
      .accessibilityLabel("Send")
    }
    .padding(.vertical, 4)
  }

  private var displayName: String {
    if let name = profile?.name, name.isValidName() {
      return name
    }
    return shortPublicKey
  }

  /// The NIP-05 identifier people search by, or the key when there is none.
  private var secondaryText: String {
    let nip05 = profile?.nip05.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return nip05.isEmpty ? shortPublicKey : nip05
  }

  private var shortPublicKey: String {
    (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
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
}

/// A quoted poll or voice message: resolved by id only, never a thread.
private struct LookupOnlyPreviewModel: Equatable {
  let event: LookupOnlyEvent
  let profile: FeedProfileSnapshot?
}

/// The author line of a quoted event: avatar, name, verification and time.
private struct QuotedAuthorHeader: View {
  let publicKey: String
  let profile: FeedProfileSnapshot?
  let date: Date

  var body: some View {
    HStack(spacing: 8) {
      AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: 30)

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

      Spacer(minLength: 6)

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
      SoundCloudEventPlayer(embed: soundCloud, framedLikeMention: false)
    }

    if let youTube = presentation.youTube {
      YouTubeEventPlayer(embed: youTube)
    }

    if let videoUrl = presentation.videoUrl {
      if shouldLoadAttachment(videoUrl) {
        let mediaItem = EventFullscreenMediaItem.video(url: videoUrl)
        mediaContainer(aspectRatio: mediaAspectRatio(for: videoUrl)) {
          EventVideoAttachment(url: videoUrl) { posterSize in
            recordMediaAspectRatio(posterSize, for: videoUrl)
          } onOpenFullscreen: {
            openFullscreenMedia(mediaItem)
          }
        }
      } else {
        attachmentPlaceholder(for: [videoUrl], includesVideo: true)
      }
    } else if presentation.imageUrls.count > 1 {
      if presentation.imageUrls.allSatisfy(shouldLoadAttachment) {
        // One frame for every page, shaped by the first picture; each page
        // covers it, as in the other big feeds. Full screen shows each whole.
        TabView {
          ForEach(Array(presentation.imageUrls.enumerated()), id: \.offset) { _, imageUrl in
            imageView(for: imageUrl, fillsPage: true)
          }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .indexViewStyle(.page(backgroundDisplayMode: .always))
        .aspectRatio(mediaAspectRatio(for: presentation.imageUrls[0]), contentMode: .fit)
      } else {
        attachmentPlaceholder(for: presentation.imageUrls)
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
  private func imageView(for imageUrl: URL, fillsPage: Bool = false) -> some View {
    let mediaItem = EventFullscreenMediaItem.image(url: imageUrl)

    mediaContainer(aspectRatio: fillsPage ? nil : mediaAspectRatio(for: imageUrl)) {
      switch imageUrl.pathExtension.lowercased() {
      case "gif", "webp", "svg":
        AnimatedImage(
          url: imageUrl,
          context: [
            .imageThumbnailPixelSize: CGSize(width: 1_024, height: 768)
          ]
        )
        .onSuccess { image, _, _ in
          recordMediaAspectRatio(image.size, for: imageUrl)
        }
        .resizable()
        .coveringMediaFrame(
          aspectRatio: naturalMediaAspectRatio(for: imageUrl) ?? mediaAspectRatio(for: imageUrl))
        .blur(radius: isBlurred ? 40 : 0)
      default:
        EventStillImage(
          url: imageUrl, isBlurred: isBlurred,
          naturalAspectRatio: naturalMediaAspectRatio(for: imageUrl)
        ) { size in
          recordMediaAspectRatio(size, for: imageUrl)
        }
        .id(imageUrl)
      }
    }
    .gesture(mediaTapGesture(for: mediaItem))
    .accessibilityAction {
      openFullscreenMedia(mediaItem)
    }
  }

  /// With no ratio the container takes the size it is offered, which is how a
  /// page of a carousel fills the frame the carousel decided on.
  private func mediaContainer<Content: View>(
    aspectRatio: CGFloat?,
    @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    GeometryReader { proxy in
      ZStack {
        EventMediaSkeleton()

        content()
          .frame(width: proxy.size.width, height: proxy.size.height)
          .clipped()
      }
    }
    .fittingAspectRatio(aspectRatio)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.secondary.opacity(0.08))
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
        mediaPresenter.present(mediaItem)
      }
  }

  private func openFullscreenMedia(_ mediaItem: EventFullscreenMediaItem) {
    if isBlurred {
      withAnimation(.easeOut(duration: 0.16)) {
        isBlurred = false
      }
      return
    }

    mediaPresenter.present(mediaItem)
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

/// A reply's parent while it loads: the shape of a post, avatar column and all,
/// so the thread line has an avatar to leave from and the row keeps its layout.
private struct ReplyParentSkeleton: View {
  var accessibilityLabel = "Loading replied note"

  var body: some View {
    HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: EventCardLayoutMetrics.avatarSize, height: EventCardLayoutMetrics.avatarSize)
        .frame(
          width: EventCardLayoutMetrics.avatarColumnWidth,
          height: EventCardLayoutMetrics.avatarFrameHeight
        )

      VStack(alignment: .leading, spacing: 8) {
        Capsule()
          .fill(SkeletonTone.strong)
          .frame(width: 140, height: 12)
        Capsule()
          .fill(SkeletonTone.soft)
          .frame(width: 96, height: 10)
        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 12, maxHeight: 12)
        Capsule()
          .fill(SkeletonTone.soft)
          .frame(maxWidth: 220, minHeight: 12, maxHeight: 12)
      }
      .padding(.top, 6)
    }
    .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
    .frame(maxWidth: .infinity, alignment: .leading)
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityLabel)
  }
}

struct MentionedNoteSkeleton: View {
  var accessibilityLabel = "Loading mentioned note"

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        Circle()
          .fill(SkeletonTone.strong)
          .frame(width: 30, height: 30)

        Capsule()
          .fill(SkeletonTone.strong)
          .frame(width: 112, height: 12)

        Spacer(minLength: 8)

        Capsule()
          .fill(SkeletonTone.soft)
          .frame(width: 28, height: 10)
      }

      VStack(alignment: .leading, spacing: 6) {
        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 12, maxHeight: 12)
        Capsule()
          .fill(SkeletonTone.soft)
          .frame(maxWidth: 210, minHeight: 12, maxHeight: 12)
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
    RoundedRectangle(cornerRadius: 10, style: .continuous)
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
      .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
      .accessibilityHidden(true)
  }
}

private struct EventEmbeddedReferences: View {
  let presentation: EventPresentationModel
  let sourceEventID: String

  var body: some View {
    ForEach(presentation.referenceEmbeds, id: \.self) { embed in
      switch embed {
      case .event(let reference):
        EventReferencePreview(
          reference: reference, sourceEventID: sourceEventID, showsEventActions: true
        )
      case .article(let reference):
        ArticleReferencePreview(reference: reference)
      case .address(let reference):
        AddressableReferencePreview(reference: reference)
      case .youTube, .image, .video, .link:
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
  /// A note quoted in a post shows its own actions under it, like a feed
  /// reply's parent; a card that only previews a note (in the composer, a
  /// message, search, or a repost still loading) does not.
  var showsEventActions = false
  var onResolvedTextNote: ((FeedItem) -> Void)? = nil

  enum Role {
    /// A note quoted in another one's text: a card inside that note.
    case quote
    /// The note a feed reply answers: a full post above the reply, with the
    /// thread line down its avatar column. A status, an approval or a poll
    /// stays a card, in the content column.
    case replyParent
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

private struct EventReferenceCard: View {
  private enum Phase: Equatable {
    case loading
    case resolved(EventReferencePreviewModel)
    case resolvedLookupOnly(LookupOnlyPreviewModel)
    case externalRelayAuthorization([URL])
    /// Every relay that was asked answered without it.
    case notFound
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
  /// Bumped by Try Again, which restarts the lookup.
  @State private var attempt = 0
  @State private var externalRelayApprovalPublicKey: String?
  @State private var isAuthorizingExternalRelay = false

  var body: some View {
    Group {
      switch configuration.role {
      case .quote:
        phaseContent
          .frame(maxWidth: .infinity, alignment: .leading)
          .embedCard()
      case .replyParent:
        replyParentContent
      }
    }
    .task(id: attempt) {
      await resolveReference()
    }
    .task(id: reference.id) {
      await observeArrivalWhileUnresolved()
    }
    .task(id: resolvedProfileObserverTaskID) {
      await observePersistedProfilesWhileMissingMetadata()
    }
  }

  // A new hosting cell measures its content before .task runs. Supply the
  // same view tree on that first pass, including media and safety checks.
  private var displayPhase: Phase {
    guard reference.id != sourceEventID else { return phase }
    switch phase {
    case .loading, .couldNotLoad, .notFound, .externalRelayAuthorization:
      return cachedResolvedPhase ?? phase
    case .resolved, .resolvedLookupOnly:
      return phase
    }
  }

  private var cachedResolvedPhase: Phase? {
    switch nostrData.cachedQuote(for: reference) {
    case .note(let item):
      return .resolved(resolvedPreviewModel(for: item))
    case .lookupOnly(let event):
      return .resolvedLookupOnly(
        LookupOnlyPreviewModel(event: event, profile: profileSnapshot(for: event.publicKey))
      )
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
        ReplyParentSkeleton(accessibilityLabel: configuration.loadingTitle)
      case .resolved(let preview) where showsPost:
        EventView(replyParent: preview.item)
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
            .embedCard()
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
        MentionedNoteSkeleton(accessibilityLabel: configuration.loadingTitle)
      case .notFound:
        statusLabel(configuration.missingTitle, systemImage: "doc")
      case .couldNotLoad:
        HStack(spacing: 12) {
          statusLabel(
            configuration.unloadableTitle,
            systemImage: "exclamationmark.arrow.triangle.2.circlepath"
          )

          Button {
            attempt += 1
          } label: {
            Text("Try Again")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.tint)
              .lineLimit(1)
              .fixedSize(horizontal: true, vertical: false)
              .padding(.vertical, 10)
              .padding(.leading, 8)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .padding(.vertical, -10)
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
        } else {
          resolvedPreview(preview)
        }
      case .resolvedLookupOnly(let preview):
        if shouldHide(preview.event) {
          statusLabel(configuration.unavailableTitle, systemImage: "eye.slash")
        } else {
          resolvedLookupOnlyPreview(preview)
        }
      }
    }
  }

  @ViewBuilder
  private func statusLabel(_ title: String, systemImage: String?) -> some View {
    HStack(spacing: 10) {
      if let systemImage {
        Image(systemName: systemImage)
          .font(.title3)
          .foregroundStyle(.secondary)
      } else {
        ProgressView()
          .controlSize(.small)
      }

      Text(title)
        .font(.subheadline)
        .foregroundStyle(systemImage == nil ? Color.secondary : Color.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private func resolvedPreview(_ preview: EventReferencePreviewModel) -> some View {
    let quotedEvent = EventViewModel(feedItem: preview.item)
    let quotedPresentation = EventRenderCache.shared.rendered(for: quotedEvent)
    let excerpt = resolvedExcerpt(
      from: quotedPresentation,
      mentionNames: preview.mentionProfileNames
    )

    return VStack(alignment: .leading, spacing: 8) {
      Button {
        navigation.push(.event(reference: reference))
      } label: {
        VStack(alignment: .leading, spacing: 8) {
          QuotedAuthorHeader(
            publicKey: preview.item.pubkey,
            profile: preview.profile,
            date: preview.item.eventCreatedAt
          )

          if let excerpt {
            Text(excerpt)
              .font(.subheadline)
              .foregroundStyle(.primary)
              .lineLimit(3)
              .multilineTextAlignment(.leading)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Open \(configuration.accessibilityNoun) by \(displayName(for: preview))")

      EventInlineMedia(presentation: quotedPresentation)

      if configuration.showsEventActions {
        EventActionBar(
          event: quotedEvent,
          authorDisplayName: displayName(for: preview),
          authorAvatarURL: preview.profile?.avatarURL ?? quotedEvent.profileAvatarURL
        )
      }
    }
  }

  /// A quoted poll or voice message: the author (who opens their profile, as
  /// there is no thread to open) above the poll or the player.
  private func resolvedLookupOnlyPreview(_ preview: LookupOnlyPreviewModel) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Button {
        navigation.push(.profile(publicKey: preview.event.publicKey))
      } label: {
        QuotedAuthorHeader(
          publicKey: preview.event.publicKey,
          profile: preview.profile,
          date: preview.event.createdAt
        )
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Open profile of \(displayName(for: preview))")

      switch preview.event.content {
      case .poll(let poll):
        if !poll.question.isEmpty {
          Text(poll.question)
            .font(.subheadline)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
        }
        NostrPollView(poll: poll)
      case .voiceMessage(let message):
        VoiceMessageEmbed(message: message)
      case .picture(let post):
        pictureContent(post, tags: preview.event.tags)
      }
    }
  }

  /// A picture post: its title and description above its pictures, which
  /// follow the same loading, blur and full-screen rules as a note's.
  @ViewBuilder
  private func pictureContent(_ post: NostrPicturePost, tags: [NostrTag]) -> some View {
    if !post.title.isEmpty {
      Text(post.title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
    if !post.description.isEmpty {
      Text(post.description)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .lineLimit(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }
    EventInlineMedia(presentation: EventPresentationModel(picturePost: post, tags: tags))
  }

  @MainActor
  private func resolveReference() async {
    // A retained card can reappear after its author request was cancelled.
    // Refresh the author without collapsing the already measured content.
    switch phase {
    case .resolved(let preview):
      applyStoredQuotedProfiles(for: preview.item)
      requestQuotedNoteProfilesIfNeeded(for: preview.item)
      return
    case .resolvedLookupOnly(let preview):
      applyStoredQuotedAuthorProfile(for: preview.event.publicKey)
      requestQuotedAuthorProfileIfNeeded(for: preview.event.publicKey)
      return
    default:
      phase = .loading
    }
    guard reference.id != sourceEventID else {
      phase = .notFound
      return
    }

    let resolution = await JobRunner.shared.run(
      EventReferenceLookupJob(
        reference: reference,
        allowsExternalRelayReads: externalRelayReadsAreAllowed,
        nostrData: nostrData
      )
    )
    guard !Task.isCancelled else { return }

    switch resolution {
    case .note(let item):
      phase = .resolved(resolvedPreviewModel(for: item))
      configuration.onResolvedTextNote?(item)
      requestQuotedNoteProfilesIfNeeded(for: item)
    case .lookupOnly(let event):
      phase = .resolvedLookupOnly(
        LookupOnlyPreviewModel(event: event, profile: profileSnapshot(for: event.publicKey))
      )
      requestQuotedAuthorProfileIfNeeded(for: event.publicKey)
    case .needsExternalRelayApproval(let relayURLs):
      phase = .externalRelayAuthorization(relayURLs)
    case .notFound:
      phase = .notFound
    case .couldNotLoad:
      phase = .couldNotLoad
    }
  }

  private var externalRelayReadsAreAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || externalRelayApprovalPublicKey == keyManager.selectedPublicKeyHex
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead() else { return }
      externalRelayApprovalPublicKey = keyManager.selectedPublicKeyHex
      await resolveReference()
    }
  }

  private var resolvedProfileObserverTaskID: String {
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
    var keys = [item.pubkey.lowercased()]
    keys.append(contentsOf: NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8).map {
      $0.lowercased()
    })
    let stored = storedProfilesByPublicKey(for: keys)
    return keys.contains { stored[$0]?.hasFeedDisplayMetadata != true }
  }

  @MainActor
  private func observePersistedProfilesWhileMissingMetadata() async {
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
    let targetKind = reference.kind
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
        if event.kind == .textNote,
          let item = NostrRelay.lookedUpItems([event], eventID: noteID).first
        {
          nostrData.rememberTextNote(item)
        } else if LookupOnlyEventKind.contains(event.kind.integerValue),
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
    case .resolved, .resolvedLookupOnly:
      return true
    case .loading, .couldNotLoad, .notFound, .externalRelayAuthorization:
      break
    }

    switch nostrData.cachedQuote(for: reference) {
    case .note(let item):
      phase = .resolved(resolvedPreviewModel(for: item))
      configuration.onResolvedTextNote?(item)
      requestQuotedNoteProfilesIfNeeded(for: item)
      return true
    case .lookupOnly(let event):
      phase = .resolvedLookupOnly(
        LookupOnlyPreviewModel(event: event, profile: profileSnapshot(for: event.publicKey))
      )
      requestQuotedAuthorProfileIfNeeded(for: event.publicKey)
      return true
    case nil:
      return false
    }
  }

  @MainActor
  private func requestQuotedNoteProfilesIfNeeded(for item: FeedItem) {
    var orderedKeys: [String] = [item.pubkey.lowercased()]
    var seenKeys = Set(orderedKeys)
    for mentionKey in NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8) {
      let key = mentionKey.lowercased()
      if seenKeys.insert(key).inserted {
        orderedKeys.append(key)
      }
    }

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
          mentionProfileNames: preview.mentionProfileNames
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
    let authorKey = item.pubkey.lowercased()
    let mentionKeys = Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8))
    let stored = storedProfilesByPublicKey(for: [authorKey] + mentionKeys)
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
      mentionProfileNames: mentionNames
    )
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
    let warning = event.contentWarning
    return ContentSafetyPolicy.presentationDecision(
      isSensitive: warning.isSensitive,
      reason: warning.reason,
      tags: event.tags,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
    ) == .sensitiveUnavailable
      || contentSafety.shouldHide(eventID: event.id, authorPublicKey: event.publicKey)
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
      || contentSafety.shouldHide(
        eventID: item.eventId,
        authorPublicKey: item.pubkey,
        actorPublicKey: item.repost?.publicKey
      )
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
      case .youTube, .image, .video, .link: return false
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

  var videoUrl: URL? {
    embeds.lazy.compactMap {
      guard case .video(let url) = $0 else { return nil }
      return url
    }.first
  }

  var linkPreview: LinkPreviewDescriptor? {
    embeds.lazy.compactMap {
      guard case .link(let descriptor) = $0 else { return nil }
      return descriptor
    }.first
  }

  func aspectRatio(for url: URL) -> CGFloat? {
    mediaDimensions[url]?.aspectRatio
  }
}

enum EventReferenceExcerpt {
  static func attributedString(
    from presentation: EventPresentationModel,
    mentionNames: [String: String],
    font: Font = .subheadline.weight(.semibold)
  ) -> AttributedString? {
    guard let visible = presentation.contentWithoutImageLinks ?? presentation.contentFormatted else {
      return nil
    }
    let resolved = NostrInlineText.resolvingProfileMentions(
      in: visible,
      displayNamesByPublicKey: mentionNames,
      font: font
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
  private static let minimumAspectRatio: CGFloat = 2 / 5
  private static let maximumAspectRatio: CGFloat = 5 / 2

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
  /// `aspectRatio(_:contentMode:)` that leaves the view alone without a ratio.
  /// The system version with `nil` sizes by the view's ideal size, which for a
  /// `GeometryReader` is a fixed square.
  @ViewBuilder
  fileprivate func fittingAspectRatio(_ aspectRatio: CGFloat?) -> some View {
    if let aspectRatio {
      self.aspectRatio(aspectRatio, contentMode: .fit)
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

/// A still image in a post. `KFImage` always draws one empty frame before it
/// starts loading, even for a picture that is already decoded in memory, which
/// showed the skeleton flashing whenever a row was rebuilt (leaving a profile
/// and entering it again). A picture found in memory is drawn on the first
/// frame instead; anything else goes through `KFImage` as before.
private struct EventStillImage: View {
  let url: URL
  let isBlurred: Bool
  /// The picture's own shape when it is already known, so it is drawn at that
  /// shape from the first frame instead of one inferred from its loading view.
  let naturalAspectRatio: CGFloat?
  let onImageSize: (CGSize) -> Void

  // Chosen once per view identity so a later cache fill cannot swap the branch
  // under a `KFImage` that is already on screen.
  @State private var memoryImage: UIImage?

  init(
    url: URL, isBlurred: Bool, naturalAspectRatio: CGFloat?,
    onImageSize: @escaping (CGSize) -> Void
  ) {
    self.url = url
    self.isBlurred = isBlurred
    self.naturalAspectRatio = naturalAspectRatio
    self.onImageSize = onImageSize
    _memoryImage = State(initialValue: EventStillImageLoader.memoryCachedImage(for: url))
  }

  var body: some View {
    if let memoryImage {
      Image(uiImage: memoryImage)
        .resizable()
        .coveringMediaFrame(
          aspectRatio: memoryImage.size.height > 0
            ? memoryImage.size.width / memoryImage.size.height : nil)
        .blur(radius: isBlurred ? 40 : 0)
        .onAppear { onImageSize(memoryImage.size) }
    } else {
      KFImage(url)
        .setProcessor(EventStillImageLoader.processor)
        .onSuccess { result in
          onImageSize(result.image.size)
        }
        .resizable()
        .cancelOnDisappear(true)
        .transition(.fade(duration: 0.16))
        .coveringMediaFrame(aspectRatio: naturalAspectRatio)
        .blur(radius: isBlurred ? 40 : 0)
    }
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
  }

  /// Parses, off the main thread, the events a list is about to show, so their
  /// cells read the cache instead of parsing during layout. Bounded by the
  /// list's prefetch window, which stays well under the cache's count limit.
  func prerender(_ events: [EventViewModel]) {
    let inputs = events.map { (id: $0.id, content: $0.content, tags: $0.tags) }
    guard !inputs.isEmpty else { return }
    prerenderQueue.async {
      for input in inputs {
        _ = self.rendered(id: input.id, content: input.content, tags: input.tags)
      }
    }
  }

  func rendered(for event: EventViewModel) -> EventPresentationModel {
    rendered(id: event.id, content: event.content, tags: event.tags)
  }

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
    let contentCost = max(content.utf8.count * 4, 1)
    cache.setObject(EventPresentationBox(rendered), forKey: cacheKey, cost: contentCost)
    return rendered
  }

  private func render(content: String, tags: [NostrTag]) -> EventPresentationModel {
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
    let parsedAttributed = try? AttributedString(
      markdown: parsedReferences.displayContent,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    )

    guard let parsedAttributed else {
      return EventPresentationModel(
        contentFormatted: nil,
        contentWithoutImageLinks: nil,
        embeds: parsedReferences.embeds,
        mediaDimensions: mediaDimensions,
        inlineImage: inlineImage,
        soundCloud: soundCloudMatch?.embed
      )
    }

    let attributed = applyingInlineActionsAndEmphasis(to: parsedAttributed)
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

      if !embeds.contains(where: { embed in
        if case .video = embed { return true }
        return false
      }),
        absoluteURL.isVideoType(mimeType: mimeType)
      {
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

      if !embeds.contains(where: { embed in
        if case .link = embed { return true }
        return false
      }),
        let detectedLink = LinkPreviewDescriptor.detect(url: absoluteURL)
      {
        embeds.append(.link(detectedLink))
        continue
      }

      contentWithoutImageLinks.append(slice)
    }

    contentWithoutImageLinks = NostrInlineText.trimmingBoundaryWhitespace(
      from: contentWithoutImageLinks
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

  private func applyingInlineActionsAndEmphasis(to attributed: AttributedString) -> AttributedString {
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

      emphasized[start..<end].font = .body.weight(.semibold)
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
      .aspectRatio(aspectRatio, contentMode: .fit)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.secondary.opacity(0.08))
      .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
      .onTapGesture {
        guard isBlurred else { return }
        withAnimation(.easeOut(duration: 0.16)) {
          isBlurred = false
        }
      }
      .accessibilityLabel("Image")
  }
}

private struct EventMediaSkeleton: View {
  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 14, style: .continuous)
        .fill(SkeletonTone.soft)

      Image(systemName: "photo")
        .font(.system(size: 24, weight: .regular))
        .foregroundColor(.secondary.opacity(0.45))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .skeletonShimmer()
  }
}

private struct SensitiveContentUnavailableView: View {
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
          .buttonStyle(.bordered)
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

  func present(_ item: EventFullscreenMediaItem) {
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
  let item: EventFullscreenMediaItem
  let onDismiss: () -> Void

  @Environment(\.displayScale) private var displayScale
  @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
  @State private var settledZoomScale: CGFloat = 1
  @State private var settledPanOffset = CGSize.zero
  @GestureState private var gestureState = EventMediaViewerGestureState()

  var body: some View {
    ZStack(alignment: .topTrailing) {
      Color.black
        .opacity(1 - Double(dismissalProgress * 0.72))
        .ignoresSafeArea()

      GeometryReader { proxy in
        mediaContent(size: proxy.size)
          .frame(width: proxy.size.width, height: proxy.size.height)
          .scaleEffect(zoomScale, anchor: .center)
          .scaleEffect(dismissalScale, anchor: .center)
          .offset(panOffset(in: proxy.size))
          .offset(y: dismissalOffset)
          .gesture(viewerGesture(in: proxy.size))
          .onChange(of: proxy.size) { _, newSize in
            settledPanOffset = EventMediaZoomPolicy.clampedOffset(
              settledPanOffset,
              viewportSize: newSize,
              scale: settledZoomScale
            )
          }
          .accessibilityHidden(true)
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
    .animation(
      .spring(response: 0.28, dampingFraction: 0.86),
      value: dismissalOffset
    )
    .accessibilityAction(.escape, onDismiss)
    .presentationBackground(.clear)
    .statusBarHidden(true)
  }

  @ViewBuilder
  private func mediaContent(size: CGSize) -> some View {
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
          .placeholder { EventMediaSkeleton() }
          .resizable()
          .scaledToFit()
          .padding()
          .safeAreaPadding()
          .frame(width: size.width, height: size.height)
      } else {
        KFImage(item.url)
          .placeholder { EventMediaSkeleton() }
          .resizable()
          .cacheOriginalImage()
          .transition(.fade(duration: 0.16))
          .scaledToFit()
          .padding()
          .safeAreaPadding()
          .frame(width: size.width, height: size.height)
      }

    case .video:
      EventFullscreenVideoPlayer(url: item.url)
        .frame(width: size.width, height: size.height)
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

private struct EventFullscreenVideoPlayer: UIViewRepresentable {
  let url: URL

  func makeUIView(context: Context) -> PlayerView {
    let view = PlayerView()
    view.playerLayer.videoGravity = .resizeAspect
    view.playerLayer.player = context.coordinator.player
    context.coordinator.player.play()
    return view
  }

  func updateUIView(_ uiView: PlayerView, context: Context) {
    if uiView.playerLayer.player !== context.coordinator.player {
      uiView.playerLayer.player = context.coordinator.player
    }
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(url: url)
  }

  static func dismantleUIView(_ uiView: PlayerView, coordinator: Coordinator) {
    EventVideoSessionStore.shared.setPosition(
      EventVideoSessionStore.resumablePosition(of: coordinator.player),
      for: coordinator.url
    )
    coordinator.player.pause()
    uiView.playerLayer.player = nil
  }

  @MainActor
  final class Coordinator {
    let player: AVPlayer
    let url: URL

    init(url: URL) {
      self.url = url
      let player = RemoteVideoCache.shared.makePlayer(for: url)
      if let position = EventVideoSessionStore.shared.position(for: url) {
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
      }
      self.player = player
    }
  }

  final class PlayerView: UIView {
    override static var layerClass: AnyClass {
      AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
      layer as! AVPlayerLayer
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

    let ranked = candidates.compactMap { candidate -> (id: String, distance: CGFloat)? in
      guard visibleFraction(of: candidate.frame, in: viewport) >= minimumVisibleFraction else { return nil }
      return (candidate.id, abs(candidate.frame.midY - viewport.midY))
    }
    .sorted { $0.distance < $1.distance }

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
    guard let player, let loadedURL, let position = sessions.position(for: loadedURL) else { return }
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

/// The video of a reel page: fitted to the page, never cropped, playing while
/// its page is the one in view. Opening the reel is the request to watch, so it
/// plays even when feed autoplay is off; it starts muted, keeps the viewer's
/// sound choice like every inline video, and loops.
private struct EventReelVideo: View {
  let url: URL

  @Environment(\.displayScale) private var displayScale
  @Environment(\.scenePhase) private var scenePhase
  @ObservedObject private var playback = EventVideoPlaybackCenter.shared
  @StateObject private var controller = EventInlineVideoController()
  @State private var playbackID = UUID().uuidString
  @State private var posterImage: UIImage?
  /// The player has drawn its first frame. Until then the poster stays.
  @State private var isFrameReady = false
  @State private var handoffToken = UUID()

  init(url: URL) {
    self.url = url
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

  /// Asked to play, but no frame yet: the poster stays under a shimmer, so the
  /// page never goes black while the video starts.
  private var isWaitingForFrame: Bool {
    isPlaying && !isFrameReady && !controller.didFail
  }

  var body: some View {
    ZStack {
      if let posterImage {
        // The shimmer is laid on the picture itself, in its fitted frame, not
        // over the black around it.
        Image(uiImage: posterImage)
          .resizable()
          .scaledToFit()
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
          videoGravity: .resizeAspect,
          onReadyForDisplay: { isFrameReady = $0 }
        )
        .opacity(isFrameReady ? 1 : 0)
      }

      if posterImage == nil, !isFrameReady {
        Rectangle()
          .fill(SkeletonTone.soft)
          .aspectRatio(9.0 / 16.0, contentMode: .fit)
          .skeletonShimmer()
          .allowsHitTesting(false)
      }

      if controller.didFail {
        EventVideoFailureNotice(failureKind: controller.failureKind) {
          controller.retry(url: url)
          if !isPlaying { playback.toggle(playbackID) }
        }
      }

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
    .overlay(alignment: .topTrailing) {
      if controller.player != nil {
        Button {
          controller.toggleMute(isPlaying: isPlaying)
        } label: {
          Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(.ultraThinMaterial, in: Circle())
        }
        .buttonStyle(.plain)
        .padding(12)
        .accessibilityLabel(controller.isMuted ? "Turn sound on" : "Mute")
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
private struct EventVideoFailureNotice: View {
  let failureKind: VideoFailureKind?
  let onRetry: () -> Void

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: "exclamationmark.triangle")
        .font(.system(size: 30, weight: .regular))
      Text("This video can't be played.")
        .font(.headline)
      if failureKind == .permanent {
        Text("Its link no longer works or its format isn't supported on this device.")
          .font(.subheadline)
          .multilineTextAlignment(.center)
      } else {
        Button("Try Again", action: onRetry)
          .buttonStyle(.bordered)
      }
    }
    .foregroundStyle(.white)
    .padding(24)
    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
  }
}

private struct EventVideoAttachment: View {
  let url: URL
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
    onPosterLoaded: @escaping (CGSize) -> Void,
    onOpenFullscreen: @escaping () -> Void
  ) {
    self.url = url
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
          .padding(12)
        }
      }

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
      guard
        let derived = await ChatMediaDerivativeStore.shared.poster(
          for: url,
          maxPixelSize: 1_024 * displayScale
        )
      else {
        return
      }

      onPosterLoaded(derived.pixelSize)

      if let image = await ChatAttachmentImageStore.shared.image(
        for: derived.url,
        maxPixelSize: 1_024 * displayScale
      ) {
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
        RoundedRectangle(cornerRadius: 14, style: .continuous)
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
    .aspectRatio(aspectRatio, contentMode: .fit)
    .frame(maxWidth: .infinity, alignment: .leading)
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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
