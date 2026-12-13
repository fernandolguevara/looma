// a

import AVFoundation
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
  @State private var voicePressID: UUID?
  @State private var voiceStartTask: Task<Void, Never>?
  @State private var isPreparingVoiceRecording = false
  @State private var voiceDragOffset: CGFloat = 0
  @State private var isVoiceCancelArmed = false
  @StateObject private var conversationController = DirectConversationController()
  @StateObject private var voiceRecorder = VoiceMessageRecorder()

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
        VStack(spacing: 0) {
          Group {
            if currentUserPublicKey == nil || conversationController.hasLoadedInitialPage {
              conversationScrollView
            } else {
              ConversationLoadingSkeleton()
            }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(Color(.systemGroupedBackground))

          composer
            .frame(maxWidth: .infinity)
            .background(Color(.systemBackground))
        }
      }
    }
    .navigationTitle(displayName)
    .navigationBarTitleDisplayMode(.inline)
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
      cancelVoiceRecording()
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
          .buttonStyle(.bordered)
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
        voiceRecordingStatus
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

  private var voiceRecordingStatus: some View {
    HStack(spacing: 10) {
      Image(systemName: "mic.fill")
        .foregroundStyle(isVoiceCancelArmed ? Color.secondary : Color.red)

      if let startedAt = voiceRecorder.startedAt {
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
        isVoiceCancelArmed ? "Release to cancel" : "Slide left to cancel",
        systemImage: "chevron.left"
      )
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .lineLimit(1)
      .offset(x: max(-12, voiceDragOffset * 0.15))
    }
    .frame(maxWidth: .infinity)
  }

  private var voiceRecordControl: some View {
    Image(systemName: "mic.fill")
      .font(.system(size: 20, weight: .semibold))
      .foregroundStyle(voiceRecorder.isRecording ? Color.red : Color.primary)
      .frame(width: 44, height: 44)
      .contentShape(Circle())
      .glassEffect(.regular.interactive(), in: Circle())
      .gesture(voiceRecordingGesture)
      .accessibilityElement()
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(voiceRecorder.isRecording ? "Send Voice Message" : "Record Voice Message")
      .accessibilityHint(
        voiceRecorder.isRecording
          ? "Double-tap to finish and send."
          : "Touch and hold to record. Release to send, or slide left to cancel."
      )
      .accessibilityAction {
        if voiceRecorder.isRecording {
          finishVoiceRecordingAndSend()
        } else {
          beginVoiceRecordingPress()
        }
      }
  }

  private var voiceRecordingGesture: some Gesture {
    DragGesture(minimumDistance: 0)
      .onChanged { value in
        beginVoiceRecordingPress()
        updateVoiceRecordingDrag(value.translation.width)
      }
      .onEnded { value in
        endVoiceRecordingPress(horizontalTranslation: value.translation.width)
      }
  }

  private var hasComposerContent: Bool {
    !trimmedMessage.isEmpty || !attachments.isEmpty
  }

  private var isVoiceInteractionActive: Bool {
    isPreparingVoiceRecording || voiceRecorder.isRecording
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
      .buttonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var trimmedMessage: String {
    chatField.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Voice recording

  @MainActor
  private func beginVoiceRecordingPress() {
    guard voicePressID == nil,
      (currentUserPublicKey.map { contentSafety.canPublish(as: $0) } ?? true),
      !hasComposerContent,
      !isImportingAttachments
    else {
      return
    }

    let pressID = UUID()
    voicePressID = pressID
    isPreparingVoiceRecording = true
    deliveryNotice = nil

    voiceStartTask?.cancel()
    voiceStartTask = Task { @MainActor in
      defer {
        if voicePressID == pressID {
          isPreparingVoiceRecording = false
        }
      }

      do {
        try await voiceRecorder.start()
        try Task.checkCancellation()

        guard voicePressID == pressID else {
          voiceRecorder.cancel()
          return
        }

        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
      } catch is CancellationError {
        voiceRecorder.cancel()
      } catch {
        guard voicePressID == pressID else { return }
        voicePressID = nil
        deliveryNotice = userFacingVoiceRecordingMessage(for: error)
        voiceRecorder.cancel()
      }
    }
  }

  @MainActor
  private func updateVoiceRecordingDrag(_ horizontalTranslation: CGFloat) {
    voiceDragOffset = min(0, max(-120, horizontalTranslation))
    let shouldArmCancellation = VoiceMessageRecordingPolicy.shouldCancel(
      horizontalTranslation: horizontalTranslation
    )

    guard shouldArmCancellation != isVoiceCancelArmed else { return }
    isVoiceCancelArmed = shouldArmCancellation
    UISelectionFeedbackGenerator().selectionChanged()
  }

  @MainActor
  private func endVoiceRecordingPress(horizontalTranslation: CGFloat) {
    let hadActivePress = voicePressID != nil
    let shouldCancel = VoiceMessageRecordingPolicy.shouldCancel(
      horizontalTranslation: horizontalTranslation
    )
    voicePressID = nil
    voiceStartTask?.cancel()
    voiceStartTask = nil
    isPreparingVoiceRecording = false
    resetVoiceDragState()

    guard voiceRecorder.isRecording else {
      voiceRecorder.cancel()
      if hadActivePress {
        deliveryNotice = "Touch and hold the microphone to record a voice message."
      }
      return
    }

    if shouldCancel {
      voiceRecorder.cancel()
      UINotificationFeedbackGenerator().notificationOccurred(.warning)
    } else {
      finishVoiceRecordingAndSend()
    }
  }

  @MainActor
  private func finishVoiceRecordingAndSend() {
    voicePressID = nil
    voiceStartTask?.cancel()
    voiceStartTask = nil
    isPreparingVoiceRecording = false
    resetVoiceDragState()

    let attachment: ComposerAttachment
    do {
      attachment = try voiceRecorder.finish()
    } catch {
      deliveryNotice = userFacingVoiceRecordingMessage(for: error)
      voiceRecorder.cancel()
      return
    }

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

  @MainActor
  private func cancelVoiceRecording() {
    voicePressID = nil
    voiceStartTask?.cancel()
    voiceStartTask = nil
    isPreparingVoiceRecording = false
    resetVoiceDragState()
    voiceRecorder.cancel()
  }

  private func resetVoiceDragState() {
    voiceDragOffset = 0
    isVoiceCancelArmed = false
  }

  private func userFacingVoiceRecordingMessage(for error: Error) -> String {
    if let localizedError = error as? LocalizedError,
      let description = localizedError.errorDescription
    {
      return description
    }
    return "The voice message could not be recorded."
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

private enum VoiceMessageRecordingError: LocalizedError {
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
private final class VoiceMessageRecorder: ObservableObject {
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
