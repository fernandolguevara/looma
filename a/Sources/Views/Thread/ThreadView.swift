import NostrKit
import SwiftData
import SwiftUI
import UIKit

struct ThreadView: View {
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @Environment(\.layoutDirection) private var layoutDirection
  @Environment(\.modelContext) private var modelContext

  @StateObject private var controller: ThreadController
  @StateObject private var eventPresenter = FeedEventPresenter()
  @State private var repository: NostrThreadRepository?
  @State private var draftText = ""
  @FocusState private var isComposerFocused: Bool
  @State private var isPosting = false
  @State private var publishError: String?
  @State private var failedEvent: PostEventContent?
  @State private var attachments: [ComposerAttachment] = []
  @State private var isImportingAttachments = false
  @State private var postingStatus: String?
  @State private var postTask: Task<Void, Never>?
  @State private var externalRelayAccess: ThreadExternalRelayAccess = .checking
  @State private var isAuthorizingExternalRelay = false
  @ObservedObject private var fileCloudProviders = FileCloudProviderStore.shared

  init(target: ThreadTarget) {
    _controller = StateObject(wrappedValue: ThreadController(target: target))
  }

  var body: some View {
    FeedCollectionView(
      header: headerState,
      rows: replyRows,
      footer: repliesFooter,
      rowSpacing: 16,
      contentInsets: NSDirectionalEdgeInsets(top: 12, leading: 0, bottom: 24, trailing: 0),
      headerContent: { state in
        VStack(alignment: .leading, spacing: 16) {
          VStack(alignment: .leading, spacing: 0) {
            if case .item = state.focus {
              conversationAbove(state.conversation)
            }
            focusedSection(state.focus)
          }
          Divider()
        }
        .feedCellEnvironment(cellEnvironment)
      },
      rowContent: { row in
        VStack(alignment: .leading, spacing: 16) {
          VStack(alignment: .leading, spacing: 8) {
            EventView(threadItem: row.item, layout: .threadReply)
              .frame(maxWidth: .infinity, alignment: .leading)

            if let summary = row.summary {
              ThreadReplySummaryRow(summary: summary, target: row.item.target)
            }
          }
          .backgroundPreferenceValue(ThreadReplySummaryAvatarBounds.self) { bounds in
            if let bounds {
              GeometryReader { geometry in
                ThreadReplySummaryConnector(
                  avatarStack: geometry[bounds],
                  layoutDirection: layoutDirection
                )
                .stroke(
                  Color(uiColor: .separator),
                  style: StrokeStyle(lineWidth: ReplyThreadMetrics.lineWidth, lineCap: .round)
                )
              }
              .allowsHitTesting(false)
              .accessibilityHidden(true)
            }
          }
          .padding(.horizontal, 16)
          Divider()
        }
        .feedCellEnvironment(cellEnvironment)
      },
      footerContent: { footer in
        repliesFooterView(footer)
          .feedCellEnvironment(cellEnvironment)
      },
      onNearEnd: {
        controller.loadOlderReplies()
      }
    )
    // Rows scroll beneath the navigation bar; the list insets its content by
    // the bar's safe area itself.
    .ignoresSafeArea(.container, edges: .top)
    .navigationTitle(navigationTitle)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar(.hidden, for: .tabBar)
    .safeAreaInset(edge: .bottom, spacing: 0) {
      if canShowComposer {
        replyComposer
      }
    }
    .feedEventPresentations(eventPresenter)
    .task(id: ProfileHydrationRequest(
      publicKeys: displayedProfilePublicKeys,
      allowsExternalRelayReads: profilesAllowExternalRelayReads
    )) {
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: displayedProfilePublicKeys,
        nostrData: nostrData,
        allowsExternalRelayReads: profilesAllowExternalRelayReads
      )
    }
    .task(id: externalRelayPrivacyTaskID) {
      await prepareThreadAccess()
    }
    .task(id: externalRelayFallbackTaskID) {
      await checkExternalRelayFallbackIfNeeded()
    }
    .onDisappear {
      controller.cancel()
      let hadActivePost = postTask != nil
      postTask?.cancel()
      postTask = nil
      if !hadActivePost {
        ComposerAttachmentCollection.cleanup(&attachments)
      }
    }
  }

  private var cellEnvironment: FeedCellEnvironment {
    FeedCellEnvironment(
      nostrData: nostrData,
      navigation: navigation,
      keyManager: keyManager,
      coordinator: coordinator,
      contentSafety: contentSafety,
      mediaPresenter: mediaPresenter,
      eventPresenter: eventPresenter,
      modelContext: modelContext
    )
  }

  private var headerState: ThreadHeaderState {
    ThreadHeaderState(
      focus: focusState,
      conversation: ThreadConversationState(
        ancestors: controller.ancestors,
        earlierTarget: controller.earlierTarget,
        isLoading: controller.isLoadingAncestors
      )
    )
  }

  /// Everyone the screen shows outside a full event card: the authors of the
  /// notes above and the people they mention, and the latest repliers under
  /// each reply. Cards ask for their own author and mentions; these rows only
  /// read the cache, so the screen asks for them in one batch.
  private var displayedProfilePublicKeys: [String] {
    var publicKeys: [String] = []
    if let selected = keyManager.selectedPublicKeyHex {
      publicKeys.append(selected)
    }
    if let focusedItem = controller.focusedItem {
      publicKeys.append(focusedItem.publicKey)
      publicKeys.append(contentsOf: ThreadItemPreviewText.mentionPublicKeys(in: focusedItem))
    }
    for ancestor in controller.ancestors {
      publicKeys.append(ancestor.publicKey)
      publicKeys.append(contentsOf: ThreadItemPreviewText.mentionPublicKeys(in: ancestor))
    }
    for reply in visibleReplies {
      publicKeys.append(contentsOf: controller.replySummaries[reply.id]?.participantPublicKeys ?? [])
    }
    return ProfileMetadataHydrationPlan.batches(for: publicKeys).flatMap { $0 }
  }

  private var replyRows: [ThreadReplyRow] {
    visibleReplies.map { reply in
      ThreadReplyRow(item: reply, summary: controller.replySummaries[reply.id])
    }
  }

  private var focusState: ThreadFocusState {
    if let focusedItem = controller.focusedItem {
      if contentSafety.isBlocked(focusedItem.publicKey) {
        return .blocked(publicKey: focusedItem.publicKey)
      }
      if contentSafety.isEventHidden(focusedItem.id) {
        return .hidden(eventID: focusedItem.id)
      }
      return .item(focusedItem)
    }
    if controller.isLoadingFocusedItem {
      return .loading
    }
    if controller.target.focused.eventID == nil {
      return .external(query: controller.target.focused.parentQueryValue)
    }
    switch externalRelayAccess {
    case .checking:
      return .loading
    case .authorizationRequired(let relayURLs):
      return .externalRelayAuthorization(relayURLs)
    case .allowed:
      break
    }
    return .unavailable(canRetry: controller.errorMessage != nil)
  }

  private var repliesFooter: ThreadRepliesFooter {
    guard externalRelayAccess == .allowed else { return .end }
    if visibleReplies.isEmpty {
      if controller.isLoadingInitialReplies {
        return .loadingInitial
      }
      if activeRelayURLs.isEmpty {
        return .noRelays
      }
      if let errorMessage = controller.errorMessage {
        return .failed(errorMessage)
      }
      return controller.hasReachedReplyEnd ? .noReplies : .noRepliesFound
    }
    if controller.isLoadingOlderReplies {
      return .loadingOlder
    }
    if let errorMessage = controller.errorMessage {
      return .failed(errorMessage)
    }
    return controller.canLoadOlderReplies ? .more : .end
  }

  /// The notes the focused one answers, nearest last, joined to it by a line in
  /// the avatar column. Everything stays in one flat column: depth is reached
  /// by pushing the earlier note's own thread, never by indenting.
  @ViewBuilder
  private func conversationAbove(_ conversation: ThreadConversationState) -> some View {
    if conversation.isLoading {
      ThreadAncestorSkeleton()
    } else if let earlierTarget = conversation.earlierTarget {
      ThreadEarlierRow(target: earlierTarget)
    }

    ForEach(conversation.ancestors) { ancestor in
      ThreadAncestorRow(item: ancestor)
    }
  }

  @ViewBuilder
  private func focusedSection(_ state: ThreadFocusState) -> some View {
    switch state {
    case .blocked(let publicKey):
      ContentUnavailableView {
        Label("Account Blocked", systemImage: "person.crop.circle.badge.xmark")
      } description: {
        Text("This account and its post are hidden for the active key.")
      } actions: {
        Button("Unblock") {
          unblock(publicKey)
        }
        .buttonStyle(.inlineAction)
      }
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
    case .hidden(let eventID):
      ContentUnavailableView {
        Label("Post Hidden", systemImage: "eye.slash")
      } description: {
        Text("You hid this post on this device.")
      } actions: {
        Button("Restore Post") {
          contentSafety.unhideEvent(eventID)
        }
        .buttonStyle(.inlineAction)
      }
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
    case .item(let focusedItem):
      // This screen already is the focused note's thread, so its comment
      // button writes a reply here instead of opening the same thread again.
      EventView(
        threadItem: focusedItem,
        layout: .threadFocus,
        onComment: { isComposerFocused = true }
      )
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 16)
    case .loading:
      ThreadEventSkeleton(count: 1, layout: .threadFocus)
    case .external(let query):
      externalTargetHeader(query: query)
        .padding(.horizontal, 16)
    case .externalRelayAuthorization(let relayURLs):
      Button(action: authorizeExternalRelayRead) {
        ExternalRelayApprovalCard(
          relayURLs: relayURLs,
          isAuthenticating: isAuthorizingExternalRelay
        )
        .embedCard()
      }
      .buttonStyle(.plain)
      .disabled(isAuthorizingExternalRelay)
      .padding(.horizontal, 16)
    case .unavailable(let canRetry):
      Group {
        ContentUnavailableView(
          "Post Unavailable",
          systemImage: "exclamationmark.bubble",
          description: Text("This event was not returned by your active relays.")
        )
        .frame(maxWidth: .infinity)

        if canRetry {
          Button("Try Again") {
            controller.retry()
          }
          .buttonStyle(.inlineAction)
          .frame(maxWidth: .infinity)
        }
      }
      .padding(.horizontal, 16)
    }
  }

  /// Participants' missing profiles may use their own write relays when
  /// External Relay Reads is off, or once this thread's lookup was approved.
  private var profilesAllowExternalRelayReads: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || (externalRelayAccess == .allowed && repository?.allowsExternalRelayReads == true)
  }

  private var externalRelayPrivacyTaskID: String {
    "\(controller.target.focused.canonicalKey):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthenticationForExternalRelayReads)"
  }

  private var externalRelayFallbackTaskID: String {
    "\(externalRelayPrivacyTaskID):\(controller.isLoadingFocusedItem):\(controller.focusedItem == nil)"
  }

  @MainActor
  private func prepareThreadAccess() async {
    controller.cancel()

    let requiresAuthentication = keyManager.requiresAuthenticationForExternalRelayReads
    let repository = NostrThreadRepository(
      nostrData: nostrData,
      allowsExternalRelayReads: !requiresAuthentication
    )
    self.repository = repository
    // Start with the sources allowed by this account's relay privacy setting.
    externalRelayAccess = .allowed
    controller.start(repository: repository)
  }

  @MainActor
  private func checkExternalRelayFallbackIfNeeded() async {
    guard !controller.isLoadingFocusedItem,
      controller.focusedItem == nil,
      let eventID = controller.target.focused.eventID,
      nostrData.isNetworkEnabled,
      keyManager.requiresAuthenticationForExternalRelayReads,
      repository?.allowsExternalRelayReads == false
    else { return }

    externalRelayAccess = .checking
    let focus = controller.target.focused
    let reference = NostrEventReference(
      id: eventID, relayHints: focus.relayHints, kind: focus.nostrKind, publicKey: focus.publicKey
    )
    if await NostrEventStore.shared.isExpired(reference) {
      externalRelayAccess = .allowed
      return
    }
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    guard !Task.isCancelled else { return }

    let externalRelays = EmbeddedEventLookup.externalEventRelayApproval(
      for: reference, activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer
    )
    externalRelayAccess = externalRelays.map(ThreadExternalRelayAccess.authorizationRequired) ?? .allowed
  }

  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay, let repository else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead(), self.repository === repository else { return }
      repository.allowExternalRelayReadsForCurrentScreen()
      externalRelayAccess = .allowed
      controller.start(repository: repository)
    }
  }

  @ViewBuilder
  private func repliesFooterView(_ footer: ThreadRepliesFooter) -> some View {
    switch footer {
    case .loadingInitial:
      ThreadEventSkeleton(count: 3, layout: .threadReply)
    case .noRelays:
      ContentUnavailableView(
        "No Active Relays",
        systemImage: "network.slash",
        description: Text("Enable a relay to load replies.")
      )
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
      .padding(.vertical, 28)
    case .noReplies:
      ContentUnavailableView(
        "No Replies",
        systemImage: "bubble.left",
        description: Text("Be the first to reply.")
      )
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
      .padding(.vertical, 28)
    case .noRepliesFound:
      VStack(spacing: 12) {
        ContentUnavailableView(
          "No Replies Found",
          systemImage: "bubble.left",
          description: Text("There may be older replies on your relays.")
        )

        Button("Load Older Replies") {
          controller.loadOlderReplies()
        }
        .buttonStyle(.inlineAction)
      }
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
      .padding(.vertical, 28)
    case .loadingOlder:
      ThreadEventSkeleton(count: 1, layout: .threadReply)
    case .failed(let errorMessage):
      VStack(spacing: 10) {
        Text(errorMessage)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)

        Button("Try Again") {
          controller.retry()
        }
        .buttonStyle(.inlineAction)
      }
      .frame(maxWidth: .infinity)
      .padding(.horizontal, 16)
      .padding(.vertical, 16)
    case .more:
      ThreadEventSkeleton(count: 1, layout: .threadReply)
        .opacity(0.55)
        .accessibilityHidden(true)
    case .end:
      EmptyView()
    }
  }

  private func externalTargetHeader(query: String) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Image(systemName: "link")
        .font(.title2)
        .foregroundStyle(.secondary)

      Text("Comments")
        .font(.headline)

      Text(query)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(3)
        .textSelection(.enabled)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var replyComposer: some View {
    ThreadReplyComposerBar(
      focusedItem: controller.focusedItem,
      activeAccountPublicKey: keyManager.selectedPublicKeyHex ?? keyManager.pendingPublicKey,
      draftText: $draftText,
      attachments: $attachments,
      isImportingAttachments: $isImportingAttachments,
      publishError: $publishError,
      postingStatus: postingStatus,
      canShowRetry: failedEvent != nil,
      canPost: canPost,
      isPosting: isPosting,
      isComposerFocused: $isComposerFocused,
      onRetry: retryFailedPublish,
      onSend: {
        postTask?.cancel()
        postTask = Task {
          await postReply()
        }
      }
    )
  }

  private var navigationTitle: String {
    controller.target.focused.canonicalKey == controller.target.root.canonicalKey
      ? "Post"
      : "Reply"
  }

  private var trimmedDraftText: String {
    draftText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var canPost: Bool {
    canShowComposer
      && (keyManager.selectedPublicKeyHex.map { contentSafety.canPublish(as: $0) } ?? true)
      && (!trimmedDraftText.isEmpty || !attachments.isEmpty)
      && !isPosting
      && !isImportingAttachments
  }

  private var canShowComposer: Bool {
    guard let focusedItem = controller.focusedItem else {
      return controller.target.focused.eventID == nil
    }

    return !contentSafety.isBlocked(focusedItem.publicKey)
      && !contentSafety.isEventHidden(focusedItem.id)
  }

  private var visibleReplies: [ThreadItem] {
    controller.directReplies.filter { reply in
      !contentSafety.shouldHide(
        eventID: reply.id,
        authorPublicKey: reply.publicKey
      )
    }
  }

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }

  private var replyRelayURLs: [URL] {
    ThreadPublishRelayResolver.resolve(
      localRelayAddresses: nostrData.storedRelays.activeRelayAddresses,
      target: controller.target
    )
  }

  private func unblock(_ publicKey: String) {
    guard keyManager.selectedPrivateKeyHex != nil else {
      performUnblock(publicKey, privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performUnblock(publicKey, privateKeyHex: privateKeyHex)
    }
  }

  private func performUnblock(_ publicKey: String, privateKeyHex: String?) {
    guard contentSafety.unblock(publicKey) else { return }

    NostrModerationService().reconcileAndPublishMuteList(
      mutation: .unblock(publicKey),
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: activeRelayURLs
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

  @MainActor
  private func postReply() async {
    guard canPost else { return }
    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { eventPresenter.sheet = .keyGenerator }
      return
    }
    guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .reply) else {
      return
    }
    guard !replyRelayURLs.isEmpty else {
      publishError = "Enable at least one relay before replying."
      return
    }
    let trimmedReply = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedReply.isEmpty, !TextNoteFeedPolicy.accepts(content: trimmedReply) {
      publishError = TextNoteFeedPolicy.rejectedContentMessage
      return
    }
    guard let repository else { return }

    defer { postTask = nil }

    do {
      isPosting = true
      publishError = nil
      failedEvent = nil
      let uploadedAttachments = try await uploadReplyAttachments(
        privateKeyHex: privateKeyHex
      )
      let content = composedReplyContent(with: uploadedAttachments)
      let mediaMetadata = uploadedAttachments.map(\.metadataTags)
      let strategy = ThreadProtocolStrategies.strategy(for: controller.target)
      let baseDraft = try strategy.makeReplyDraft(
        content: content,
        target: controller.target,
        parseProfileMentions: true
      )
      let draft = addingMediaMetadata(mediaMetadata, to: baseDraft)
      let event = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
      let fallbackEvent: PostEventContent?

      if draft.nips.contains(.nip27) {
        let fallbackBaseDraft = try strategy.makeReplyDraft(
          content: content,
          target: controller.target,
          parseProfileMentions: false
        )
        let fallbackDraft = addingMediaMetadata(mediaMetadata, to: fallbackBaseDraft)
        fallbackEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: fallbackDraft)
      } else {
        fallbackEvent = nil
      }

      guard let optimisticItem = ThreadItem(event: event.event, context: controller.target) else {
        throw ThreadProtocolValidationError.unsupportedTarget
      }

      controller.registerPublishedReply(optimisticItem)
      draftText = ""
      postingStatus = "Publishing"
      ComposerAttachmentCollection.cleanup(&attachments)
      publish(
        event,
        fallbackEvent: fallbackEvent,
        optimisticEventID: optimisticItem.id,
        repository: repository
      )
    } catch is CancellationError {
      ComposerAttachmentCollection.cleanup(&attachments)
      isPosting = false
      postingStatus = nil
    } catch {
      isPosting = false
      postingStatus = nil
      publishError = userFacingErrorMessage(error)
    }
  }

  @MainActor
  private func uploadReplyAttachments(
    privateKeyHex: String
  ) async throws -> [FileCloudUploadResult] {
    guard !attachments.isEmpty else { return [] }
    guard let provider = fileCloudProviders.selectedProvider else {
      throw FileCloudUploadError.noProvider
    }

    let attemptID = MediaUploadDebug.makeAttemptID()
    var results: [FileCloudUploadResult] = []
    results.reserveCapacity(attachments.count)

    for index in attachments.indices {
      if let uploaded = attachments[index].uploadResult {
        results.append(uploaded)
        continue
      }

      let attachment = attachments[index]
      guard MediaUploadPolicy.supports(attachment.kind, provider: provider) else {
        throw ComposerAttachmentError.providerDoesNotSupport(
          provider.title,
          attachment.kindLabel
        )
      }

      postingStatus = attachments.count == 1
        ? "Preparing \(attachment.kindLabel.lowercased())"
        : "Preparing \(index + 1) of \(attachments.count)"
      let prepared = try await ComposerAttachmentProcessor.prepare(
        attachment,
        fullQuality: fileCloudProviders.usesFullQualityUploads
      )

      do {
        postingStatus = attachments.count == 1
          ? "Uploading \(attachment.kindLabel.lowercased())"
          : "Uploading \(index + 1) of \(attachments.count)"
        let uploaded = try await FileCloudUploader.upload(
          prepared.uploadFile,
          using: provider,
          privateKeyHex: privateKeyHex,
          attemptID: attemptID
        )
        attachments[index].uploadResult = uploaded
        results.append(uploaded)
      } catch {
        if let disposableURL = prepared.disposableURL {
          ComposerAttachmentFileStore.remove(disposableURL)
        }
        throw error
      }

      if let disposableURL = prepared.disposableURL {
        ComposerAttachmentFileStore.remove(disposableURL)
      }
    }

    return results
  }

  private func composedReplyContent(
    with uploadedAttachments: [FileCloudUploadResult]
  ) -> String {
    let attachmentURLs = uploadedAttachments.map { $0.url.absoluteString }
    guard !trimmedDraftText.isEmpty else {
      return attachmentURLs.joined(separator: "\n")
    }
    guard !attachmentURLs.isEmpty else { return trimmedDraftText }
    return ([trimmedDraftText] + attachmentURLs).joined(separator: "\n\n")
  }

  private func addingMediaMetadata(
    _ metadata: [[[String]]],
    to draft: NostrWriteEventDraft
  ) -> NostrWriteEventDraft {
    guard !metadata.isEmpty else { return draft }
    return NostrWriteEventDraft(
      kind: draft.kind,
      tags: draft.tags + metadata.map(NIP92.imetaTag),
      content: draft.content,
      nips: draft.nips.union([.nip92])
    )
  }

  private func retryFailedPublish() {
    guard let failedEvent, let repository, !replyRelayURLs.isEmpty else { return }
    isPosting = true
    publishError = nil
    self.failedEvent = nil
    publish(
      failedEvent,
      fallbackEvent: nil,
      optimisticEventID: failedEvent.event.id,
      repository: repository
    )
  }

  private func publish(
    _ event: PostEventContent,
    fallbackEvent: PostEventContent?,
    optimisticEventID: String,
    repository: NostrThreadRepository
  ) {
    let relayURLs = replyRelayURLs
    var completedCount = 0
    var failedCount = 0
    var didPersist = false
    var firstFailure: String?

    print(
      "[ThreadPublish] SEND event=\(event.event.id.prefix(8)) kind=\(event.event.kind.integerValue) tags=\(event.event.tags.count) relays=\(relayURLs.count)"
    )

    for relayURL in relayURLs {
      event.sendToNostr(relayUrl: relayURL, contentSafety: contentSafety) { result in
        DispatchQueue.main.async {
          completedCount += 1
          switch result {
          case .success:
            print(
              "[ThreadPublish] ACCEPT event=\(event.event.id.prefix(8)) relay=\(relayURL.absoluteString)"
            )
            if !didPersist {
              didPersist = repository.persistPublishedEvent(event.event) != nil
            }
          case .failure(let error):
            failedCount += 1
            firstFailure = firstFailure ?? shortErrorMessage(error)
            print(
              "[ThreadPublish] REJECT event=\(event.event.id.prefix(8)) relay=\(relayURL.absoluteString) reason=\(shortErrorMessage(error))"
            )
          }

          guard completedCount == relayURLs.count else { return }

          if failedCount == relayURLs.count, let fallbackEvent,
            let fallbackItem = ThreadItem(event: fallbackEvent.event, context: controller.target)
          {
            controller.replacePublishedReply(eventID: optimisticEventID, with: fallbackItem)
            publish(
              fallbackEvent,
              fallbackEvent: nil,
              optimisticEventID: fallbackItem.id,
              repository: repository
            )
            return
          }

          isPosting = false
          postingStatus = nil
          if failedCount == relayURLs.count {
            failedEvent = event
            publishError = firstFailure ?? "No relay accepted this reply."
          } else if !didPersist {
            publishError = "Reply sent, but it could not be cached on this device."
          } else {
            publishError = nil
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
          }
        }
      }
    }
  }

  private func shortErrorMessage(_ error: Error) -> String {
    let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !message.isEmpty else { return "Could not send reply." }
    guard message.count > 160 else { return message }
    return "\(message.prefix(160))..."
  }

  private func userFacingErrorMessage(_ error: Error) -> String {
    if let uploadError = error as? FileCloudUploadError {
      return uploadError.userMessage
    }
    return shortErrorMessage(error)
  }
}

/// Everything the focused post's cell reads, so it is reconfigured whenever
/// one of these changes.
private enum ThreadFocusState: Equatable {
  case item(ThreadItem)
  case blocked(publicKey: String)
  case hidden(eventID: String)
  case loading
  case external(query: String)
  case externalRelayAuthorization([URL])
  case unavailable(canRetry: Bool)
}

private enum ThreadExternalRelayAccess: Equatable {
  case checking
  case allowed
  case authorizationRequired([URL])
}

/// Everything the header cell reads: the focused note and the notes above it.
private struct ThreadHeaderState: Equatable {
  let focus: ThreadFocusState
  let conversation: ThreadConversationState
}

private struct ThreadConversationState: Equatable {
  let ancestors: [ThreadItem]
  let earlierTarget: ThreadTarget?
  let isLoading: Bool
}

/// A reply and what its cell shows beneath it, so the cell is reconfigured
/// when either one changes.
private struct ThreadReplyRow: Identifiable, Equatable {
  let item: ThreadItem
  let summary: ThreadReplySummary?

  var id: String { item.id }
}

private enum ThreadRepliesFooter: Equatable {
  case loadingInitial
  case noRelays
  case noReplies
  case noRepliesFound
  case loadingOlder
  case failed(String)
  case more
  case end
}

private struct ThreadEventSkeleton: View {
  let count: Int
  var layout: EventViewLayout = .standard

  var body: some View {
    ForEach(0..<count, id: \.self) { _ in
      EventCardSkeleton(layout: layout)
        .padding(.horizontal, 16)

      Divider()
    }
  }
}

/// Sizes the row from its avatar and content, then draws the connector in
/// the remaining space in the avatar column.
struct ThreadConversationRow<Avatar: View, Content: View>: View {
  var avatarHeight: CGFloat = EventCardLayoutMetrics.avatarFrameHeight
  var bottomPadding: CGFloat = 20
  @ViewBuilder let avatar: () -> Avatar
  @ViewBuilder let content: () -> Content

  var body: some View {
    HStack(alignment: .top, spacing: EventCardLayoutMetrics.avatarContentSpacing) {
      Color.clear
        .frame(width: EventCardLayoutMetrics.avatarColumnWidth, height: avatarHeight)
        .overlay { avatar() }

      content()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .padding(.bottom, bottomPadding)
    .background(alignment: .leading) {
      Capsule()
        .fill(Color(uiColor: .separator))
        .frame(width: 2)
        .frame(maxHeight: .infinity)
        .padding(.top, avatarHeight)
        .frame(width: EventCardLayoutMetrics.avatarColumnWidth)
        .accessibilityHidden(true)
    }
    .padding(.horizontal, 16)
  }
}

/// Shared author and body preview resolution for ancestor rows and the reply composer header.
private enum ThreadItemPreviewText {
  static func mentionPublicKeys(in item: ThreadItem) -> [String] {
    Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8))
  }

  static func authorName(
    for item: ThreadItem,
    profile: RUserProfile?,
    isHidden: Bool,
    fallbackToPublicKey: Bool = false
  ) -> String {
    guard !isHidden else { return "Hidden note" }
    if let name = profile?.name, name.isValidName() {
      return name
    }
    if fallbackToPublicKey {
      return bech32_pubkey(item.publicKey)?.accordionString(index: 8)
        ?? item.publicKey.accordionString(index: 8)
    }
    return "Anonymous"
  }

  static func bodyText(
    for item: ThreadItem,
    mentionNames: [String: String],
    isHidden: Bool,
    singleLine: Bool = false
  ) -> String {
    guard !isHidden else { return "You hid this on this device." }
    guard !item.isSensitiveContent else { return "Sensitive content" }

    let presentation = EventRenderCache.shared.rendered(
      id: item.id,
      content: item.content,
      tags: item.tags
    )
    if let formatted = presentation.contentWithoutImageLinks ?? presentation.contentFormatted {
      let resolved = NostrInlineText.resolvingProfileMentions(
        in: formatted,
        displayNamesByPublicKey: mentionNames
      )
      var text = String(resolved.characters).trimmingCharacters(in: .whitespacesAndNewlines)
      if singleLine {
        text = text.components(separatedBy: .newlines)
          .map { $0.trimmingCharacters(in: .whitespaces) }
          .filter { !$0.isEmpty }
          .joined(separator: " ")
      }
      if !text.isEmpty { return text }
    }
    return fallbackMediaText(for: item)
  }

  private static func fallbackMediaText(for item: ThreadItem) -> String {
    switch item.typedContent {
    case .picture(let post):
      let title = post.title.trimmingCharacters(in: .whitespacesAndNewlines)
      return title.isEmpty ? "Picture" : title
    case .voiceMessage:
      return "Voice message"
    case .highlight(let highlight):
      return highlight.text.isEmpty ? "Highlight" : highlight.text
    case .poll(let poll):
      let question = poll.question.trimmingCharacters(in: .whitespacesAndNewlines)
      return question.isEmpty ? "Poll" : question
    case nil:
      return "Media"
    }
  }
}

private struct ThreadReplyComposerBar: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @Query private var profiles: [RUserProfile]

  let focusedItem: ThreadItem?
  let activeAccountPublicKey: String
  @Binding var draftText: String
  @Binding var attachments: [ComposerAttachment]
  @Binding var isImportingAttachments: Bool
  @Binding var publishError: String?
  let postingStatus: String?
  let canShowRetry: Bool
  let canPost: Bool
  let isPosting: Bool
  @FocusState.Binding var isComposerFocused: Bool
  let onRetry: () -> Void
  let onSend: () -> Void

  @State private var isPhotoPickerPresented = false
  @State private var isFileImporterPresented = false
  @StateObject private var voiceController = HoldToRecordVoiceController()

  init(
    focusedItem: ThreadItem?,
    activeAccountPublicKey: String,
    draftText: Binding<String>,
    attachments: Binding<[ComposerAttachment]>,
    isImportingAttachments: Binding<Bool>,
    publishError: Binding<String?>,
    postingStatus: String?,
    canShowRetry: Bool,
    canPost: Bool,
    isPosting: Bool,
    isComposerFocused: FocusState<Bool>.Binding,
    onRetry: @escaping () -> Void,
    onSend: @escaping () -> Void
  ) {
    self.focusedItem = focusedItem
    self.activeAccountPublicKey = activeAccountPublicKey
    _draftText = draftText
    _attachments = attachments
    _isImportingAttachments = isImportingAttachments
    _publishError = publishError
    self.postingStatus = postingStatus
    self.canShowRetry = canShowRetry
    self.canPost = canPost
    self.isPosting = isPosting
    _isComposerFocused = isComposerFocused
    self.onRetry = onRetry
    self.onSend = onSend

    var keys = Set([activeAccountPublicKey.lowercased()])
    if let focusedItem {
      keys.insert(focusedItem.publicKey.lowercased())
      keys.formUnion(ThreadItemPreviewText.mentionPublicKeys(in: focusedItem).map { $0.lowercased() })
    }
    _profiles = Query(
      FetchDescriptor<RUserProfile>(
        predicate: #Predicate { keys.contains($0.publicKey) }
      )
    )
  }

  private var hasComposerContent: Bool {
    !draftText.isEmpty || !attachments.isEmpty
  }

  private var viewerProfile: RUserProfile? {
    let key = activeAccountPublicKey.lowercased()
    return profiles.first { $0.publicKey == key }
  }

  private var mentionNames: [String: String] {
    Dictionary(
      profiles.map { ($0.publicKey, $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if let publishError {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text(publishError)
            .font(.caption)
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading)

          if canShowRetry {
            Button("Retry", action: onRetry)
              .buttonStyle(InlineActionButtonStyle(font: .caption))
          }
        }
      }

      if let focusedItem {
        replyingToHeader(for: focusedItem)
      }

      if let postingStatus {
        Text(postingStatus)
          .font(.caption)
          .foregroundStyle(.secondary)
          .padding(.horizontal, 4)
      }

      HStack(alignment: .bottom, spacing: 10) {
        inputContainer
          .frame(maxWidth: .infinity, alignment: .leading)

        if hasComposerContent {
          sendButton
            .transition(.scale(scale: 0.85).combined(with: .opacity))
        }
      }
      .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: hasComposerContent)
      .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: attachments.count)
    }
    .padding(.horizontal, 16)
    .padding(.top, 10)
    .padding(.bottom, 12)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
    .composerAttachmentPickers(
      attachments: $attachments,
      isImporting: $isImportingAttachments,
      isPhotoPickerPresented: $isPhotoPickerPresented,
      isFileImporterPresented: $isFileImporterPresented,
      isDisabled: isPosting || voiceController.isInteractionActive,
      onError: { publishError = $0 }
    )
    .onDisappear {
      voiceController.cancel()
    }
  }

  private func replyingToHeader(for item: ThreadItem) -> some View {
    let isHidden = contentSafety.shouldHide(eventID: item.id, authorPublicKey: item.publicKey)
    let authorProfile = profiles.first { $0.publicKey == item.publicKey.lowercased() }
    let author = ThreadItemPreviewText.authorName(
      for: item,
      profile: authorProfile,
      isHidden: isHidden,
      fallbackToPublicKey: true
    )
    let snippet = ThreadItemPreviewText.bodyText(
      for: item,
      mentionNames: mentionNames,
      isHidden: isHidden,
      singleLine: true
    )

    return VStack(alignment: .leading, spacing: 2) {
      Text("Replying to \(author)")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)

      Text(snippet)
        .font(.subheadline)
        .foregroundStyle(.primary)
        .lineLimit(1)
        .truncationMode(.tail)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
  }

  private var inputContainer: some View {
    let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    return VStack(alignment: .leading, spacing: 8) {
      if !attachments.isEmpty {
        attachmentPreviewStrip
          .padding(.top, 10)
          .padding(.horizontal, 10)
          .accessibilityLabel("Selected attachments")
      }

      HStack(spacing: 10) {
        if !hasComposerContent && !voiceController.isInteractionActive {
          AvatarView(
            publicKey: activeAccountPublicKey,
            url: viewerProfile?.avatarUrl,
            size: 28,
            animatesFallbackEyes: false
          )
          .padding(.leading, 8)
        }

        TextField(
          "",
          text: $draftText,
          prompt: voiceController.isInteractionActive ? Text(verbatim: "") : Text("Add your reply..."),
          axis: .vertical
        )
        .focused($isComposerFocused)
        .textFieldStyle(.plain)
        .textInputAutocapitalization(.sentences)
        .lineLimit(1...6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, hasComposerContent ? 14 : 0)
        .padding(.trailing, hasComposerContent ? 14 : 0)
        .padding(.vertical, 10)
        .tint(voiceController.isInteractionActive ? .clear : nil)
        .opacity(voiceController.isInteractionActive ? 0 : 1)
        .allowsHitTesting(!voiceController.isInteractionActive)
        .overlay(alignment: .leading) {
          if voiceController.isInteractionActive {
            VoiceMessageRecordingStatusBar(
              startedAt: voiceController.startedAt,
              dragOffset: voiceController.dragOffset,
              isCancelArmed: voiceController.isCancelArmed
            )
            .padding(.leading, 14)
            .allowsHitTesting(false)
          }
        }

        if !hasComposerContent {
          if isImportingAttachments {
            ProgressView()
              .controlSize(.small)
              .frame(width: 36, height: 36)
              .padding(.trailing, 8)
              .accessibilityLabel("Importing attachment")
          } else {
            HStack(spacing: 0) {
              if !voiceController.isInteractionActive {
                Button {
                  isPhotoPickerPresented = true
                } label: {
                  Image(systemName: "photo.on.rectangle")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Photo or Video")
                .disabled(isPosting || !ComposerAttachmentCollection.canAddPhotoOrVideo(to: attachments))

                Button {
                  isFileImporterPresented = true
                } label: {
                  Image(systemName: "doc")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Attach File")
                .disabled(isPosting || !attachments.isEmpty)
              }

              voiceRecordControl
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.trailing, 6)
          }
        }
      }
      .frame(minHeight: 44)
    }
    .glassEffect(.regular.interactive(), in: shape)
  }

  @ViewBuilder
  private var attachmentPreviewStrip: some View {
    if attachments.count == 1, let attachment = attachments.first, attachment.kind == .audio {
      ReplyAttachmentPreviewTile(
        attachment: attachment,
        audioControlColor: coordinator.accentColorSwitcher,
        isInteractionDisabled: isPosting,
        onRemove: {
          removeAttachment(attachment)
        }
      )
    } else {
      ScrollView(.horizontal) {
        HStack(spacing: 8) {
          ForEach(attachments) { attachment in
            ReplyAttachmentPreviewTile(
              attachment: attachment,
              audioControlColor: coordinator.accentColorSwitcher,
              isInteractionDisabled: isPosting,
              onRemove: {
                removeAttachment(attachment)
              }
            )
          }
        }
      }
      .scrollIndicators(.hidden)
    }
  }

  private var canBeginVoiceRecording: Bool {
    (keyManager.selectedPublicKeyHex.map { contentSafety.canPublish(as: $0) } ?? true)
      && !hasComposerContent
      && !isPosting
      && !isImportingAttachments
  }

  private var voiceRecordControl: some View {
    Image(systemName: voiceController.isInteractionActive ? "mic.fill" : "mic")
      .font(.system(size: 18, weight: voiceController.isInteractionActive ? .semibold : .medium))
      .foregroundStyle(
        voiceController.isRecording
          ? Color.red
          : (voiceController.isPreparing ? Color.primary : Color.secondary)
      )
      .frame(width: 34, height: 34)
      .contentShape(Rectangle())
      .gesture(voiceRecordingGesture)
      .accessibilityElement()
      .accessibilityAddTraits(.isButton)
      .accessibilityLabel(voiceController.isRecording ? "Attach Voice Recording" : "Record Voice Message")
      .accessibilityHint(
        voiceController.isRecording
          ? "Double-tap to finish and attach."
          : "Touch and hold to record. Release to attach, or slide left to cancel."
      )
      .accessibilityAction {
        if voiceController.isRecording {
          voiceController.finish(
            onError: { publishError = $0 },
            onFinish: attachRecordedVoice
          )
        } else {
          voiceController.beginPress(
            canBegin: { canBeginVoiceRecording },
            onBegin: { publishError = nil },
            onError: { publishError = $0 }
          )
        }
      }
  }

  private var voiceRecordingGesture: some Gesture {
    voiceController.dragGesture(
      canBegin: { canBeginVoiceRecording },
      onBegin: { publishError = nil },
      onError: { publishError = $0 },
      onFinish: attachRecordedVoice
    )
  }

  private func attachRecordedVoice(_ attachment: ComposerAttachment) {
    do {
      try ComposerAttachmentCollection.add(attachment, to: &attachments)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    } catch {
      publishError = error.localizedDescription
    }
  }

  private func removeAttachment(_ attachment: ComposerAttachment) {
    if attachment.kind == .audio {
      VoiceMessagePlaybackCoordinator.shared.pauseActivePlayback()
    }
    ComposerAttachmentCollection.remove(id: attachment.id, from: &attachments)
  }

  private var sendButton: some View {
    let isSendActive = canPost || isPosting
    return Button(action: onSend) {
      ZStack {
        if isPosting {
          ProgressView()
            .controlSize(.small)
            .tint(isSendActive ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
        } else {
          Image(systemName: "arrow.up")
            .font(.system(size: 18, weight: .bold))
        }
      }
      .foregroundStyle(isSendActive ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
      .frame(width: 44, height: 44)
      .background(
        isSendActive ? Color(uiColor: .label) : Color(uiColor: .secondarySystemFill),
        in: Circle()
      )
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(!canPost)
    .accessibilityLabel("Send Reply")
  }
}

private struct ReplyAttachmentPreviewTile: View {
  let attachment: ComposerAttachment
  let audioControlColor: Color
  let isInteractionDisabled: Bool
  let onRemove: () -> Void

  var body: some View {
    ZStack(alignment: .topTrailing) {
      previewContent
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
          RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }

      Button(action: onRemove) {
        Image(systemName: "xmark")
          .font(.system(size: 11, weight: .bold))
          .foregroundStyle(.white)
          .frame(width: 24, height: 24)
          .background(Color.black.opacity(0.65), in: Circle())
          .frame(width: 34, height: 34)
          .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .disabled(isInteractionDisabled)
      .accessibilityLabel("Remove \(attachment.fileName)")
    }
  }

  @ViewBuilder
  private var previewContent: some View {
    if let thumbnailData = attachment.thumbnailData,
      let image = UIImage(data: thumbnailData)
    {
      Image(uiImage: image)
        .resizable()
        .scaledToFill()
        .frame(width: 88, height: 112)
        .clipped()
    } else if attachment.kind == .audio {
      VoiceMessagePlayer(
        url: attachment.sourceURL,
        controlColor: audioControlColor
      )
      .id(attachment.id)
      .padding(.leading, 12)
      .padding(.trailing, 34)
      .padding(.vertical, 5)
      .frame(maxWidth: .infinity)
      .frame(height: 64)
      .background(Color.secondary.opacity(0.12))
    } else {
      VStack(spacing: 6) {
        Image(systemName: attachment.systemImage)
          .font(.system(size: 24, weight: .regular))
          .foregroundStyle(.secondary)

        Text(attachment.fileName)
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .multilineTextAlignment(.center)
          .padding(.horizontal, 6)
      }
      .frame(width: 88, height: 112)
      .background(Color.secondary.opacity(0.12))
    }
  }
}

/// A note above the focused one, as compact context: who wrote it and the start
/// of what they said. Opening it pushes that note's own thread, where it has the
/// full card and its actions.
private struct ThreadAncestorRow: View {
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @Query private var profiles: [RUserProfile]

  private let item: ThreadItem

  init(item: ThreadItem) {
    self.item = item
    let publicKeys = Set(
      [item.publicKey.lowercased()] + ThreadItemPreviewText.mentionPublicKeys(in: item)
    )
    _profiles = Query(
      FetchDescriptor<RUserProfile>(
        predicate: #Predicate { publicKeys.contains($0.publicKey) }
      )
    )
  }

  private var authorProfile: RUserProfile? {
    let publicKey = item.publicKey.lowercased()
    return profiles.first { $0.publicKey == publicKey }
  }

  private var mentionNames: [String: String] {
    Dictionary(
      profiles.map { ($0.publicKey, $0.name) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  var body: some View {
    Button {
      navigation.push(.thread(target: item.target))
    } label: {
      ThreadConversationRow {
        AvatarView(
          publicKey: item.publicKey,
          url: authorProfile?.avatarUrl,
          size: EventCardLayoutMetrics.avatarSize
        )
      } content: {
        VStack(alignment: .leading, spacing: 2) {
          Text(displayName)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)

          Text(preview)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .multilineTextAlignment(.leading)
        }
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .combine)
    .accessibilityHint("Opens this note's thread")
  }

  private var isHidden: Bool {
    contentSafety.shouldHide(eventID: item.id, authorPublicKey: item.publicKey)
  }

  private var displayName: String {
    ThreadItemPreviewText.authorName(for: item, profile: authorProfile, isHidden: isHidden)
  }

  private var preview: String {
    ThreadItemPreviewText.bodyText(for: item, mentionNames: mentionNames, isHidden: isHidden)
  }
}

/// Stands where the notes above are still being looked up, so the focused note
/// does not jump when they arrive.
private struct ThreadAncestorSkeleton: View {
  var body: some View {
    ThreadConversationRow {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: EventCardLayoutMetrics.avatarSize, height: EventCardLayoutMetrics.avatarSize)
    } content: {
      VStack(alignment: .leading, spacing: 10) {
        Capsule()
          .fill(SkeletonTone.strong)
          .frame(width: 132, height: 14)

        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13)
      }
      .padding(.top, 6)
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading")
  }
}

/// Leads to the note above the oldest one shown, when the conversation goes on.
private struct ThreadEarlierRow: View {
  @EnvironmentObject private var navigation: AppNavigation

  let target: ThreadTarget

  var body: some View {
    Button {
      navigation.push(.thread(target: target))
    } label: {
      ThreadConversationRow(avatarHeight: 0, bottomPadding: 0) {
        EmptyView()
      } content: {
        Text("Show Earlier Notes")
          .frame(minHeight: 44)
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.inlineAction)
    .accessibilityHint("Opens the earlier part of this conversation")
  }
}

private struct ThreadReplySummaryAvatarBounds: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil

  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = nextValue() ?? value
  }
}

/// Joins the reply's avatar to its summary in the space beside the text.
struct ThreadReplySummaryConnector: Shape {
  let avatarStack: CGRect
  let layoutDirection: LayoutDirection
  var layoutDirectionBehavior: LayoutDirectionBehavior { .fixed }

  func path(in rect: CGRect) -> Path {
    let avatar = EventCardLayoutMetrics.avatarMetrics(for: .threadReply)
    let gap: CGFloat = 5
    let isLeftToRight = layoutDirection == .leftToRight
    let start = CGPoint(
      x: isLeftToRight ? rect.minX + avatar.columnWidth / 2 : rect.maxX - avatar.columnWidth / 2,
      y: rect.minY + EventCardLayoutMetrics.cardVerticalPadding + (avatar.frameHeight + avatar.size) / 2 + gap
    )
    let end = CGPoint(
      x: isLeftToRight ? avatarStack.minX - gap : avatarStack.maxX + gap,
      y: avatarStack.midY
    )
    guard end.y > start.y else { return Path() }
    let radius = min(12, end.y - start.y, abs(end.x - start.x))
    let turn = isLeftToRight ? radius : -radius

    var path = Path()
    path.move(to: start)
    path.addLine(to: CGPoint(x: start.x, y: end.y - radius))
    path.addQuadCurve(to: CGPoint(x: start.x + turn, y: end.y), control: CGPoint(x: start.x, y: end.y))
    path.addLine(to: end)
    return path
  }
}

/// How many replies a reply already has and who wrote the latest ones, taken
/// from what is cached. It opens that reply's own thread, so the hierarchy is
/// reached by navigation instead of by nesting the cards.
private struct ThreadReplySummaryRow: View {
  private static let avatarSize: CGFloat = 22

  @EnvironmentObject private var navigation: AppNavigation
  @Query private var profiles: [RUserProfile]

  private let summary: ThreadReplySummary
  private let target: ThreadTarget

  init(summary: ThreadReplySummary, target: ThreadTarget) {
    self.summary = summary
    self.target = target
    let publicKeys = Set(summary.participantPublicKeys)
    _profiles = Query(
      FetchDescriptor<RUserProfile>(
        predicate: #Predicate { publicKeys.contains($0.publicKey) }
      )
    )
  }

  var body: some View {
    let avatar = EventCardLayoutMetrics.avatarMetrics(for: .threadReply)
    Button {
      navigation.push(.thread(target: target))
    } label: {
      HStack(spacing: 8) {
        HStack(spacing: -6) {
          ForEach(summary.participantPublicKeys, id: \.self) { publicKey in
            AvatarView(
              publicKey: publicKey,
              url: profiles.first { $0.publicKey == publicKey }?.avatarUrl,
              size: Self.avatarSize,
              animatesFallbackEyes: false
            )
            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
          }
        }
        .anchorPreference(key: ThreadReplySummaryAvatarBounds.self, value: .bounds) { $0 }

        Text(countLabel)
          .font(.footnote.weight(.semibold))

        Image(systemName: "chevron.right")
          .font(.caption2.weight(.bold))
      }
      .foregroundStyle(.tint)
      .frame(minHeight: 32, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .padding(.leading, avatar.columnWidth + avatar.contentSpacing)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(countLabel)
    .accessibilityHint("Opens the replies")
    .accessibilityAddTraits(.isButton)
  }

  private var countLabel: String {
    summary.replyCount == 1 ? "1 reply" : "\(summary.replyCount) replies"
  }
}
