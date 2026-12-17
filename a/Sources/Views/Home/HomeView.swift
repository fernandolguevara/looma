// a

import Kingfisher
import NostrKit
import SwiftData
import SwiftUI

enum HomeSessionLifecycle {
  static func canStart(
    viewIsVisible: Bool,
    navigationIsAtRoot: Bool,
    initialLoadIsAllowed: Bool
  ) -> Bool {
    viewIsVisible && navigationIsAtRoot && initialLoadIsAllowed
  }
}

enum FeedSettingsSection: String, CaseIterable, Identifiable {
  case crew = "Crew"
  case verse = "My Verse"

  var id: String { rawValue }
}

// MARK: - Home View

struct HomeView: View {

  // MARK: - Properties

  private static let mediaPrefetchNoteLimit = 8
  private static let mediaPrefetchURLLimit = 4
  let accessState: AppAccessState
  var isLaunchComplete = true
  var canStartInitialLoad = true
  var onInitialContentReady: (() -> Void)? = nil
  var onMenuTap: (() -> Void)? = nil
  var onMessagesTap: (() -> Void)? = nil
  var onNotificationsTap: (() -> Void)? = nil
  var onRelaysTap: (() -> Void)? = nil
  var onWelcomeCompleted: (() -> Void)? = nil

  @State private var textNotesFilter: TextNotesFilter = .global
  @State private var viewIsVisible = false
  @State private var mediaPrefetcher: ImagePrefetcher?
  @State private var prefetchedMediaURLs: [URL] = []
  @StateObject private var feedController = HomeFeedController()
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var toolbarState = ToolbarState()
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject var navigation: AppNavigation
  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject var coordinator: Coordinator
  @EnvironmentObject var contentSafety: ContentSafetyStore
  @ObservedObject private var storedRelays = NostrData.shared.storedRelays
  @Environment(\.modelContext) private var modelContext
  @State private var guestWelcomeDetent: PresentationDetent = .medium
  @State private var isWelcomePresented = false
  @State private var welcomeFlowMode: WelcomeFlowMode?
  @State private var onboardingPreviewInterests = Set<String>()
  @State private var showKeyGenerator = false
  @State private var showFeedSettings = false
  @State private var feedSettingsSection: FeedSettingsSection = .crew
  @State private var crewReach: CrewReach = .following
  @State private var didBootstrapRelays = false
  @State private var isToolbarCollapsed = false
  @StateObject private var pullRefresh = FeedPullRefresh()
  @State private var feedScrollState = FeedScrollState(offset: 0)
  @State private var scrollToTopRequestID = 0
  /// A sideways swipe between sections, read only by the selector.
  @State private var sectionSwipe = FeedSectionSwipe()
  @State private var isLoadingNewPosts = false
  @StateObject private var eventPresenter = FeedEventPresenter()
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter

  /// The selected account's own follow list (`observingFollowing`).
  @State private var viewerFollowing: AccountFollowing?
  @Query var verseWatchers: [VerseWatcher]

  /// The sections in the order the selector shows them and a swipe moves through.
  static let feedSectionOrder: [TextNotesFilter] = [.global, .crew, .verse]

  /// Text Notes Filter
  enum TextNotesFilter: String {
    case global = "Global"
    case verse = "My Verse"
    case crew = "Crew"

    var systemImage: String {
      switch self {
      case .global: return "globe.americas"
      case .verse: return "sparkles"
      case .crew: return "person.3"
      }
    }
  }

  var textNotes: [FeedItem] {
    visibleFeedItems(in: feedController.visibleItems)
  }

  private func visibleFeedItems(in items: [FeedItem]) -> [FeedItem] {
    items.filter { item in
      !contentSafety.shouldHide(
        eventID: item.eventId,
        authorPublicKey: item.pubkey,
        actorPublicKey: item.repost?.publicKey
      )
    }
  }

  private var warmTextNotes: [FeedItem] {
    Array(textNotes.prefix(Self.mediaPrefetchNoteLimit))
  }

  private var relayInterestSuggestions: [String] {
    var counts: [String: Int] = [:]

    for item in feedController.visibleItems.prefix(24) {
      for rawHashtag in item.hashtags {
        let hashtag = rawHashtag
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
          .lowercased()
        guard hashtag.count >= 2, hashtag.count <= 32 else { continue }
        counts[hashtag, default: 0] += 1
      }
    }

    return counts
      .sorted { lhs, rhs in
        lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
      }
      .prefix(8)
      .map(\.key)
  }

  private var visibleItemIDs: [String] {
    textNotes.map(\.id)
  }

  private var shouldShowWelcome: Bool {
    welcomeFlowMode != nil
  }

  private var welcomeCanPresent: Bool {
    isLaunchComplete
      && navigation.isAtRoot
      && shouldShowWelcome
      && welcomePreviewIsReady
  }

  private var welcomePreviewIsReady: Bool {
    !textNotes.isEmpty
      || (!feedController.isLoadingOlder && feedController.hasReachedOlderEnd)
  }

  private var initialContentIsReady: Bool {
    !feedController.visibleItems.isEmpty
      || (!feedController.isLoadingOlder && feedController.hasReachedOlderEnd)
  }

  private var canSignEvents: Bool {
    keyManager.selectedPrivateKeyHex != nil
  }

  private var allowsPrimaryChrome: Bool {
    accessState.allowsPrimaryChrome
  }

  private var isPreviewMode: Bool {
    accessState.requiresSetup
  }

  private var currentUserPublicKey: String? {
    keyManager.selectedPublicKeyHex
  }

  private var verseOwnerPublicKey: String? {
    currentUserPublicKey ?? PublicKeyIdentity.publicKeyHex(from: keyManager.pendingPublicKey)
  }

  /// The selected account's own follow list, never another account's: right
  /// after a key switch it is empty until the new account's list is read.
  private var currentViewerFollowing: AccountFollowing? {
    guard let currentUserPublicKey, viewerFollowing?.ownerPublicKey == currentUserPublicKey else {
      return nil
    }
    return viewerFollowing
  }

  private var crewRequest: CrewRequest? {
    guard crewReach == .circleOfTrust, let viewer = currentViewerFollowing,
      viewer.isResolved else { return nil }
    let owner = viewer.ownerPublicKey.lowercased()
    return CrewRequest(
      owner: owner, following: viewer.publicKeySet.subtracting([owner, ""]),
      relayAddresses: storedRelays.activeRelayAddresses.sorted(),
      online: nostrData.isNetworkEnabled
    )
  }

  private var crewPublicKeys: Set<String> {
    guard let request = crewRequest else { return currentViewerFollowing?.publicKeySet ?? [] }
    let graph = nostrData.crewGraph
    guard request.sameGraph(as: graph.request), let snapshot = graph.snapshot else {
      return request.following
    }
    return request.following.union(snapshot.entries.map(\.publicKey))
  }

  private var currentVerseWatchers: [VerseWatcher] {
    guard let verseOwnerPublicKey else { return [] }
    return verseWatchers.filter {
      $0.ownerPublicKey == verseOwnerPublicKey && $0.isEnabled
    }
  }

  private var currentFeedScope: FeedScope {
    if isPreviewMode, welcomeFlowMode?.showsInterestStep == true {
      return OnboardingFeedPreview.scope(for: onboardingPreviewInterests)
    }

    return feedScope(for: textNotesFilter)
  }

  private func feedScope(for filter: TextNotesFilter) -> FeedScope {
    switch filter {
    case .global:
      return .global
    case .verse:
      return compiledVerseScope
    case .crew:
      return .crew(pubkeys: crewPublicKeys)
    }
  }

  private var compiledVerseScope: FeedScope {
    let authors = Set(currentVerseWatchers.flatMap(\.publicKeys))
    let hashtags = Set(currentVerseWatchers.flatMap(\.hashtags))
    return .verse(authors: authors, hashtags: hashtags)
  }

  private var hasActiveVerseFilters: Bool {
    currentVerseWatchers.contains {
      !$0.publicKeys.isEmpty || !$0.hashtags.isEmpty
    }
  }

  private var hasSavedRelays: Bool {
    !storedRelays.relayItems.isEmpty
  }

  private var hasActiveRelays: Bool {
    !storedRelays.activeRelayAddresses.isEmpty
  }

  private var shouldShowRelayResolutionState: Bool {
    !shouldShowWelcome
      && storedRelays.isResolvingActiveOwner
      && !hasActiveRelays
  }

  private var shouldShowRelayEmptyState: Bool {
    !shouldShowWelcome
      && !storedRelays.isResolvingActiveOwner
      && !hasActiveRelays
  }

  private var shouldShowFeedEmptyState: Bool {
    !shouldShowRelayResolutionState
      && !shouldShowRelayEmptyState
      && !shouldShowWelcome
      && textNotes.isEmpty
      && !feedController.isLoadingOlder
      && feedController.hasReachedOlderEnd
  }

  var body: some View {
    homeContent
      .onChange(of: coordinator.hideGeneralContentWarnings) { _, _ in
        prefetchWarmMedia()
      }
  }

  private var homeContent: some View {
    homeStateDrivenContent
      // MARK: - Title

      // The custom principal item is the only title. A simultaneous
      // navigationTitle makes iOS reserve a second title slot and shifts it.
      .navigationBarTitleDisplayMode(.inline)
      .toolbar(allowsPrimaryChrome ? .visible : .hidden, for: .navigationBar)
      .toolbarVisibility(allowsPrimaryChrome ? .visible : .hidden, for: .navigationBar)
      .toolbarBackground(.hidden, for: .navigationBar)
      .toolbar {
        if allowsPrimaryChrome {
          // Where the title was, in its font, with no glass behind it.
          ToolbarItem(placement: .principal) {
            feedSectionSelector
          }
          .sharedBackgroundVisibility(.hidden)

          ToolbarItem(placement: .navigationBarTrailing) {
            Button(action: openSearch) {
              Image(systemName: "safari.fill")
            }
            .accessibilityLabel("Search")
          }

          ToolbarItem(placement: .navigationBarTrailing) {
            Button(action: openNotifications) {
              Image(systemName: "heart.fill")
            }
            .accessibilityLabel("Activity")
          }
        }
      }
  }

  private var homeStack: some View {
    ZStack(alignment: .bottom) {
      FeedSectionPager(
        sections: Self.feedSectionOrder,
        selection: textNotesFilter,
        swipe: sectionSwipe,
        isEnabled: allowsPrimaryChrome && navigation.path.isEmpty,
        onCommit: commitFeedSection
      ) {
        refreshableFeed
      } preview: { section in
        feedSectionPreview(section)
      }
      floatingToolbar
    }
  }

  /// Global, Crew and My Verse in the navigation bar. Tapping a section opens
  /// it; tapping the open Crew or My Verse opens that section in Feed Settings.
  private var feedSectionSelector: some View {
    FeedSectionSelector(
      sections: Self.feedSectionOrder,
      title: \.rawValue,
      selection: textNotesFilter,
      swipe: sectionSwipe
    ) { section in
      if section != textNotesFilter {
        withAnimation(.smooth(duration: 0.25)) {
          textNotesFilter = section
        }
      } else if section == .crew {
        openFeedSettings(.crew)
      } else if section == .verse {
        openFeedSettings(.verse)
      } else {
        expandToolbar()
        scrollToTopRequestID += 1
      }
    }
    .contextMenu {
      Button {
        openFeedSettings(.crew)
      } label: {
        Label("Edit Crew", systemImage: "person.3")
      }
      Button {
        openFeedSettings(.verse)
      } label: {
        Label("Edit My Verse", systemImage: "slider.horizontal.3")
      }
    }
  }

  /// The incoming page is inert. A cached section previews its actual rows
  /// without changing the active scope or opening relay work; only an
  /// uncached section shows a static placeholder and loader.
  @ViewBuilder
  private func feedSectionPreview(_ section: TextNotesFilter) -> some View {
    let cachedItems = feedController.cachedItems(for: feedScope(for: section))
    ZStack(alignment: .top) {
      Color(uiColor: .systemBackground)
        .ignoresSafeArea(.container, edges: .vertical)

      if let cachedItems {
        let visibleItems = visibleFeedItems(in: cachedItems)
        if visibleItems.isEmpty {
          ContentUnavailableView("No posts", systemImage: section.systemImage)
            .padding(.horizontal)
            .padding(.top, 72)
        } else {
          cachedFeedSectionPreview(visibleItems, section: section)
        }
      } else {
        ZStack(alignment: .top) {
          FeedSectionSkeletonColumn()

          ProgressView("Loading \(section.rawValue)")
            .controlSize(.regular)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.top, 72)
        }
      }
    }
  }

  private func cachedFeedSectionPreview(
    _ items: [FeedItem],
    section: TextNotesFilter
  ) -> some View {
    let rows = items.map { item in
      HomeFeedRow(
        item: item,
        supplement: supplementStore.supplement(for: item),
        isPreviewMode: isPreviewMode
      )
    }

    return FeedCollectionView(
      rows: rows,
      footer: FeedOlderPageState.hidden,
      rowSpacing: 20,
      contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 112, trailing: 0),
      rowContent: { row in
        feedCell(row, filter: section)
      },
      footerContent: { _ in EmptyView() },
      onNearEnd: {}
    )
    // Laid out like the live feed, under the bars, so its rows land exactly
    // where the live feed shows them once the swipe commits.
    .ignoresSafeArea(.container, edges: .vertical)
  }

  private var refreshableFeed: some View {
    FeedRefreshContainer(pullRefresh: pullRefresh) {
      feedContent
        .onDisappear(perform: handleFeedDisappear)
        .onAppear(perform: handleFeedAppear)
        .onChange(of: canStartInitialLoad) { _, canStart in
          guard canStart else { return }
          startHomeSessionIfReady()
        }
        .onChange(of: scenePhase) { _, newPhase in
          handleScenePhaseChange(newPhase)
        }
        .accessibilityAction(named: "Refresh Feed", requestPullRefresh)
        .onChange(of: scrollToTopRequestID) { _, _ in
          expandToolbar()
        }
    }
  }

  @ViewBuilder
  private var floatingToolbar: some View {
    // MARK: - Floating Toolbar

    if allowsPrimaryChrome {
      floatingToolbarView(
        toolbarState: toolbarState,
        canInteract: canSignEvents,
        onInteractionRequiresKey: requestKeySetup,
        onMenuTap: openMenu,
        onProfileTap: openCurrentProfile,
        onMessagesTap: openMessages,
        isCollapsed: isToolbarCollapsed
      )
      .padding(.horizontal)
      .padding(.bottom, 8)
    }
  }

  private var homePresentationContent: some View {
    homeStack
      .feedEventPresentations(eventPresenter)
      .sheet(
        isPresented: $isWelcomePresented
      ) {
        if let welcomeFlowMode {
          WelcomeView(
            mode: welcomeFlowMode,
            relayInterestSuggestions: relayInterestSuggestions,
            onConfirmRelays: confirmWelcomeRelays,
            onInterestsChange: updateOnboardingPreviewInterests,
            onStart: completeWelcome,
            onFinish: completeWelcomeNavigation
          )
          .id(welcomeFlowMode)
          .presentationDetents(
            [.medium, .large],
            selection: $guestWelcomeDetent
          )
          .presentationContentInteraction(.scrolls)
          .presentationDragIndicator(.visible)
          .presentationBackground {
            WelcomeSheetSurface()
          }
          .presentationBackgroundInteraction(.enabled(upThrough: .medium))
          .interactiveDismissDisabled()
        }
      }
      .sheet(isPresented: $showKeyGenerator) {
        NavigationStack {
          KeyGen(initialMode: keyManager.keyCreationModeForSigning)
            .environmentObject(keyManager)
        }
      }
      .sheet(isPresented: $showFeedSettings) {
        if let currentUserPublicKey {
          FeedSettingsView(
            ownerPublicKey: currentUserPublicKey,
            selection: $feedSettingsSection,
            crewReach: Binding(
              get: { crewReach },
              set: { setCrewReach($0) }
            ),
            graph: nostrData.crewGraph,
            followingCount: currentViewerFollowing?.publicKeySet.count ?? 0,
            onVerseChange: {
              applyFeedScope()
            }
          )
        }
      }
  }

  private var homeAccountStateContent: some View {
    homePresentationContent
      .onChange(of: accessState) { _, _ in
        let isFinishingFullWelcome =
          !accessState.requiresSetup
          && welcomeFlowMode?.showsInterestStep == true
          && isWelcomePresented
        if !isFinishingFullWelcome {
          syncWelcomeFlow()
        }
        syncPreviewRelay()
        if !accessState.requiresSetup {
          showKeyGenerator = false
        }
      }
      .onChange(of: isWelcomePresented) { _, isPresented in
        guard !isPresented, !accessState.requiresSetup else { return }
        welcomeFlowMode = nil
        onboardingPreviewInterests.removeAll()
      }
      .onChange(of: navigation.path) { _, path in
        syncFeedViewportActivity()
        if path.isEmpty {
          startHomeSessionIfReady()
          presentWelcomeWhenReady()
        } else {
          isWelcomePresented = false
        }
      }
      .onChange(of: welcomeCanPresent) { _, canPresent in
        if canPresent {
          isWelcomePresented = true
        }
      }
      // Per account: switching accounts or the setting changes the value.
      .onChange(of: keyManager.requiresAuthenticationForExternalRelayReads) {
        _, requiresAuthentication in
        feedController.setAllowsExternalRelayReads(!requiresAuthentication)
      }
      .onChange(of: keyManager.selectedKey) { _, _ in
        storedRelays.activate(ownerPublicKey: currentUserPublicKey)
        restoreCrewReach()
        showFeedSettings = false
        fetchCurrentUserFollowList()
        supplementStore.updateSelectionPublicKey(currentUserPublicKey)
        let didChangeFilter = restorePersistedFeedFilter()
        feedController.resetForIdentityChange()
        if !didChangeFilter {
          applyFeedScope()
        }
      }
      .onChange(of: storedRelays.activeRelayAddresses) { oldRelays, newRelays in
        guard oldRelays != newRelays else { return }
        feedController.reset()
        syncPreviewRelay()
      }
      .onChange(of: crewRequest, initial: true) { _, request in
        nostrData.crewGraph.select(request)
      }
      .onChange(of: crewPublicKeys) { _, _ in
        // Crew itself follows `currentFeedScope`; another section only needs
        // its adjacent Crew preview to match the new membership.
        if textNotesFilter != .crew { prepareAdjacentSectionPreviews() }
      }
      .observingFollowing(of: currentUserPublicKey, into: $viewerFollowing)
  }

  private var homeStateDrivenContent: some View {
    homeAccountStateContent
      .onChange(of: textNotesFilter) { oldValue, newValue in
        persistFeedFilter(newValue)
      }
      .onChange(of: currentFeedScope) { _, newScope in
        // A swipe applies its section as it commits; this covers the rest.
        guard feedController.scope != newScope else { return }
        applyFeedScope()
      }
      .onChange(of: feedController.sectionPreviewRevision) { _, _ in
        refreshVisibleSupplements()
      }
      .onChange(of: coordinator.attachmentLoadingMode) { _, _ in
        prefetchWarmMedia()
      }
      .onChange(of: visibleItemIDs) { _, _ in
        refreshVisibleSupplements()
        prefetchWarmMedia()
      }
      .onChange(of: initialContentIsReady) { _, isReady in
        guard isReady else { return }
        onInitialContentReady?()
      }
      .onChange(of: currentUserPublicKey) { _, newValue in
        supplementStore.updateSelectionPublicKey(newValue)
      }
      .onChange(of: feedController.liveCollectionState) { _, state in
        if case .inactive(needsRebase: true) = state {
          stopMediaPrefetch()
        }
      }

      .overlay(alignment: .top) {
        Group {
          if isNewPostsCounterVisible {
            NewPostsCounterButton(
              count: feedController.pendingNewerCount,
              action: loadNewPostsFromCounter
            )
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
          }
        }
        .animation(
          .spring(response: 0.24, dampingFraction: 0.86),
          value: isNewPostsCounterVisible
        )
      }
  }

  private func handleFeedDisappear() {
    viewIsVisible = false
    isLoadingNewPosts = false
    syncFeedViewportActivity()
    mediaPrefetcher?.stop()
    mediaPrefetcher = nil
    prefetchedMediaURLs.removeAll()
    nostrData.setPreviewRelayEnabled(false)
    pullRefresh.reset()
  }

  private func handleFeedAppear() {
    viewIsVisible = true
    syncFeedViewportActivity()
    startHomeSessionIfReady()
  }

  private func handleScenePhaseChange(_ newPhase: ScenePhase) {
    logLifecycle(
      "scene=\(newPhase) visible=\(viewIsVisible) atRoot=\(navigation.isAtRoot)"
    )
    syncFeedViewportActivity(for: newPhase)
    guard viewIsVisible, navigation.isAtRoot else { return }

    switch newPhase {
    case .active:
      nostrData.crewGraph.resume()
      syncPreviewRelay()
      let needsLatestRebase = feedController.setActive(true)
      if needsLatestRebase {
        Task {
          await returnToLatest()
        }
      }
    case .inactive, .background:
      feedController.setActive(false)
      stopMediaPrefetch()
    @unknown default:
      break
    }
  }

  @ViewBuilder
  private var relayEmptyState: some View {
    ContentUnavailableView {
      Label(
        hasSavedRelays ? "No Active Relays" : "No Relays",
        systemImage: "antenna.radiowaves.left.and.right"
      )
    } description: {
      Text(
        hasSavedRelays
          ? "Turn on at least one relay to load posts."
          : "Add a relay to start loading posts."
      )
    } actions: {
      Button(hasSavedRelays ? "Manage Relays" : "Choose a Relay") {
        if accessState.requiresSetup && !hasSavedRelays {
          presentWelcome(expand: true)
        } else {
          onRelaysTap?()
        }
      }
      .buttonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 96)
  }

  private var relayResolutionState: some View {
    ContentUnavailableView {
      Label("Finding Your Relays", systemImage: "antenna.radiowaves.left.and.right")
    } description: {
      Text("Checking your published relay list for this account.")
    } actions: {
      ProgressView()
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 96)
  }

  @ViewBuilder
  private var feedEmptyState: some View {
    ContentUnavailableView {
      Label(feedEmptyStateTitle, systemImage: feedEmptyStateSystemImage)
    } description: {
      Text(feedEmptyStateDescription)
    } actions: {
      switch textNotesFilter {
      case .verse where !hasActiveVerseFilters:
        Button("Edit My Verse", systemImage: "slider.horizontal.3") {
          openFeedSettings(.verse)
        }
          .buttonStyle(.borderedProminent)
      case .crew:
        Button("Search", systemImage: "magnifyingglass", action: openSearch)
          .buttonStyle(.borderedProminent)
      default:
        EmptyView()
      }
    }
    .frame(maxWidth: .infinity)
    .padding(.top, 96)
  }

  private var feedEmptyStateTitle: String {
    switch textNotesFilter {
    case .global:
      return "No Posts Yet"
    case .verse:
      return hasActiveVerseFilters ? "No My Verse Posts" : "No Active Watchers"
    case .crew:
      return "No Crew Posts"
    }
  }

  private var feedEmptyStateDescription: String {
    switch textNotesFilter {
    case .global:
      return "No recent posts were returned by your active relays."
    case .verse:
      return hasActiveVerseFilters
        ? "No recent posts match your active watchers."
        : "Add a watcher to build your My Verse feed."
    case .crew:
      return crewPublicKeys.isEmpty
        ? "Follow people to build your Crew feed."
        : "No recent posts were returned for your Crew."
    }
  }

  private var feedEmptyStateSystemImage: String {
    switch textNotesFilter {
    case .global:
      return "message"
    case .verse:
      return "sparkles"
    case .crew:
      return "person.3"
    }
  }

  private func requestKeySetup() {
    if accessState.requiresSetup {
      presentWelcome(expand: true)
      return
    }

    keyManager.requestSigningKey { showKeyGenerator = true }
  }

  private func confirmWelcomeRelays(_ roles: LocalRelayRoles) async -> Bool {
    let ownerPublicKey = keyManager.publicKeyHex(for: keyManager.selectedKey)
    // A keypair authorizes Relay Changes before anything changes, so a
    // canceled authentication leaves the relay configuration as it was.
    var privateKeyHex: String?
    if keyManager.selectedPrivateKeyHex != nil, ownerPublicKey != nil {
      guard let authorizedKey = await keyManager.authorizedPrivateKey(for: .relayChanges) else {
        return false
      }
      privateKeyHex = authorizedKey
    }

    guard nostrData.storedRelays.replaceActiveConfiguration(
      ownerPublicKey: ownerPublicKey,
      roles: roles
    ) else {
      return false
    }

    nostrData.bootstrapConfiguredRelays()
    didBootstrapRelays = true
    feedController.reset()

    guard let privateKeyHex, let ownerPublicKey else {
      return true
    }

    do {
      try await PublishedRelayListCoordinator.shared.publishAdvertisedLists(
        privateKeyHex: privateKeyHex,
        publicKey: ownerPublicKey,
        roles: roles,
        modelContainer: nostrData.modelContainer,
        messagingService: MessagingService(),
        includeOutbox: true,
        includeInbox: true
      )
      return true
    } catch {
      return false
    }
  }

  private func completeWelcome(key: String, interests: Set<String>) -> Bool {
    guard let normalizedKey = keyManager.normalizedKey(key),
      let ownerPublicKey = keyManager.publicKeyHex(for: normalizedKey)
    else {
      return false
    }

    let didSelectKey: Bool
    if keyManager.storedKeys.contains(normalizedKey) {
      keyManager.selectKey(normalizedKey)
      didSelectKey = keyManager.selectedKey == normalizedKey
    } else {
      didSelectKey = keyManager.saveKey(normalizedKey)
    }

    guard didSelectKey else { return false }

    if keyManager.normalizedKey(keyManager.pendingKeypair.privkey_bech32 ?? "") == normalizedKey {
      keyManager.regeneratePendingKeypair()
    }
    saveWelcomeInterests(interests, ownerPublicKey: ownerPublicKey)
    onboardingPreviewInterests.removeAll()
    return true
  }

  private func completeWelcomeNavigation() {
    onWelcomeCompleted?()
  }

  private func updateOnboardingPreviewInterests(_ interests: Set<String>) {
    onboardingPreviewInterests = interests
  }

  private func saveWelcomeInterests(
    _ interests: Set<String>,
    ownerPublicKey: String
  ) {
    let normalizedInterests = Set(
      interests.compactMap { interest -> String? in
        let normalized = interest
          .trimmingCharacters(
            in: CharacterSet(charactersIn: "#").union(.whitespacesAndNewlines)
          )
          .lowercased()
        return normalized.isEmpty ? nil : normalized
      }
    ).sorted()
    guard !normalizedInterests.isEmpty else {
      HomeFeedFilterPreferences.setFilter(.global, for: ownerPublicKey)
      textNotesFilter = .global
      return
    }

    let watcherID = VerseWatcher.defaultID(forPublicKey: ownerPublicKey)
    let existingWatcher = verseWatchers.first { $0.id == watcherID }
    let watcher = existingWatcher ?? VerseWatcher(
      id: watcherID,
      ownerPublicKey: ownerPublicKey,
      title: "My Interests"
    )

    watcher.title = "My Interests"
    watcher.termsText = normalizedInterests.map { "#\($0)" }.joined(separator: " ")
    watcher.isEnabled = true
    watcher.updatedAt = Date()

    if existingWatcher == nil {
      modelContext.insert(watcher)
    }

    do {
      try modelContext.save()
      HomeFeedFilterPreferences.setFilter(.verse, for: ownerPublicKey)
      textNotesFilter = .verse
    } catch {
      EfimerousManager.shared.showMessage("Could not save interests")
    }
  }

  private func returnToLatest(showsNoNewCrewFeedback: Bool = false) async {
    guard viewIsVisible, navigation.isAtRoot else {
      logLifecycle(
        "refresh-to-latest ignored visible=\(viewIsVisible) atRoot=\(navigation.isAtRoot)"
      )
      return
    }

    let outcome = await feedController.refreshToLatest()
    switch outcome {
    case .updated:
      break
    case .upToDate:
      guard showsNoNewCrewFeedback,
        textNotesFilter == .crew,
        viewIsVisible,
        navigation.isAtRoot
      else {
        return
      }
      EfimerousManager.shared.showMessage("No new Crew posts to show.")
      return
    case .failed:
      guard showsNoNewCrewFeedback, viewIsVisible, navigation.isAtRoot else { return }
      EfimerousManager.shared.showMessage("Couldn't load new posts. Try again.")
      return
    case .unavailable:
      return
    }

    prefetchWarmMedia()
    guard viewIsVisible, navigation.isAtRoot else {
      logLifecycle(
        "refresh completed without presentation visible=\(viewIsVisible) atRoot=\(navigation.isAtRoot)"
      )
      return
    }

    expandToolbar()
    scrollToTopRequestID += 1
  }

  private func logLifecycle(_ message: @autoclosure () -> String) {
    #if DEBUG
      print("[HomeLifecycle] \(message())")
    #endif
  }

  private func syncFeedViewportActivity(for phase: ScenePhase? = nil) {
    let resolvedPhase = phase ?? scenePhase
    feedController.setViewportActive(
      viewIsVisible && navigation.isAtRoot && resolvedPhase == .active
    )
  }

  private func openMessages() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    guard canSignEvents else {
      requestKeySetup()
      return
    }

    onMessagesTap?()
  }

  private func updateToolbarCollapseState(from previousState: FeedScrollState, to scrollState: FeedScrollState) {
    guard viewIsVisible, !shouldShowWelcome else {
      expandToolbar()
      return
    }

    guard scrollState.isBeyondToolbarCollapseOffset else {
      expandToolbar()
      return
    }

    if scrollState.scrollOffsetBucket < previousState.scrollOffsetBucket {
      expandToolbar()
    } else if scrollState.scrollOffsetBucket > previousState.scrollOffsetBucket {
      setToolbarCollapsed(true)
    }
  }

  private func updateFeedScroll(offset: CGFloat) {
    let scrollState = FeedScrollState(offset: offset)
    guard scrollState != feedScrollState else { return }

    let previousState = feedScrollState
    feedScrollState = scrollState
    feedController.recordScrollOffset(
      points: scrollState.scrollOffsetBucket * Int(FeedScrollState.scrollDirectionBucketSize)
    )
    updateToolbarCollapseState(from: previousState, to: scrollState)
  }

  private var isNewPostsCounterVisible: Bool {
    feedController.pendingNewerCount > 0
      && !isLoadingNewPosts
      && allowsPrimaryChrome
      && pullRefresh.progress == 0
      && !pullRefresh.isRefreshing
  }

  private func loadNewPostsFromCounter() {
    guard !isLoadingNewPosts, !pullRefresh.isRefreshing else { return }

    isLoadingNewPosts = true
    scrollToTopRequestID += 1
    pullRefresh.refresh(revealingHeader: true) {
      defer { isLoadingNewPosts = false }
      await returnToLatest(showsNoNewCrewFeedback: true)
    }
  }

  private func finishPullGesture() {
    if pullRefresh.dragEnded() {
      requestPullRefresh()
    }
  }

  private func requestPullRefresh() {
    guard viewIsVisible,
      navigation.isAtRoot,
      !shouldShowWelcome
    else {
      return
    }

    pullRefresh.refresh {
      await returnToLatest(showsNoNewCrewFeedback: true)
    }
  }

  private func expandToolbar() {
    setToolbarCollapsed(false)
  }

  private func setToolbarCollapsed(_ isCollapsed: Bool) {
    guard isToolbarCollapsed != isCollapsed else { return }
    isToolbarCollapsed = isCollapsed
  }

  private func requestOlderFeedPage(reason: String) {
    guard viewIsVisible,
      navigation.isAtRoot,
      !shouldShowRelayEmptyState,
      !shouldShowFeedEmptyState,
      feedController.canLoadOlder
    else {
      return
    }

    guard !feedController.isLoadingOlder else { return }

    feedController.loadOlder(trigger: reason)
  }

  private func openMenu() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    onMenuTap?()
  }

  private func openSearch() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    navigation.popToRoot(reason: "home-search")
    navigation.push(.search)
  }

  private func openNotifications() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    guard currentUserPublicKey != nil else {
      requestKeySetup()
      return
    }

    onNotificationsTap?()
  }

  private func openCurrentProfile() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    guard let currentUserPublicKey else {
      requestKeySetup()
      return
    }

    navigation.popToRoot(reason: "home-current-profile")
    navigation.push(.profile(publicKey: currentUserPublicKey))
  }

  private func openFeedSettings(_ section: FeedSettingsSection) {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    guard currentUserPublicKey != nil else {
      requestKeySetup()
      return
    }

    feedSettingsSection = section
    showFeedSettings = true
  }

  private func setCrewReach(_ reach: CrewReach) {
    guard crewReach != reach, let currentUserPublicKey else { return }
    CrewReachPreferences.setReach(reach, for: currentUserPublicKey)
    crewReach = reach
  }

  private func restoreCrewReach() {
    guard let currentUserPublicKey else {
      crewReach = .following
      return
    }
    crewReach = CrewReachPreferences.reach(for: currentUserPublicKey)
  }

  private func fetchCurrentUserFollowList() {
    guard let currentUserPublicKey else { return }
    nostrData.fetchContactList(forPublicKey: currentUserPublicKey)
  }

  private var feedContent: some View {
    let placeholder = feedPlaceholder
    return FeedCollectionView(
      header: placeholder,
      rows: feedRows,
      footer: placeholder == nil ? feedController.olderPageState : .hidden,
      scrollToTopRequest: scrollToTopRequestID,
      contentIdentity: feedController.listIdentity,
      rowSpacing: 20,
      contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 112, trailing: 0),
      headerContent: { placeholder in
        feedPlaceholderView(placeholder)
          .feedCellEnvironment(cellEnvironment)
      },
      rowContent: feedCell,
      footerContent: { state in
        olderFeedLoader(state)
          .padding(.horizontal)
      },
      onNearEnd: {
        requestOlderFeedPage(reason: "near-end")
      },
      onScrollOffsetChange: updateFeedScroll,
      onPull: pullRefresh.updatePull,
      onDragEnded: finishPullGesture,
      onPrefetchRows: { rows in
        EventRenderCache.shared.prerender(rows.map { EventViewModel(feedItem: $0.item) })
      }
    )
    .ignoresSafeArea(.container, edges: .vertical)
  }

  private var feedPlaceholder: HomeFeedPlaceholder? {
    if shouldShowRelayResolutionState {
      return .resolvingRelays
    }
    if shouldShowRelayEmptyState {
      return .noRelays(hasSavedRelays: hasSavedRelays)
    }
    guard textNotes.isEmpty else { return nil }
    if feedController.isLoadingNewer || feedController.isLoadingOlder {
      return .skeleton(count: feedController.isLoadingNewer ? 10 : 3)
    }
    if shouldShowFeedEmptyState {
      return .noPosts(filter: textNotesFilter, hasActiveVerseFilters: hasActiveVerseFilters)
    }
    return nil
  }

  @ViewBuilder
  private func feedPlaceholderView(_ placeholder: HomeFeedPlaceholder) -> some View {
    VStack(alignment: .leading, spacing: 20) {
      switch placeholder {
      case .resolvingRelays:
        relayResolutionState
      case .skeleton(let count):
        FeedSkeletonBatch(count: count)
      case .noRelays:
        relayEmptyState
          .padding(.horizontal)
      case .noPosts:
        feedEmptyState
          .padding(.horizontal)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var feedRows: [HomeFeedRow] {
    guard !shouldShowRelayResolutionState, !shouldShowRelayEmptyState else { return [] }
    return textNotes.map { item in
      HomeFeedRow(
        item: item,
        supplement: supplementStore.supplement(for: item),
        isPreviewMode: isPreviewMode
      )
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

  private func feedCell(_ row: HomeFeedRow) -> some View {
    feedCell(row, filter: textNotesFilter)
  }

  private func feedCell(_ row: HomeFeedRow, filter: TextNotesFilter) -> some View {
    VStack(spacing: 20) {
      feedEventRow(row, filter: filter)
        .padding(.horizontal)
      Divider()
    }
    .feedCellEnvironment(cellEnvironment)
  }

  @ViewBuilder
  private func olderFeedLoader(_ state: FeedOlderPageState) -> some View {
    switch state {
    case .available, .loading:
      FeedOlderFooterLoader(isLoading: state == .loading)
    case .reachedEnd:
      Text("No earlier posts")
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    case .hidden:
      EmptyView()
    }
  }

  @ViewBuilder
  private func feedEventRow(_ row: HomeFeedRow, filter: TextNotesFilter) -> some View {
    FeedEventView(
      feedItem: row.item,
      supplement: row.supplement,
      allowsFollow: filter == .global || filter == .verse,
      // Follow state is the account's own list, never Crew's wider circles.
      isFollowedByViewer: currentViewerFollowing?.follows(row.item.pubkey) == true,
      onInteractionRequiresKey: requestKeySetup
    )
    .equatable()
    .frame(maxWidth: .infinity, alignment: .leading)
    .overlay {
      if row.isPreviewMode {
        Rectangle()
          .fill(Color.clear)
          .contentShape(Rectangle())
          .onTapGesture {
            presentWelcome(expand: true)
          }
          .accessibilityLabel("Finish setup to open this post")
      }
    }
  }

  private func presentWelcome(expand: Bool) {
    if welcomeFlowMode == nil {
      syncWelcomeFlow()
    }

    isWelcomePresented = welcomeFlowMode != nil
    if expand {
      guestWelcomeDetent = .large
    }
  }

  private func syncWelcomeFlow() {
    guard accessState.requiresSetup else {
      isWelcomePresented = false
      welcomeFlowMode = nil
      onboardingPreviewInterests.removeAll()
      return
    }

    guestWelcomeDetent = .medium

    let nextFlowMode: WelcomeFlowMode?
    switch (accessState.needsRelay, accessState.needsIdentity) {
    case (true, true):
      nextFlowMode = .full
    case (true, false):
      nextFlowMode = .relayOnly
    case (false, true):
      nextFlowMode = .identityOnly
    case (false, false):
      nextFlowMode = nil
    }

    welcomeFlowMode = nextFlowMode

    presentWelcomeWhenReady()
  }

  private func presentWelcomeWhenReady() {
    guard welcomeCanPresent else { return }
    isWelcomePresented = true
  }

  private func syncPreviewRelay() {
    nostrData.setPreviewRelayEnabled(accessState.requiresSetup && !hasActiveRelays)
  }

  /// A swipe's commit. The live feed takes the section's rows in the same
  /// update that removes the incoming preview, so no frame shows the old
  /// section's rows in its place.
  private func commitFeedSection(_ section: TextNotesFilter) {
    textNotesFilter = section
    applyFeedScope()
  }

  private func applyFeedScope() {
    let scope = currentFeedScope
    _ = feedController.setScope(scope, owner: currentUserPublicKey, bootstrapImmediately: false)
    nostrData.updateHomeFeedScope(scope)
    _ = feedController.restoreCachedPage()
    refreshVisibleSupplements()
    prefetchWarmMedia()
    if feedController.needsInitialContent,
      viewIsVisible,
      navigation.isAtRoot,
      scenePhase == .active
    {
      feedController.requestLatestBootstrap()
    }
    prepareAdjacentSectionPreviews()
  }

  private func prepareAdjacentSectionPreviews() {
    feedController.prepareSectionPreviews(
      for: Self.feedSectionOrder
        .filter { $0 != textNotesFilter }
        .map(feedScope(for:))
    )
  }

  @discardableResult
  private func restorePersistedFeedFilter() -> Bool {
    guard let verseOwnerPublicKey else {
      if textNotesFilter != .global {
        textNotesFilter = .global
        return true
      }
      return false
    }

    let persistedFilter = HomeFeedFilterPreferences.filter(for: verseOwnerPublicKey)
    guard textNotesFilter != persistedFilter else { return false }
    textNotesFilter = persistedFilter
    return true
  }

  private func persistFeedFilter(_ filter: TextNotesFilter) {
    guard let verseOwnerPublicKey else { return }
    HomeFeedFilterPreferences.setFilter(filter, for: verseOwnerPublicKey)
  }

  private func refreshVisibleSupplements() {
    supplementStore.update(
      items: feedController.visibleItems,
      cachedItems: feedController.retainedPresentationItems(),
      selectedPublicKeyHex: currentUserPublicKey
    )
  }

  private func startHomeSessionIfReady() {
    guard HomeSessionLifecycle.canStart(
      viewIsVisible: viewIsVisible,
      navigationIsAtRoot: navigation.isAtRoot,
      initialLoadIsAllowed: canStartInitialLoad
    ) else {
      return
    }

    syncWelcomeFlow()
    syncPreviewRelay()
    restorePersistedFeedFilter()
    restoreCrewReach()
    feedController.configure(
      modelContainer: nostrData.modelContainer,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
    supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
    let needsLatestRebase = scenePhase == .active ? feedController.setActive(true) : false
    applyFeedScope()
    if initialContentIsReady {
      onInitialContentReady?()
    }
    presentWelcomeWhenReady()
    if nostrData.isNetworkEnabled, !didBootstrapRelays {
      nostrData.bootstrapConfiguredRelays()
      didBootstrapRelays = true
    }
    fetchCurrentUserFollowList()
    refreshVisibleSupplements()
    prefetchWarmMedia()
    if needsLatestRebase {
      logLifecycle("latest rebase available after appear; refreshing automatically")
      Task {
        await returnToLatest()
      }
    }
  }

  private func prefetchWarmMedia() {
    var seenURLs = Set<URL>()
    var urls: [URL] = []

    for textNote in warmTextNotes where urls.count < Self.mediaPrefetchURLLimit {
      guard shouldPrefetchMedia(for: textNote) else { continue }

      for imageURL in EventRenderCache.shared.rendered(for: EventViewModel(feedItem: textNote)).imageUrls
        where seenURLs.insert(imageURL).inserted
      {
        urls.append(imageURL)
        if urls.count == Self.mediaPrefetchURLLimit {
          break
        }
      }
    }

    guard urls != prefetchedMediaURLs else { return }
    prefetchedMediaURLs = urls

    guard !urls.isEmpty else {
      mediaPrefetcher?.stop()
      mediaPrefetcher = nil
      return
    }

    mediaPrefetcher?.stop()
    mediaPrefetcher = ImagePrefetcher(
      urls: urls,
      options: [
        .processor(DownsamplingImageProcessor(size: CGSize(width: 1_024, height: 768)))
      ]
    )
    mediaPrefetcher?.start()
  }

  private func stopMediaPrefetch() {
    mediaPrefetcher?.stop()
    mediaPrefetcher = nil
    prefetchedMediaURLs.removeAll(keepingCapacity: false)
  }

  private func shouldPrefetchMedia(for textNote: FeedItem) -> Bool {
    guard ContentSafetyPolicy.allowsAttachmentDownload(
      isSensitive: textNote.isSensitiveContent,
      reason: textNote.sensitiveContentReason,
      hashtags: textNote.hashtags,
      tags: textNote.tags,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings
    ) else {
      return false
    }

    switch coordinator.selectedAttachmentLoadingMode {
    case .automatically:
      return true
    case .askFirst:
      return false
    }
  }
}
enum OnboardingFeedPreview {
  static func scope(for interests: Set<String>) -> FeedScope {
    let normalizedInterests = Set(
      interests.compactMap { interest -> String? in
        let normalized = interest
          .trimmingCharacters(
            in: CharacterSet(charactersIn: "#").union(.whitespacesAndNewlines)
          )
          .lowercased()
        return normalized.isEmpty ? nil : normalized
      }
    )

    guard !normalizedInterests.isEmpty else { return .global }
    return .verse(authors: [], hashtags: normalizedInterests)
  }
}

private struct FeedScrollState: Equatable {
  private static let toolbarCollapseOffset: CGFloat = 28
  static let scrollDirectionBucketSize: CGFloat = 12

  let isBeyondToolbarCollapseOffset: Bool
  let scrollOffsetBucket: Int

  init(offset: CGFloat) {
    isBeyondToolbarCollapseOffset = offset > Self.toolbarCollapseOffset
    scrollOffsetBucket = Int(max(0, offset) / Self.scrollDirectionBucketSize)
  }
}

/// What the feed shows while it has no posts. Its values are everything the
/// placeholder reads, so its cell is reconfigured whenever one changes.
private enum HomeFeedPlaceholder: Equatable {
  case resolvingRelays
  case skeleton(count: Int)
  case noRelays(hasSavedRelays: Bool)
  case noPosts(filter: HomeView.TextNotesFilter, hasActiveVerseFilters: Bool)
}

private struct HomeFeedRow: Identifiable, Equatable {
  let item: FeedItem
  let supplement: FeedEventSupplement?
  let isPreviewMode: Bool

  var id: String { item.id }
}


/// A section while a swipe moves it in: the feed's skeletons, laid out like
/// the feed's first rows.
private struct FeedSectionSkeletonColumn: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      FeedSkeletonBatch(count: 4, isAnimated: false)
    }
    .padding(.top, 16)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
  }
}

private struct FeedSkeletonBatch: View {
  let count: Int
  var isAnimated = true

  var body: some View {
    ForEach(0..<count, id: \.self) { _ in
      EventSkeletonView(isAnimated: isAnimated)
        .padding(.horizontal)
      Divider()
        .frame(maxWidth: .infinity)
    }
  }
}

private struct FeedOlderFooterLoader: View {
  let isLoading: Bool

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: 44, height: 44)

      VStack(alignment: .leading, spacing: 10) {
        Capsule()
          .fill(SkeletonTone.strong)
          .frame(width: 132, height: 14)

        VStack(alignment: .leading, spacing: 7) {
          Capsule()
            .fill(SkeletonTone.medium)
            .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13)
          Capsule()
            .fill(SkeletonTone.soft)
            .frame(maxWidth: 220, minHeight: 13, maxHeight: 13)
        }

        HStack(spacing: 28) {
          ForEach(0..<4, id: \.self) { _ in
            Circle()
              .fill(SkeletonTone.soft)
              .frame(width: 18, height: 18)
          }
        }
      }
    }
    .skeletonShimmer(isActive: isLoading)
    .opacity(isLoading ? 0.9 : 0.55)
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 2)
    .animation(.easeInOut(duration: 0.16), value: isLoading)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(isLoading ? "Loading older posts" : "More posts available")
  }
}

struct FeedSettingsView: View {
  /// Feed Settings is its own presentation, so it owns its navigation path.
  @StateObject private var navigation = AppNavigation()
  @Environment(\.dismiss) private var dismiss

  let ownerPublicKey: String
  @Binding var selection: FeedSettingsSection
  @Binding var crewReach: CrewReach
  let graph: CrewGraphCoordinator
  let followingCount: Int
  let onVerseChange: () -> Void

  var body: some View {
    NavigationStack(path: $navigation.path) {
      VStack(spacing: 0) {
        Picker("Feed", selection: $selection) {
          ForEach(FeedSettingsSection.allCases) { section in
            Text(section.rawValue).tag(section)
          }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.vertical, 10)

        Divider()

        switch selection {
        case .crew:
          CrewSettingsContent(
            owner: ownerPublicKey,
            reach: $crewReach,
            graph: graph,
            followingCount: followingCount
          )
        case .verse:
          VerseWatchersContent(
            ownerPublicKey: ownerPublicKey,
            onChange: onVerseChange
          )
        }
      }
      .navigationTitle("Feed Settings")
      .navigationBarTitleDisplayMode(.inline)
      .navigationDestination(for: AppNavigation.Route.self) { route in
        AppRouteDestination(route: route)
      }
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
    }
    .environmentObject(navigation)
    .environment(graph)
    .onChange(of: ownerPublicKey) { _, _ in
      navigation.popToRoot(reason: "feed-settings-account-change")
    }
    .onChange(of: graph.request?.owner) { _, _ in
      navigation.popToRoot(reason: "feed-settings-crew-owner-change")
    }
  }
}

/// The active key's saved ranking, pushed from Feed Settings. Rows reuse the
/// profile Following list so names, avatars and paging behave the same.
struct TrustedAccountsView: View {
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var safety: ContentSafetyStore
  /// Feed Settings provides the coordinator it shows; elsewhere use the app's.
  @Environment(CrewGraphCoordinator.self) private var providedGraph: CrewGraphCoordinator?
  @State private var rowLimit = ContactProfileListContent.pageSize
  let owner: String

  private var entries: [CircleOfTrustPolicy.Entry] {
    let graph = providedGraph ?? nostrData.crewGraph
    guard graph.request?.owner == owner else { return [] }
    return graph.snapshot?.entries.filter { !safety.isBlocked($0.publicKey) } ?? []
  }

  var body: some View {
    let entries = entries
    let counts = Dictionary(
      entries.map { ($0.publicKey, $0.sharedCount) }, uniquingKeysWith: { first, _ in first }
    )
    let keys = entries.map(\.publicKey)
    Group {
      if keys.isEmpty {
        ContentUnavailableView("No Trusted Accounts", systemImage: "person.2")
      } else {
        ContactProfileListContent(
          keys: Array(keys.prefix(rowLimit)),
          prefetchKeys: Array(keys.dropFirst(rowLimit).prefix(ContactProfileListContent.pageSize)),
          totalCount: keys.count,
          onRequestNextPage: {
            rowLimit = min(rowLimit + ContactProfileListContent.pageSize, keys.count)
          },
          detail: { key in
            counts[key].map { Text("Followed by ^[\($0) person](inflect: true) you follow") }
          },
          showsCopyMenu: true
        )
      }
    }
    .navigationTitle("Trusted Accounts")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct CrewSettingsContent: View {
  @EnvironmentObject private var safety: ContentSafetyStore
  let owner: String
  @Binding var reach: CrewReach
  let graph: CrewGraphCoordinator
  let followingCount: Int

  private var trusted: [CircleOfTrustPolicy.Entry]? {
    guard reach == .circleOfTrust, graph.request?.owner == owner else { return nil }
    return graph.snapshot?.entries.filter { !safety.isBlocked($0.publicKey) }
  }

  var body: some View {
    List {
      Section {
        Picker("Crew reach", selection: $reach) {
          ForEach(CrewReach.allCases) { option in
            Text(option.title).tag(option)
          }
        }
        .pickerStyle(.inline)
        .labelsHidden()
      } header: {
        Text("Crew")
      } footer: {
        Text("Everyone you follow stays in Crew. Circle of Trust adds up to \(CircleOfTrustPolicy.maximumTrustedAccounts) people followed by at least \(CircleOfTrustPolicy.minimumSharedFollows) of them, ranked by shared follows.")
      }

      Section {
        LabeledContent("Following", value: followingCount.formatted())
        if reach == .circleOfTrust {
          let snapshot = graph.snapshot
          let total = graph.request?.following.count ?? followingCount
          if let trusted, !trusted.isEmpty {
            NavigationLink(value: AppNavigation.Route.trustedAccounts(owner: owner)) {
              LabeledContent("Trusted", value: trusted.count.formatted())
            }
          } else if let trusted {
            LabeledContent("Trusted", value: trusted.count.formatted())
          } else {
            LabeledContent("Trusted") {
              if total == 0 && graph.request != nil {
                Text("0")
              } else {
                Text("—").accessibilityLabel("Unavailable")
              }
            }
          }
          LabeledContent("Lists read") {
            if let snapshot {
              Text("\(snapshot.sources.count) of \(total)")
            } else {
              Text("—").accessibilityLabel("Unavailable")
            }
          }
          LabeledContent("Last calculated") {
            if let date = snapshot?.calculatedAt {
              Text(date, format: .dateTime.year().month().day().hour().minute())
            } else if graph.request == nil || graph.isBusy {
              Text("Loading…")
            } else if graph.failed {
              Text("Unavailable")
            } else {
              Text("Never")
            }
          }
          Button("Recalculate Now") { graph.recalculate() }
            .disabled(graph.isBusy || graph.request?.online != true || total == 0)
        }
      } header: {
        Text("Status")
      } footer: {
        if reach == .circleOfTrust {
          VStack(alignment: .leading, spacing: 8) {
            refreshStatus
            Text("Recalculating checks every follow list and may take time. Crew can read follow lists and posts from people’s published relays. Your External Relay Reads setting still applies to linked events.")
          }
        }
      }
    }
  }

  @ViewBuilder
  private var refreshStatus: some View {
    if let request = graph.request {
      let total = request.following.count
      if total == 0 {
        Text("Follow people to build your circle.")
      } else if !request.online {
        Text("Connect to relays to recalculate.")
      } else if let activity = graph.activity {
        CrewGraphActivityView(activity: activity, total: total)
      } else if graph.failed {
        Label("Couldn’t update the circle. Try again.", systemImage: "exclamationmark.triangle")
      } else if let pending = graph.snapshot?.pending.count, pending > 0 {
        Text("^[\(pending) follow list](inflect: true) not confirmed yet")
      }
    } else {
      Text("Waiting for your follow list.")
    }
  }
}

/// What the running Circle of Trust pass is doing, in words built only from
/// the events it reports. The current step shimmers while it runs, the way
/// agent interfaces show live work.
private struct CrewGraphActivityView: View {
  let activity: JobState
  let total: Int

  private var isRanking: Bool {
    activity.step == CrewGraphRefreshJob.Step.ranking.rawValue
  }

  var body: some View {
    let checked = isRanking ? total : min(activity.done, total)
    let unanswered = activity.unansweredSourceCount
    VStack(alignment: .leading, spacing: 4) {
      ProgressView(value: Double(checked), total: Double(max(total, 1))) {
        Group {
          if isRanking {
            Text("Ranking shared follows")
          } else {
            Text("Reading \(checked) of ^[\(total) follow list](inflect: true)")
          }
        }
        .skeletonShimmer(isActive: activity.isRunning)
      }
      if !isRanking, unanswered > 0 {
        Text("^[\(unanswered) relay](inflect: true) not answering")
          .foregroundStyle(.secondary)
      }
    }
  }
}

struct VerseWatchersEditor: View {
  @Environment(\.dismiss) private var dismiss

  let ownerPublicKey: String
  let onChange: () -> Void

  var body: some View {
    NavigationStack {
      VerseWatchersContent(ownerPublicKey: ownerPublicKey, onChange: onChange)
        .navigationTitle("My Verse")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done") {
              dismiss()
            }
          }
        }
    }
  }
}

private struct VerseWatchersContent: View {
  @Environment(\.modelContext) private var modelContext

  let ownerPublicKey: String
  let onChange: () -> Void

  @Query private var watchers: [VerseWatcher]
  @State private var draft: VerseWatcherDraft?

  init(ownerPublicKey: String, onChange: @escaping () -> Void) {
    self.ownerPublicKey = ownerPublicKey
    self.onChange = onChange

    let owner = ownerPublicKey
    let descriptor = FetchDescriptor<VerseWatcher>(
      predicate: #Predicate { $0.ownerPublicKey == owner },
      sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
    )
    _watchers = Query(descriptor)
  }

  private var sortedWatchers: [VerseWatcher] {
    watchers.sorted {
      if $0.updatedAt == $1.updatedAt {
        return $0.title < $1.title
      }

      return $0.updatedAt > $1.updatedAt
    }
  }

  var body: some View {
    List {
      Section {
        if sortedWatchers.isEmpty {
          ContentUnavailableView {
            Label("Make My Verse Yours", systemImage: "sparkles")
          } description: {
            Text("Watchers are little radars you tune to topics, hashtags, or people. My Verse uses them to bring the posts you care about into one feed.")
          }
        } else {
          ForEach(sortedWatchers, id: \.id) { watcher in
            VerseWatcherRow(
              watcher: watcher,
              isEnabled: Binding(
                get: { watcher.isEnabled },
                set: { setWatcher(watcher, isEnabled: $0) }
              ),
              onEdit: {
                draft = VerseWatcherDraft(watcher: watcher)
              }
            )
            .swipeActions {
              Button(role: .destructive) {
                deleteWatcher(watcher)
              } label: {
                Label("Delete", systemImage: "trash")
              }
            }
          }
        }
      } header: {
        Text("Watchers")
      }

      Section {
        Button {
          draft = VerseWatcherDraft(ownerPublicKey: ownerPublicKey)
        } label: {
          Label("New Watcher", systemImage: "plus")
        }
      } footer: {
        Text("Each watcher follows #hashtags and people. My Verse shows posts from your relays that carry those hashtags or come from those people, and each watcher that is on gets its own pill in Search videos. Turn a watcher off to pause it without deleting it. Watchers are saved on this device and are not published.")
      }
    }
    .sheet(item: $draft) { draft in
      VerseWatcherDraftEditor(
        draft: draft,
        ownerPublicKey: ownerPublicKey,
        onCancel: {
          self.draft = nil
        },
        onSave: { savedDraft in
          saveDraft(savedDraft)
        }
      )
    }
  }

  private func setWatcher(_ watcher: VerseWatcher, isEnabled: Bool) {
    watcher.isEnabled = isEnabled
    watcher.updatedAt = Date()
    saveChanges()
  }

  private func deleteWatcher(_ watcher: VerseWatcher) {
    withAnimation {
      modelContext.delete(watcher)
      saveChanges()
    }
  }

  private func saveDraft(_ draft: VerseWatcherDraft) {
    let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
    let termsText = draft.termsText.trimmingCharacters(in: .whitespacesAndNewlines)

    guard !title.isEmpty || !termsText.isEmpty else {
      self.draft = nil
      return
    }

    let watcher = draft.watcher ?? VerseWatcher(ownerPublicKey: ownerPublicKey)
    watcher.title = title.isEmpty ? "Watcher" : title
    watcher.termsText = termsText
    watcher.isEnabled = draft.isEnabled
    watcher.updatedAt = Date()

    if draft.watcher == nil {
      modelContext.insert(watcher)
    }

    saveChanges()
    self.draft = nil
  }

  private func saveChanges() {
    try? modelContext.save()
    onChange()
  }
}

private struct VerseWatcherRow: View {
  let watcher: VerseWatcher
  @Binding var isEnabled: Bool
  let onEdit: () -> Void

  /// Stored profiles of the people the card shows, so it names them.
  @Query private var profiles: [RUserProfile]

  init(watcher: VerseWatcher, isEnabled: Binding<Bool>, onEdit: @escaping () -> Void) {
    self.watcher = watcher
    _isEnabled = isEnabled
    self.onEdit = onEdit

    let publicKeys = watcher.summary.shownItems.compactMap { item -> String? in
      guard case .person(let publicKey) = item else { return nil }
      return publicKey
    }
    _profiles = Query(filter: #Predicate<RUserProfile> { publicKeys.contains($0.publicKey) })
  }

  var body: some View {
    HStack(spacing: 12) {
      Button(action: onEdit) {
        VStack(alignment: .leading, spacing: 4) {
          Text(watcher.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Watcher" : watcher.title)
            .font(.body)
            .foregroundStyle(.primary)

          Text(summaryText)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .buttonStyle(.plain)

      Toggle("", isOn: $isEnabled)
        .labelsHidden()
    }
    .contentShape(Rectangle())
  }

  private func name(for publicKey: String) -> String? {
    profiles.first { $0.publicKey == publicKey }?.name
  }

  /// Hashtags and people (@name, or a short npub without a name) in secondary
  /// text; "+N more" in the tint, so it reads as more to see in the editor.
  private var summaryText: AttributedString {
    let summary = watcher.summary
    guard !summary.isEmpty else { return AttributedString(summary.plainText()) }

    var text = AttributedString(
      summary.shownItems
        .map { VerseWatcher.Summary.text(for: $0, name: name(for:)) }
        .joined(separator: " ")
    )
    if let moreText = summary.moreText {
      var more = AttributedString(moreText)
      more.swiftUI.foregroundColor = Color.accentColor
      more.swiftUI.font = Font.footnote.weight(.semibold)
      text += AttributedString(" ") + more
    }
    return text
  }
}

/// Where the watcher's filters field is, so its suggestions float under it.
private struct WatcherTermsFieldBoundsKey: PreferenceKey {
  static let defaultValue: Anchor<CGRect>? = nil

  static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
    value = value ?? nextValue()
  }
}

private struct VerseWatcherDraft: Identifiable {
  let id: String
  let watcher: VerseWatcher?
  var title: String
  var termsText: String
  var isEnabled: Bool

  init(ownerPublicKey: String) {
    self.id = UUID().uuidString
    self.watcher = nil
    self.title = ""
    self.termsText = ""
    self.isEnabled = true
  }

  init(watcher: VerseWatcher) {
    self.id = watcher.id
    self.watcher = watcher
    self.title = watcher.title
    self.termsText = watcher.termsText
    self.isEnabled = watcher.isEnabled
  }
}

private struct VerseWatcherDraftEditor: View {
  @Environment(\.dismiss) private var dismiss
  @Environment(\.modelContext) private var modelContext
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var title: String
  @State private var termsText: String
  @State private var isEnabled: Bool
  @State private var termsSelection = NSRange(location: 0, length: 0)
  /// The name or hashtag being completed at the caret.
  @State private var activeTermQuery: ComposerMentionQuery?
  /// How often each hashtag appears in notes cached from the person's relays.
  @State private var cachedHashtagCounts: [String: Int] = [:]
  @State private var peopleSearch = ProfileSearchController(options: .completion)

  let draft: VerseWatcherDraft
  let ownerPublicKey: String
  let onCancel: () -> Void
  let onSave: (VerseWatcherDraft) -> Void

  init(
    draft: VerseWatcherDraft,
    ownerPublicKey: String,
    onCancel: @escaping () -> Void,
    onSave: @escaping (VerseWatcherDraft) -> Void
  ) {
    self.draft = draft
    self.ownerPublicKey = ownerPublicKey
    self.onCancel = onCancel
    self.onSave = onSave
    _title = State(initialValue: draft.title)
    _termsText = State(initialValue: draft.termsText)
    _isEnabled = State(initialValue: draft.isEnabled)
  }

  private var canSave: Bool {
    !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !termsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  /// The filters field: people become `@name` pills (a short npub without a
  /// stored name), hashtags are tinted, and names and hashtags are completed.
  private var termsPillStyle: TextPillStyle {
    let modelContext = modelContext
    return TextPillStyle(
      pillRanges: VerseWatcher.personRanges(in:),
      label: { token in
        guard let publicKey = VerseWatcher.normalizedPublicKey(token) else { return token }
        return VerseWatcher.Summary.text(for: .person(publicKey: publicKey)) { key in
          var descriptor = FetchDescriptor<RUserProfile>(predicate: #Predicate { $0.publicKey == key })
          descriptor.fetchLimit = 1
          return try? modelContext.fetch(descriptor).first?.name
        }
      },
      tintedRanges: VerseWatcher.hashtagRanges(in:),
      activeQuery: Self.termQuery(in:selection:),
      autocapitalization: .none,
      autocorrection: .no
    )
  }

  /// The word at the caret as the field reports it: a person's name or a
  /// hashtag (`VerseWatcher.termQuery`).
  private static func termQuery(in text: String, selection: NSRange) -> ComposerMentionQuery? {
    guard selection.length == 0,
      let caret = Range(NSRange(location: selection.location, length: 0), in: text)?.lowerBound,
      let query = VerseWatcher.termQuery(in: text, caret: caret)
    else {
      return nil
    }
    return ComposerMentionQuery(
      query: query.text,
      replacementRange: NSRange(query.range, in: text),
      kind: query.kind == .hashtag ? .hashtag : .mention
    )
  }

  private var suggestedProfiles: [ProfileSearchProfile] {
    let added = Set(VerseWatcher.parseTerms(termsText).compactMap(VerseWatcher.normalizedPublicKey))
    return peopleSearch.results
      .compactMap(\.profile)
      .filter { !added.contains($0.publicKey) }
      .prefix(8)
      .map { $0 }
  }

  @ViewBuilder
  private var termSuggestions: some View {
    switch activeTermQuery?.kind {
    case .mention?:
      if !suggestedProfiles.isEmpty || peopleSearch.isSearchingRelays {
        ComposerMentionSuggestionList(
          profiles: suggestedProfiles,
          isSearching: peopleSearch.isSearchingRelays,
          onSelect: { profile in
            complete(with: bech32_pubkey(profile.publicKey) ?? profile.publicKey)
          }
        )
      }
    case .hashtag?:
      if !suggestedHashtags.isEmpty {
        HashtagSuggestionList(suggestions: suggestedHashtags) { suggestion in
          complete(with: "#\(suggestion.hashtag)")
        }
      }
    case nil:
      EmptyView()
    }
  }

  private var suggestedHashtags: [HashtagSuggestion] {
    guard let query = activeTermQuery, query.kind == .hashtag else { return [] }
    let added = Set(VerseWatcher(ownerPublicKey: ownerPublicKey, termsText: termsText).hashtags)
    return HashtagCompletion.suggestions(
      for: query.query,
      counts: cachedHashtagCounts,
      excluding: added
    )
  }

  private func searchPeople(for query: ComposerMentionQuery?) {
    guard let query, query.kind == .mention else {
      peopleSearch.cancel()
      return
    }
    let contentSafety = contentSafety
    peopleSearch.search(
      query.query,
      context: ProfileSearchController.Context(
        modelContext: modelContext,
        nostrData: nostrData,
        activePublicKey: ownerPublicKey,
        isBlocked: { contentSafety.isBlocked($0) }
      )
    )
  }

  /// Puts the chosen npub or hashtag where the word was typed.
  private func complete(with term: String) {
    guard let query = activeTermQuery,
      let range = Range(query.replacementRange, in: termsText)
    else {
      return
    }
    let termQuery = VerseWatcher.TermQuery(
      kind: query.kind == .hashtag ? .hashtag : .person,
      range: range,
      text: query.query
    )
    let result = VerseWatcher.replacing(termQuery, in: termsText, with: term)
    let caret = result.text.index(result.text.startIndex, offsetBy: result.caretOffset)
    termsText = result.text
    termsSelection = NSRange(caret..<caret, in: result.text)
    activeTermQuery = nil
    peopleSearch.cancel()
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Name", text: $title)
            .textInputAutocapitalization(.words)
        }

        Section {
          NostrComposerInput(
            text: $termsText,
            selection: $termsSelection,
            activeMentionQuery: $activeTermQuery,
            placeholder: "#bitcoin, #nostr, name...",
            pillStyle: termsPillStyle
          )
          .anchorPreference(key: WatcherTermsFieldBoundsKey.self, value: .bounds) { $0 }
        } header: {
          Text("Filters")
        } footer: {
          Text("Add #hashtags and people, separated by commas or spaces. Type # to see hashtags used on your relays, or a name to find a person; choosing one adds their npub. Words without # are not used.")
        }

        Section {
          Toggle("Enabled", isOn: $isEnabled)
        }
      }
      // The suggestions float over the form, under the filters field, as the
      // composer's do under its text: they never push the form around.
      .overlayPreferenceValue(WatcherTermsFieldBoundsKey.self) { anchor in
        GeometryReader { proxy in
          if let anchor {
            let field = proxy[anchor]
            termSuggestions
              .frame(width: field.width + 16)
              .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
              .offset(x: field.minX - 8, y: field.maxY + 10)
          }
        }
      }
      .onChange(of: activeTermQuery) { _, query in
        searchPeople(for: query)
      }
      .onAppear {
        cachedHashtagCounts = HashtagCompletion.cachedCounts(in: modelContext)
      }
      .onDisappear {
        peopleSearch.cancel()
      }
      .navigationTitle(draft.watcher == nil ? "New Watcher" : "Watcher")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel") {
            onCancel()
            dismiss()
          }
        }

        ToolbarItem(placement: .confirmationAction) {
          Button("Save") {
            var savedDraft = draft
            savedDraft.title = title
            savedDraft.termsText = termsText
            savedDraft.isEnabled = isEnabled
            onSave(savedDraft)
            dismiss()
          }
          .disabled(!canSave)
        }
      }
    }
  }
}

private struct EventSkeletonView: View {
  var isAnimated = true

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: 44, height: 44)

      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Capsule()
            .fill(SkeletonTone.strong)
            .frame(width: 132, height: 14)

          Capsule()
            .fill(SkeletonTone.soft)
            .frame(width: 36, height: 12)

          Spacer()
        }

        VStack(alignment: .leading, spacing: 7) {
          Capsule()
            .fill(SkeletonTone.medium)
            .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13)
          Capsule()
            .fill(SkeletonTone.soft)
            .frame(maxWidth: 260, minHeight: 13, maxHeight: 13)
        }

        RoundedRectangle(cornerRadius: 14, style: .continuous)
          .fill(SkeletonTone.soft)
          .aspectRatio(4 / 3, contentMode: .fit)

        Capsule()
          .fill(SkeletonTone.soft)
          .frame(width: 58, height: 18)
      }
    }
    .skeletonShimmer(isActive: isAnimated)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading")
    .padding(.vertical, 2)
  }
}

struct HomeView_Previews: PreviewProvider {
  static var previews: some View {
    HomeView(accessState: .readySigned)
      .environmentObject(AppNavigation())
      .environmentObject(NostrData.shared.initPreview())
      .environmentObject(Coordinator())
      .environmentObject(KeyManager())
      .environmentObject(ContentSafetyStore())
      .modelContainer(NostrData.shared.modelContainer)
  }
}

private enum HomeFeedFilterPreferences {
  private static let defaultsKeyPrefix = "home.feed.filter"

  static func filter(for publicKey: String) -> HomeView.TextNotesFilter {
    let key = defaultsKey(for: publicKey)
    guard let rawValue = UserDefaults.standard.string(forKey: key),
      let filter = HomeView.TextNotesFilter(rawValue: rawValue)
    else {
      return .global
    }

    return filter
  }

  static func setFilter(_ filter: HomeView.TextNotesFilter, for publicKey: String) {
    UserDefaults.standard.set(filter.rawValue, forKey: defaultsKey(for: publicKey))
  }

  private static func defaultsKey(for publicKey: String) -> String {
    "\(defaultsKeyPrefix).\(publicKey.lowercased())"
  }
}

@MainActor
final class FeedEventSupplementStore: ObservableObject {
  @Published private(set) var supplements: [String: FeedEventSupplement] = [:]

  private var modelContainer: ModelContainer?
  private weak var nostrData: NostrData?
  private var storeObserverID: UUID?
  /// Reposts and replies from the event store for `storedEngagementIDs`. It
  /// is read asynchronously, so the main thread never waits for the store;
  /// `refresh` uses the last result and runs again when a new one differs.
  private var storedEngagement = EventEngagementReader.Engagement()
  private var storedEngagementIDs = Set<String>()
  private var storedEngagementTask: Task<Void, Never>?
  private var loadingStoredEngagementIDs: Set<String>?
  private var activityObserverID: UUID?
  private var profileObserverID: UUID?
  private var visibleItems: [FeedItem] = []
  private var cachedItems: [FeedItem] = []
  private var selectedPublicKeyHex: String?
  private var profileMetadataRequests: [String: ProfileSearchRequest] = [:]
  private var lastProfileMetadataRequestAt: [String: Date] = [:]
  private let profileRefreshCooldown: TimeInterval = 30

  func configure(modelContainer: ModelContainer, nostrData: NostrData) {
    guard self.modelContainer == nil else { return }

    self.modelContainer = modelContainer
    self.nostrData = nostrData
    storeObserverID = RelayEventIngester.shared.observeStoredEvents { [weak self] events in
      self?.refreshIfAffected(byStored: events)
    }
    activityObserverID = nostrData.observePersistedActivityItems { [weak self] items in
      Task { @MainActor in
        self?.refreshIfAffected(by: items)
      }
    }
    profileObserverID = nostrData.observePersistedProfiles { [weak self] in
      Task { @MainActor in
        self?.refresh()
      }
    }
  }

  func update(
    items: [FeedItem],
    cachedItems: [FeedItem] = [],
    selectedPublicKeyHex: String?
  ) {
    let itemIDs = items.map(\.id)
    let cachedItemIDs = cachedItems.map(\.id)
    guard visibleItems.map(\.id) != itemIDs
      || self.cachedItems.map(\.id) != cachedItemIDs
      || self.selectedPublicKeyHex != selectedPublicKeyHex
    else {
      return
    }

    self.visibleItems = items
    self.cachedItems = cachedItems
    self.selectedPublicKeyHex = selectedPublicKeyHex
    nostrData?.updateVisibleZapReceiptTargets(Set(items.map(\.eventId)))
    refresh()
  }

  func updateSelectionPublicKey(_ publicKey: String?) {
    guard selectedPublicKeyHex != publicKey else { return }
    selectedPublicKeyHex = publicKey
    refresh()
  }

  func supplement(for item: FeedItem) -> FeedEventSupplement? {
    supplements[item.id]
  }

  private var presentedItems: [FeedItem] {
    var seen = Set<String>()
    return (visibleItems + cachedItems).filter { seen.insert($0.id).inserted }
  }

  /// Reposts and replies the event store just added for a presented note.
  private func refreshIfAffected(byStored events: [Event]) {
    let eventIDs = Set(presentedItems.map(\.eventId))
    guard EventEngagementReader.touches(events, eventIDs: eventIDs) else { return }
    loadStoredEngagement(for: eventIDs)
  }

  /// Reads the store's reposts and replies for these notes off the main
  /// thread; supplements are rebuilt only when the answer changed.
  private func loadStoredEngagement(for eventIDs: Set<String>) {
    storedEngagementTask?.cancel()
    loadingStoredEngagementIDs = eventIDs
    storedEngagementTask = Task { [weak self] in
      let engagement = await EventEngagementReader.engagement(for: eventIDs)
      guard !Task.isCancelled, let self else { return }
      self.loadingStoredEngagementIDs = nil
      self.storedEngagementIDs = eventIDs
      guard engagement != self.storedEngagement else { return }
      self.storedEngagement = engagement
      self.refresh()
    }
  }

  private func refreshIfAffected(by items: [ActivityItem]) {
    let targetEventIDs = Set(presentedItems.map(\.eventId))
    guard items.contains(where: { item in
      item.relatedEventID.map(targetEventIDs.contains) == true
    }) else {
      return
    }
    refresh()
  }

  private func refresh() {
    guard let modelContainer else {
      supplements = [:]
      return
    }

    let presentedItems = presentedItems
    guard !presentedItems.isEmpty else {
      supplements = [:]
      return
    }

    let context = ModelContext(modelContainer)
    let authorPublicKeys = Set(presentedItems.map(\.pubkey))
    let reposterPublicKeys = Set(presentedItems.compactMap(\.repost?.publicKey))
    let mentionPublicKeysByItemID = Dictionary(
      uniqueKeysWithValues: presentedItems.map { item in
        (
          item.id,
          Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8))
        )
      }
    )
    let mentionPublicKeys = Set(mentionPublicKeysByItemID.values.joined())
    let replyParentPublicKeysByItemID: [String: String] = Dictionary(
      uniqueKeysWithValues: presentedItems.compactMap { item -> (String, String)? in
        guard let publicKey = ThreadReplyContext(feedItem: item)?.parentAuthorPublicKey else {
          return nil
        }
        return (item.id, publicKey)
      }
    )
    let replyParentPublicKeys = Set(replyParentPublicKeysByItemID.values)
    let targetEventIDs = Set(presentedItems.map(\.eventId))
    let parentKeys = Set(presentedItems.map { "e:\($0.eventId)" })
    let zapReceiptsByEventID = fetchZapReceipts(
      for: targetEventIDs,
      in: context
    )
    let zapperPublicKeys = Set(
      zapReceiptsByEventID.values.joined().compactMap { receipt -> String? in
        receipt.isAnonymous ? nil : receipt.senderPublicKey
      }
    )
    let allProfileKeys = Array(
      authorPublicKeys
        .union(reposterPublicKeys)
        .union(zapperPublicKeys)
        .union(mentionPublicKeys)
        .union(replyParentPublicKeys)
    )
    let activeMentionPublicKeys = Set(
      visibleItems.flatMap { NostrInlineText.profileMentionPublicKeys(in: $0.content).prefix(8) }
    )
    let activeReplyParentPublicKeys = Set(
      visibleItems.compactMap { ThreadReplyContext(feedItem: $0)?.parentAuthorPublicKey }
    )
    let activeZapperPublicKeys = Set(
      visibleItems.flatMap { item in
        (zapReceiptsByEventID[item.eventId] ?? []).compactMap { receipt in
          receipt.isAnonymous ? nil : receipt.senderPublicKey
        }
      }
    )
    let activeProfileKeys = Array(
      Set(visibleItems.map(\.pubkey))
        .union(visibleItems.compactMap(\.repost?.publicKey))
        .union(activeMentionPublicKeys)
        .union(activeReplyParentPublicKeys)
        .union(activeZapperPublicKeys)
    )

    let profilesByPublicKey = fetchProfiles(
      for: allProfileKeys,
      in: context
    )
    let reactionsByEventID = fetchReactions(
      for: targetEventIDs,
      in: context
    )
    let repostsByEventID = fetchReposts(
      for: targetEventIDs,
      in: context
    )
    // Reposts and replies from the event store, merged with the older rows
    // only SwiftData still holds. A newly presented note is read in the
    // background and shown with its store counts once they arrive.
    let storedEngagement = storedEngagement
    if targetEventIDs != storedEngagementIDs, targetEventIDs != loadingStoredEngagementIDs {
      loadStoredEngagement(for: targetEventIDs)
    }
    let textRepliesByEventID = fetchTextReplies(
      for: targetEventIDs,
      in: context
    )
    let threadRepliesByParentKey = fetchThreadReplies(
      for: parentKeys,
      in: context
    )

    var updatedSupplements: [String: FeedEventSupplement] = [:]
    updatedSupplements.reserveCapacity(presentedItems.count)

    for item in presentedItems {
      let authorProfile = profilesByPublicKey[item.pubkey].map(FeedProfileSnapshot.init)
      let reposterProfile = item.repost.flatMap { repost in
        profilesByPublicKey[repost.publicKey].map(FeedProfileSnapshot.init)
      }

      let likerPublicKeys = Set(
        (reactionsByEventID[item.eventId] ?? [])
          .filter(\.isLike)
          .map(\.reactorPublicKey)
      )
      let reposterPublicKeySet = Set(
        (repostsByEventID[item.eventId] ?? [])
          .map { $0.publicKey.lowercased() }
      ).union(storedEngagement.reposterPublicKeys(of: item.eventId))
      let textReplies = textRepliesByEventID[item.eventId] ?? []
      let threadReplies = threadRepliesByParentKey["e:\(item.eventId)"] ?? []
      let commentIDs = Set(textReplies.map(\.eventId))
        .union(threadReplies.map(\.eventId))
        .union(storedEngagement.replyIDs(to: item.eventId))
      let selectedKey = selectedPublicKeyHex?.lowercased()
      let isCommentedBySelectedKey = selectedKey.map { key in
        textReplies.contains { $0.publicKey.lowercased() == key }
          || storedEngagement.hasReply(to: item.eventId, by: key)
          || threadReplies.contains {
            $0.threadItem()?.publicKey.lowercased() == key
          }
      } ?? false
      let zapReceipts = zapReceiptsByEventID[item.eventId] ?? []
      let zapAmountMillisatoshis = zapReceipts.reduce(Int64(0)) { partialResult, receipt in
        let sum = partialResult.addingReportingOverflow(receipt.amountMillisatoshis)
        return sum.overflow ? Int64.max : sum.partialValue
      }

      updatedSupplements[item.id] = FeedEventSupplement(
        authorProfile: authorProfile,
        reposterProfile: reposterProfile,
        mentionProfileNames: Dictionary(
          uniqueKeysWithValues: (mentionPublicKeysByItemID[item.id] ?? []).compactMap { publicKey in
            guard let name = profilesByPublicKey[publicKey]?.name else { return nil }
            return (publicKey, name)
          }
        ),
        likeCount: likerPublicKeys.count,
        commentCount: commentIDs.count,
        repostCount: reposterPublicKeySet.count,
        zapCount: zapReceipts.count,
        zapAmountMillisatoshis: zapAmountMillisatoshis,
        zapSenders: ZapSenderSummary.make(
          totals: ZapSenderAggregation.grouped(receipts: zapReceipts),
          profiles: profilesByPublicKey
        ),
        isLikedBySelectedKey: selectedPublicKeyHex.map(likerPublicKeys.contains) ?? false,
        isCommentedBySelectedKey: isCommentedBySelectedKey,
        isRepostedBySelectedKey: selectedKey.map(reposterPublicKeySet.contains) ?? false,
        isZappedBySelectedKey: selectedPublicKeyHex.map { publicKey in
          let key = publicKey.lowercased()
          return zapReceipts.contains { !$0.isAnonymous && $0.senderPublicKey.lowercased() == key }
        } ?? false,
        replyParentProfile: replyParentPublicKeysByItemID[item.id]
          .flatMap { profilesByPublicKey[$0] }
          .map(FeedProfileSnapshot.init)
      )
    }

    if supplements != updatedSupplements {
      supplements = updatedSupplements
    }
    refreshVisibleProfilesIfNeeded(
      publicKeys: activeProfileKeys,
      cachedProfilesByPublicKey: profilesByPublicKey
    )
  }

  private func refreshVisibleProfilesIfNeeded(
    publicKeys: [String],
    cachedProfilesByPublicKey: [String: RUserProfile]
  ) {
    guard let nostrData else { return }

    for publicKey in Set(publicKeys.map { $0.lowercased() }) {
      let cachedProfile = cachedProfilesByPublicKey[publicKey]

      if shouldRequestProfileMetadata(for: publicKey, cachedProfile: cachedProfile) {
        requestProfileMetadata(for: publicKey, using: nostrData)
      }

      guard let cachedProfile else { continue }
      let identifier = cachedProfile.nip05.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
      guard !identifier.isEmpty, NIP05.parse(identifier) != nil else { continue }
      guard NIP05VerificationPolicy.shouldRefresh(
        status: cachedProfile.nip05VerificationStatus,
        lastCheckedAt: cachedProfile.nip05LastCheckedAt
      ) else {
        continue
      }

      Task {
        await nostrData.verifyNIP05IfNeeded(
          forPublicKey: publicKey,
          identifier: identifier
        )
      }
    }
  }

  private func shouldRequestProfileMetadata(
    for publicKey: String,
    cachedProfile: RUserProfile?
  ) -> Bool {
    guard profileMetadataRequests[publicKey] == nil else { return false }

    if let lastRequestAt = lastProfileMetadataRequestAt[publicKey],
      Date().timeIntervalSince(lastRequestAt) < profileRefreshCooldown
    {
      return false
    }

    guard let cachedProfile else { return true }
    return !cachedProfile.hasFeedDisplayMetadata
  }

  private func requestProfileMetadata(for publicKey: String, using nostrData: NostrData) {
    lastProfileMetadataRequestAt[publicKey] = Date()
    let repository = NostrProfileSearchRepository(nostrData: nostrData)
    profileMetadataRequests[publicKey] = repository.search(
      mode: .publicKey(publicKey),
      limit: 1
    ) { [weak self] profiles in
      Task { @MainActor in
        guard let self else { return }
        self.profileMetadataRequests[publicKey] = nil
        self.refresh()

        guard let profile = profiles.first(where: { $0.publicKey == publicKey }) else { return }
        let identifier = profile.nip05.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        guard !identifier.isEmpty, NIP05.parse(identifier) != nil else { return }

        await nostrData.verifyNIP05IfNeeded(
          forPublicKey: publicKey,
          identifier: identifier
        )
      }
    }
  }

  private func fetchProfiles(
    for publicKeys: [String],
    in context: ModelContext
  ) -> [String: RUserProfile] {
    guard !publicKeys.isEmpty else { return [:] }

    let keys = Set(publicKeys)
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    )
    let profiles = (try? context.fetch(descriptor)) ?? []
    return Dictionary(
      profiles.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private func fetchReactions(
    for eventIDs: Set<String>,
    in context: ModelContext
  ) -> [String: [RReaction]] {
    guard !eventIDs.isEmpty else { return [:] }

    let descriptor = FetchDescriptor<RReaction>(
      predicate: #Predicate { eventIDs.contains($0.reactedEventId) }
    )
    let reactions = (try? context.fetch(descriptor)) ?? []
    return Dictionary(grouping: reactions, by: \.reactedEventId)
  }

  private func fetchZapReceipts(
    for eventIDs: Set<String>,
    in context: ModelContext
  ) -> [String: [RZapReceipt]] {
    guard !eventIDs.isEmpty else { return [:] }

    let descriptor = FetchDescriptor<RZapReceipt>(
      predicate: #Predicate { eventIDs.contains($0.targetEventId) }
    )
    let receipts = (try? context.fetch(descriptor)) ?? []
    return Dictionary(grouping: receipts, by: \.targetEventId)
  }

  private func fetchReposts(
    for eventIDs: Set<String>,
    in context: ModelContext
  ) -> [String: [RRepost]] {
    guard !eventIDs.isEmpty else { return [:] }

    let descriptor = FetchDescriptor<RRepost>(
      predicate: #Predicate { eventIDs.contains($0.targetEventId) }
    )
    let reposts = (try? context.fetch(descriptor)) ?? []
    return Dictionary(grouping: reposts, by: \.targetEventId)
  }

  private func fetchTextReplies(
    for eventIDs: Set<String>,
    in context: ModelContext
  ) -> [String: [RTextNote]] {
    guard !eventIDs.isEmpty else { return [:] }

    let descriptor = FetchDescriptor<RTextNote>(
      predicate: #Predicate { eventIDs.contains($0.replyEventId) }
    )
    let replies = (try? context.fetch(descriptor)) ?? []
    return Dictionary(grouping: replies, by: \.replyEventId)
  }

  private func fetchThreadReplies(
    for parentKeys: Set<String>,
    in context: ModelContext
  ) -> [String: [RThreadEvent]] {
    guard !parentKeys.isEmpty else { return [:] }

    let descriptor = FetchDescriptor<RThreadEvent>(
      predicate: #Predicate { parentKeys.contains($0.parentKey) }
    )
    let replies = (try? context.fetch(descriptor)) ?? []
    return Dictionary(grouping: replies, by: \.parentKey)
  }

  deinit {
    let nostrData = nostrData
    let activityObserverID = activityObserverID
    let profileObserverID = profileObserverID
    let profileMetadataRequests = profileMetadataRequests
    if let storeObserverID {
      RelayEventIngester.shared.removeObserver(storeObserverID)
    }
    storedEngagementTask?.cancel()

    Task { @MainActor in
      if let activityObserverID {
        nostrData?.removePersistedActivityObserver(activityObserverID)
      }
      if let profileObserverID {
        nostrData?.removePersistedProfileObserver(profileObserverID)
      }
      profileMetadataRequests.values.forEach { $0.cancel() }
    }
  }
}
