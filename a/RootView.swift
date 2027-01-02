// a

import SwiftData
import SwiftUI
import UIKit

enum AppAccessState: Equatable {
  case onboarding(needsRelay: Bool, needsIdentity: Bool)
  case readyReadOnly
  case readySigned

  static func resolve(
    hasActiveRelay: Bool,
    hasSelectedIdentity: Bool,
    canSign: Bool
  ) -> AppAccessState {
    if !hasSelectedIdentity {
      return .onboarding(
        needsRelay: !hasActiveRelay,
        needsIdentity: true
      )
    }

    // A known identity with no relays is a valid account state. Home explains
    // that no posts can load and links to Relay Manager; it must not reopen the
    // first-run Welcome flow after an account switch or an intentional delete.
    return canSign ? .readySigned : .readyReadOnly
  }

  var requiresSetup: Bool {
    if case .onboarding = self {
      return true
    }
    return false
  }

  var needsRelay: Bool {
    guard case .onboarding(let needsRelay, _) = self else { return false }
    return needsRelay
  }

  var needsIdentity: Bool {
    guard case .onboarding(_, let needsIdentity) = self else { return false }
    return needsIdentity
  }

  var allowsPrimaryChrome: Bool {
    !requiresSetup
  }

  static func shouldResetNavigation(
    from previousState: AppAccessState,
    to newState: AppAccessState
  ) -> Bool {
    !previousState.requiresSetup && newState.requiresSetup
  }

  var debugName: String {
    switch self {
    case .onboarding(let needsRelay, let needsIdentity):
      return "onboarding(relay=\(needsRelay),identity=\(needsIdentity))"
    case .readyReadOnly:
      return "ready-read-only"
    case .readySigned:
      return "ready-signed"
    }
  }
}

// MARK: - Root View

struct RootView: View {

  // MARK: - Properties

  @State private var regularSelection: SelectedView? = .home
  @State private var selectedTab: PrimaryTab = .home
  @StateObject var navigation = AppNavigation()
  @StateObject private var activityNavigation = AppNavigation()
  @StateObject private var messagesNavigation = AppNavigation()
  @StateObject private var profileNavigation = AppNavigation()
  @StateObject private var searchNavigation = AppNavigation()
  @StateObject var coordinator: Coordinator = Coordinator()
  @StateObject var keyManager: KeyManager = KeyManager()
  @StateObject private var contentSafety: ContentSafetyStore
  @StateObject private var moderation = ModerationStore()
  @StateObject private var mediaPresenter = EventMediaPresenter()
  @StateObject private var foregroundActivityNotifications =
    ForegroundActivityNotificationCenter()
  @StateObject private var messagingInboxCoordinator = MessagingInboxCoordinator(
    modelContainer: NostrData.shared.modelContainer
  )
  @StateObject private var directMessageOutbox: DirectMessageOutbox
  @ObservedObject private var storedRelays = NostrData.shared.storedRelays
  @ObservedObject private var networkPathMonitor = NetworkPathMonitor.shared
  @EnvironmentObject var nostrData: NostrData
  @Environment(\.horizontalSizeClass) private var horizontalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.modelContext) private var modelContext
  @State private var authenticatingSidebarKey: String?
  @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
  @State private var isSidebarSheetPresented = false
  @StateObject private var compactSidebarNavigation = AppNavigation()
  @State private var isNewPostSheetPresented = false
  @State private var articleWorkspace: ArticleComposerModel?
  @State private var isComposerKeySetupPresented = false
  @State private var isLaunchCurtainPresented = true
  @State private var canStartInitialHomeLoad = false
  @State private var isInitialHomeContentReady = false
  @State private var pendingActivityRoute: AppNavigation.Route?
  @State private var pendingExternalRoute: AppNavigation.Route?
  @State private var contentSafetySyncTask: Task<Void, Never>?
  @State private var contentSafetySyncScopeID: String?

  init() {
    let safety = ContentSafetyStore()
    _contentSafety = StateObject(wrappedValue: safety)
    _directMessageOutbox = StateObject(wrappedValue: DirectMessageOutbox(
      modelContainer: NostrData.shared.modelContainer, contentSafety: safety
    ))
  }

  private var hasSelectedIdentity: Bool {
    keyManager.normalizedKey(keyManager.selectedKey) != nil
  }

  private var hasActiveRelay: Bool {
    !storedRelays.activeRelayAddresses.isEmpty
  }

  private var appAccessState: AppAccessState {
    AppAccessState.resolve(
      hasActiveRelay: hasActiveRelay,
      hasSelectedIdentity: hasSelectedIdentity,
      canSign: keyManager.selectedPrivateKeyHex != nil
    )
  }

  private var activeModerationNotice: ModerationAccountNotice? {
    guard keyManager.selectedPrivateKeyHex != nil,
      moderation.publicKey == keyManager.selectedPublicKeyHex else { return nil }
    return moderation.accountNotice
  }

  private var postDeletionRetryAuthor: String? {
    guard scenePhase == .active, networkPathMonitor.isConnected, nostrData.isNetworkEnabled else { return nil }
    return keyManager.selectedPublicKeyHex
  }

  var body: some View {
    ZStack {
      Group {
        // The notices sit above the whole shell and push it down. As a safe
        // area inset they were drawn over the navigation bars' buttons.
        VStack(spacing: 0) {
          if !isLaunchCurtainPresented {
            ConnectivityNoticeBar(monitor: networkPathMonitor)
          }
          if !isLaunchCurtainPresented, appAccessState.allowsPrimaryChrome,
            let notice = activeModerationNotice {
            ModerationRestrictionNotice(
              notice: notice,
              onOpen: { openModerationNotice(notice) },
              onDismiss: { moderation.acknowledgeNotice(notice.id) }
            )
          } else if !isLaunchCurtainPresented, appAccessState.allowsPrimaryChrome,
            keyManager.selectedPrivateKeyHex != nil {
            RelayRiskNotice(
              storedRelays: storedRelays,
              isOnline: networkPathMonitor.isConnected && nostrData.isNetworkEnabled,
              onReview: { activeTabNavigation.push(.relays) }
            )
          }
          appShell
        }

        // MARK: - Quick ephemeral notifications

        EphemeralNotificationView()

        if let item = foregroundActivityNotifications.currentItem, activeModerationNotice == nil {
          VStack {
            ForegroundActivityBanner(
              item: item,
              onOpen: { openForegroundActivity(item) },
              onDismiss: foregroundActivityNotifications.dismissCurrent
            )
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Spacer(minLength: 0)
          }
          .transition(.move(edge: .top).combined(with: .opacity))
          .zIndex(2)
        }
      }
      .allowsHitTesting(!isLaunchCurtainPresented)
      .accessibilityHidden(isLaunchCurtainPresented)

      if isLaunchCurtainPresented {
        AppLaunchCurtain(
          isReady: isInitialHomeContentReady,
          onInitialPassCompleted: {
            canStartInitialHomeLoad = true
          },
          onFinished: {
            isLaunchCurtainPresented = false
          }
        )
        .zIndex(3)
      }
    }
    .navigationSplitViewStyle(.balanced)
    .environmentObject(navigation)
    .environmentObject(coordinator)
    .environmentObject(keyManager)
    .environmentObject(contentSafety)
    .environmentObject(messagingInboxCoordinator)
    .environmentObject(directMessageOutbox)
    .onAppear {
      keyManager.loadKeys()
      profileNavigation.rootProfilePublicKey = keyManager.selectedPublicKeyHex
      coordinator.activate(publicKey: keyManager.selectedPublicKeyHex)
      EventVideoPlaybackCenter.shared.setAutoplay(coordinator.autoplayVideos)
      activateSelectedIdentityRelays()
      directMessageOutbox.recoverInterruptedSends()
      moderation.restorePolicy(into: contentSafety)
      if appAccessState.requiresSetup {
        returnToSetup(reason: "initial-state")
      }
      activateContentSafety()
      synchronizeContentSafety()
      foregroundActivityNotifications.configure(nostrData: nostrData)
      activateForegroundActivityNotifications()
      activateMessagingInbox()
    }
    .onChange(of: regularSelection) { oldSelection, newSelection in
      if oldSelection != newSelection {
        navigation.popToRoot(reason: "regular-sidebar-selection-changed")
      }
      if let pendingActivityRoute {
        navigation.push(pendingActivityRoute)
        self.pendingActivityRoute = nil
      }
      closeSidebar()
    }
    .onChange(of: appAccessState) { previousState, newState in
      #if DEBUG
        print(
          "[Access] transition=\(previousState.debugName)->\(newState.debugName)"
        )
      #endif

      if AppAccessState.shouldResetNavigation(from: previousState, to: newState) {
        guard !isManagingAccessConfiguration else { return }
        returnToSetup(reason: "access-became-incomplete")
      }
      openPendingExternalRoute()
    }
    .onOpenURL { url in
      guard let route = NostrDeepLink.route(for: url) else { return }
      pendingExternalRoute = route
      openPendingExternalRoute()
    }
    .onChange(of: isLaunchCurtainPresented) { _, isPresented in
      if !isPresented { openPendingExternalRoute() }
    }
    .onChange(of: keyManager.selectedKey) { _, _ in
      profileNavigation.rootProfilePublicKey = keyManager.selectedPublicKeyHex
      coordinator.activate(publicKey: keyManager.selectedPublicKeyHex)
      EventVideoPlaybackCenter.shared.setAutoplay(coordinator.autoplayVideos)
      activateSelectedIdentityRelays()
      moderation.activate(publicKey: keyManager.selectedPublicKeyHex)
      activateContentSafety()
      synchronizeContentSafety(force: true)
      activateForegroundActivityNotifications()
      activateMessagingInbox(forceRefresh: true)
    }
    .task(id: "\(keyManager.selectedKey)|\(scenePhase == .active)|\(networkPathMonitor.isConnected)|\(nostrData.isNetworkEnabled)") {
      resumeArticleDrafts()
    }
    .task(id: "\(scenePhase == .active)|\(keyManager.selectedKey)") {
      guard scenePhase == .active else { return }
      await moderation.refreshSession(keyManager: keyManager)
      await moderation.refreshAccountStatus(
        publicKey: keyManager.selectedPublicKeyHex, privateKey: keyManager.selectedPrivateKeyHex,
        force: true
      )
      while !Task.isCancelled {
        await moderation.refreshPolicy(into: contentSafety)
        await messagingInboxCoordinator.refreshOfficialInbox(
          client: moderation.client, privateKey: keyManager.selectedPrivateKeyHex
        )
        do { try await Task.sleep(for: .seconds(300)) } catch { return }
        await moderation.refreshAccountStatus(
          publicKey: keyManager.selectedPublicKeyHex, privateKey: keyManager.selectedPrivateKeyHex
        )
      }
    }
    .task(
      id: [
        String(scenePhase == .active), String(nostrData.isNetworkEnabled),
        String(networkPathMonitor.isConnected), String(nostrData.localDataEpoch),
        keyManager.storedPublicKeyHexes.joined(separator: ","),
        storedRelays.activeRelayAddresses.joined(separator: ","),
      ]
    ) {
      // At launch, on returning to the app, when the network comes back and
      // when a key is added: the sidebar lists every stored key, not only the
      // active one.
      guard scenePhase == .active else { return }
      await ProfileMetadataHydrator.shared.hydrateStoredKeys(
        publicKeys: keyManager.storedPublicKeyHexes,
        nostrData: nostrData
      )
      // At most once a day: other people's events older than 30 days leave
      // the event store; every stored key's own events stay.
      await NostrEventStore.shared.pruneIfDue(
        keepingAuthors: Set(keyManager.storedPublicKeyHexes)
      )
      // Continue recovering each key's older likes from its own relays.
      if networkPathMonitor.isConnected {
        await nostrData.backfillOwnReactionsIfNeeded(publicKeys: keyManager.storedPublicKeyHexes)
      }
    }
    .task(id: scenePhase == .active, priority: .utility) {
      // Once per device: posts stored before search existed join its index.
      guard scenePhase == .active else { return }
      await NostrEventStore.shared.indexOlderPosts()
    }
    .task(id: postDeletionRetryAuthor) {
      guard let author = postDeletionRetryAuthor else { return }
      await PostDeletionPublisher.sendPending(author: author)
    }
    .onChange(of: storedRelays.activeRelayAddresses) { _, _ in
      activateMessagingInbox(forceRefresh: true)
    }
    .onChange(of: networkPathMonitor.isConnected) { _, isConnected in
      // Relays that waited out their retries while the device was offline
      // connect now instead of at their next retry, or never.
      guard isConnected else { return }
      nostrData.networkPathDidReturn()
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active:
        synchronizeContentSafety()
        activateForegroundActivityNotifications()
        activateMessagingInbox()
      case .background:
        keyManager.clearAuthorizedAccess(for: .openMessages)
        messagingInboxCoordinator.suspend()
        ProfileAccessTracker.shared.persist()
        let identityPublicKeys = Set(
          keyManager.storedKeys.compactMap { keyManager.publicKeyHex(for: $0) }
        )
        nostrData.scheduleProfileCacheMaintenance(
          protecting: identityPublicKeys.union(ProfileAccessTracker.shared.snapshot())
        )
      case .inactive:
        break
      @unknown default:
        break
      }
    }
    .onChange(of: selectedTab) { previousTab, newTab in
      if !appAccessState.allowsPrimaryChrome, newTab != .home {
        selectedTab = .home
        return
      }
      if previousTab == .messages, newTab != .messages {
        keyManager.clearAuthorizedAccess(for: .openMessages)
        messagesNavigation.resetMessagingAccessScope()
      }
    }
    .sheet(isPresented: $isSidebarSheetPresented) {
      NavigationStack(path: $compactSidebarNavigation.path) {
        sidebarSheetContent
          .navigationTitle("Land")
          .navigationBarTitleDisplayMode(.inline)
          .navigationDestination(for: AppNavigation.Route.self) { route in
            AppRouteDestination(route: route)
          }
          .toolbar {
            ToolbarItem(placement: .confirmationAction) {
              Button("Done") {
                closeSidebar()
              }
            }
          }
      }
      .environmentObject(compactSidebarNavigation)
      .environmentObject(coordinator)
      .environmentObject(keyManager)
      .environmentObject(contentSafety)
      .environmentObject(nostrData)
      .environmentObject(messagingInboxCoordinator)
      .environmentObject(directMessageOutbox)
      .preferredColorScheme(coordinator.preferredColorScheme)
      .tint(coordinator.accentColorSwitcher)
      .overlay {
        EphemeralNotificationView()
      }
    }
    .sheet(isPresented: $isNewPostSheetPresented, onDismiss: {
      if articleWorkspace?.hasPendingDrafts == true { resumeArticleDrafts() }
    }) {
      NewEventView(focusesOnOpen: true, articleWorkspace: articleWorkspace)
        .environmentObject(coordinator)
        .environmentObject(keyManager)
        .environmentObject(nostrData)
        .environmentObject(contentSafety)
        .preferredColorScheme(coordinator.preferredColorScheme)
        .tint(coordinator.accentColorSwitcher)
        .overlay {
          EphemeralNotificationView()
        }
    }
    .sheet(isPresented: $isComposerKeySetupPresented) {
      NavigationStack {
        KeyGen(initialMode: keyManager.keyCreationModeForSigning)
          .environmentObject(keyManager)
      }
      .preferredColorScheme(coordinator.preferredColorScheme)
      .tint(coordinator.accentColorSwitcher)
    }
    .fullScreenCover(item: $mediaPresenter.item) { mediaItem in
      EventFullscreenMediaViewer(
        item: mediaItem,
        gallery: mediaPresenter.gallery,
        onDismiss: mediaPresenter.dismiss
      )
    }
    .environmentObject(mediaPresenter)
    .environmentObject(moderation)
    .modifier(
      AccountPreferencesSyncModifier(
        coordinator: coordinator,
        foregroundActivityNotifications: foregroundActivityNotifications
      )
    )
    .preferredColorScheme(coordinator.preferredColorScheme)
    .tint(coordinator.accentColorSwitcher)/// Sets the tint or accent color of the entire app
    .accentColor(coordinator.accentColorSwitcher)
    .saturation(coordinator.saturationColor)
    .font(.system(size: coordinator.selectedFontSize.fontSizeValue))
    .dynamicTypeSize(...DynamicTypeSize.large)
  }
}

enum SelectedView: String, Codable, Hashable {
  case home, notifications, messages, profile, search, keyManager, relays, settings
  var title: String {
    switch self {
    case .notifications:
      return "Activity"
    case .keyManager:
      return "Keys"
    default:
      return rawValue.capitalized
    }
  }

  var compactRoute: AppNavigation.Route? {
    switch self {
    case .home, .profile:
      return nil
    case .notifications:
      return .notifications
    case .messages:
      return .messages
    case .search:
      return .search
    case .keyManager:
      return .keyManager
    case .relays:
      return .relays
    case .settings:
      return .settings
    }
  }
}

extension RootView {

  @ViewBuilder
  var appShell: some View {
    if usesCompactSidebarSheet {
      compactTabShell
    } else {
      NavigationSplitView(columnVisibility: $columnVisibility) {
        sidebarContent
          .navigationTitle("Land")
      } detail: {
        detailContent
      }
    }
  }

  private var compactTabShell: some View {
    TabView(selection: $selectedTab) {
      Tab(value: PrimaryTab.home) {
        tabRoot(navigation) {
          homeScreen
        }
      } label: {
        tabLabel("Home", systemImage: "house", tab: .home)
      }

      Tab(value: PrimaryTab.notifications) {
        tabRoot(activityNavigation) {
          NotificationsView(
            onMenuTap: showSidebar,
            onNewPostTap: openNewPost
          )
        }
      } label: {
        tabLabel("Activity", systemImage: "heart", tab: .notifications)
      }

      Tab(value: PrimaryTab.messages) {
        tabRoot(messagesNavigation) {
          SigningActionAccessGate(
            action: .openMessages,
            scope: messagesNavigation.messagingAccessScope,
            isActive: selectedTab == .messages,
            title: "Unlock Messages",
            message: "Authenticate to open messages for this account.",
            navigationTitle: "Messages"
          ) {
            MessagesView(onMenuTap: showSidebar)
          }
        }
      } label: {
        tabLabel("Messages", systemImage: "message", tab: .messages)
      }

      Tab(value: PrimaryTab.profile) {
        tabRoot(profileNavigation, appliesReadingColumn: false) {
          profileTabRoot
        }
      } label: {
        tabLabel("Profile", systemImage: "person", tab: .profile)
      }

      Tab(value: PrimaryTab.search, role: .search) {
        tabRoot(searchNavigation) {
          SearchView(
            onMenuTap: showSidebar,
            onNewPostTap: openNewPost
          )
        }
      } label: {
        tabLabel("Search", systemImage: "magnifyingglass", tab: .search)
      }
    }
    .tint(.primary)
    .tabBarMinimizeBehavior(.onScrollDown)
    // iPadOS puts the tab bar of a regular-width TabView at the top, and has
    // no option for its position. A compact one keeps it at the bottom, as on
    // iPhone; `tabRoot` gives the screens their real size class back.
    .environment(\.horizontalSizeClass, .compact)
  }

  private func tabRoot(
    _ navigation: AppNavigation,
    appliesReadingColumn: Bool = true,
    @ViewBuilder content: @escaping () -> some View
  ) -> some View {
    AppNavigationContainer(
      navigation: navigation,
      appliesReadingColumn: appliesReadingColumn,
      content: content
    )
      .environment(\.horizontalSizeClass, horizontalSizeClass)
  }

  private func tabLabel(_ title: String, systemImage: String, tab: PrimaryTab) -> some View {
    PrimaryTabLabel(
      title: title,
      systemImage: systemImage,
      isSelected: selectedTab == tab
    )
  }

  var sidebarContent: some View {
    List(selection: $regularSelection) {
      Section(header: Text("Stored Keys")) {
        if keyManager.storedKeys.isEmpty {
          navigationLink(to: .keyManager)
        } else {
          ForEach(keyManager.storedKeys, id: \.self) { key in
            Button {
              authenticateAndSelectKey(key)
            } label: {
              sidebarKeyRow(for: key)
            }
            .buttonStyle(.plain)
            .disabled(authenticatingSidebarKey != nil)
          }
          navigationLink(to: .keyManager)
        }
      }

      Section(header: Text("Access")) {
        navigationLink(to: .home)
        navigationLink(to: .notifications)
        navigationLink(to: .messages)
        navigationLink(to: .profile)
        navigationLink(to: .search)
        navigationLink(to: .relays)
      }
      Section(header: Text("More")) {
        navigationLink(to: .settings)
      }
      Section(header: Text("Connection")) {
        networkToggleRow
      }
    }
  }

  var sidebarSheetContent: some View {
    List {
      Section(header: Text("Stored Keys")) {
        if keyManager.storedKeys.isEmpty {
          sheetButton(to: .keyManager)
        } else {
          ForEach(keyManager.storedKeys, id: \.self) { key in
            Button {
              authenticateAndSelectKey(key)
            } label: {
              sidebarKeyRow(for: key)
            }
            .buttonStyle(.plain)
            .disabled(authenticatingSidebarKey != nil)
          }
          sheetButton(to: .keyManager)
        }
      }

      Section(header: Text("Access")) {
        sheetButton(to: .relays)
      }
      Section(header: Text("More")) {
        sheetButton(to: .settings)
      }
      Section(header: Text("Connection")) {
        networkToggleRow
      }
    }
  }

  func sidebarKeyRow(for key: String) -> some View {
    let publicKey = keyManager.publicKey(for: key) ?? key

    return SidebarStoredKeyRow(
      publicKey: publicKey,
      publicKeyHex: keyManager.publicKeyHex(for: key) ?? "",
      keyAccess: keyManager.keyAccessDescription(for: key),
      isSelected: keyManager.selectedKey == key,
      isAuthenticating: authenticatingSidebarKey == key,
      selectionColor: coordinator.accentColorSwitcher
    )
  }

  func authenticateAndSelectKey(_ key: String) {
    guard authenticatingSidebarKey == nil else { return }

    authenticatingSidebarKey = key

    Task {
      let reason =
        keyManager.selectedKey == key
        ? "Unlock the active key."
        : "Unlock this key to make it active."
      let didAuthenticate = await KeyAccessAuthenticator.authenticate(reason: reason)

      await MainActor.run {
        authenticatingSidebarKey = nil

        guard didAuthenticate else {
          EfimerousManager.shared.showMessage("Authentication canceled")
          return
        }

        keyManager.selectKey(key)
        popAllNavigationStacks(reason: "sidebar-key-selected")
        selectedTab = .home
        regularSelection = .home
        closeSidebar()
      }
    }
  }

  func navigationLink(to page: SelectedView) -> some View {
    NavigationLink(value: page) {
      sidebarLabel(for: page)
    }
  }

  func sheetButton(to page: SelectedView) -> some View {
    Group {
      if page == .home {
        Button {
          closeSidebar()
        } label: {
          sidebarLabel(for: page)
            .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
      } else if let route = page.compactRoute {
        NavigationLink(value: route) {
          sidebarLabel(for: page)
        }
      }
    }
  }

  func sidebarLabel(for page: SelectedView) -> some View {
    sidebarPlainLabel(for: page)
  }

  func sidebarPlainLabel(for page: SelectedView) -> some View {
    let metadata = sidebarLabelMetadata(for: page)

    return HStack {
      metadata.image
        .frame(minWidth: 20)
      Text(metadata.title)
    }
    .foregroundColor(.primary)
  }

  func sidebarLabelMetadata(for page: SelectedView) -> (title: String, image: Image) {
    switch page {
    case .home:
      return ("Home", Image(systemName: "house"))
    case .notifications:
      return ("Activity", Image(systemName: "heart"))
    case .messages:
      return ("Messages", Image(systemName: "message"))
    case .profile:
      return ("Profile", Image(systemName: "person"))
    case .search:
      return ("Search", Image(systemName: "magnifyingglass"))
    case .keyManager:
      return ("Keys", Image(systemName: "key"))
    case .relays:
      return ("Relays", Image(systemName: "aqi.medium"))
    case .settings:
      return ("Settings", Image(systemName: "transmission"))
    }
  }

  var networkToggleRow: some View {
    Toggle(
      isOn: Binding(
        get: { nostrData.isNetworkEnabled },
        set: { nostrData.setNetworkEnabled($0) }
      )
    ) {
      HStack(spacing: 12) {
        Circle()
          .fill(nostrData.isNetworkEnabled ? Color.green : Color.gray)
          .frame(width: 12, height: 12)
          .frame(minWidth: 20)

        VStack(alignment: .leading, spacing: 2) {
          Text(nostrData.isNetworkEnabled ? "Online" : "Offline")
            .foregroundStyle(.primary)

          Text(nostrData.isNetworkEnabled ? "Relays active" : "Relays paused")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .tint(.green)
  }

}

private struct SidebarStoredKeyRow: View {
  @EnvironmentObject private var nostrData: NostrData
  @Query private var userProfiles: [RUserProfile]

  let publicKey: String
  let keyAccess: String
  let isSelected: Bool
  let isAuthenticating: Bool
  let selectionColor: Color

  init(
    publicKey: String,
    publicKeyHex: String,
    keyAccess: String,
    isSelected: Bool,
    isAuthenticating: Bool,
    selectionColor: Color
  ) {
    self.publicKey = publicKey
    self.keyAccess = keyAccess
    self.isSelected = isSelected
    self.isAuthenticating = isAuthenticating
    self.selectionColor = selectionColor
    _userProfiles = Query(
      filter: #Predicate<RUserProfile> { profile in
        profile.publicKey == publicKeyHex
      }
    )
  }

  var body: some View {
    HStack {
      AvatarView(
        publicKey: publicKey,
        url: userProfiles.first?.avatarUrl,
        size: 30,
        animatesFallbackEyes: false
      )

      VStack(alignment: .leading) {
        HStack(spacing: 4) {
          Text(displayName)
            .font(.subheadline)
            .bold()

          if userProfile?.verifiedNIP05 != nil {
            Image(systemName: "checkmark.seal.fill")
              .font(.caption2.weight(.semibold))
              .foregroundStyle(.tint)
              .accessibilityLabel("Verified NIP-05")
          }
        }
        StoredKeyCaption(
          access: keyAccess,
          npub: publicKey.accordionString(index: 8)
        )
      }

      Spacer()

      if isAuthenticating {
        ProgressView()
          .controlSize(.small)
      }
      if isSelected {
        Image(systemName: "checkmark.circle.fill")
          .foregroundStyle(selectionColor)
      }
    }
    .contentShape(Rectangle())
    .task(id: nip05VerificationTaskID) {
      await verifyNIP05IfNeeded()
    }
  }

  private var userProfile: RUserProfile? {
    userProfiles.first
  }

  /// Who the key is. Whether it can sign is a separate fact, shown below, so it
  /// stays visible for a named key too.
  private var displayName: String {
    guard let name = userProfile?.name, name.isValidName() else { return "Anonymous" }
    return name
  }

  private var nip05VerificationTaskID: String {
    "\(userProfile?.publicKey ?? "")|\(userProfile?.nip05 ?? "")"
  }

  @MainActor
  private func verifyNIP05IfNeeded() async {
    guard let userProfile else { return }
    let identifier = userProfile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !identifier.isEmpty, NIP05.parse(identifier) != nil else { return }

    await nostrData.verifyNIP05IfNeeded(
      forPublicKey: userProfile.publicKey,
      identifier: identifier
    )
  }
}

extension RootView {

  @ViewBuilder
  var detailContent: some View {
    if let regularSelection {
      detailContent(for: regularSelection)
    } else {
      Text("No selection")
    }
  }

  @ViewBuilder
  func detailContent(for selectedView: SelectedView) -> some View {
    switch selectedView {
    case .home:
      homeNavigationContent
    case .notifications:
      appNavigationStack {
        NotificationsView(onNewPostTap: openNewPost)
      }
    case .messages:
      appNavigationStack {
        SigningActionAccessGate(
          action: .openMessages,
          scope: navigation.messagingAccessScope,
          isActive: regularSelection == .messages,
          title: "Unlock Messages",
          message: "Authenticate to open messages for this account.",
          navigationTitle: "Messages"
        ) {
          MessagesView()
        }
      }
    case .profile:
      appNavigationStack {
        if let publicKey = keyManager.selectedPublicKeyHex {
          ProfileDetailView(
            publicKey: publicKey,
            isTabRoot: true,
            onNewPostTap: openNewPost
          )
          .id(publicKey)
        } else {
          ContentUnavailableView(
            "Select a Key",
            systemImage: "person.crop.circle",
            description: Text("Select or create an identity to view your profile.")
          )
        }
      }
    case .search:
      appNavigationStack {
        SearchView(onNewPostTap: openNewPost)
      }
    case .keyManager:
      appNavigationStack {
        KeyManagerSecuredView()
      }
    case .relays:
      appNavigationStack {
        RelayChangesAccessGate {
          RelayManager()
        }
      }
    case .settings:
      appNavigationStack {
        SettingsView()
      }
    }
  }

  var homeNavigationContent: some View {
    appNavigationStack {
      homeScreen
    }
  }

  private var homeScreen: some View {
    HomeView(
      accessState: appAccessState,
      isLaunchComplete: !isLaunchCurtainPresented,
      canStartInitialLoad: canStartInitialHomeLoad,
      isSelectedTab: !usesCompactSidebarSheet || selectedTab == .home,
      onInitialContentReady: {
        isInitialHomeContentReady = true
      },
      onMenuTap: usesCompactSidebarSheet ? showSidebar : nil,
      onNewPostTap: openNewPost,
      onSearchTap: {
        if usesCompactSidebarSheet {
          selectedTab = .search
        } else {
          regularSelection = .search
        }
      },
      onRelaysTap: { activeTabNavigation.push(.relays) },
      onWelcomeCompleted: returnHomeAfterWelcome
    )
  }

  @ViewBuilder
  private var profileTabRoot: some View {
    if let publicKey = keyManager.selectedPublicKeyHex {
      ProfileDetailView(
        publicKey: publicKey,
        isTabRoot: true,
        onMenuTap: showSidebar,
        onNewPostTap: openNewPost
      )
      .id(publicKey)
    } else {
      ContentUnavailableView(
        "Select a Key",
        systemImage: "person.crop.circle",
        description: Text("Select or create an identity to view your profile.")
      )
      .primaryRootChromeToolbar(onMenuTap: showSidebar, onNewPostTap: nil)
    }
  }

  private func openNewPost() {
    guard appAccessState.allowsPrimaryChrome else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey {
        isComposerKeySetupPresented = true
      }
      return
    }

    resumeArticleDrafts(shouldSync: false)
    isNewPostSheetPresented = true
  }

  private func resumeArticleDrafts(shouldSync: Bool = true) {
    guard keyManager.canSignWithSelectedIdentity,
      let owner = keyManager.selectedPublicKeyHex, let key = keyManager.selectedPrivateKeyHex else {
      articleWorkspace?.endSession()
      articleWorkspace = nil
      return
    }
    if articleWorkspace?.owner != owner {
      articleWorkspace?.endSession()
      articleWorkspace = ArticleComposerModel.workspace(owner: owner)
    }
    guard shouldSync, scenePhase == .active, let workspace = articleWorkspace,
      workspace.hasLocalWorkspace, workspace.hasCachedPrivateStorage else { return }
    workspace.load()
    let write = ArticlePrivateRelayTargets.writes(owner: owner, relays: storedRelays, context: modelContext)
    workspace.scheduleSync(key: key, writeRelays: write, discoverRelays: true) {
      [keyManager, nostrData, networkPathMonitor] in
      keyManager.selectedPublicKeyHex == owner && nostrData.isNetworkEnabled && networkPathMonitor.isConnected
    }
  }

  func showSidebar() {
    guard appAccessState.allowsPrimaryChrome else { return }

    if usesCompactSidebarSheet {
      compactSidebarNavigation.popToRoot(reason: "compact-sidebar-opened")
      isSidebarSheetPresented = true
    } else {
      withAnimation(.spring(response: 0.22, dampingFraction: 0.86)) {
        columnVisibility = .all
      }
    }
  }

  private func returnHomeAfterWelcome() {
    popAllNavigationStacks(reason: "welcome-completed")
    selectedTab = .home
    regularSelection = .home
    closeSidebar()
  }

  func closeSidebar() {
    isSidebarSheetPresented = false
    columnVisibility = .detailOnly
  }

  func activateForegroundActivityNotifications() {
    syncForegroundNotificationPreferences()
    foregroundActivityNotifications.activate(
      publicKey: keyManager.publicKeyHex(for: keyManager.selectedKey)
    )
  }

  func syncForegroundNotificationPreferences() {
    foregroundActivityNotifications.setPreferences(
      allowedKinds: coordinator.selectedNotificationScope.allowedActivityKinds,
      playsSound: coordinator.playNotificationSounds
    )
  }

  func activateSelectedIdentityRelays() {
    storedRelays.activate(ownerPublicKey: keyManager.selectedPublicKeyHex)
    nostrData.bootstrapConfiguredRelays()
  }

  func activateMessagingInbox(forceRefresh: Bool = false) {
    let activeRelayURLs = storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let relayListDiscoveryURLs = PublishedRelayListPolicy.uniqueURLs(
      activeRelayURLs
        + NostrData.recommendedRelayURLs.compactMap(
          PublishedRelayListPolicy.normalizedRelayURL
        )
    )
    messagingInboxCoordinator.activate(
      privateKeyHex: keyManager.selectedPrivateKeyHex,
      relayURLs: activeRelayURLs,
      forceRefresh: forceRefresh
    )

    guard let publicKey = keyManager.publicKeyHex(for: keyManager.selectedKey) else {
      return
    }

    let modelContainer = nostrData.modelContainer
    Task {
      let harvest = await PublishedRelayListCoordinator.shared.harvestIfStale(
        publicKey: publicKey,
        discoveryRelayURLs: relayListDiscoveryURLs,
        modelContainer: modelContainer
      )
      guard keyManager.publicKeyHex(for: keyManager.selectedKey) == publicKey else { return }

      let publishedEvents = PublishedRelayListStore.events(
        ownerPublicKey: publicKey,
        in: ModelContext(modelContainer)
      )
      storedRelays.applyHarvest(publishedEvents)
      let didAdoptPublishedRelays = storedRelays.adoptPublishedConfigurationIfNeeded(
        ownerPublicKey: publicKey,
        events: publishedEvents
      )

      if didAdoptPublishedRelays {
        nostrData.bootstrapConfiguredRelays()
      }

      if scenePhase != .background, harvest != nil || didAdoptPublishedRelays {
        let restoredRelayURLs = storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
        messagingInboxCoordinator.activate(
          privateKeyHex: keyManager.selectedPrivateKeyHex,
          relayURLs: restoredRelayURLs,
          forceRefresh: didAdoptPublishedRelays
        )
      }

      storedRelays.finishResolution(ownerPublicKey: publicKey)

      await ProfileMetadataHydrator.shared.hydrate(
        publicKeys: [publicKey],
        nostrData: nostrData
      )
    }
  }

  func activateContentSafety() {
    contentSafety.activate(
      ownerPublicKey: keyManager.publicKeyHex(for: keyManager.selectedKey)
    )
  }

  func synchronizeContentSafety(force: Bool = false) {
    guard let ownerPublicKey = keyManager.publicKeyHex(for: keyManager.selectedKey) else {
      contentSafetySyncTask?.cancel()
      contentSafetySyncTask = nil
      contentSafetySyncScopeID = nil
      return
    }

    let privateKeyHex = keyManager.selectedPrivateKeyHex
    let expectedScopeID = ownerPublicKey.lowercased()
    if !force, contentSafetySyncTask != nil, contentSafetySyncScopeID == expectedScopeID {
      return
    }

    contentSafetySyncTask?.cancel()
    contentSafetySyncScopeID = expectedScopeID
    contentSafetySyncTask = Task {
      defer {
        if !Task.isCancelled, contentSafetySyncScopeID == expectedScopeID {
          contentSafetySyncTask = nil
        }
      }
      do {
        let remoteBlockedPublicKeys = try await NostrMuteRepository().snapshot(
          ownerPublicKey: ownerPublicKey,
          privateKeyHex: privateKeyHex,
          nostrData: nostrData
        )
        guard !Task.isCancelled, contentSafety.activeScopeID == expectedScopeID else { return }
        contentSafety.mergeBlockedPublicKeys(remoteBlockedPublicKeys)
      } catch {
        // Local safety state remains authoritative when relay sync is incomplete.
      }
    }
  }

  func openForegroundActivity(_ item: ActivityItem) {
    guard appAccessState.allowsPrimaryChrome else { return }

    foregroundActivityNotifications.dismissCurrent()

    let route: AppNavigation.Route
    switch item.route {
    case .profile(let publicKey):
      route = .profile(publicKey: publicKey)
    case .event(let reference):
      route = .event(reference: reference)
    }

    if usesCompactSidebarSheet {
      activeTabNavigation.push(route)
      closeSidebar()
      return
    }

    navigation.popToRoot(reason: "activity-regular-navigation")
    if regularSelection == .notifications {
      navigation.push(route)
    } else {
      pendingActivityRoute = route
      regularSelection = .notifications
    }
    closeSidebar()
  }

  private func openPendingExternalRoute() {
    guard !isLaunchCurtainPresented, appAccessState.allowsPrimaryChrome,
      let route = pendingExternalRoute else { return }
    pendingExternalRoute = nil
    pendingActivityRoute = nil
    if usesCompactSidebarSheet {
      selectedTab = .home
      navigation.path = [route]
    } else if regularSelection != .home {
      pendingActivityRoute = route
      regularSelection = .home
    } else {
      navigation.path = [route]
    }
    closeSidebar()
  }

  private func openModerationNotice(_ notice: ModerationAccountNotice) {
    guard moderation.publicKey == keyManager.selectedPublicKeyHex,
      moderation.accountStatus?.restrictions.contains(where: { $0.notificationID == notice.id }) == true else { return }
    moderation.acknowledgeNotice(notice.id)
    activeTabNavigation.push(notice.route)
  }

  private var activeTabNavigation: AppNavigation {
    guard usesCompactSidebarSheet else { return navigation }
    switch selectedTab {
    case .home:
      return navigation
    case .notifications:
      return activityNavigation
    case .messages:
      return messagesNavigation
    case .profile:
      return profileNavigation
    case .search:
      return searchNavigation
    }
  }

  private func popAllNavigationStacks(reason: String) {
    navigation.popToRoot(reason: reason)
    activityNavigation.popToRoot(reason: reason)
    messagesNavigation.popToRoot(reason: reason)
    profileNavigation.popToRoot(reason: reason)
    searchNavigation.popToRoot(reason: reason)
    compactSidebarNavigation.popToRoot(reason: reason)
  }

  /// The iPhone shell, with its bottom tab bar, on iPhone and iPad. Only the
  /// Mac keeps the split view.
  private var usesCompactSidebarSheet: Bool {
    #if targetEnvironment(macCatalyst)
      horizontalSizeClass != .regular
    #else
      true
    #endif
  }

  private var isManagingAccessConfiguration: Bool {
    if !usesCompactSidebarSheet {
      return regularSelection == .keyManager || regularSelection == .relays
    }

    guard isSidebarSheetPresented else { return false }
    return compactSidebarNavigation.path.contains { route in
      switch route {
      case .keyManager, .addKey, .keyDetail, .relays, .relayDetail:
        return true
      default:
        return false
      }
    }
  }

  private func returnToSetup(reason: String) {
    #if DEBUG
      print("[Access] return-to-setup reason=\(reason) state=\(appAccessState.debugName)")
    #endif

    popAllNavigationStacks(reason: reason)
    selectedTab = .home
    if regularSelection != .home {
      regularSelection = .home
    }
    closeSidebar()
  }

  func appNavigationStack<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    AppNavigationContainer(navigation: navigation, content: content)
  }
}

private struct AppNavigationContainer<Content: View>: View {
  @EnvironmentObject private var coordinator: Coordinator
  @ObservedObject var navigation: AppNavigation
  let appliesReadingColumn: Bool
  let content: Content

  init(
    navigation: AppNavigation,
    appliesReadingColumn: Bool = true,
    @ViewBuilder content: () -> Content
  ) {
    self.navigation = navigation
    self.appliesReadingColumn = appliesReadingColumn
    self.content = content()
  }

  var body: some View {
    NavigationStack(path: $navigation.path) {
      Group {
        if appliesReadingColumn {
          content.modifier(ReadingColumn())
        } else {
          content
        }
      }
      .navigationDestination(for: AppNavigation.Route.self) { route in
        if route.managesOwnReadingColumn {
          AppRouteDestination(route: route)
        } else {
          AppRouteDestination(route: route)
            .modifier(ReadingColumn())
        }
      }
    }
    .tint(coordinator.accentColorSwitcher)
    .environmentObject(navigation)
  }
}

private extension AppNavigation.Route {
  var managesOwnReadingColumn: Bool {
    if case .profile = self { return true }
    return false
  }
}

/// Keeps a screen's content in one centered column on a wide screen. It pads
/// the safe area, so lists still scroll from the margins and the navigation bar
/// keeps the full width. A screen narrower than the column gets no padding.
struct ReadingColumn: ViewModifier {
  /// Room for a picture at `EventMediaLayout.maximumLandscapeWidth` beside the
  /// avatar column.
  static let width: CGFloat = 660

  @State private var margin: CGFloat = 0

  func body(content: Content) -> some View {
    content
      .safeAreaPadding(.horizontal, margin)
      .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
        margin = max(0, (width - Self.width) / 2)
      }
  }
}

/// Renders filled tab bar icons using `.primary` when selected and `.secondary` when unselected.
/// UIKit `.alwaysOriginal` tinting is isolated here for unselected items because iOS 26's
/// Liquid Glass tab bar overrides template `.foregroundStyle` and `unselectedItemTintColor`.
struct PrimaryTabLabel: View {
  @Environment(\.colorScheme) private var colorScheme
  let title: String
  let systemImage: String
  let isSelected: Bool

  static func unselectedSymbolImage(systemImage: String, colorScheme: ColorScheme) -> UIImage? {
    let base = UIImage(systemName: "\(systemImage).fill") ?? UIImage(systemName: systemImage)
    guard let base else { return nil }
    let traits = UITraitCollection(userInterfaceStyle: colorScheme == .dark ? .dark : .light)
    let color = UIColor.secondaryLabel.resolvedColor(with: traits)
    return base.withTintColor(color, renderingMode: .alwaysOriginal)
  }

  var body: some View {
    Label {
      Text(title)
    } icon: {
      if isSelected {
        Image(systemName: systemImage)
          .environment(\.symbolVariants, .fill)
      } else if let unselectedImage = Self.unselectedSymbolImage(
        systemImage: systemImage,
        colorScheme: colorScheme
      ) {
        Image(uiImage: unselectedImage)
      } else {
        Image(systemName: systemImage)
          .environment(\.symbolVariants, .fill)
      }
    }
    .labelStyle(.iconOnly)
  }
}

/// Shared by the main stack and independently navigable sheets.
struct AppRouteDestination: View {
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var navigation: AppNavigation
  let route: AppNavigation.Route

  var body: some View {
    switch route {
    case .profile(let publicKey):
      ProfileDetailView(publicKey: publicKey)
    case .following(let publicKey):
      FollowingView(publicKey: publicKey)
    case .followers(let publicKey):
      FollowersView(publicKey: publicKey)
    case .trustedAccounts(let owner):
      TrustedAccountsView(owner: owner)
    case .qr(let publicKey):
      QRView(publicKey: publicKey)
    case .editProfile(let publicKey):
      if keyManager.canSignWithSelectedIdentity,
        keyManager.selectedPublicKeyHex == publicKey
      {
        EditProfileView(publicKey: publicKey)
      } else {
        ContentUnavailableView(
          "Private Key Required",
          systemImage: "eye",
          description: Text("This account is read-only and cannot edit its profile.")
        )
      }
    case .messages, .newChat, .chat:
      SigningActionAccessGate(
        action: .openMessages,
        scope: navigation.messagingAccessScope,
        title: "Unlock Messages",
        message: "Authenticate to open messages for this account.",
        navigationTitle: "Messages"
      ) {
        switch route {
        case .chat(let publicKey): ChatView(publicKey: publicKey)
        case .newChat: NewChat()
        default: MessagesView()
        }
      }
    case .event(let reference):
      if reference.isRepost {
        RepostDetailView(reference: reference)
      } else {
        ThreadView(target: reference.threadTarget)
      }
    case .thread(let target):
      ThreadView(target: target)
    case .article(let target):
      ArticleReaderView(target: target)
    case .pinnedPosts(let publicKey):
      PinnedPostsView(publicKey: publicKey)
    case .hashtag(let hashtag):
      HashtagFeedView(hashtag: hashtag)
    case .notifications:
      NotificationsView()
    case .keyManager:
      KeyManagerSecuredView()
    case .addKey(let mode):
      KeyGen(initialMode: mode)
    case .keyDetail(let key):
      KeyDetailView(key: key)
    case .relays:
      RelayChangesAccessGate {
        RelayManager()
      }
    case .relayDetail(let relayID):
      RelayChangesAccessGate {
        RelayDetailView(relayID: relayID)
      }
    case .settings:
      SettingsView()
    case .accountSettings:
      AccountSettingsView()
    case .signingActionSettings:
      SigningActionSettingsGate()
    case .diagnostics:
      DiagnosticsView()
    case .mediaUpload:
      MediaUploadSettingsView()
    case .search:
      SearchView()
    case .videoReel(let source, let startEventID):
      VideoReelView(source: source, startEventID: startEventID)
    case .safety:
      SafetySettingsView()
    case .moderation:
      ModerationView()
    case .moderationCase(let id):
      ModerationCaseView(id: id)
    case .bugReport(let postID):
      BugReportForm(postID: postID)
    case .bugReports:
      BugReportsView()
    case .bugReportDetail(let id):
      BugReportDetailView(id: id)
    case .officialRecommendedRelays:
      OfficialRecommendedRelaysView()
    case .moderationTeam:
      ModerationTeamView()
    case .moderationAppeals:
      ModerationAppealsView()
    case .moderationAccount:
      ModerationAccountView()
    case .moderationAppeal(let reportID):
      ModerationAppealForm(
        reportID: reportID,
        reason: moderation.accountStatus?.restrictions.first(where: { $0.reportId == reportID })?.reason,
        reload: {}
      )
    case .safetyReport(let target, let threadTarget):
      ModerationReportView(target: target, threadTarget: threadTarget)
    case .aboutAndLegal:
      AboutAndLegalView()
    case .legal(let document):
      LegalDocumentView(document: document)
    }
  }
}

private struct AccountPreferencesSyncModifier: ViewModifier {
  @ObservedObject var coordinator: Coordinator
  let foregroundActivityNotifications: ForegroundActivityNotificationCenter

  func body(content: Content) -> some View {
    content
      .onChange(of: coordinator.autoplayVideos) { _, isEnabled in
        EventVideoPlaybackCenter.shared.setAutoplay(isEnabled)
      }
      .onChange(of: coordinator.notifyMeAbout) { _, _ in
        syncNotifications()
      }
      .onChange(of: coordinator.playNotificationSounds) { _, _ in
        syncNotifications()
      }
  }

  private func syncNotifications() {
    foregroundActivityNotifications.setPreferences(
      allowedKinds: coordinator.selectedNotificationScope.allowedActivityKinds,
      playsSound: coordinator.playNotificationSounds
    )
  }
}

struct RootView_Previews: PreviewProvider {
  static var previews: some View {
    RootView()
      .environmentObject(AppNavigation())
      .environmentObject(NostrData.shared.initPreview())
      .environmentObject(KeyManager())
  }
}
