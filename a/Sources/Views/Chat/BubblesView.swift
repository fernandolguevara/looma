// a

import AVFoundation
import CryptoKit
import ImageIO
import QuickLook
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ChatMessageDeliveryState: Equatable {
  case pending
  case sent
  case failed

  var systemImage: String {
    switch self {
    case .pending: return "clock"
    case .sent: return "checkmark"
    case .failed: return "exclamationmark.circle"
    }
  }

  var inlineSystemImage: String? {
    switch self {
    case .pending: return "clock"
    case .sent: return "checkmark"
    case .failed: return nil
    }
  }
}

struct ChatMessage: Identifiable, Hashable {
  let id: String
  let authorPublicKey: String
  let content: String
  let createdAt: Date
  let deliveryState: ChatMessageDeliveryState
  let errorMessage: String?
  let attachment: MessagingFileAttachment?
  let localAttachment: MessagingLocalAttachment?
  let rumorID: String
  let wrapEventIDs: [String]
  let relayURLs: [String]
  let protocolKind: String
  let eventKind: Int

  init(
    id: String,
    authorPublicKey: String,
    content: String,
    createdAt: Date,
    deliveryState: ChatMessageDeliveryState = .sent,
    errorMessage: String? = nil,
    attachment: MessagingFileAttachment? = nil,
    localAttachment: MessagingLocalAttachment? = nil,
    rumorID: String? = nil,
    wrapEventIDs: [String] = [],
    relayURLs: [String] = [],
    protocolKind: String = MessagingProtocolKind.nip17.rawValue,
    eventKind: Int = 14
  ) {
    self.id = id
    self.authorPublicKey = authorPublicKey
    self.content = content
    self.createdAt = createdAt
    self.deliveryState = deliveryState
    self.errorMessage = errorMessage
    self.attachment = attachment
    self.localAttachment = localAttachment
    self.rumorID = rumorID ?? id
    self.wrapEventIDs = wrapEventIDs
    self.relayURLs = relayURLs
    self.protocolKind = protocolKind
    self.eventKind = eventKind
  }
}

enum ChatVisibleDateResolver {
  static func topmostDate(
    in messages: [ChatMessage],
    visibleMessageIDs: Set<String>
  ) -> Date? {
    messages.first { visibleMessageIDs.contains($0.id) }?.createdAt
  }
}

enum ChatDateIndicatorStyle: Equatable {
  case weekday
  case dayMonth
  case dayMonthYear
}

enum ChatDateIndicatorFormatter {
  static func style(
    for date: Date,
    relativeTo now: Date = Date(),
    calendar: Calendar = .autoupdatingCurrent
  ) -> ChatDateIndicatorStyle {
    let messageDay = calendar.startOfDay(for: date)
    let today = calendar.startOfDay(for: now)
    let daysAgo = calendar.dateComponents([.day], from: messageDay, to: today).day

    if let daysAgo, (0...6).contains(daysAgo) {
      return .weekday
    }

    if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
      return .dayMonth
    }

    return .dayMonthYear
  }

  static func string(for date: Date, relativeTo now: Date = Date()) -> String {
    switch style(for: date, relativeTo: now) {
    case .weekday:
      return date.formatted(.dateTime.weekday(.wide))
    case .dayMonth:
      return date.formatted(
        .dateTime.weekday(.abbreviated).day().month(.abbreviated)
      )
    case .dayMonthYear:
      return date.formatted(
        .dateTime.weekday(.abbreviated).day().month(.abbreviated).year()
      )
    }
  }
}

/// Layout facts for one bubble that depend on its neighbors. Resolving them up
/// front keeps every row a pure function of its own model, so inserting or
/// updating a message only invalidates the rows whose grouping changed.
struct ChatBubbleRow: Identifiable, Hashable {
  static let horizontalInset: CGFloat = 16
  static let groupSpacing: CGFloat = 8

  let message: ChatMessage
  let isFromCurrentUser: Bool
  let isFirstInGroup: Bool
  let isLastInGroup: Bool
  let endsGroupBeforeNext: Bool

  var id: String { message.id }

  static func rows(for messages: [ChatMessage], currentUserPublicKey: String) -> [ChatBubbleRow] {
    messages.indices.map { index in
      let message = messages[index]
      let previousAuthor = index > 0 ? messages[index - 1].authorPublicKey : nil
      let nextAuthor = index < messages.count - 1 ? messages[index + 1].authorPublicKey : nil
      let isLastInGroup = nextAuthor != message.authorPublicKey

      return ChatBubbleRow(
        message: message,
        isFromCurrentUser: message.authorPublicKey == currentUserPublicKey,
        isFirstInGroup: previousAuthor != message.authorPublicKey,
        isLastInGroup: isLastInGroup,
        endsGroupBeforeNext: isLastInGroup && nextAuthor != nil
      )
    }
  }
}

/// Keeps one fixed height across states so content above the newest rows never
/// shifts when a page starts, fails or reaches the start of the conversation.
struct ChatOlderHistoryHeader: View {
  let state: DirectConversationOlderHistoryState
  let onRetry: () -> Void

  @ScaledMetric(relativeTo: .footnote) private var height: CGFloat = 44

  var body: some View {
    Group {
      switch state {
      case .available:
        Color.clear
          .accessibilityHidden(true)
      case .loading:
        ProgressView()
          .accessibilityLabel("Loading earlier messages")
      case .failed:
        HStack(spacing: 6) {
          Text("Couldn’t load earlier messages.")
            .foregroundStyle(.secondary)
          Button("Try Again", action: onRetry)
            .buttonStyle(InlineActionButtonStyle(font: .footnote))
        }
        .font(.footnote)
      case .reachedStart:
        Label("No earlier messages found on your relays", systemImage: "lock.fill")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, minHeight: height)
    .padding(.horizontal, ChatBubbleRow.horizontalInset)
  }
}

struct BubblesView: View {
  let messages: [ChatMessage]
  let currentUserPublicKey: String
  let peerPublicKey: String
  let peerAvatarURL: URL?
  let onNostrEventLinkTap: (NostrEventReference) -> Void
  let onNostrProfileLinkTap: (String) -> Void
  let onHashtagTap: (String) -> Void
  let onRetryMessage: (ChatMessage) -> Void
  let onDeleteMessage: (ChatMessage) -> Void
  let olderHistoryState: DirectConversationOlderHistoryState
  let onRetryOlderHistory: () -> Void
  let onUserScroll: () -> Void
  let onNearTopChange: (Bool) -> Void
  let onScrollActivityChange: (Bool) -> Void
  let onTopVisibleMessageChange: (String?) -> Void

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var keyManager: KeyManager
  @State private var selectedMessageInfo: ChatMessage?
  @State private var previewedAttachmentURL: URL?
  @State private var mentionProfileRevision = 0

  private var rows: [ChatBubbleRow] {
    ChatBubbleRow.rows(for: messages, currentUserPublicKey: currentUserPublicKey)
  }

  private var mentionProfileNames: [String: String] {
    _ = mentionProfileRevision
    return EventReferenceExcerpt.cachedMentionNames(
      forContents: messages.map(\.content),
      in: ModelContext(nostrData.modelContainer)
    )
  }

  private var missingMentionProfilePublicKeys: [String] {
    let names = mentionProfileNames
    var ordered: [String] = []
    var seen = Set<String>()
    for message in messages {
      for key in NostrInlineText.profileMentionPublicKeys(in: message.content).prefix(8) {
        let lowered = key.lowercased()
        guard seen.insert(lowered).inserted else { continue }
        let cachedName = names[lowered]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cachedName.isEmpty {
          ordered.append(lowered)
        }
      }
    }
    return ordered
  }

  private var mentionProfileHydrationKey: String {
    "\(peerPublicKey)|\(missingMentionProfilePublicKeys.joined(separator: ","))"
  }

  private var transcriptRows: [ChatTranscriptRow] {
    let names = mentionProfileNames
    return rows.map { row in
      let text = ChatMessageTextCache.shared.text(
        for: row.message,
        isFromCurrentUser: row.isFromCurrentUser,
        mentionProfileNames: names
      )
      return ChatTranscriptRow(
        row: row,
        text: text,
        peerAvatarURL: peerAvatarURL
      )
    }
  }

  var body: some View {
    // Hosted rows do not inherit this view's environment, so everything they
    // read is passed on explicitly; presentations stay at this level.
    let accentColor = coordinator.accentColorSwitcher
    let appCoordinator = coordinator
    let appNavigation = navigation
    let appContentSafety = contentSafety
    let appMediaPresenter = mediaPresenter
    let appNostrData = nostrData
    let appKeyManager = keyManager
    let openAttachment: (URL) -> Void = { previewedAttachmentURL = $0 }

    ChatTranscriptView(
      rows: transcriptRows,
      header: olderHistoryState,
      isOutgoing: \.row.isFromCurrentUser,
      rowContent: { transcriptRow in
        ChatBubbleRowView(
          row: transcriptRow.row,
          text: transcriptRow.text,
          peerPublicKey: peerPublicKey,
          peerAvatarURL: transcriptRow.peerAvatarURL,
          onNostrEventLinkTap: onNostrEventLinkTap,
          onNostrProfileLinkTap: onNostrProfileLinkTap,
          onHashtagTap: onHashtagTap,
          onShowInfo: { selectedMessageInfo = $0 }
        )
        .environmentObject(appCoordinator)
        .environmentObject(appNavigation)
        .environmentObject(appContentSafety)
        .environmentObject(appMediaPresenter)
        .environmentObject(appNostrData)
        .environmentObject(appKeyManager)
        .environment(\.openChatAttachment, openAttachment)
        .tint(accentColor)
        .accentColor(accentColor)
      },
      headerContent: { state in
        ChatOlderHistoryHeader(state: state, onRetry: onRetryOlderHistory)
          .tint(accentColor)
      },
      onUserScroll: onUserScroll,
      onNearTopChange: onNearTopChange,
      onScrollActivityChange: onScrollActivityChange,
      onTopVisibleRowChange: onTopVisibleMessageChange
    )
    .quickLookPreview($previewedAttachmentURL)
    .task(id: mentionProfileHydrationKey) {
      let missing = missingMentionProfilePublicKeys
      guard !missing.isEmpty else { return }
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: missing,
        nostrData: nostrData,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
      ) {
        mentionProfileRevision += 1
      }
    }
    .onChange(of: previewedAttachmentURL) { previousURL, url in
      if let url, UTType(filenameExtension: url.pathExtension)?.conforms(to: .audiovisualContent) == true {
        try? ChatMediaAudioSession.activateForPlayback(mode: .moviePlayback)
      } else if url == nil, previousURL != nil {
        ChatMediaAudioSession.deactivate()
      }
    }
    .sheet(item: $selectedMessageInfo) { message in
      let canManageFailure = message.authorPublicKey == currentUserPublicKey
        && message.deliveryState == .failed
      ChatMessageInfoView(
        message: message,
        onRetry: canManageFailure
          ? {
            selectedMessageInfo = nil
            onRetryMessage(message)
          }
          : nil,
        onDelete: canManageFailure
          ? {
            selectedMessageInfo = nil
            onDeleteMessage(message)
          }
          : nil
      )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
  }

}

extension EnvironmentValues {
  /// Attachments open in the conversation's Quick Look preview, which also plays
  /// video full screen; hosted rows cannot present anything themselves.
  @Entry var openChatAttachment: (URL) -> Void = { _ in }
}

/// Everything a row renders. The transcript reconfigures a cell only when this
/// value changes, so paging and scroll state never re-render unchanged bubbles.
private struct ChatTranscriptRow: Identifiable, Equatable {
  let row: ChatBubbleRow
  let text: ChatMessageText
  let peerAvatarURL: URL?

  var id: String { row.id }

  static func == (lhs: ChatTranscriptRow, rhs: ChatTranscriptRow) -> Bool {
    lhs.row == rhs.row && lhs.text.attributedContent == rhs.text.attributedContent
      && lhs.peerAvatarURL == rhs.peerAvatarURL
  }
}

private struct ChatBubbleRowView: View {
  let row: ChatBubbleRow
  let text: ChatMessageText
  let peerPublicKey: String
  let peerAvatarURL: URL?
  let onNostrEventLinkTap: (NostrEventReference) -> Void
  let onNostrProfileLinkTap: (String) -> Void
  let onHashtagTap: (String) -> Void
  let onShowInfo: (ChatMessage) -> Void

  var body: some View {
    HStack(alignment: .bottom, spacing: 8) {
      if !row.isFromCurrentUser {
        peerAvatar(showsAvatar: row.isLastInGroup)
      }

      VStack(alignment: .trailing, spacing: 4) {
        HStack(alignment: .center, spacing: 8) {
          ChatBubble(
            message: row.message,
            text: text,
            isFromCurrentUser: row.isFromCurrentUser,
            isFirstInGroup: row.isFirstInGroup,
            isLastInGroup: row.isLastInGroup,
            onNostrEventLinkTap: onNostrEventLinkTap,
            onNostrProfileLinkTap: onNostrProfileLinkTap,
            onHashtagTap: onHashtagTap,
            onShowInfo: { onShowInfo(row.message) }
          )

          if showsFailedDelivery(row) {
            failedDeliveryIcon(for: row.message)
          }
        }

        if showsFailedDelivery(row) {
          Text("Not Delivered")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Color(.systemRed))
            .padding(.trailing, Self.failedDeliveryIconWidth + 8)
            .accessibilityHidden(true)
        }
      }
    }
    .frame(
      maxWidth: .infinity,
      alignment: row.isFromCurrentUser ? .trailing : .leading
    )
    .padding(.horizontal, ChatBubbleRow.horizontalInset)
    .padding(.bottom, row.endsGroupBeforeNext ? ChatBubbleRow.groupSpacing : 0)
  }

  @ViewBuilder
  private func peerAvatar(showsAvatar: Bool) -> some View {
    if showsAvatar {
      AvatarView(publicKey: peerPublicKey, url: peerAvatarURL, size: 30)
        .offset(y: 4)
    } else {
      Color.clear
        .frame(width: 30, height: 30)
    }
  }

  private static let failedDeliveryIconWidth: CGFloat = 26

  private func showsFailedDelivery(_ row: ChatBubbleRow) -> Bool {
    row.isFromCurrentUser && row.message.deliveryState == .failed
  }

  @ViewBuilder
  private func failedDeliveryIcon(for message: ChatMessage) -> some View {
    Button {
      onShowInfo(message)
    } label: {
      Image(systemName: message.deliveryState.systemImage)
        .font(.system(size: 22, weight: .semibold))
        .foregroundColor(Color(.systemRed))
        .frame(width: Self.failedDeliveryIconWidth, height: Self.failedDeliveryIconWidth)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Message not delivered")
    .accessibilityHint("Shows retry and delete actions")
  }
}

/// Everything a bubble derives from its text. Parsing links and building the
/// attributed string is too costly to repeat on every render of a visible row.
struct ChatMessageText {
  let attributedContent: AttributedString
  let presentation: EventPresentationModel

  var hasVisibleText: Bool { !attributedContent.characters.isEmpty }
}

final class ChatMessageTextCache: @unchecked Sendable {
  static let shared = ChatMessageTextCache()

  private final class Entry {
    let content: String
    let mentionProfileNames: [String: String]
    let text: ChatMessageText

    init(content: String, mentionProfileNames: [String: String], text: ChatMessageText) {
      self.content = content
      self.mentionProfileNames = mentionProfileNames
      self.text = text
    }
  }

  private let entries = NSCache<NSString, Entry>()

  init() {
    entries.countLimit = 1_000
  }

  func text(
    for message: ChatMessage,
    isFromCurrentUser: Bool,
    mentionProfileNames: [String: String] = [:]
  ) -> ChatMessageText {
    let key = "\(message.id)|\(isFromCurrentUser)" as NSString
    if let entry = entries.object(forKey: key),
      entry.content == message.content,
      entry.mentionProfileNames == mentionProfileNames
    {
      return entry.text
    }

    let text = Self.derive(message: message, mentionProfileNames: mentionProfileNames)
    entries.setObject(
      Entry(content: message.content, mentionProfileNames: mentionProfileNames, text: text),
      forKey: key
    )
    return text
  }

  private static func derive(
    message: ChatMessage,
    mentionProfileNames: [String: String]
  ) -> ChatMessageText {
    let presentation = EventRenderCache.shared.rendered(id: message.id, content: message.content)
    let parsed = presentation.contentFormatted
      ?? AttributedString(NostrInlineText.displayContent(message.content))
    let resolvedMentions = NostrInlineText.resolvingProfileMentions(
      in: NostrInlineText.shorteningAddresses(in: parsed),
      displayNamesByPublicKey: mentionProfileNames
    )
    let attributedContent = ChatNostrEventLinks.attributedContent(
      NostrInlineText.trimmingBoundaryWhitespace(from: resolvedMentions),
      linkColor: .accentColor
    )

    return ChatMessageText(
      attributedContent: attributedContent,
      presentation: presentation
    )
  }
}

private struct ChatBubble: View {
  let message: ChatMessage
  let text: ChatMessageText
  let isFromCurrentUser: Bool
  let isFirstInGroup: Bool
  let isLastInGroup: Bool
  let onNostrEventLinkTap: (NostrEventReference) -> Void
  let onNostrProfileLinkTap: (String) -> Void
  let onHashtagTap: (String) -> Void
  let onShowInfo: () -> Void

  @EnvironmentObject private var coordinator: Coordinator
  @State private var attachmentDisplaysVisualMedia = false

  var body: some View {
    Group {
      if message.attachment != nil || message.localAttachment != nil {
        attachmentBubble
      } else {
        textBubble
      }
    }
    .frame(maxWidth: 280, alignment: isFromCurrentUser ? .trailing : .leading)
    .accessibilityElement(children: text.presentation.referenceEmbeds.isEmpty ? .combine : .contain)
    .onPreferenceChange(ChatAttachmentDisplaysVisualMediaKey.self) { isDisplayed in
      guard attachmentDisplaysVisualMedia != isDisplayed else { return }
      attachmentDisplaysVisualMedia = isDisplayed
    }
  }

  private var textBubble: some View {
    VStack(alignment: isFromCurrentUser ? .trailing : .leading, spacing: 4) {
      if shouldShowMessageText {
        Text(text.attributedContent)
          .font(.body)
          .foregroundColor(.primary)
          .textSelection(.enabled)
          .environment(\.openURL, OpenURLAction { url in
            if let publicKey = NostrInlineText.profilePublicKey(from: url) {
              onNostrProfileLinkTap(publicKey)
              return .handled
            }

            if let hashtag = NostrInlineText.hashtag(from: url) {
              onHashtagTap(hashtag)
              return .handled
            }

            guard let reference = NostrEventReference(url: url) else {
              return .systemAction
            }

            onNostrEventLinkTap(reference)
            return .handled
          })
      }

      EventEmbeddedReferences(presentation: text.presentation, sourceEventID: message.id, style: .message)

      if coordinator.selectedAttachmentLoadingMode == .automatically,
        let linkPreview = text.presentation.linkPreview
      {
        LinkPreviewCard(descriptor: linkPreview)
      }

      messageFooter()
        .frame(minHeight: 18)
        .contentShape(Rectangle())
        .contextMenu {
          messageContextMenu
        }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .background(bubbleColor, in: bubbleShape)
  }

  @ViewBuilder
  private var attachmentBubble: some View {
    if attachmentIsVisual {
      ZStack(alignment: .bottomTrailing) {
        bubbleColor

        attachmentContent

        visualAttachmentFooter
      }
      .clipShape(bubbleShape)
      .contentShape(bubbleShape)
      .contextMenu {
        messageContextMenu
      }
    } else {
      AttachmentFooterLayout(alignment: isFromCurrentUser ? .trailing : .leading, spacing: 4) {
        attachmentContent

        messageFooter()
          .frame(minHeight: 18)
          .contentShape(Rectangle())
          .contextMenu {
            messageContextMenu
          }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      .background(bubbleColor, in: bubbleShape)
    }
  }

  private var attachmentContent: some View {
    ChatAttachmentView(
      localAttachment: message.localAttachment,
      attachment: message.attachment,
      onShowInfo: onShowInfo
    )
  }

  private var visualAttachmentFooter: some View {
    messageFooter(onMedia: true)
      .padding(.horizontal, 12)
      .padding(.top, 24)
      .padding(.bottom, 8)
      .frame(maxWidth: .infinity, alignment: .trailing)
      .background {
        LinearGradient(
          colors: [.clear, .black.opacity(0.42)],
          startPoint: .top,
          endPoint: .bottom
        )
      }
      .allowsHitTesting(false)
  }

  private func messageFooter(onMedia: Bool = false) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 4) {
      Text(Self.timeFormatter.string(from: message.createdAt))
        .foregroundStyle(onMedia ? Color.white : Color.secondary)

      if isFromCurrentUser, let inlineSystemImage = message.deliveryState.inlineSystemImage {
        Image(systemName: inlineSystemImage)
          .fontWeight(.semibold)
          .foregroundStyle(Color.accentColor)
      }
    }
    .font(.caption2)
  }

  private var bubbleColor: Color {
    Color(.secondarySystemGroupedBackground)
  }

  private var attachmentIsVisual: Bool {
    guard let mimeType = message.attachment?.mimeType ?? message.localAttachment?.mimeType,
      let contentType = UTType(mimeType: mimeType),
      contentType.conforms(to: .image)
        || contentType.conforms(to: .movie)
        || contentType.conforms(to: .video)
    else {
      return false
    }

    if attachmentDisplaysVisualMedia {
      return true
    }

    if let localAttachment = message.localAttachment,
      FileManager.default.fileExists(atPath: localAttachment.fileURL.path)
    {
      return true
    }

    if let attachment = message.attachment,
      NIP17FileCrypto.cachedDecryptedURL(for: attachment) != nil
    {
      return true
    }

    return false
  }

  @ViewBuilder
  private var messageContextMenu: some View {
    if let copyableText {
      Button {
        UIPasteboard.general.string = copyableText
      } label: {
        Label("Copy", systemImage: "doc.on.doc")
      }
    }

    Button(action: onShowInfo) {
      Label("Info", systemImage: "info.circle")
    }
  }

  private var copyableText: String? {
    guard message.attachment == nil, message.localAttachment == nil else { return nil }
    let text = NostrInlineText.displayContent(message.content)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  private var shouldShowMessageText: Bool {
    if message.attachment != nil || message.localAttachment != nil {
      return false
    }

    return text.hasVisibleText
  }

  private var bubbleShape: UnevenRoundedRectangle {
    UnevenRoundedRectangle(
      topLeadingRadius: isFromCurrentUser || isFirstInGroup ? 18 : 8,
      bottomLeadingRadius: isFromCurrentUser || isLastInGroup ? 18 : 8,
      bottomTrailingRadius: isFromCurrentUser && !isLastInGroup ? 8 : 18,
      topTrailingRadius: !isFromCurrentUser || isFirstInGroup ? 18 : 8,
      style: .continuous
    )
  }

  private static let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.timeStyle = .short
    formatter.dateStyle = .none
    return formatter
  }()
}

private struct ChatMessageInfoView: View {
  let message: ChatMessage
  let onRetry: (() -> Void)?
  let onDelete: (() -> Void)?

  @Environment(\.dismiss) private var dismiss
  @State private var isConfirmingDeletion = false

  var body: some View {
    NavigationStack {
      List {
        Section("Message") {
          LabeledContent("Sent") {
            Text(message.createdAt.formatted(date: .abbreviated, time: .shortened))
          }

          LabeledContent("Status") {
            HStack(spacing: 4) {
              Image(systemName: message.deliveryState.systemImage)
              Text(deliveryTitle)
            }
            .foregroundStyle(deliveryColor)
          }
        }

        Section("Privacy") {
          Label("End-to-End Encrypted", systemImage: "lock.shield.fill")
            .foregroundStyle(.green)

          Text(
            "Relays receive encrypted NIP-17 gift wraps, not the readable message. "
              + "The message is unwrapped and decrypted on a participant's device using NIP-44. "
              + "Relays can still observe delivery metadata such as the recipient key and timing."
          )
          .font(.subheadline)
          .foregroundStyle(.secondary)

          if message.attachment != nil {
            Label("Encrypted Attachment", systemImage: "lock.doc.fill")

            Text(
              "The attachment was encrypted before upload. Its location and decryption material "
                + "are carried inside the encrypted direct message."
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
          }
        }

        Section {
          if confirmedRelayURLs.isEmpty {
            Label(relayUnavailableMessage, systemImage: "questionmark.circle")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } else {
            ForEach(confirmedRelayURLs, id: \.self) { relayURL in
              HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: "network")
                  .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                  Text(relayDisplayName(relayURL))
                  Text(relayURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                }

                Spacer(minLength: 8)

                Image(systemName: "checkmark.circle.fill")
                  .foregroundStyle(.green)
                  .accessibilityLabel("Confirmed")
              }
            }
          }
        } header: {
          Text("Confirmed Relays")
        } footer: {
          Text(
            "A confirmed relay accepted or supplied an encrypted gift wrap for this message. "
              + "This does not mean the message is public."
          )
        }

        if let attachment = message.attachment {
          Section {
            if let fileName = attachment.fileName, !fileName.isEmpty {
              LabeledContent("Name", value: fileName)
            }

            LabeledContent("Type", value: attachment.displayLabel)

            HStack(alignment: .firstTextBaseline, spacing: 12) {
              Image(systemName: "externaldrive")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

              VStack(alignment: .leading, spacing: 2) {
                Text(relayDisplayName(attachment.url))
                Text(attachment.url)
                  .font(.caption)
                  .foregroundStyle(.secondary)
                  .textSelection(.enabled)
              }

              Spacer(minLength: 8)

              Button {
                UIPasteboard.general.string = attachment.url
              } label: {
                Image(systemName: "doc.on.doc")
              }
              .buttonStyle(.plain)
              .accessibilityLabel("Copy file URL")
            }

            if remoteFileIsMissing {
              Label("This file is no longer on the server.", systemImage: "exclamationmark.circle.fill")
                .font(.subheadline)
                .foregroundStyle(.red)
            }
          } header: {
            Text("File")
          } footer: {
            Text(
              remoteFileIsMissing
                ? "Relays still keep the message that pointed to this file."
                : "The encrypted file is stored on this server. Relays keep the message that points to it."
            )
          }
        } else if message.localAttachment != nil {
          Section {
            Label("On this device", systemImage: "iphone")
            Text("This file has not been uploaded to a file server yet.")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          } header: {
            Text("File")
          }
        }

        Section("Technical Details") {
          LabeledContent("Protocol", value: protocolTitle)
          LabeledContent("Encryption", value: "NIP-44 v2")
          LabeledContent("Rumor kind", value: String(message.eventKind))
          MessageInfoIdentifierRow(title: "Message ID", value: message.rumorID)

          ForEach(Array(message.wrapEventIDs.enumerated()), id: \.element) { index, eventID in
            MessageInfoIdentifierRow(
              title: message.wrapEventIDs.count == 1
                ? "Gift wrap ID"
                : "Gift wrap \(index + 1)",
              value: eventID
            )
          }
        }

        if onRetry != nil || onDelete != nil {
          Section("Actions") {
            if let onRetry {
              Button {
                dismiss()
                onRetry()
              } label: {
                Label("Try Again", systemImage: "arrow.clockwise")
              }
            }

            if onDelete != nil {
              Button(role: .destructive) {
                isConfirmingDeletion = true
              } label: {
                Label("Delete Message", systemImage: "trash")
              }
            }
          }
        }
      }
      .navigationTitle("Message Info")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
      .confirmationDialog(
        "Delete this message?",
        isPresented: $isConfirmingDeletion,
        titleVisibility: .visible
      ) {
        Button("Delete Message", role: .destructive) {
          dismiss()
          onDelete?()
        }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("This removes the undelivered message from this device.")
      }
    }
  }

  private var confirmedRelayURLs: [String] {
    var seen = Set<String>()
    return message.relayURLs
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
      .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
  }

  private var protocolTitle: String {
    MessagingProtocolKind(rawValue: message.protocolKind)?.title
      ?? message.protocolKind.uppercased()
  }

  private var deliveryTitle: String {
    switch message.deliveryState {
    case .pending: return "Sending"
    case .sent: return "Sent"
    case .failed: return "Not Delivered"
    }
  }

  private var deliveryColor: Color {
    switch message.deliveryState {
    case .pending: return .secondary
    case .sent: return .green
    case .failed: return .red
    }
  }

  private var relayUnavailableMessage: String {
    switch message.deliveryState {
    case .pending:
      return "Waiting for relay confirmation."
    case .failed:
      return "No relay confirmation was recorded."
    case .sent:
      return "This device has no relay provenance for this message. This is expected for older cached messages."
    }
  }

  private var remoteFileIsMissing: Bool {
    guard let encryptedHash = message.attachment?.encryptedHash else { return false }
    return NIP17MissingRemoteFileStore.contains(encryptedHash)
  }

  private func relayDisplayName(_ relayURL: String) -> String {
    guard let url = URL(string: relayURL), let host = url.host else {
      return relayURL
    }
    return host
  }
}

private struct MessageInfoIdentifierRow: View {
  let title: String
  let value: String

  var body: some View {
    LabeledContent(title) {
      HStack(spacing: 8) {
        Text(shortValue)
          .font(.caption.monospaced())
          .foregroundStyle(.secondary)
          .lineLimit(1)

        Button {
          UIPasteboard.general.string = value
        } label: {
          Image(systemName: "doc.on.doc")
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy \(title)")
      }
    }
  }

  private var shortValue: String {
    guard value.count > 18 else { return value }
    return "\(value.prefix(8))...\(value.suffix(8))"
  }
}

private struct ChatAttachmentDisplaysVisualMediaKey: PreferenceKey {
  static var defaultValue = false

  static func reduce(value: inout Bool, nextValue: () -> Bool) {
    value = value || nextValue()
  }
}

/// One view renders an attachment through its whole life: the sender's local
/// file while it uploads, then the decrypted copy of the sent file. A single
/// identity keeps the media on screen across that handoff instead of rebuilding
/// the bubble when delivery completes.
private struct ChatAttachmentView: View {
  private enum LoadState: Equatable {
    case idle
    case loading
    case loaded(URL)
    case failed(message: String, canRetry: Bool, remoteFileMissing: Bool)
  }

  let localAttachment: MessagingLocalAttachment?
  let attachment: MessagingFileAttachment?
  let onShowInfo: () -> Void

  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.openChatAttachment) private var openAttachment
  @State private var loadState: LoadState

  init(
    localAttachment: MessagingLocalAttachment?,
    attachment: MessagingFileAttachment?,
    onShowInfo: @escaping () -> Void
  ) {
    self.localAttachment = localAttachment
    self.attachment = attachment
    self.onShowInfo = onShowInfo
    if let encryptedHash = attachment?.encryptedHash,
      NIP17MissingRemoteFileStore.contains(encryptedHash)
    {
      _loadState = State(
        initialValue: .failed(
          message: MessagingFileError.remoteFileUnavailable.localizedDescription,
          canRetry: false,
          remoteFileMissing: true
        )
      )
    } else {
      _loadState = State(initialValue: .idle)
    }
  }

  var body: some View {
    Group {
      if let displayURL {
        loadedView(displayURL)
      } else {
        switch loadState {
        case .idle, .loaded:
          loadButton
        case .loading:
          loadingView
        case .failed(let message, let canRetry, let remoteFileMissing):
          failureView(message, canRetry: canRetry, remoteFileMissing: remoteFileMissing)
        }
      }
    }
    .frame(maxWidth: isVisualMedia ? 280 : 250, alignment: .leading)
    .foregroundStyle(Color.primary)
    .preference(
      key: ChatAttachmentDisplaysVisualMediaKey.self,
      value: displayURL != nil && isVisualMedia
    )
    .task(id: attachment?.encryptedHash) {
      guard displayURL == nil else { return }
      if rememberedRemoteFileMissing {
        showRememberedMissingFile()
        return
      }
      guard coordinator.selectedAttachmentLoadingMode == .automatically else { return }
      await load()
    }
  }

  private var rememberedRemoteFileMissing: Bool {
    guard let encryptedHash = attachment?.encryptedHash else { return false }
    return NIP17MissingRemoteFileStore.contains(encryptedHash)
  }

  private func showRememberedMissingFile() {
    loadState = .failed(
      message: MessagingFileError.remoteFileUnavailable.localizedDescription,
      canRetry: false,
      remoteFileMissing: true
    )
  }

  private var displayURL: URL? {
    if case .loaded(let url) = loadState {
      return url
    }
    if let attachment, let cachedURL = NIP17FileCrypto.cachedDecryptedURL(for: attachment) {
      return cachedURL
    }
    return localAttachment?.fileURL
  }

  private var displayLabel: String {
    attachment?.displayLabel ?? localAttachment?.displayLabel ?? ""
  }

  private var mimeType: String {
    attachment?.mimeType ?? localAttachment?.mimeType ?? ""
  }

  private var loadButton: some View {
    Button {
      Task { await load() }
    } label: {
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        Image(systemName: "arrow.down.circle")
        Text("Load \(displayLabel)")
        Spacer(minLength: 0)
      }
        .font(.subheadline.weight(.medium))
        .frame(maxWidth: .infinity, minHeight: unloadedContentHeight)
        .background(Color.clear)
        .contentShape(Rectangle())
        .alignmentGuide(.voiceMessageFooterBaseline) { dimensions in
          unloadedFooterBaseline(in: dimensions)
        }
    }
    .buttonStyle(.plain)
    .frame(maxWidth: .infinity)
    .contentShape(Rectangle())
    .foregroundStyle(Color.primary)
    .accessibilityHint("Downloads and decrypts this attachment")
  }

  private var loadingView: some View {
    HStack(spacing: 10) {
      ProgressView()
        .tint(Color.primary)
      Text("Downloading")
        .font(.subheadline)
    }
    .frame(maxWidth: .infinity, minHeight: unloadedContentHeight)
    .alignmentGuide(.voiceMessageFooterBaseline) { dimensions in
      unloadedFooterBaseline(in: dimensions)
    }
  }

  private var unloadedContentHeight: CGFloat {
    // Visual media draws its footer over the attachment. Nonvisual media is
    // wrapped in eight points of bubble padding, so 56 + 16 yields the same
    // effective 72-point placeholder height for photos, video and audio.
    isVisualMedia ? 72 : 56
  }

  private func unloadedFooterBaseline(in dimensions: ViewDimensions) -> CGFloat {
    // Lets AttachmentFooterLayout place the timestamp inside an unloaded
    // audio/file placeholder instead of adding a second row below it.
    dimensions.height - 8
  }

  @ViewBuilder
  private func loadedView(_ url: URL) -> some View {
    if contentType?.conforms(to: .image) == true,
      let pixelSize = ChatAttachmentImageStore.shared.pixelSize(for: url)
    {
      Button {
        openAttachment(url)
      } label: {
        ChatAttachmentImage(url: url, pixelSize: pixelSize)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Open \(displayLabel)")
    } else if contentType?.conforms(to: .movie) == true
      || contentType?.conforms(to: .video) == true
      || contentType?.conforms(to: .audio) == true
    {
      DecryptedMediaPlayer(
        url: url,
        isAudio: contentType?.conforms(to: .audio) == true
      )
    } else {
      Button {
        openAttachment(url)
      } label: {
        HStack(spacing: 10) {
          Image(systemName: "doc.fill")
            .font(.title2)
          VStack(alignment: .leading, spacing: 2) {
            Text(displayLabel)
              .font(.subheadline.weight(.semibold))
              .lineLimit(1)
            Text(mimeType)
              .font(.caption)
              .opacity(0.7)
              .lineLimit(1)
          }
          Spacer(minLength: 0)
        }
        .frame(minHeight: 58)
      }
      .buttonStyle(.plain)
    }
  }

  private func failureView(
    _ message: String,
    canRetry: Bool,
    remoteFileMissing: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Label("Couldn't Open Attachment", systemImage: "exclamationmark.triangle")
        .font(.subheadline.weight(.semibold))
      Text(message)
        .font(.caption)
        .lineLimit(3)
      HStack(spacing: 16) {
        if remoteFileMissing {
          Button("Retry") {
            Task { await load(force: true) }
          }
          .accessibilityHint("Tries to download this attachment again")
        } else if canRetry {
          Button("Try Again") {
            Task { await load() }
          }
          .accessibilityHint("Retries downloading the attachment")
        }

        Button("See Info", action: onShowInfo)
          .accessibilityHint("Shows where this attachment was stored")
      }
      .buttonStyle(InlineActionButtonStyle(font: .caption))
    }
    .frame(maxWidth: 250, alignment: .leading)
  }

  private var contentType: UTType? {
    UTType(mimeType: mimeType)
  }

  private var isVisualMedia: Bool {
    guard let contentType else { return false }
    return contentType.conforms(to: .image)
      || contentType.conforms(to: .movie)
      || contentType.conforms(to: .video)
  }

  @MainActor
  private func load(force: Bool = false) async {
    guard let attachment, loadState != .loading else { return }
    if !force, NIP17MissingRemoteFileStore.contains(attachment.encryptedHash) {
      showRememberedMissingFile()
      return
    }

    loadState = .loading
    defer {
      if loadState == .loading {
        loadState = .idle
      }
    }

    do {
      let url = try await NIP17FileCrypto.downloadAndDecrypt(attachment)
      try Task.checkCancellation()
      NIP17MissingRemoteFileStore.forget(attachment.encryptedHash)
      loadState = .loaded(url)
    } catch is CancellationError {
    } catch let error as MessagingFileError {
      let remoteFileMissing = error == .remoteFileUnavailable
      if remoteFileMissing {
        NIP17MissingRemoteFileStore.remember(attachment.encryptedHash)
      }
      loadState = .failed(
        message: error.localizedDescription,
        canRetry: error.isRetryable,
        remoteFileMissing: remoteFileMissing
      )
    } catch {
      loadState = .failed(message: error.localizedDescription, canRetry: true, remoteFileMissing: false)
    }
  }
}

/// Full-size photos decoded on the main thread stall conversation entry. Images
/// are measured from their header so rows get their final size on the first
/// layout pass, then downsampled to display size off the main thread.
final class ChatAttachmentImageStore: @unchecked Sendable {
  static let shared = ChatAttachmentImageStore()
  static let maximumDisplayWidth: CGFloat = 280

  private let pixelSizes = NSCache<NSURL, NSValue>()
  private let images = NSCache<NSURL, UIImage>()

  private init() {
    pixelSizes.countLimit = 512
    images.countLimit = 64
    images.totalCostLimit = 48 * 1_024 * 1_024
  }

  func pixelSize(for url: URL) -> CGSize? {
    if let cached = pixelSizes.object(forKey: url as NSURL) {
      return cached.cgSizeValue
    }

    guard
      let source = CGImageSourceCreateWithURL(
        url as CFURL,
        [kCGImageSourceShouldCache: false] as CFDictionary
      ),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
      let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
      width > 0,
      height > 0
    else {
      return nil
    }

    let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let isRotated = (5...8).contains(orientation)
    let size = isRotated
      ? CGSize(width: height, height: width)
      : CGSize(width: width, height: height)
    pixelSizes.setObject(NSValue(cgSize: size), forKey: url as NSURL)
    return size
  }

  func cachedImage(for url: URL) -> UIImage? {
    images.object(forKey: url as NSURL)
  }

  func image(for url: URL, maxPixelSize: CGFloat) async -> UIImage? {
    if let cached = cachedImage(for: url) {
      return cached
    }

    let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
      guard
        let source = CGImageSourceCreateWithURL(
          url as CFURL,
          [kCGImageSourceShouldCache: false] as CFDictionary
        ),
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(
          source,
          0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
          ] as CFDictionary
        )
      else {
        return nil
      }
      return UIImage(cgImage: thumbnail)
    }.value

    if let image, let cgImage = image.cgImage {
      images.setObject(
        image,
        forKey: url as NSURL,
        cost: cgImage.bytesPerRow * cgImage.height
      )
    }
    return image
  }
}

private struct ChatAttachmentImage: View {
  let url: URL
  let pixelSize: CGSize

  @Environment(\.displayScale) private var displayScale
  @State private var image: UIImage?

  init(url: URL, pixelSize: CGSize) {
    self.url = url
    self.pixelSize = pixelSize
    _image = State(initialValue: ChatAttachmentImageStore.shared.cachedImage(for: url))
  }

  var body: some View {
    ZStack {
      if let image {
        Image(uiImage: image)
          .resizable()
          .scaledToFit()
      } else {
        Rectangle()
          .fill(Color(.tertiarySystemFill))
      }
    }
    .mediaShape(pixelSize.width / pixelSize.height)
    .frame(
      maxWidth: min(
        ChatAttachmentImageStore.maximumDisplayWidth,
        EventMediaLayout.maximumWidth(aspectRatio: pixelSize.width / pixelSize.height)
      )
    )
    // A new URL for the same media (the uploaded copy replacing the local file)
    // keeps the current image until the new one is decoded.
    .task(id: url) {
      if let loaded = await ChatAttachmentImageStore.shared.image(
        for: url,
        maxPixelSize: ChatAttachmentImageStore.maximumDisplayWidth * displayScale
      ) {
        image = loaded
      }
    }
  }
}

private struct DecryptedMediaPlayer: View {
  let url: URL
  let isAudio: Bool

  var body: some View {
    if isAudio {
      VoiceMessagePlayer(url: url)
    } else {
      ChatVideoPlayer(url: url)
    }
  }
}

struct ChatVideoPoster: Equatable, Sendable {
  let url: URL
  let pixelSize: CGSize
}

/// Voice waveforms and video posters are derived from each media file once and
/// stored on disk. Rendering a conversation then only reads small files with
/// ImageIO and Foundation: the first AVFoundation use in a process loads its
/// audio and video stack, whose image loading holds runtime locks the main
/// thread needs while the conversation's rows appear.
final class ChatMediaDerivativeStore: @unchecked Sendable {
  static let shared = ChatMediaDerivativeStore(
    directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("a-chat-media-derivatives", isDirectory: true)
  )

  private let directory: URL
  private let waveforms = NSCache<NSURL, VoiceMessageWaveformBox>()
  private let lock = NSLock()
  // Lazy rows are recreated while the stack settles, so every appearance joins
  // the derivation already running for its file instead of starting another.
  private var inFlightWaveforms: [URL: Task<VoiceMessageWaveform, Never>] = [:]
  private var inFlightPosters: [URL: Task<Result<ChatVideoPoster, Error>, Never>] = [:]

  init(directory: URL) {
    self.directory = directory
    waveforms.countLimit = 256
  }

  func cachedWaveform(for mediaURL: URL) -> VoiceMessageWaveform? {
    waveforms.object(forKey: mediaURL as NSURL)?.waveform
  }

  func waveform(for mediaURL: URL) async -> VoiceMessageWaveform {
    if let cached = cachedWaveform(for: mediaURL) {
      return cached
    }

    let task = lock.withLock { () -> Task<VoiceMessageWaveform, Never> in
      if let existing = inFlightWaveforms[mediaURL] {
        return existing
      }
      let storedURL = derivativeURL(for: mediaURL, pathExtension: "waveform.json")
      let task = Task.detached(priority: .utility) { [directory] () -> VoiceMessageWaveform in
        if let data = try? Data(contentsOf: storedURL),
          let stored = try? JSONDecoder().decode(VoiceMessageWaveform.self, from: data)
        {
          return stored
        }

        let waveform = VoiceMessageWaveform.analyze(mediaURL)
        if waveform.duration > 0, let data = try? JSONEncoder().encode(waveform) {
          try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
          try? data.write(to: storedURL, options: .atomic)
        }
        return waveform
      }
      inFlightWaveforms[mediaURL] = task
      return task
    }

    let waveform = await task.value
    lock.withLock {
      inFlightWaveforms[mediaURL] = nil
      if waveform.duration > 0 {
        waveforms.setObject(VoiceMessageWaveformBox(waveform), forKey: mediaURL as NSURL)
      }
    }
    return waveform
  }

  /// A poster already on disk, measured from its header so the row gets its
  /// final aspect ratio on the first layout pass.
  func storedPoster(for videoURL: URL) -> ChatVideoPoster? {
    let posterURL = derivativeURL(for: videoURL, pathExtension: "poster.jpg")
    guard FileManager.default.fileExists(atPath: posterURL.path),
      let pixelSize = ChatAttachmentImageStore.shared.pixelSize(for: posterURL)
    else {
      return nil
    }
    return ChatVideoPoster(url: posterURL, pixelSize: pixelSize)
  }

  func poster(for videoURL: URL, maxPixelSize: CGFloat) async -> ChatVideoPoster? {
    try? await posterResult(for: videoURL, maxPixelSize: maxPixelSize).get()
  }

  /// The poster, or why the video could not give one (its host, the server's
  /// answer, the file's format), so a caller can tell a dead video from a
  /// passing network problem.
  func posterResult(for videoURL: URL, maxPixelSize: CGFloat) async -> Result<ChatVideoPoster, Error> {
    if let stored = storedPoster(for: videoURL) {
      return .success(stored)
    }

    let task = lock.withLock { () -> Task<Result<ChatVideoPoster, Error>, Never> in
      if let existing = inFlightPosters[videoURL] {
        return existing
      }
      let posterURL = derivativeURL(for: videoURL, pathExtension: "poster.jpg")
      let task = Task.detached(priority: .utility) { [directory] () -> Result<ChatVideoPoster, Error> in
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let candidateTimes = [
          CMTime.zero,
          CMTime(seconds: 0.1, preferredTimescale: 600),
          CMTime(seconds: 0.5, preferredTimescale: 600),
          CMTime(seconds: 1, preferredTimescale: 600),
        ]
        var posterImage: CGImage?
        var lastError: Error?
        for time in candidateTimes {
          do {
            posterImage = try await generator.image(at: time).image
            break
          } catch {
            lastError = error
          }
        }
        guard let cgImage = posterImage else {
          return .failure(lastError ?? CocoaError(.fileReadUnknown))
        }

        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard
          let destination = CGImageDestinationCreateWithURL(
            posterURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
          )
        else {
          return .failure(CocoaError(.fileWriteUnknown))
        }
        CGImageDestinationAddImage(
          destination,
          cgImage,
          [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
          return .failure(CocoaError(.fileWriteUnknown))
        }
        return .success(
          ChatVideoPoster(
            url: posterURL,
            pixelSize: CGSize(width: cgImage.width, height: cgImage.height)
          )
        )
      }
      inFlightPosters[videoURL] = task
      return task
    }

    let result = await task.value
    lock.withLock { inFlightPosters[videoURL] = nil }
    return result
  }

  /// Local files (chat media) are keyed by path; remote videos by their whole
  /// address, so two hosts serving the same path (`/playlist.m3u8`) never
  /// share a poster.
  private func derivativeURL(for mediaURL: URL, pathExtension: String) -> URL {
    let identity = mediaURL.isFileURL ? mediaURL.standardizedFileURL.path : mediaURL.absoluteString
    let digest = SHA256.hash(data: Data(identity.utf8))
    let name = digest.map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent("\(name).\(pathExtension)")
  }
}

private final class VoiceMessageWaveformBox {
  let waveform: VoiceMessageWaveform

  init(_ waveform: VoiceMessageWaveform) {
    self.waveform = waveform
  }
}

/// Rows show the stored poster; playback happens full screen in Quick Look, as
/// in Messages, so no player lives inside the scrolling list.
private struct ChatVideoPlayer: View {
  let url: URL

  @Environment(\.displayScale) private var displayScale
  @Environment(\.openChatAttachment) private var openAttachment
  @State private var poster: ChatVideoPoster?

  init(url: URL) {
    self.url = url
    _poster = State(initialValue: ChatMediaDerivativeStore.shared.storedPoster(for: url))
  }

  var body: some View {
    posterView
      .mediaShape(aspectRatio)
      .frame(maxWidth: EventMediaLayout.maximumWidth(aspectRatio: aspectRatio))
      .task(id: url) {
        if let derived = await ChatMediaDerivativeStore.shared.poster(
          for: url,
          maxPixelSize: ChatAttachmentImageStore.maximumDisplayWidth * displayScale
        ) {
          poster = derived
        }
      }
  }

  private var posterView: some View {
    Button {
      openAttachment(url)
    } label: {
      ZStack {
        if let poster {
          ChatAttachmentImage(url: poster.url, pixelSize: poster.pixelSize)
        } else {
          Rectangle()
            .fill(Color(.tertiarySystemFill))
        }

        Image(systemName: "play.fill")
          .font(.system(size: 22, weight: .semibold))
          .foregroundStyle(.white)
          .frame(width: 52, height: 52)
          .background(.ultraThinMaterial, in: Circle())
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .clipped()
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Play Video")
  }

  private var aspectRatio: CGFloat {
    guard let poster, poster.pixelSize.width > 0, poster.pixelSize.height > 0 else { return 16 / 9 }
    return poster.pixelSize.width / poster.pixelSize.height
  }
}

private extension VerticalAlignment {
  enum VoiceWaveformCenter: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat {
      context[VerticalAlignment.center]
    }
  }

  static let voiceWaveformCenter = VerticalAlignment(VoiceWaveformCenter.self)

  enum VoiceMessageFooterBaseline: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat {
      context[.lastTextBaseline]
    }
  }

  static let voiceMessageFooterBaseline = VerticalAlignment(VoiceMessageFooterBaseline.self)
}

/// Plays one voice message: a decrypted local file in chat, or the remote file
/// of a NIP-A0 voice message in a post.
struct VoiceMessagePlayer: View {
  let url: URL
  private let controlColor: Color
  @StateObject private var playback: VoiceMessagePlaybackController

  /// A remote file cannot be analyzed without downloading it, so a caller that
  /// already knows the waveform (an `imeta` tag) passes it as `knownWaveform`.
  init(
    url: URL,
    knownWaveform: VoiceMessageWaveform? = nil,
    controlColor: Color = .accentColor
  ) {
    self.url = url
    self.controlColor = controlColor
    _playback = StateObject(
      wrappedValue: VoiceMessagePlaybackController(url: url, knownWaveform: knownWaveform)
    )
  }

  var body: some View {
    HStack(alignment: .voiceWaveformCenter, spacing: 10) {
      Button(action: playback.togglePlayback) {
        Group {
          if playback.isLoading {
            ProgressView()
              .tint(.primary)
          } else {
            Image(systemName: playButtonSymbol)
              .font(.system(size: 20, weight: .semibold))
          }
        }
        .frame(width: 38, height: 38)
        .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .foregroundStyle(playback.failure?.canRetry == false ? Color.secondary : Color.primary)
      .disabled(playback.failure?.canRetry == false)
      .accessibilityLabel(playButtonAccessibilityLabel)
      .alignmentGuide(.voiceWaveformCenter) { $0[VerticalAlignment.center] }

      VStack(alignment: .leading, spacing: 3) {
        VoiceMessageWaveformView(
          samples: playback.waveformSamples,
          progress: playback.progress,
          color: controlColor,
          currentTime: playback.currentTime,
          duration: playback.duration,
          onSeek: playback.seek
        )
        .frame(height: 30)
        .opacity(playback.failure?.canRetry == false ? 0.4 : 1)
        .alignmentGuide(.voiceWaveformCenter) { $0[VerticalAlignment.center] }

        footer
          .alignmentGuide(.voiceMessageFooterBaseline) { $0[.lastTextBaseline] }
      }
    }
    .frame(maxWidth: .infinity, minHeight: 54)
    .onChange(of: url) { _, newURL in
      playback.replaceMedia(with: newURL)
    }
    .onDisappear {
      playback.pause()
    }
  }

  @ViewBuilder
  private var footer: some View {
    if let failure = playback.failure {
      HStack(spacing: 6) {
        Text(failure.message)
          .foregroundStyle(secondaryControlColor)
        // Safari decodes formats AVPlayer cannot (WebM/Opus from web clients).
        if failure == .unsupportedFormat, ["http", "https"].contains(url.scheme?.lowercased()) {
          Link("Open in Browser", destination: url)
            .fontWeight(.semibold)
            .foregroundStyle(controlColor)
        }
      }
      .font(.caption2)
      .lineLimit(1)
      .minimumScaleFactor(0.8)
    } else {
      Text(VoiceMessagePlaybackTime.string(displayedTime))
        .font(.caption2.monospacedDigit())
        .foregroundStyle(secondaryControlColor)
    }
  }

  private var playButtonSymbol: String {
    switch playback.failure {
    case .some(let failure) where failure.canRetry: "arrow.clockwise"
    case .some: "exclamationmark.triangle.fill"
    case .none: playback.isPlaying ? "pause.fill" : "play.fill"
    }
  }

  private var playButtonAccessibilityLabel: String {
    switch playback.failure {
    case .some(let failure) where failure.canRetry: "Retry Voice Message, \(failure.message)"
    case .some(let failure): "Voice Message, \(failure.message)"
    case .none: playback.isPlaying ? "Pause Voice Message" : "Play Voice Message"
    }
  }

  private var displayedTime: TimeInterval {
    playback.isPlaying ? playback.currentTime : playback.duration
  }

  private var secondaryControlColor: Color {
    .secondary
  }
}

/// Stacks attachment content above the message footer, like a `VStack`. When
/// the content exposes `voiceMessageFooterBaseline`, the footer shares that row
/// instead, aligned to the trailing edge.
private struct AttachmentFooterLayout: Layout {
  let alignment: HorizontalAlignment
  let spacing: CGFloat

  private struct Arrangement {
    var contentOrigin: CGPoint
    var footerOrigin: CGPoint
    var size: CGSize
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    arrangement(proposal: proposal, subviews: subviews)?.size ?? .zero
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    guard let arrangement = arrangement(proposal: proposal, subviews: subviews) else { return }
    subviews[0].place(
      at: CGPoint(
        x: bounds.minX + arrangement.contentOrigin.x,
        y: bounds.minY + arrangement.contentOrigin.y
      ),
      proposal: proposal
    )
    subviews[1].place(
      at: CGPoint(
        x: bounds.minX + arrangement.footerOrigin.x,
        y: bounds.minY + arrangement.footerOrigin.y
      ),
      proposal: .unspecified
    )
  }

  private func arrangement(proposal: ProposedViewSize, subviews: Subviews) -> Arrangement? {
    guard subviews.count == 2 else { return nil }
    let content = subviews[0].dimensions(in: proposal)
    let footer = subviews[1].dimensions(in: .unspecified)
    let width = max(content.width, footer.width)

    if let baseline = content[explicit: .voiceMessageFooterBaseline] {
      let footerTop = baseline - footer[.lastTextBaseline]
      let minY = min(0, footerTop)
      let maxY = max(content.height, footerTop + footer.height)
      return Arrangement(
        contentOrigin: CGPoint(x: 0, y: -minY),
        footerOrigin: CGPoint(x: width - footer.width, y: footerTop - minY),
        size: CGSize(width: width, height: maxY - minY)
      )
    }

    return Arrangement(
      contentOrigin: CGPoint(x: offset(for: content.width, in: width), y: 0),
      footerOrigin: CGPoint(
        x: offset(for: footer.width, in: width),
        y: content.height + spacing
      ),
      size: CGSize(width: width, height: content.height + spacing + footer.height)
    )
  }

  private func offset(for childWidth: CGFloat, in width: CGFloat) -> CGFloat {
    switch alignment {
    case .trailing: return width - childWidth
    case .center: return (width - childWidth) / 2
    default: return 0
    }
  }
}

private struct VoiceMessageWaveformView: View {
  let samples: [Double]
  let progress: Double
  let color: Color
  let currentTime: TimeInterval
  let duration: TimeInterval
  let onSeek: (Double) -> Void

  var body: some View {
    GeometryReader { _ in
      let playedProgress = min(max(progress, 0), 1)
      let knobDiameter: CGFloat = 11
      let knobRadius = knobDiameter / 2

      Canvas { context, size in
        let spacing: CGFloat = 2
        let trackWidth = max(0, size.width - knobDiameter)
        let count = max(samples.count, 1)
        let availableWidth = max(0, trackWidth - (CGFloat(count - 1) * spacing))
        let barWidth = max(1.5, availableWidth / CGFloat(count))
        let playheadX = knobRadius + playedProgress * trackWidth

        var waveformPath = Path()
        for (index, sample) in samples.enumerated() {
          let amplitude = min(max(CGFloat(sample), 0.12), 1)
          let barHeight = max(3, size.height * amplitude)
          let x = knobRadius + CGFloat(index) * (barWidth + spacing)
          let rect = CGRect(
            x: x,
            y: (size.height - barHeight) / 2,
            width: barWidth,
            height: barHeight
          )
          waveformPath.addRoundedRect(
            in: rect,
            cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2)
          )
        }

        context.fill(waveformPath, with: .color(Color.primary.opacity(0.28)))

        if playedProgress > 0 {
          context.drawLayer { layerContext in
            layerContext.clip(to: Path(CGRect(x: 0, y: 0, width: playheadX, height: size.height)))
            layerContext.fill(waveformPath, with: .color(Color.primary))
          }
        }

        let knobRect = CGRect(
          x: playheadX - knobRadius,
          y: (size.height - knobDiameter) / 2,
          width: knobDiameter,
          height: knobDiameter
        )
        context.fill(Path(ellipseIn: knobRect), with: .color(color))
      }
      .contentShape(Rectangle())
      .overlay {
        VoiceMessageHorizontalSeekGesture(onSeek: onSeek)
      }
    }
    .accessibilityElement()
    .accessibilityLabel("Voice Message Position")
    .accessibilityValue(
      "\(VoiceMessagePlaybackTime.string(currentTime)) of \(VoiceMessagePlaybackTime.string(duration))"
    )
    .accessibilityAdjustableAction { direction in
      let nextProgress: Double
      switch direction {
      case .increment:
        nextProgress = progress + 0.05
      case .decrement:
        nextProgress = progress - 0.05
      @unknown default:
        return
      }
      onSeek(min(max(nextProgress, 0), 1))
    }
  }
}

// SwiftUI's DragGesture cannot fail after inspecting direction, so a vertical
// drag can still delay the enclosing ScrollView. This recognizer declines the
// gesture before it begins unless horizontal movement clearly dominates.
private struct VoiceMessageHorizontalSeekGesture: UIViewRepresentable {
  let onSeek: (Double) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(onSeek: onSeek)
  }

  func makeUIView(context: Context) -> UIView {
    let view = UIView(frame: .zero)
    view.backgroundColor = .clear
    view.isOpaque = false
    view.isAccessibilityElement = false

    let pan = UIPanGestureRecognizer(
      target: context.coordinator,
      action: #selector(Coordinator.handlePan(_:))
    )
    pan.delegate = context.coordinator
    HorizontalPanPolicy.seek.configure(pan)
    view.addGestureRecognizer(pan)

    let tap = UITapGestureRecognizer(
      target: context.coordinator,
      action: #selector(Coordinator.handleTap(_:))
    )
    view.addGestureRecognizer(tap)
    return view
  }

  func updateUIView(_ uiView: UIView, context: Context) {
    context.coordinator.onSeek = onSeek
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    var onSeek: (Double) -> Void

    init(onSeek: @escaping (Double) -> Void) {
      self.onSeek = onSeek
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
      guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
      return HorizontalPanPolicy.seek.begins(pan)
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      !(otherGestureRecognizer is UIScreenEdgePanGestureRecognizer)
    }

    func gestureRecognizer(
      _ gestureRecognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
      otherGestureRecognizer is UIScreenEdgePanGestureRecognizer
    }

    @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
      guard recognizer.state == .began || recognizer.state == .changed else { return }
      seek(using: recognizer)
    }

    @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
      guard recognizer.state == .ended else { return }
      seek(using: recognizer)
    }

    private func seek(using recognizer: UIGestureRecognizer) {
      guard let view = recognizer.view, view.bounds.width > 0 else { return }
      let location = recognizer.location(in: view)
      onSeek(min(max(location.x / view.bounds.width, 0), 1))
    }
  }
}

typealias VoiceMessageSeekGestureDirection = HorizontalPanPolicy.Direction

/// Seeking keeps its own name for its callers; the rule is the app's shared
/// sideways-pan policy (`HorizontalPanPolicy.seek`).
enum VoiceMessageSeekGesturePolicy {
  static let minimumDistance: CGFloat = 8

  static func direction(for translation: CGSize) -> VoiceMessageSeekGestureDirection {
    HorizontalPanPolicy.seek.direction(for: translation)
  }
}

@MainActor
protocol VoiceMessagePlaybackCoordinating: AnyObject {
  func pauseForCompetingPlayback()
}

@MainActor
final class VoiceMessagePlaybackCoordinator {
  static let shared = VoiceMessagePlaybackCoordinator()

  private weak var activePlayback: (any VoiceMessagePlaybackCoordinating)?

  func activate(_ playback: any VoiceMessagePlaybackCoordinating) {
    guard activePlayback !== playback else { return }

    let previousPlayback = activePlayback
    activePlayback = playback
    previousPlayback?.pauseForCompetingPlayback()
  }

  func deactivate(_ playback: any VoiceMessagePlaybackCoordinating) {
    guard activePlayback === playback else { return }
    activePlayback = nil
  }

  func pauseActivePlayback() {
    guard let activePlayback else { return }
    self.activePlayback = nil
    activePlayback.pauseForCompetingPlayback()
  }
}

enum VoiceMessagePlaybackPolicy {
  static func shouldRestart(
    currentTime: TimeInterval,
    duration: TimeInterval,
    didReachEnd: Bool
  ) -> Bool {
    if didReachEnd {
      return true
    }

    guard duration.isFinite, duration > 0, currentTime.isFinite else {
      return false
    }
    return currentTime >= duration - 0.05
  }
}

/// Every player configures the shared session itself: the launch default
/// (`soloAmbient`) is muted by the Ring/Silent switch, and recording leaves
/// `playAndRecord` behind, so playback must never rely on whoever ran before.
enum ChatMediaAudioSessionError: LocalizedError {
  case outputUnavailable
  case inputUnavailable

  var errorDescription: String? {
    switch self {
    case .outputUnavailable:
      return "No audio output is available."
    case .inputUnavailable:
      return "No microphone is available."
    }
  }
}

enum ChatMediaAudioSession {
  static func activateForPlayback(mode: AVAudioSession.Mode) throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, mode: mode)
    try session.setActive(true)

    guard !session.currentRoute.outputs.isEmpty else {
      deactivate()
      throw ChatMediaAudioSessionError.outputUnavailable
    }
  }

  static func activateForRecording() throws {
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(
      .playAndRecord,
      mode: .default,
      options: [.defaultToSpeaker, .allowBluetoothHFP]
    )
    try session.setActive(true)

    guard session.isInputAvailable, !session.currentRoute.inputs.isEmpty else {
      deactivate()
      throw ChatMediaAudioSessionError.inputUnavailable
    }
  }

  static func deactivate() {
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }
}

/// Why a voice message cannot be played, as shown under its waveform.
enum VoiceMessagePlaybackFailure: Equatable {
  /// The file's format or codec cannot be decoded on this device (for example
  /// WebM or Opus recorded by a web client). Retrying never helps.
  case unsupportedFormat
  case offline
  /// The file is gone or refused (HTTP 404 or 403, a missing local file).
  case unavailable
  case failed

  init(error: Error?) {
    var errors: [NSError] = []
    var next = error as NSError?
    while let current = next, errors.count < 4 {
      errors.append(current)
      next = current.userInfo[NSUnderlyingErrorKey] as? NSError
    }
    self = .failed
    for error in errors {
      if let failure = Self.classify(error) {
        self = failure
        return
      }
    }
  }

  private static func classify(_ error: NSError) -> VoiceMessagePlaybackFailure? {
    switch error.domain {
    case NSURLErrorDomain:
      switch error.code {
      case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
        NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
        return .offline
      case NSURLErrorFileDoesNotExist, NSURLErrorResourceUnavailable,
        NSURLErrorBadServerResponse, NSURLErrorCannotFindHost, NSURLErrorBadURL,
        NSURLErrorUnsupportedURL, NSURLErrorNoPermissionsToReadFile:
        return .unavailable
      default:
        return nil
      }
    case AVFoundationErrorDomain:
      switch AVError.Code(rawValue: error.code) {
      case .fileFormatNotRecognized, .decoderNotFound, .failedToParse, .decodeFailed:
        return .unsupportedFormat
      case .contentIsUnavailable, .noLongerPlayable:
        return .unavailable
      default:
        return nil
      }
    case "CoreMediaErrorDomain":
      // -12938 HTTP 404, -12660 HTTP 403, -12937 authentication required.
      return [-12938, -12660, -12937].contains(error.code) ? .unavailable : nil
    case NSCocoaErrorDomain:
      return [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code)
        ? .unavailable : nil
    default:
      return nil
    }
  }

  var message: String {
    switch self {
    case .unsupportedFormat: "Audio format not supported"
    case .offline: "You're offline"
    case .unavailable: "Audio unavailable"
    case .failed: "Couldn't play audio"
    }
  }

  var canRetry: Bool { self != .unsupportedFormat }
}

@MainActor
private final class VoiceMessagePlaybackController: ObservableObject,
  VoiceMessagePlaybackCoordinating
{
  @Published private(set) var isPlaying = false
  /// Waiting for audio to arrive after Play.
  @Published private(set) var isLoading = false
  @Published private(set) var failure: VoiceMessagePlaybackFailure?
  @Published private(set) var currentTime: TimeInterval = 0
  @Published private(set) var duration: TimeInterval = 0
  @Published private(set) var waveformSamples = VoiceMessageWaveform.placeholderSamples

  private var url: URL
  private let playbackCoordinator: VoiceMessagePlaybackCoordinator
  private var player: AVPlayer?
  private var playerURL: URL?
  private var periodicTimeObserver: Any?
  private var playbackEndObserver: NSObjectProtocol?
  private var playbackFailureObserver: NSObjectProtocol?
  private var itemStatusObservation: NSKeyValueObservation?
  private var timeControlObservation: NSKeyValueObservation?
  private var waveformTask: Task<Void, Never>?
  private var didReachEnd = false
  private let knownWaveform: VoiceMessageWaveform?

  convenience init(url: URL, knownWaveform: VoiceMessageWaveform? = nil) {
    self.init(
      url: url,
      playbackCoordinator: VoiceMessagePlaybackCoordinator.shared,
      knownWaveform: knownWaveform
    )
  }

  init(
    url: URL,
    playbackCoordinator: VoiceMessagePlaybackCoordinator,
    knownWaveform: VoiceMessageWaveform? = nil
  ) {
    self.url = url
    self.playbackCoordinator = playbackCoordinator
    self.knownWaveform = knownWaveform
    loadWaveform()
  }

  /// The uploaded copy of a sent message replaces the sender's local file. The
  /// drawn waveform stays until the new file's is ready, and audio already
  /// playing finishes from the file it started with.
  func replaceMedia(with newURL: URL) {
    guard newURL != url else { return }
    url = newURL
    failure = nil
    if !isPlaying {
      discardPlayer()
    }
    loadWaveform()
  }

  private func loadWaveform() {
    waveformTask?.cancel()
    if let knownWaveform {
      if !knownWaveform.samples.isEmpty {
        waveformSamples = knownWaveform.samples
      }
      duration = knownWaveform.duration
      return
    }
    // A remote file cannot be analyzed without downloading it; its duration
    // arrives from the player once playback starts.
    guard url.isFileURL else { return }
    if let waveform = ChatMediaDerivativeStore.shared.cachedWaveform(for: url) {
      waveformSamples = waveform.samples
      duration = waveform.duration
      return
    }

    let url = url
    waveformTask = Task { [weak self] in
      let waveform = await ChatMediaDerivativeStore.shared.waveform(for: url)
      guard !Task.isCancelled, let self else { return }
      guard waveform.duration > 0 || duration == 0 else { return }
      waveformSamples = waveform.samples
      duration = waveform.duration
    }
  }

  deinit {
    waveformTask?.cancel()
    if let player, let periodicTimeObserver {
      player.removeTimeObserver(periodicTimeObserver)
    }
    if let playbackEndObserver {
      NotificationCenter.default.removeObserver(playbackEndObserver)
    }
    if let playbackFailureObserver {
      NotificationCenter.default.removeObserver(playbackFailureObserver)
    }
  }

  var progress: Double {
    guard duration > 0 else { return 0 }
    return min(max(currentTime / duration, 0), 1)
  }

  func togglePlayback() {
    if isPlaying {
      pause()
      return
    }
    if let failure {
      guard failure.canRetry else { return }
      self.failure = nil
    }

    let player = player ?? makePlayer()

    if VoiceMessagePlaybackPolicy.shouldRestart(
      currentTime: currentTime,
      duration: duration,
      didReachEnd: didReachEnd
    ) {
      player.seek(to: .zero)
      currentTime = 0
      didReachEnd = false
    }

    playbackCoordinator.activate(self)
    do {
      try ChatMediaAudioSession.activateForPlayback(mode: .spokenAudio)
      player.play()
      isPlaying = true
    } catch {
      player.pause()
      isPlaying = false
      playbackCoordinator.deactivate(self)
    }
  }

  func pause() {
    guard isPlaying else { return }
    player?.pause()
    isPlaying = false
    isLoading = false
    playbackCoordinator.deactivate(self)
    ChatMediaAudioSession.deactivate()
    discardStalePlayer()
  }

  func pauseForCompetingPlayback() {
    pause()
  }

  func seek(to progress: Double) {
    guard duration > 0 else { return }
    let clampedProgress = min(max(progress, 0), 1)
    let nextTime = duration * clampedProgress
    currentTime = nextTime
    didReachEnd = clampedProgress >= 0.999
    let player = player ?? makePlayer()
    player.seek(
      to: CMTime(seconds: nextTime, preferredTimescale: 600),
      toleranceBefore: .zero,
      toleranceAfter: .zero
    )
  }

  private func updatePlaybackTime(_ seconds: TimeInterval) {
    guard seconds.isFinite else { return }
    currentTime = max(0, seconds)

    if let itemDuration = player?.currentItem?.duration.seconds,
      itemDuration.isFinite,
      itemDuration > 0
    {
      duration = itemDuration
    }
  }

  /// The file could not be loaded or decoded: stop, say why, and drop the
  /// player so Retry starts from a fresh request.
  private func playbackDidFail(_ error: Error?) {
    let wasActive = isPlaying
    isPlaying = false
    isLoading = false
    failure =
      url.isFileURL && !FileManager.default.fileExists(atPath: url.path)
      ? .unavailable
      : VoiceMessagePlaybackFailure(error: error)
    discardPlayer()
    guard wasActive else { return }
    playbackCoordinator.deactivate(self)
    ChatMediaAudioSession.deactivate()
  }

  private func playbackDidEnd() {
    isPlaying = false
    isLoading = false
    currentTime = duration
    didReachEnd = true
    playbackCoordinator.deactivate(self)
    ChatMediaAudioSession.deactivate()
    discardStalePlayer()
  }

  private func discardStalePlayer() {
    guard playerURL != url else { return }
    discardPlayer()
  }

  private func discardPlayer() {
    if let player, let periodicTimeObserver {
      player.removeTimeObserver(periodicTimeObserver)
    }
    if let playbackEndObserver {
      NotificationCenter.default.removeObserver(playbackEndObserver)
    }
    if let playbackFailureObserver {
      NotificationCenter.default.removeObserver(playbackFailureObserver)
    }
    itemStatusObservation?.invalidate()
    timeControlObservation?.invalidate()
    player?.pause()
    player = nil
    playerURL = nil
    periodicTimeObserver = nil
    playbackEndObserver = nil
    playbackFailureObserver = nil
    itemStatusObservation = nil
    timeControlObservation = nil
  }

  private func makePlayer() -> AVPlayer {
    let player = AVPlayer(url: url)
    self.player = player
    playerURL = url
    if currentTime > 0, !didReachEnd {
      player.seek(
        to: CMTime(seconds: currentTime, preferredTimescale: 600),
        toleranceBefore: .zero,
        toleranceAfter: .zero
      )
    }

    periodicTimeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(seconds: 0.1, preferredTimescale: 600),
      queue: .main
    ) { [weak self] time in
      Task { @MainActor in
        self?.updatePlaybackTime(time.seconds)
      }
    }

    playbackEndObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemDidPlayToEndTime,
      object: player.currentItem,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in
        self?.playbackDidEnd()
      }
    }

    playbackFailureObserver = NotificationCenter.default.addObserver(
      forName: .AVPlayerItemFailedToPlayToEndTime,
      object: player.currentItem,
      queue: .main
    ) { [weak self] notification in
      let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
      Task { @MainActor in
        self?.playbackDidFail(error)
      }
    }

    itemStatusObservation = player.currentItem?.observe(\.status, options: [.new]) {
      [weak self] item, _ in
      guard item.status == .failed else { return }
      let error = item.error
      Task { @MainActor in
        self?.playbackDidFail(error)
      }
    }

    let playerID = ObjectIdentifier(player)
    timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) {
      [weak self] player, _ in
      let isWaiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
      Task { @MainActor in
        guard let self, let current = self.player, ObjectIdentifier(current) == playerID else {
          return
        }
        self.isLoading = isWaiting && self.isPlaying
      }
    }

    return player
  }
}

enum VoiceMessagePlaybackTime {
  static func string(_ duration: TimeInterval) -> String {
    guard duration.isFinite else { return "0:00" }
    let totalSeconds = max(0, Int(duration.rounded(.down)))
    return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
  }
}

struct VoiceMessageWaveform: Codable, Sendable {
  let samples: [Double]
  let duration: TimeInterval

  static let placeholderSamples = Array(repeating: 0.18, count: 44)

  static func load(from url: URL) async -> VoiceMessageWaveform {
    await Task.detached(priority: .utility) { analyze(url) }.value
  }

  static func analyze(_ url: URL) -> VoiceMessageWaveform {
    do {
      let audioFile = try AVAudioFile(forReading: url)
      let format = audioFile.processingFormat
      let totalFrames = audioFile.length
      let duration = format.sampleRate > 0
        ? TimeInterval(totalFrames) / format.sampleRate
        : 0
      let samples = try sampledAmplitudes(
        from: audioFile,
        format: format,
        totalFrames: totalFrames,
        count: placeholderSamples.count
      )
      return VoiceMessageWaveform(samples: samples, duration: duration)
    } catch {
      return VoiceMessageWaveform(samples: placeholderSamples, duration: 0)
    }
  }

  private static func sampledAmplitudes(
    from audioFile: AVAudioFile,
    format: AVAudioFormat,
    totalFrames: AVAudioFramePosition,
    count: Int
  ) throws -> [Double] {
    guard totalFrames > 0, format.channelCount > 0 else {
      return placeholderSamples
    }

    var amplitudes = [Double](repeating: 0, count: count)
    let framesPerBucket = max(1, totalFrames / AVAudioFramePosition(count))
    let sampleFrameCount = AVAudioFrameCount(min(framesPerBucket, 2_048))

    for index in 0..<count {
      let bucketStart = AVAudioFramePosition(index) * framesPerBucket
      let centeredStart = bucketStart + max(0, (framesPerBucket - AVAudioFramePosition(sampleFrameCount)) / 2)
      audioFile.framePosition = min(centeredStart, max(0, totalFrames - 1))

      guard let buffer = AVAudioPCMBuffer(
        pcmFormat: format,
        frameCapacity: sampleFrameCount
      ) else {
        continue
      }

      try audioFile.read(into: buffer, frameCount: sampleFrameCount)
      amplitudes[index] = rootMeanSquareAmplitude(buffer)
    }

    return normalized(amplitudes)
  }

  private static func rootMeanSquareAmplitude(_ buffer: AVAudioPCMBuffer) -> Double {
    guard let channelData = buffer.floatChannelData, buffer.frameLength > 0 else {
      return 0
    }

    let channelCount = Int(buffer.format.channelCount)
    let frameCount = Int(buffer.frameLength)
    var squaredSampleSum: Double = 0

    for channel in 0..<channelCount {
      let samples = channelData[channel]
      for frame in 0..<frameCount {
        let sample = Double(samples[frame])
        squaredSampleSum += sample * sample
      }
    }

    return sqrt(squaredSampleSum / Double(frameCount * channelCount))
  }

  private static func normalized(_ amplitudes: [Double]) -> [Double] {
    let sorted = amplitudes.filter { $0 > 0 }.sorted()
    guard !sorted.isEmpty else { return placeholderSamples }

    let referenceIndex = min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.9))
    let reference = max(sorted[referenceIndex], 0.000_001)

    return amplitudes.map { amplitude in
      let scaled = sqrt(min(max(amplitude / reference, 0), 1))
      return max(0.12, scaled)
    }
  }
}

private enum ChatNostrEventLinks {
  static func attributedContent(
    _ content: AttributedString,
    linkColor: Color
  ) -> AttributedString {
    var attributed = content
    let plainText = String(content.characters)

    for match in NostrEventLinks.matches(in: plainText) {
      guard let lowerBound = AttributedString.Index(match.range.lowerBound, within: attributed),
        let upperBound = AttributedString.Index(match.range.upperBound, within: attributed),
        let url = match.url
      else {
        continue
      }

      let attributedRange = lowerBound..<upperBound
      attributed[attributedRange].foregroundColor = linkColor
      attributed[attributedRange].link = url
    }

    let linkRanges = attributed.runs.compactMap { run in
      run.link == nil ? nil : run.range
    }
    for range in linkRanges {
      attributed[range].font = nil
      attributed[range].foregroundColor = linkColor
    }

    return attributed
  }

}
