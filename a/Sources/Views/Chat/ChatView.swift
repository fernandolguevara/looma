// a

import AVFoundation
import Combine
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct ChatView: View {
  let publicKey: String

  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject var navigation: AppNavigation
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var messagingInboxCoordinator: MessagingInboxCoordinator
  @EnvironmentObject private var outbox: DirectMessageOutbox
  @EnvironmentObject private var nostrData: NostrData
  @Environment(\.scenePhase) private var scenePhase
  @Query private var userProfiles: [RUserProfile]

  @State private var chatField = ""
  @State private var showKeyGenerator = false
  @State private var deliveryNotice: String?
  @State private var attachments: [ComposerAttachment] = []
  @State private var isImportingAttachments = false
  @State private var topVisibleMessageDay: Date?
  @State private var isScrollDateIndicatorVisible = false
  @State private var hasUserScrolledConversation = false
  @State private var isNearOlderBoundary = false
  @State private var composerHeight: CGFloat = 0
  @StateObject private var conversationController = DirectConversationController()
  @StateObject private var voiceController = HoldToRecordVoiceController()

  init(publicKey: String) {
    self.publicKey = publicKey

    let targetPublicKey = publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == targetPublicKey }
    )
    descriptor.fetchLimit = 1
    _userProfiles = Query(descriptor)
  }

  init(userProfile: RUserProfile) {
    self.init(publicKey: userProfile.publicKey)
  }

  var body: some View {
    Group {
      if isPeerBlocked {
        blockedConversation
      } else {
        Group {
          if currentUserPublicKey == nil || conversationController.hasLoadedInitialPage {
            conversationScrollView
              .environment(\.chatBottomInset, composerHeight)
              .ignoresSafeArea(.container, edges: .bottom)
          } else {
            ConversationLoadingSkeleton()
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .bottom, spacing: 0) {
          composer
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
      }
    }
    .navigationTitle(displayName)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.hidden, for: .tabBar)
    .toolbar {
      ToolbarItem(placement: .principal) {
        Button {
          navigation.push(.profile(publicKey: publicKey))
        } label: {
          HStack(spacing: 8) {
            AvatarView(publicKey: publicKey, url: userProfile.avatarUrl, size: 30)
            HStack(spacing: 4) {
              Text(displayName)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)

              if userProfile.verifiedNIP05 != nil {
                Image(systemName: "checkmark.seal.fill")
                  .font(.caption2.weight(.semibold))
                  .foregroundStyle(.tint)
                  .accessibilityLabel("Verified NIP-05")
              }
            }
          }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens profile")
      }
    }
    .sheet(isPresented: $showKeyGenerator) {
      NavigationStack {
        KeyGen(initialMode: keyManager.keyCreationModeForSigning)
          .environmentObject(keyManager)
      }
    }
    .task(id: conversationScopeID) {
      topVisibleMessageDay = nil
      isScrollDateIndicatorVisible = false
      hasUserScrolledConversation = false
      isNearOlderBoundary = false
      configureConversationController()
      messagingInboxCoordinator.refreshIfNeeded(for: currentUserPublicKey)
    }
    .task(id: conversationRecoveryScope) {
      guard conversationRecoveryScope.isEnabled, let currentUserPublicKey else { return }
      await messagingInboxCoordinator.recoverConversation(
        peerPublicKey: publicKey,
        for: currentUserPublicKey,
        allowsExternalRelayReads: conversationRecoveryScope.allowsExternalRelayReads
      )
    }
    .task(id: nip05VerificationTaskID) {
      await verifyPeerNIP05IfNeeded()
    }
    .onChange(of: messagingInboxCoordinator.revision(for: currentUserPublicKey)) { _, _ in
      configureConversationController()
      conversationController.refreshFromCache()
    }
    .onChange(of: outbox.revision) { _, _ in
      conversationController.refreshFromCache()
    }
    .onChange(of: conversationController.olderHistoryState) { _, state in
      guard state == .available else { return }
      loadOlderMessagesIfNeeded()
    }
    .onDisappear {
      voiceController.cancel()
      ComposerAttachmentCollection.cleanup(&attachments)
    }
  }

  @ViewBuilder
  private var conversationScrollView: some View {
    if messages.isEmpty {
      ScrollView {
        emptyState
          .frame(maxWidth: .infinity)
          .padding(.top, 80)
          .padding(.horizontal, 24)
      }
      .scrollDismissesKeyboard(.interactively)
    } else if let currentUserPublicKey {
      ZStack(alignment: .top) {
        BubblesView(
          messages: messages,
          currentUserPublicKey: currentUserPublicKey,
          peerPublicKey: publicKey,
          peerAvatarURL: userProfile.avatarUrl,
          onNostrEventLinkTap: { reference in
            navigation.push(.event(reference: reference))
          },
          onNostrProfileLinkTap: { publicKey in
            navigation.push(.profile(publicKey: publicKey))
          },
          onHashtagTap: { hashtag in
            navigation.push(.hashtag(hashtag: hashtag))
          },
          onRetryMessage: retryFailedMessage,
          onDeleteMessage: deleteFailedMessage,
          olderHistoryState: conversationController.olderHistoryState,
          onRetryOlderHistory: conversationController.loadOlder,
          onUserScroll: {
            hasUserScrolledConversation = true
            loadOlderMessagesIfNeeded()
          },
          onNearTopChange: { isNear in
            isNearOlderBoundary = isNear
            loadOlderMessagesIfNeeded()
          },
          onScrollActivityChange: { isActive in
            withAnimation(.easeOut(duration: 0.16)) {
              isScrollDateIndicatorVisible = isActive
            }
          },
          onTopVisibleMessageChange: updateTopVisibleMessageDay
        )
        // Rows scroll beneath the navigation bar; the list insets its content
        // by the bar's safe area itself.
        .ignoresSafeArea(.container, edges: .top)

        scrollDateIndicator
      }
    }
  }

  // Only the day of the topmost row is state: the indicator shows nothing finer.
  private func updateTopVisibleMessageDay(_ messageID: String?) {
    let topDate = messageID.flatMap { id in
      ChatVisibleDateResolver.topmostDate(in: messages, visibleMessageIDs: [id])
    }
    let topDay = topDate.map { Calendar.autoupdatingCurrent.startOfDay(for: $0) }
    if topVisibleMessageDay != topDay {
      topVisibleMessageDay = topDay
    }
  }

  private var userProfile: RUserProfile {
    userProfiles.first ?? RUserProfile.createEmpty(withPublicKey: publicKey)
  }

  private var displayName: String {
    if userProfile.name.isValidName() {
      return userProfile.name
    }

    return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8)
  }

  private var nip05VerificationTaskID: String {
    "\(publicKey)|\(userProfile.nip05)"
  }

  @MainActor
  private func verifyPeerNIP05IfNeeded() async {
    let identifier = userProfile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !identifier.isEmpty, NIP05.parse(identifier) != nil else { return }

    await nostrData.verifyNIP05IfNeeded(
      forPublicKey: publicKey,
      identifier: identifier
    )
  }

  private var currentUserPublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private func sender(privateKeyHex: String?) -> DirectMessageSender? {
    DirectMessageSender(privateKeyHex: privateKeyHex, relayURLs: activeRelayURLs())
  }

  private var conversationScopeID: String {
    "\(currentUserPublicKey ?? "no-key"):\(publicKey)"
  }

  private var conversationRecoveryScope: ConversationRecoveryScope {
    ConversationRecoveryScope(
      account: currentUserPublicKey,
      peer: publicKey,
      isEnabled: scenePhase == .active && nostrData.isNetworkEnabled && !isPeerBlocked,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  private struct ConversationRecoveryScope: Equatable {
    let account: String?
    let peer: String
    let isEnabled: Bool
    let allowsExternalRelayReads: Bool
  }

  private var isPeerBlocked: Bool {
    contentSafety.isBlocked(publicKey)
  }

  private var messages: [ChatMessage] {
    guard currentUserPublicKey != nil else { return [] }

    return conversationController.visibleItems
      .map {
        ChatMessage(
          id: $0.id,
          authorPublicKey: $0.senderPublicKey,
          content: $0.content,
          createdAt: $0.createdAt,
          deliveryState: deliveryState(from: $0),
          errorMessage: $0.errorMessage,
          attachment: $0.attachment,
          localAttachment: $0.localAttachment,
          rumorID: $0.rumorId,
          wrapEventIDs: $0.wrapEventIds,
          relayURLs: $0.relayURLs,
          protocolKind: $0.protocolKind,
          eventKind: $0.eventKind
        )
      }
  }

  @ViewBuilder
  private var scrollDateIndicator: some View {
    if isScrollDateIndicatorVisible, let topVisibleMessageDay {
      Text(ChatDateIndicatorFormatter.string(for: topVisibleMessageDay))
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule())
        .overlay {
          Capsule()
            .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
        }
        .padding(.top, 8)
        .transition(.opacity.combined(with: .scale(scale: 0.94)))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
  }

  private func loadOlderMessagesIfNeeded() {
    guard hasUserScrolledConversation,
      isNearOlderBoundary,
      conversationController.canLoadOlder
    else {
      return
    }

    conversationController.loadOlder()
  }

  @ViewBuilder
  private var emptyState: some View {
    switch conversationController.olderHistoryState {
    case .loading:
      VStack(spacing: 14) {
        ProgressView()
        Text("Looking for Earlier Messages")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .accessibilityElement(children: .combine)
    case .failed:
      VStack(spacing: 14) {
        Image(systemName: "exclamationmark.icloud")
          .font(.system(size: 42, weight: .regular))
          .foregroundStyle(.secondary)

        Text("Couldn't Reach Your Relays")
          .font(.title3.weight(.semibold))

        Button("Try Again", action: conversationController.loadOlder)
          .buttonStyle(.inlineAction)
      }
    case .available, .reachedStart:
      VStack(spacing: 14) {
        Image(systemName: "lock.shield")
          .font(.system(size: 42, weight: .regular))
          .foregroundColor(.secondary)

        Text("No Messages")
          .font(.title3.weight(.semibold))

        Text("Encrypted direct messages will appear here for the active key.")
          .font(.subheadline)
          .foregroundColor(.secondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 280)
      }
    }
  }

  // The composer keeps the same view structure while recording: the text field
  // stays mounted and visible so it keeps first responder status (an
  // opacity-zero or hidden field is unfocusable and would drop the keyboard),
  // and the trailing control keeps its identity so the microphone gesture
  // receives its release.
  private var composer: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let currentUserPublicKey, !contentSafety.canPublish(as: currentUserPublicKey) {
        Label(AppPublicationError.accountRestricted.localizedDescription, systemImage: "hand.raised")
          .font(.footnote)
      }
      if let deliveryNotice {
        Label(deliveryNotice, systemImage: "info.circle")
          .font(.footnote)
          .foregroundColor(.secondary)
          .labelStyle(.titleAndIcon)
          .padding(.horizontal, 4)
      }

      if !attachments.isEmpty {
        ComposerAttachmentStrip(
          attachments: $attachments,
          isInteractionDisabled: false,
          onRemove: { id in
            ComposerAttachmentCollection.remove(id: id, from: &attachments)
          }
        )
      }

      GlassEffectContainer(spacing: 10) {
        HStack(alignment: .bottom, spacing: 10) {
          ComposerAttachmentPickerButton(
            attachments: $attachments,
            isImporting: $isImportingAttachments,
            labelStyle: .plus,
            isDisabled: isVoiceInteractionActive,
            onError: { deliveryNotice = $0 }
          )

          messageInput
          composerActionControl
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
  }

  private var messageInput: some View {
    TextField(
      "Message",
      text: $chatField,
      prompt: isVoiceInteractionActive ? Text(verbatim: "") : nil,
      axis: .vertical
    )
    .textFieldStyle(.plain)
    .lineLimit(1...5)
    .tint(isVoiceInteractionActive ? .clear : nil)
    .overlay {
      if isVoiceInteractionActive {
        VoiceMessageRecordingStatusBar(
          startedAt: voiceController.startedAt,
          dragOffset: voiceController.dragOffset,
          isCancelArmed: voiceController.isCancelArmed
        )
        .contentShape(Rectangle())
      }
    }
    .padding(.horizontal, 14)
    .padding(.vertical, 10)
    .frame(maxWidth: .infinity, minHeight: 44)
    .glassEffect(.regular.interactive(), in: Capsule())
  }

  @ViewBuilder
  private var composerActionControl: some View {
    if isImportingAttachments {
      ProgressView()
        .controlSize(.small)
        .frame(width: 44, height: 44)
        .glassEffect(.regular, in: Circle())
        .accessibilityLabel("Importing attachment")
    } else if hasComposerContent, !isVoiceInteractionActive {
      Button(action: sendMessage) {
        Image(systemName: "arrow.up")
          .font(.system(size: 20, weight: .bold))
          .frame(width: 44, height: 44)
          .contentShape(Circle())
      }
      .buttonStyle(.plain)
      .glassEffect(.regular.interactive(), in: Circle())
      .disabled(!canSend)
      .opacity(canSend ? 1 : 0.35)
      .accessibilityLabel("Send")
    } else {
      voiceRecordControl
    }
  }

  private var voiceRecordControl: some View {
    Image(systemName: "mic.fill")
      .font(.system(size: 20, weight: .semibold))
      .foregroundStyle(voiceController.isRecording ? Color.red : Color.primary)
      .frame(width: 44, height: 44)
      .contentShape(Circle())
      .glassEffect(.regular.interactive(), in: Circle())
      .gesture(voiceRecordingGesture)
      .accessibilityElement()
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(voiceController.isRecording ? "Send Voice Message" : "Record Voice Message")
      .accessibilityHint(
        voiceController.isRecording
          ? "Double-tap to finish and send."
          : "Touch and hold to record. Release to send, or slide left to cancel."
      )
      .accessibilityAction {
        if voiceController.isRecording {
          voiceController.finish(
            onError: { deliveryNotice = $0 },
            onFinish: handleRecordedVoiceAttachment
          )
        } else {
          voiceController.beginPress(
            canBegin: { canBeginVoiceRecording },
            onBegin: { deliveryNotice = nil },
            onError: { deliveryNotice = $0 }
          )
        }
      }
  }

  private var voiceRecordingGesture: some Gesture {
    voiceController.dragGesture(
      canBegin: { canBeginVoiceRecording },
      onBegin: { deliveryNotice = nil },
      onError: { deliveryNotice = $0 },
      onFinish: handleRecordedVoiceAttachment
    )
  }

  private var hasComposerContent: Bool {
    !trimmedMessage.isEmpty || !attachments.isEmpty
  }

  private var isVoiceInteractionActive: Bool {
    voiceController.isInteractionActive
  }

  private var canBeginVoiceRecording: Bool {
    (currentUserPublicKey.map { contentSafety.canPublish(as: $0) } ?? true)
      && !hasComposerContent
      && !isImportingAttachments
  }

  private var canSend: Bool {
    !isPeerBlocked
      && (currentUserPublicKey.map { contentSafety.canPublish(as: $0) } ?? true)
      && hasComposerContent
      && !isImportingAttachments
  }

  private var blockedConversation: some View {
    ContentUnavailableView {
      Label("Account Blocked", systemImage: "person.crop.circle.badge.xmark")
    } description: {
      Text("Messages from this account are hidden for the active key.")
    } actions: {
      Button("Unblock") {
        unblockPeer()
      }
      .buttonStyle(.inlineAction)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var trimmedMessage: String {
    chatField.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Voice recording

  @MainActor
  private func handleRecordedVoiceAttachment(_ attachment: ComposerAttachment) {
    guard keyManager.selectedPrivateKeyHex != nil else {
      ComposerAttachmentFileStore.remove(attachment.sourceURL)
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newMessage),
        let authorizedSender = sender(privateKeyHex: privateKeyHex)
      else {
        ComposerAttachmentFileStore.remove(attachment.sourceURL)
        return
      }

      do {
        try outbox.sendAttachments([attachment], to: publicKey, from: authorizedSender)
        deliveryNotice = nil
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
      } catch {
        ComposerAttachmentFileStore.remove(attachment.sourceURL)
        deliveryNotice = DirectMessageOutbox.userFacingMessage(for: error)
      }
    }
  }

  // MARK: - Sending

  /// Hands the composer content to the outbox and clears the composer right
  /// away. Delivery progress and failures are shown on each bubble, so the
  /// composer never waits on the network.
  @MainActor
  private func sendMessage() {
    guard canSend else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newMessage),
        let authorizedSender = sender(privateKeyHex: privateKeyHex),
        canSend
      else {
        return
      }
      sendMessage(from: authorizedSender)
    }
  }

  @MainActor
  private func sendMessage(from sender: DirectMessageSender) {
    let content = trimmedMessage
    let pendingAttachments = attachments
    deliveryNotice = nil

    if !content.isEmpty {
      do {
        try outbox.sendText(content, to: publicKey, from: sender)
        chatField = ""
      } catch {
        deliveryNotice = DirectMessageOutbox.userFacingMessage(for: error)
        return
      }
    }

    if !pendingAttachments.isEmpty {
      do {
        try outbox.sendAttachments(pendingAttachments, to: publicKey, from: sender)
        attachments.removeAll(keepingCapacity: false)
      } catch {
        deliveryNotice = DirectMessageOutbox.userFacingMessage(for: error)
        return
      }
    }

    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }

  @MainActor
  private func retryFailedMessage(_ failedMessage: ChatMessage) {
    guard failedMessage.deliveryState == .failed else {
      return
    }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newMessage),
        let authorizedSender = sender(privateKeyHex: privateKeyHex),
        failedMessage.authorPublicKey == authorizedSender.publicKey
      else {
        return
      }

      deliveryNotice = nil
      outbox.retry(messageID: failedMessage.id, from: authorizedSender)
    }
  }

  @MainActor
  private func deleteFailedMessage(_ failedMessage: ChatMessage) {
    guard failedMessage.deliveryState == .failed else { return }

    do {
      try outbox.deleteFailedMessage(id: failedMessage.id)
      deliveryNotice = nil
    } catch {
      deliveryNotice = "The message could not be deleted."
    }
  }

  private func activeRelayURLs() -> [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }

  private func unblockPeer() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      performUnblockPeer(privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performUnblockPeer(privateKeyHex: privateKeyHex)
    }
  }

  private func performUnblockPeer(privateKeyHex: String?) {
    guard contentSafety.unblock(publicKey) else { return }

    NostrModerationService().reconcileAndPublishMuteList(
      mutation: .unblock(publicKey),
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    ) { result in
      switch result {
      case .completed(let acceptedRelayCount, _):
        EfimerousManager.shared.showMessage(
          acceptedRelayCount > 0 ? "Account unblocked" : "Unblocked on this device"
        )
      case .notAttempted, .couldNotCreateEvent, .remoteMuteListUnavailable:
        EfimerousManager.shared.showMessage("Unblocked on this device")
      }
    }
  }

  private func deliveryState(from directMessage: DirectMessageItem) -> ChatMessageDeliveryState {
    switch directMessage.deliveryState {
    case "pending", DirectMessageDeliveryStatus.sending:
      return .pending
    case DirectMessageDeliveryStatus.failed:
      return .failed
    default:
      return .sent
    }
  }

  private func configureConversationController() {
    guard let currentUserPublicKey else {
      conversationController.reset()
      return
    }

    let inboxCoordinator = messagingInboxCoordinator
    conversationController.configure(
      modelContainer: nostrData.modelContainer,
      activePublicKey: currentUserPublicKey,
      peerPublicKey: publicKey,
      historyBackfill: {
        await inboxCoordinator.loadOlderHistory(for: currentUserPublicKey)
      }
    )
  }
}

private struct ConversationLoadingSkeleton: View {
  private let rows: [(outgoing: Bool, widths: [CGFloat])] = [
    (false, [168, 104]),
    (true, [136]),
    (false, [188, 92]),
    (true, [152, 120]),
    (false, [112]),
  ]

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)

      VStack(spacing: 8) {
        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
          ConversationBubbleSkeleton(isOutgoing: row.outgoing, lineWidths: row.widths)
        }
      }
      .padding(.horizontal, ChatBubbleRow.horizontalInset)
      .padding(.bottom, 8)
      .skeletonShimmer()
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading conversation")
  }
}

private struct ConversationBubbleSkeleton: View {
  let isOutgoing: Bool
  let lineWidths: [CGFloat]

  var body: some View {
    HStack(alignment: .bottom, spacing: 8) {
      if !isOutgoing {
        Circle()
          .fill(SkeletonTone.strong)
          .frame(width: 30, height: 30)
      }

      VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 6) {
        ForEach(Array(lineWidths.enumerated()), id: \.offset) { index, width in
          Capsule()
            .fill(index == lineWidths.count - 1 ? SkeletonTone.medium : SkeletonTone.strong)
            .frame(width: width, height: 12)
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 14)
      .background(
        SkeletonTone.soft,
        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
      )
    }
    .frame(maxWidth: .infinity, alignment: isOutgoing ? .trailing : .leading)
    .accessibilityHidden(true)
  }
}

struct ChatView_Previews: PreviewProvider {
  static var previews: some View {
    let safety = ContentSafetyStore()
    NavigationStack {
      ChatView(userProfile: RUserProfile.preview)
        .environmentObject(KeyManager())
        .environmentObject(safety)
        .environmentObject(NostrData.shared)
        .environmentObject(
          MessagingInboxCoordinator(modelContainer: NostrData.shared.modelContainer)
        )
        .environmentObject(
          DirectMessageOutbox(modelContainer: NostrData.shared.modelContainer, contentSafety: safety)
        )
        .modelContainer(NostrData.shared.modelContainer)
    }
  }
}

enum VoiceMessageRecordingPolicy {
  static let cancellationDistance: CGFloat = 72

  static func shouldCancel(horizontalTranslation: CGFloat) -> Bool {
    horizontalTranslation <= -cancellationDistance
  }

  static func durationString(_ duration: TimeInterval) -> String {
    let totalSeconds = max(0, Int(duration.rounded(.down)))
    return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
  }
}

/// Shared recording status row showing the live timer and slide-to-cancel hint.
struct VoiceMessageRecordingStatusBar: View {
  let startedAt: Date?
  let dragOffset: CGFloat
  let isCancelArmed: Bool

  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: "mic.fill")
        .foregroundStyle(isCancelArmed ? Color.secondary : Color.red)

      if let startedAt {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
          Text(
            VoiceMessageRecordingPolicy.durationString(
              context.date.timeIntervalSince(startedAt)
            )
          )
          .monospacedDigit()
        }
      } else {
        ProgressView()
          .controlSize(.small)
          .accessibilityLabel("Preparing microphone")
      }

      Spacer(minLength: 4)

      Label(
        isCancelArmed ? "Release to cancel" : "Slide left to cancel",
        systemImage: "chevron.left"
      )
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .offset(x: max(-12, dragOffset * 0.15))
    }
    .frame(maxWidth: .infinity)
  }
}

/// Shared press-and-hold + slide-to-cancel voice recording controller.
@MainActor
final class HoldToRecordVoiceController: ObservableObject {
  @Published private(set) var isPreparing = false
  @Published private(set) var dragOffset: CGFloat = 0
  @Published private(set) var isCancelArmed = false

  let recorder = VoiceMessageRecorder()

  private var pressID: UUID?
  private var startTask: Task<Void, Never>?
  private var recorderObserver: AnyCancellable?

  init() {
    recorderObserver = recorder.objectWillChange.sink { [weak self] _ in
      self?.objectWillChange.send()
    }
  }

  var isRecording: Bool { recorder.isRecording }
  var startedAt: Date? { recorder.startedAt }
  var isInteractionActive: Bool { isPreparing || recorder.isRecording }

  func dragGesture(
    canBegin: @escaping () -> Bool,
    onBegin: @escaping () -> Void = {},
    onError: @escaping (String) -> Void,
    onFinish: @escaping (ComposerAttachment) -> Void
  ) -> some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { [weak self] value in
        guard let self else { return }
        beginPress(canBegin: canBegin, onBegin: onBegin, onError: onError)
        updateDrag(value.translation.width)
      }
      .onEnded { [weak self] value in
        self?.endPress(
          horizontalTranslation: value.translation.width,
          onError: onError,
          onFinish: onFinish
        )
      }
  }

  func beginPress(
    canBegin: () -> Bool,
    onBegin: () -> Void = {},
    onError: @escaping (String) -> Void
  ) {
    guard pressID == nil, canBegin() else { return }

    let currentPressID = UUID()
    pressID = currentPressID
    isPreparing = true
    onBegin()

    startTask?.cancel()
    startTask = Task { @MainActor [weak self] in
      guard let self else { return }
      defer {
        if pressID == currentPressID {
          isPreparing = false
        }
      }

      do {
        try await recorder.start()
        try Task.checkCancellation()

        guard pressID == currentPressID else {
          recorder.cancel()
          return
        }

        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
      } catch is CancellationError {
        recorder.cancel()
      } catch {
        guard pressID == currentPressID else { return }
        pressID = nil
        onError(Self.userFacingMessage(for: error))
        recorder.cancel()
      }
    }
  }

  func updateDrag(_ horizontalTranslation: CGFloat) {
    guard pressID != nil else { return }
    dragOffset = min(0, max(-120, horizontalTranslation))
    let shouldArmCancellation = VoiceMessageRecordingPolicy.shouldCancel(
      horizontalTranslation: horizontalTranslation
    )

    guard shouldArmCancellation != isCancelArmed else { return }
    isCancelArmed = shouldArmCancellation
    UISelectionFeedbackGenerator().selectionChanged()
  }

  func endPress(
    horizontalTranslation: CGFloat,
    onError: @escaping (String) -> Void,
    onFinish: @escaping (ComposerAttachment) -> Void
  ) {
    let hadActivePress = pressID != nil
    let shouldCancel = VoiceMessageRecordingPolicy.shouldCancel(
      horizontalTranslation: horizontalTranslation
    )
    pressID = nil
    startTask?.cancel()
    startTask = nil
    isPreparing = false
    resetDragState()

    guard recorder.isRecording else {
      recorder.cancel()
      if hadActivePress {
        onError("Touch and hold the microphone to record a voice message.")
      }
      return
    }

    if shouldCancel {
      recorder.cancel()
      UINotificationFeedbackGenerator().notificationOccurred(.warning)
    } else {
      finish(onError: onError, onFinish: onFinish)
    }
  }

  func finish(
    onError: @escaping (String) -> Void,
    onFinish: @escaping (ComposerAttachment) -> Void
  ) {
    pressID = nil
    startTask?.cancel()
    startTask = nil
    isPreparing = false
    resetDragState()

    do {
      let attachment = try recorder.finish()
      onFinish(attachment)
    } catch {
      onError(Self.userFacingMessage(for: error))
      recorder.cancel()
    }
  }

  func cancel() {
    pressID = nil
    startTask?.cancel()
    startTask = nil
    isPreparing = false
    resetDragState()
    recorder.cancel()
  }

  private func resetDragState() {
    dragOffset = 0
    isCancelArmed = false
  }

  private static func userFacingMessage(for error: Error) -> String {
    if let localizedError = error as? LocalizedError,
      let description = localizedError.errorDescription
    {
      return description
    }
    return "The voice message could not be recorded."
  }
}

enum VoiceMessageRecordingError: LocalizedError {
  case microphonePermissionDenied
  case microphoneUnavailable
  case couldNotStart
  case noRecording

  var errorDescription: String? {
    switch self {
    case .microphonePermissionDenied:
      return "Microphone access is required to record a voice message."
    case .microphoneUnavailable:
      return "No microphone is available. Check the device audio input and try again."
    case .couldNotStart:
      return "The microphone could not start recording."
    case .noRecording:
      return "No voice message was recorded."
    }
  }
}

@MainActor
final class VoiceMessageRecorder: ObservableObject {
  @Published private(set) var startedAt: Date?

  private var recorder: AVAudioRecorder?
  private var sourceURL: URL?

  var isRecording: Bool {
    recorder?.isRecording == true
  }

  func start() async throws {
    guard !isRecording else { return }
    guard await requestMicrophonePermission() else {
      throw VoiceMessageRecordingError.microphonePermissionDenied
    }

    try Task.checkCancellation()

    let outputURL = try ComposerAttachmentFileStore.outputURL(fileName: "Voice Message.m4a")
    do {
      VoiceMessagePlaybackCoordinator.shared.pauseActivePlayback()
      let recorder = try startRecorder(at: outputURL)

      self.recorder = recorder
      sourceURL = outputURL
      startedAt = Date()
    } catch {
      ComposerAttachmentFileStore.remove(outputURL)
      deactivateAudioSession()
      throw error
    }
  }

  private func startRecorder(at outputURL: URL) throws -> AVAudioRecorder {
    for attempt in 0..<2 {
      if attempt > 0 {
        deactivateAudioSession()
        ComposerAttachmentFileStore.remove(outputURL)
      }

      do {
        try ChatMediaAudioSession.activateForRecording()
      } catch ChatMediaAudioSessionError.inputUnavailable {
        throw VoiceMessageRecordingError.microphoneUnavailable
      }

      let recorder = try AVAudioRecorder(
        url: outputURL,
        settings: [
          AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
          AVSampleRateKey: 44_100,
          AVNumberOfChannelsKey: 1,
          AVEncoderBitRateKey: 64_000,
          AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
      )
      if recorder.prepareToRecord(), recorder.record() {
        return recorder
      }
    }

    throw VoiceMessageRecordingError.couldNotStart
  }

  func finish() throws -> ComposerAttachment {
    guard let recorder, let sourceURL else {
      throw VoiceMessageRecordingError.noRecording
    }

    recorder.stop()
    resetRecorderState()

    do {
      return try ComposerAttachment(
        sourceURL: sourceURL,
        suggestedContentType: .mpeg4Audio
      )
    } catch {
      ComposerAttachmentFileStore.remove(sourceURL)
      throw error
    }
  }

  func cancel() {
    recorder?.stop()
    if let sourceURL {
      ComposerAttachmentFileStore.remove(sourceURL)
    }
    resetRecorderState()
  }

  private func resetRecorderState() {
    recorder = nil
    sourceURL = nil
    startedAt = nil
    deactivateAudioSession()
  }

  private func deactivateAudioSession() {
    try? AVAudioSession.sharedInstance().setActive(
      false,
      options: .notifyOthersOnDeactivation
    )
  }

  private func requestMicrophonePermission() async -> Bool {
    switch AVAudioApplication.shared.recordPermission {
    case .granted:
      return true
    case .denied:
      return false
    case .undetermined:
      return await withCheckedContinuation { continuation in
        AVAudioApplication.requestRecordPermission { granted in
          continuation.resume(returning: granted)
        }
      }
    @unknown default:
      return false
    }
  }
}
