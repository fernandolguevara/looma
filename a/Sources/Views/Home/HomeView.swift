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
  var isSelectedTab = true
  var onInitialContentReady: (() -> Void)? = nil
  var onMenuTap: (() -> Void)? = nil
  var onNewPostTap: (() -> Void)? = nil
  var onSearchTap: (() -> Void)? = nil
  var onRelaysTap: (() -> Void)? = nil
  var onWelcomeCompleted: (() -> Void)? = nil

  @State private var textNotesFilter: TextNotesFilter = .global
  @State private var viewIsVisible = false
  @State private var mediaPrefetcher: ImagePrefetcher?
  @State private var nextPostAvatarPrefetcher: ImagePrefetcher?
  @State private var prefetchedMediaURLs: [URL] = []
  @StateObject private var feedController = HomeFeedController()
  @StateObject private var supplementStore = FeedEventSupplementStore()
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
  @State private var hasStartedInitialSession = false
  @StateObject private var pullRefresh = FeedPullRefresh()
  @State private var nextPostTask: Task<Void, Never>?
  @State private var feedViewportHeight: CGFloat = 0
  @State private var scrollToTopRequestID = 0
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

    var showsAvatarFollowMenu: Bool { self == .global || self == .verse }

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
    items.filter(isVisibleFeedItem)
  }

  private func isVisibleFeedItem(_ item: FeedItem) -> Bool {
    !contentSafety.shouldHide(feedItem: item)
  }

  private var nextReadyPost: FeedItem? {
    feedController.nextQueuedPost(isVisible: isVisibleFeedItem)
  }

  private var nextPostToWarm: FeedItem? {
    scenePhase == .active && canInteractWithFeedPull ? nextReadyPost : nil
  }

  private struct NextPostCacheRequest: Equatable {
    let identity: HomeFeedListIdentity
    let scope: FeedScope
    let newestID: String
  }

  private var nextPostCacheRequest: NextPostCacheRequest? {
    guard scenePhase == .active, canPullFeed, nextReadyPost == nil,
      let newest = feedController.visibleItems.first
    else { return nil }
    return NextPostCacheRequest(identity: feedController.listIdentity, scope: feedController.scope, newestID: newest.id)
  }

  private var nextPostAvatarURLs: [URL] {
    guard scenePhase == .active, canInteractWithFeedPull, nostrData.isNetworkEnabled,
      let nextReadyPost, let supplement = supplementStore.supplement(for: nextReadyPost)
    else { return [] }
    var seen = Set<URL>()
    return [supplement.authorProfile?.avatarURL, supplement.reposterProfile?.avatarURL]
      .compactMap { $0 }
      .filter { url in
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
          && ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased())
          && seen.insert(url).inserted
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

  private var visibleSupplementTargets: [FeedEventSupplementTarget] {
    textNotes.map(FeedEventSupplementTarget.init)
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
      || (!feedController.isLoadingInitialFeed && feedController.hasReachedOlderEnd)
  }

  private var initialContentIsReady: Bool {
    guard hasStartedInitialSession else { return false }
    if accessState.requiresSetup {
      return !feedController.visibleItems.isEmpty
        || (
          !feedController.isLoadingInitialFeed
            && (feedController.hasReachedOlderEnd || feedController.didFailInitialLoad)
        )
        || shouldShowRelayEmptyState
        || shouldShowWelcome
    }
    return true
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

  private var isWaitingForCrewFollowList: Bool {
    isWaitingForFollowList(for: textNotesFilter)
  }

  private func isWaitingForFollowList(for filter: TextNotesFilter) -> Bool {
    CrewFeedReadiness.isWaitingForFollowList(
      isCrewSection: filter == .crew,
      hasSelectedAccount: currentUserPublicKey != nil,
      isFollowListResolved: currentViewerFollowing?.isResolved == true
    )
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
      && !isWaitingForCrewFollowList
      && textNotes.isEmpty
      && !feedController.isLoadingInitialFeed
      && feedController.hasReachedOlderEnd
  }

  private var shouldShowFeedFailureState: Bool {
    !shouldShowRelayResolutionState
      && !shouldShowRelayEmptyState
      && !shouldShowWelcome
      && !isWaitingForCrewFollowList
      && textNotes.isEmpty
      && !feedController.isLoadingInitialFeed
      && !feedController.isLoadingNewer
      && !feedController.hasReachedOlderEnd
      && feedController.didFailInitialLoad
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
      .toolbarVisibility(allowsPrimaryChrome ? .automatic : .hidden, for: .tabBar)
      .toolbarBackground(.hidden, for: .navigationBar)
      .toolbar {
        if allowsPrimaryChrome {
          if let onMenuTap {
            ToolbarItem(placement: .topBarLeading) {
              AccountMenuToolbarButton(action: onMenuTap)
            }
            .sharedBackgroundVisibility(.hidden)
          }

          // Where the title was. The button brings its own glass, so the posts
          // scrolling behind it never mix with the section's name.
          ToolbarItem(placement: .principal) {
            feedSectionMenu
          }
          .sharedBackgroundVisibility(.hidden)

          if let onNewPostTap {
            ToolbarItem(placement: .topBarTrailing) {
              NewPostToolbarButton(action: onNewPostTap)
            }
          }
        }
      }
  }

  private var homeStack: some View {
    let showsToolbar = allowsPrimaryChrome && navigation.path.isEmpty
    return FeedSectionPager(
      sections: Self.feedSectionOrder,
      selection: textNotesFilter,
      isEnabled: showsToolbar,
      showsHeaderBackdrop: showsToolbar,
      onCommit: commitFeedSection
    ) { section, isActive, now in
      feedPage(section, isActive: isActive, now: now)
    }
    .onAppear(perform: handleFeedAppear)
    .onDisappear(perform: handleFeedDisappear)
    .onChange(of: canStartInitialLoad) { _, canStart in
      if canStart { startHomeSessionIfReady() }
    }
    .onChange(of: isSelectedTab) { _, selected in
      syncFeedViewportActivity()
      if !selected { stopMediaPrefetch() }
    }
    .onChange(of: scenePhase) { _, newPhase in
      handleScenePhaseChange(newPhase)
    }
    .onGeometryChange(for: CGFloat.self) { proxy in
      proxy.size.height
    } action: { newHeight in
      let rounded = newHeight.rounded()
      if feedViewportHeight != rounded {
        feedViewportHeight = rounded
      }
    }
    // An "Add to My Verse" done from the hashtag feed changes the owner's
    // watchers: re-read the committed section's scope so the My Verse view
    // reflects the change the moment this screen is back.
    .onReceive(NotificationCenter.default.publisher(for: .verseSourceChanged)) { _ in
      applyFeedScope()
    }
  }

  /// The open section's name in the navigation bar, with a menu to pick
  /// another one or open Feed Settings. A sideways swipe over the feed also
  /// moves between sections.
  private var feedSectionMenu: some View {
    Menu {
      Picker(
        "Feed",
        selection: Binding(
          get: { textNotesFilter },
          set: { section in
            commitFeedSection(section, now: ContinuousClock().now)
          }
        )
      ) {
        ForEach(Self.feedSectionOrder, id: \.self) { section in
          Text(section.rawValue).tag(section)
        }
      }
      .pickerStyle(.inline)
      .labelsHidden()

      Divider()

      Button {
        openFeedSettings(textNotesFilter == .verse ? .verse : .crew)
      } label: {
        Label("Feed Settings", systemImage: "slider.horizontal.3")
      }
    } label: {
      MenuTitle(
        title: textNotesFilter.rawValue,
        titles: Self.feedSectionOrder.map(\.rawValue)
      )
    }
    .buttonStyle(.glass)
    .tint(.primary)
    .accessibilityLabel("Feed")
    .accessibilityValue(textNotesFilter.rawValue)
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
        refreshVisibleSupplements()
      }
      .onChange(of: keyManager.selectedKey) { _, _ in
        cancelNextPostRequest()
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
        cancelNextPostRequest()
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
      .onChange(of: currentViewerFollowing?.isResolved == true) { _, isResolved in
        guard isResolved, textNotesFilter == .crew else { return }
        applyFeedScope()
      }
      .onChange(of: nostrData.localDataResetToken) { _, _ in
        cancelNextPostRequest()
        feedController.resetForIdentityChange()
        supplementStore.reset()
      }
      .onChange(of: nostrData.localDataEpoch) { _, _ in
        fetchCurrentUserFollowList(force: true)
        applyFeedScope()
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
      .onChange(of: visibleSupplementTargets) { _, _ in
        refreshVisibleSupplements()
        prefetchWarmMedia()
      }
      .task(id: nextPostCacheRequest) {
        guard nextPostCacheRequest != nil else { return }
        await feedController.prepareNextPostFromCache(isVisible: isVisibleFeedItem)
      }
      .onChange(of: nextPostToWarm, initial: true) { _, post in
        refreshVisibleSupplements()
        guard let post else { return }
        EventRenderCache.shared.prerender([EventViewModel(feedItem: post)])
        ProfileMetadataHydrator.shared.requestMissingProfiles(
          publicKeys: [post.pubkey, post.repost?.publicKey].compactMap { $0 },
          nostrData: nostrData,
          allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
        )
      }
      .onChange(of: nextPostAvatarURLs, initial: true) { _, urls in
        nextPostAvatarPrefetcher?.stop()
        nextPostAvatarPrefetcher = urls.isEmpty ? nil : ImagePrefetcher(
          urls: urls,
          options: [.processor(AvatarImageTier.small.processor)]
        )
        nextPostAvatarPrefetcher?.start()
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
        let pendingItems = visibleFeedItems(in: feedController.pendingNewerItems)
        let showsCounter = !pendingItems.isEmpty && allowsPrimaryChrome
          && pullRefresh.progress == 0 && !pullRefresh.isRefreshing && feedController.canPresentPendingNewerItems
        Group {
          if showsCounter {
            NewPostsCounterButton(
              count: pendingItems.count,
              action: { loadNewPostsFromCounter(pendingItems) }
            )
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
          }
        }
        .animation(
          .spring(response: 0.24, dampingFraction: 0.86),
          value: showsCounter
        )
      }
  }

  private func handleFeedDisappear() {
    viewIsVisible = false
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

  private var feedPlaceholderMinHeight: Int {
    // Match FeedCollectionView's top (16) and bottom (16) content insets.
    Int(max(0, feedViewportHeight - 32))
  }

  private func relayEmptyStateView(hasSavedRelays: Bool, minHeight: Int) -> some View {
    PlaceholderStatusView(
      emoji: "🔌",
      message: Text(
        hasSavedRelays
          ? "Turn on at least one relay to load posts."
          : "Add a relay to start loading posts."
      ),
      minHeight: CGFloat(minHeight),
      action: PlaceholderAction(
        title: hasSavedRelays ? "Manage Relays" : "Choose a Relay"
      ) {
        if accessState.requiresSetup && !hasSavedRelays {
          presentWelcome(expand: true)
        } else {
          onRelaysTap?()
        }
      }
    )
  }

  private func relayResolutionStateView(minHeight: Int) -> some View {
    PlaceholderStatusView(
      message: Text("Finding your relays…"),
      isShimmering: true,
      minHeight: CGFloat(minHeight)
    )
  }

  private func feedLoadingStateView(
    filter: TextNotesFilter,
    status: FeedLoadingStatus,
    isShimmering: Bool = true,
    minHeight: Int
  ) -> some View {
    PlaceholderStatusView(
      message: feedLoadingStatusText(for: filter, status: status),
      isShimmering: isShimmering,
      minHeight: CGFloat(minHeight)
    )
  }

  private func feedLoadingStatusText(
    for filter: TextNotesFilter,
    status: FeedLoadingStatus
  ) -> Text {
    switch status {
    case .readingFollowing:
      return Text("Reading who you follow…")
    case .relays(let completed, let total):
      return relayReadingText(completed: completed, total: total)
    case .refreshing(let step, let completed, let total):
      switch step {
      case .readingCache:
        return Text("Reading saved posts…")
      case .readingSources:
        if total > 0 {
          return Text("Reading \(min(completed, total)) of ^[\(total) source](inflect: true)")
        }
        return Text("Checking sources…")
      case .savingPosts:
        return Text("Saving received posts…")
      case .updatingFeed:
        return Text("Updating the feed…")
      case nil:
        return Text("Refreshing feed…")
      }
    case .followLists(let completed, let total):
      return Text("Reading \(completed) of ^[\(total) follow list](inflect: true)")
    case .rankingFollows:
      return Text("Ranking shared follows")
    case .checkingRelays:
      return Text("Loading \(filter.rawValue)…")
    }
  }

  private func pullStatusText(_ progress: FeedPageProgress?, fallback: Text) -> Text {
    guard let progress, progress.totalSources > 0 else { return fallback }
    return relayReadingText(completed: progress.completedSources, total: progress.totalSources)
  }

  private func relayReadingText(completed: Int, total: Int) -> Text {
    Text("Reading \(min(completed, total)) of ^[\(total) relay](inflect: true)")
  }

  private func crewFollowListFailureStateView(minHeight: Int) -> some View {
    PlaceholderStatusView(
      message: Text("Couldn’t load who you follow."),
      minHeight: CGFloat(minHeight),
      action: PlaceholderAction(title: "Try Again") {
        if nostrData.isNetworkEnabled {
          nostrData.bootstrapConfiguredRelays()
        }
        fetchCurrentUserFollowList(force: true)
      }
    )
  }

  private func feedEmptyStateView(
    for filter: TextNotesFilter,
    hasActiveVerseFilters: Bool,
    minHeight: Int
  ) -> some View {
    PlaceholderStatusView(
      message: Text(
        feedEmptyStateDescription(for: filter, hasActiveVerseFilters: hasActiveVerseFilters)
      ),
      minHeight: CGFloat(minHeight),
      action: feedEmptyStateAction(for: filter, hasActiveVerseFilters: hasActiveVerseFilters)
    )
  }

  private func feedEmptyStateAction(
    for filter: TextNotesFilter,
    hasActiveVerseFilters: Bool
  ) -> PlaceholderAction? {
    switch filter {
    case .verse where !hasActiveVerseFilters:
      return PlaceholderAction(title: "Edit My Verse") {
        openFeedSettings(.verse)
      }
    case .crew:
      return PlaceholderAction(title: "Search", handler: openSearch)
    default:
      return nil
    }
  }

  private func feedFailureStateView(for filter: TextNotesFilter, minHeight: Int) -> some View {
    PlaceholderStatusView(
      message: Text("Couldn’t load \(filter.rawValue.lowercased()) posts."),
      minHeight: CGFloat(minHeight),
      action: PlaceholderAction(title: "Try Again") {
        if nostrData.isNetworkEnabled {
          nostrData.bootstrapConfiguredRelays()
        }
        feedController.requestLatestBootstrap()
      }
    )
  }

  private func feedEmptyStateDescription(
    for filter: TextNotesFilter,
    hasActiveVerseFilters: Bool
  ) -> String {
    switch filter {
    case .global:
      return "No posts yet."
    case .verse:
      return hasActiveVerseFilters
        ? "No posts match your watchers."
        : "Add a watcher to build My Verse."
    case .crew:
      return crewPublicKeys.isEmpty
        ? "Follow people to build Crew."
        : "No posts from your Crew yet."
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

    var presentedEarly = false
    let outcome = await feedController.refreshToLatest { hasNewItems in
      presentedEarly = true
      pullRefresh.finishPresentation()
      if hasNewItems { prefetchWarmMedia() }
    }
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

    if !presentedEarly {
      scrollToTopRequestID += 1
    }
  }

  private func logLifecycle(_ message: @autoclosure () -> String) {
    #if DEBUG
      print("[HomeLifecycle] \(message())")
    #endif
  }

  private func syncFeedViewportActivity(for phase: ScenePhase? = nil) {
    let resolvedPhase = phase ?? scenePhase
    let isActive = viewIsVisible && isSelectedTab && navigation.isAtRoot && resolvedPhase == .active
    if !isActive {
      pullRefresh.endPullHaptics()
      cancelNextPostRequest()
      nextPostAvatarPrefetcher?.stop()
      nextPostAvatarPrefetcher = nil
    }
    feedController.setViewportActive(isActive)
  }

  private func updateFeedScroll(offset: CGFloat) {
    let bucket = FeedScrollState.scrollOffsetBucket(for: offset)
    feedController.recordScrollOffset(
      points: bucket * Int(FeedScrollState.scrollDirectionBucketSize)
    )
  }

  private func loadNewPostsFromCounter(_ pendingItems: [FeedItem]) {
    guard !pullRefresh.isRefreshing, feedController.canPresentPendingNewerItems,
      feedController.presentPendingNewerItems(visibleFeedItems(in: pendingItems)) > 0
    else { return }
    scrollToTopRequestID += 1
  }

  private func finishPullGesture() {
    switch pullRefresh.dragEnded() {
    case .nextPost:
      requestNextPost()
    case .refresh:
      requestPullRefresh()
    case nil:
      break
    }
  }

  private var canInteractWithFeedPull: Bool {
    viewIsVisible && navigation.isAtRoot && !shouldShowWelcome
  }

  private var canPullFeed: Bool {
    canInteractWithFeedPull && !feedController.isLoadingNewer && nextPostTask == nil
  }

  private var canLoadNextPost: Bool {
    canInteractWithFeedPull
      && (canPullFeed || (feedController.canPresentPendingNewerItems && nextReadyPost != nil))
  }

  private func requestNextPost() {
    guard canLoadNextPost, !textNotes.isEmpty else { return }

    pullRefresh.clearGesturePreview()
    if feedController.revealNextQueuedPost(isVisible: isVisibleFeedItem) { return }
    guard canPullFeed else { return }
    nextPostTask = Task {
      let outcome = await feedController.loadNextPost(isVisible: isVisibleFeedItem)
      guard !Task.isCancelled else { return }
      nextPostTask = nil
      switch outcome {
      case .updated:
        prefetchWarmMedia()
      case .upToDate, .failed:
        EfimerousManager.shared.showMessage("No new posts to show.")
      case .unavailable:
        break
      }
    }
  }

  private func cancelNextPostRequest() {
    nextPostTask?.cancel()
    nextPostTask = nil
  }

  private func requestPullRefresh() {
    guard canPullFeed else { return }

    pullRefresh.refresh {
      await returnToLatest(showsNoNewCrewFeedback: true)
    }
  }

  private func requestOlderFeedPage(reason: String, automatically: Bool = false) {
    guard viewIsVisible,
      isSelectedTab,
      navigation.isAtRoot,
      !shouldShowRelayEmptyState,
      !shouldShowFeedEmptyState,
      feedController.canLoadOlder
    else {
      return
    }

    guard !feedController.isLoadingOlder else { return }

    feedController.loadOlder(trigger: reason, automatically: automatically)
  }

  private func openSearch() {
    guard allowsPrimaryChrome else {
      presentWelcome(expand: true)
      return
    }

    if let onSearchTap {
      onSearchTap()
    } else {
      navigation.popToRoot(reason: "home-search")
      navigation.push(.search)
    }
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

  private func fetchCurrentUserFollowList(force: Bool = false) {
    guard let currentUserPublicKey else { return }
    nostrData.fetchContactList(forPublicKey: currentUserPublicKey, force: force)
  }

  private func feedPage(_ section: TextNotesFilter, isActive: Bool, now: ContinuousClock.Instant) -> some View {
    let scope = isActive ? feedController.scope : feedScope(for: section)
    let items = isActive ? textNotes : feedController.cachedItems(for: scope).map(visibleFeedItems)
    let placeholder = isActive ? feedPlaceholder : adjacentFeedPlaceholder(section, items: items)
    let rows = shouldShowRelayResolutionState || shouldShowRelayEmptyState ? [] : feedRows(in: items ?? [])
    let identity = isActive ? feedController.listIdentity : HomeFeedListIdentity(scope: scope, owner: currentUserPublicKey)
    let position = isActive
      ? feedController.readingPosition : feedController.recentReadingPosition(for: scope, owner: currentUserPublicKey, now: now)
    let footer = isActive ? feedController.olderPageState : feedController.savedSectionFooter(for: scope)
    let offersNextPost = scenePhase == .active && canLoadNextPost && !rows.isEmpty
    let offersFullRefresh = scenePhase == .active && canPullFeed

    return FeedRefreshContainer(
      pullRefresh: pullRefresh,
      isActive: isActive,
      refreshStatus: isActive ? feedLoadingStatusText(
        for: section,
        status: latestRefreshStatus ?? .refreshing(nil, completed: 0, total: 0)
      ) : nil,
      nextPostStatus: isActive && feedController.isLoadingNextPost
        ? pullStatusText(feedController.nextPostProgress, fallback: Text("Loading next post…"))
        : nil
    ) {
      FeedCollectionView(
        header: placeholder,
        rows: rows,
        footer: placeholder == nil && !rows.isEmpty ? footer : .hidden,
        scrollToTopRequest: scrollToTopRequestID,
        contentIdentity: identity,
        initialReadingPosition: position,
        animatedInsertionID: isActive ? feedController.nextPostInsertionID : nil,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        isInteractive: isActive,
        registersAsContentScrollView: isActive && isSelectedTab && navigation.isAtRoot,
        headerContent: { placeholder in
          feedPlaceholderView(placeholder)
            .feedCellEnvironment(cellEnvironment)
        },
        rowContent: { row in feedCell(row, filter: section) },
        footerContent: { state in olderFeedLoader(state).padding(.horizontal) },
        onNearEnd: {
          requestOlderFeedPage(reason: "near-end", automatically: true)
        },
        onScrollOffsetChange: { offset in
          if feedController.listIdentity == identity { updateFeedScroll(offset: offset) }
        },
        onReadingPositionChange: { position in
          feedController.recordReadingPosition(position, for: identity)
        },
        onPull: { distance, isTracking in
          if !offersNextPost && !offersFullRefresh {
            pullRefresh.recordPullDistance(distance)
            return
          }
          pullRefresh.updatePull(
            distance: distance, isTracking: isTracking,
            offersNextPost: offersNextPost, offersFullRefresh: offersFullRefresh
          )
        },
        onDragEnded: finishPullGesture,
        onPrefetchRows: { rows in
          EventRenderCache.shared.prerender(rows.map { EventViewModel(feedItem: $0.item) })
        }
      )
      .ignoresSafeArea(.container, edges: .vertical)
      .accessibilityAction(named: "Refresh Feed", requestPullRefresh)
      .accessibilityActions {
        if canLoadNextPost && !textNotes.isEmpty {
          Button("Load Next Post", action: requestNextPost)
        }
      }
    }
  }

  private func adjacentFeedPlaceholder(_ section: TextNotesFilter, items: [FeedItem]?) -> HomeFeedPlaceholder? {
    let minHeight = feedPlaceholderMinHeight
    if isWaitingForFollowList(for: section) {
      if nostrData.followListActivity.state(for: currentUserPublicKey) == .failed {
        return .couldNotLoadFollowList(minHeight: minHeight)
      }
      return .loading(filter: section, status: .readingFollowing, minHeight: minHeight)
    }
    guard let items else {
      return .loading(filter: section, status: .checkingRelays, minHeight: minHeight)
    }
    return items.isEmpty ? .noPosts(
      filter: section, hasActiveVerseFilters: hasActiveVerseFilters, minHeight: minHeight
    ) : nil
  }

  private var feedPlaceholder: HomeFeedPlaceholder? {
    let minHeight = feedPlaceholderMinHeight
    if shouldShowRelayResolutionState {
      return .resolvingRelays(minHeight: minHeight)
    }
    if shouldShowRelayEmptyState {
      return .noRelays(hasSavedRelays: hasSavedRelays, minHeight: minHeight)
    }
    guard textNotes.isEmpty else { return nil }
    if pullRefresh.isRefreshing { return nil }
    if isWaitingForCrewFollowList {
      if nostrData.followListActivity.state(for: currentUserPublicKey) == .failed {
        return .couldNotLoadFollowList(minHeight: minHeight)
      }
      return .loading(
        filter: textNotesFilter,
        status: .readingFollowing,
        minHeight: minHeight
      )
    }
    if shouldShowFeedFailureState {
      return .couldNotLoad(filter: textNotesFilter, minHeight: minHeight)
    }
    if shouldShowFeedEmptyState {
      return .noPosts(
        filter: textNotesFilter,
        hasActiveVerseFilters: hasActiveVerseFilters,
        minHeight: minHeight
      )
    }
    return .loading(
      filter: textNotesFilter,
      status: currentFeedLoadingStatus,
      minHeight: minHeight
    )
  }

  private var currentFeedLoadingStatus: FeedLoadingStatus {
    if isWaitingForCrewFollowList {
      return .readingFollowing
    }
    if let latestRefreshStatus { return latestRefreshStatus }
    if let progress = feedController.loadingProgress, progress.totalSources > 0 {
      return .relays(
        completed: min(progress.completedSources, progress.totalSources),
        total: progress.totalSources
      )
    }
    if textNotesFilter == .crew,
      crewReach == .circleOfTrust,
      let activity = nostrData.crewGraph.activity,
      activity.isRunning,
      let total = nostrData.crewGraph.request?.following.count,
      total > 0
    {
      if activity.step == CrewGraphRefreshJob.Step.ranking.rawValue {
        return .rankingFollows
      }
      return .followLists(completed: min(activity.done, total), total: total)
    }
    return .checkingRelays
  }

  private var latestRefreshStatus: FeedLoadingStatus? {
    guard let activity = feedController.latestRefreshActivity else { return nil }
    let step = activity.step.flatMap(HomeFeedRefreshJob.Step.init(rawValue:))
    return .refreshing(step, completed: activity.done, total: activity.total)
  }

  @ViewBuilder
  private func feedPlaceholderView(_ placeholder: HomeFeedPlaceholder) -> some View {
    switch placeholder {
    case .resolvingRelays(let minHeight):
      relayResolutionStateView(minHeight: minHeight)
    case .loading(let filter, let status, let minHeight):
      feedLoadingStateView(filter: filter, status: status, minHeight: minHeight)
    case .noRelays(let hasSavedRelays, let minHeight):
      relayEmptyStateView(hasSavedRelays: hasSavedRelays, minHeight: minHeight)
    case .couldNotLoadFollowList(let minHeight):
      crewFollowListFailureStateView(minHeight: minHeight)
    case .couldNotLoad(let filter, let minHeight):
      feedFailureStateView(for: filter, minHeight: minHeight)
    case .noPosts(let filter, let hasActiveVerseFilters, let minHeight):
      feedEmptyStateView(
        for: filter,
        hasActiveVerseFilters: hasActiveVerseFilters,
        minHeight: minHeight
      )
    }
  }

  private func feedRows(in items: [FeedItem]) -> [HomeFeedRow] {
    items.map { item in
      HomeFeedRow(
        item: item,
        supplement: supplementStore.supplement(for: item),
        isPreviewMode: isPreviewMode,
        isFollowedByViewer: currentViewerFollowing?.follows(item.pubkey) == true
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

  private func feedCell(_ row: HomeFeedRow, filter: TextNotesFilter) -> some View {
    VStack(spacing: EventCardLayoutMetrics.dividerSpacing) {
      feedEventRow(row, filter: filter)
        .padding(.horizontal)
      Divider()
    }
    .feedCellEnvironment(cellEnvironment)
  }

  @ViewBuilder
  private func olderFeedLoader(_ state: FeedOlderPageState) -> some View {
    switch state {
    case .available, .continueManually, .retry:
      Button(state == .retry ? "Retry Loading Earlier Posts" : "Load Earlier Posts") {
        requestOlderFeedPage(reason: "footer")
      }
      .buttonStyle(.inlineAction)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 4)
    case .loading:
      EventCardSkeleton(accessibilityLabel: "Loading older posts", fadesBottom: true)
        .opacity(0.9)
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
      allowsFollow: filter.showsAvatarFollowMenu && !row.isPreviewMode,
      // Follow state is the account's own list, never Crew's wider circles.
      isFollowedByViewer: row.isFollowedByViewer,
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

  /// Change the active relay scope while the incoming collection stays mounted.
  private func commitFeedSection(_ section: TextNotesFilter, now: ContinuousClock.Instant) {
    guard textNotesFilter != section else { return }
    textNotesFilter = section
    applyFeedScope(now: now)
  }

  private func applyFeedScope(now: ContinuousClock.Instant = ContinuousClock().now) {
    let scope = currentFeedScope
    if feedController.setScope(scope, owner: currentUserPublicKey, bootstrapImmediately: false, now: now) {
      cancelNextPostRequest()
      pullRefresh.reset()
    }
    nostrData.updateHomeFeedScope(scope)
    if isWaitingForCrewFollowList {
      fetchCurrentUserFollowList()
      refreshVisibleSupplements()
      prepareAdjacentSectionPreviews()
      return
    }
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
    var cachedItems = feedController.retainedPresentationItems()
    if let nextReadyPost { cachedItems.append(nextReadyPost) }
    supplementStore.update(
      items: feedController.visibleItems,
      cachedItems: cachedItems,
      selectedPublicKeyHex: currentUserPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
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
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
    supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
    let needsLatestRebase = scenePhase == .active ? feedController.setActive(true) : false
    applyFeedScope()
    hasStartedInitialSession = true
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

private enum FeedScrollState {
  static let scrollDirectionBucketSize: CGFloat = 12

  static func scrollOffsetBucket(for offset: CGFloat) -> Int {
    Int(max(0, offset) / scrollDirectionBucketSize)
  }
}

private enum FeedLoadingStatus: Equatable {
  case readingFollowing
  case relays(completed: Int, total: Int)
  case refreshing(HomeFeedRefreshJob.Step?, completed: Int, total: Int)
  case followLists(completed: Int, total: Int)
  case rankingFollows
  case checkingRelays
}

enum CrewFeedReadiness {
  static func isWaitingForFollowList(
    isCrewSection: Bool,
    hasSelectedAccount: Bool,
    isFollowListResolved: Bool
  ) -> Bool {
    isCrewSection && hasSelectedAccount && !isFollowListResolved
  }
}

/// What the feed shows above its posts or when it has none. The cell is
/// reconfigured when any of the values it reads changes.
private enum HomeFeedPlaceholder: Equatable {
  case resolvingRelays(minHeight: Int)
  case loading(filter: HomeView.TextNotesFilter, status: FeedLoadingStatus, minHeight: Int)
  case noRelays(hasSavedRelays: Bool, minHeight: Int)
  case couldNotLoadFollowList(minHeight: Int)
  case couldNotLoad(filter: HomeView.TextNotesFilter, minHeight: Int)
  case noPosts(filter: HomeView.TextNotesFilter, hasActiveVerseFilters: Bool, minHeight: Int)
}

private struct HomeFeedRow: Identifiable, Equatable {
  let item: FeedItem
  let supplement: FeedEventSupplement?
  let isPreviewMode: Bool
  let isFollowedByViewer: Bool

  var id: String { item.id }
}

struct PlaceholderAction {
  let title: String
  let handler: () -> Void
}

/// The empty, loading and failure state of a list: a short message and, when
/// there is something to do, one inline action.
struct PlaceholderStatusView: View {
  var emoji: String? = nil
  let message: Text
  var isShimmering = false
  var minHeight: CGFloat = 0
  var action: PlaceholderAction? = nil

  var body: some View {
    VStack(spacing: 4) {
      if let emoji {
        Text(emoji)
          .font(.system(size: 56))
          .grayscale(1.0)
          .padding(.bottom, 6)
          .accessibilityHidden(true)
      }

      message
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .skeletonShimmer(isActive: isShimmering)

      if let action {
        Button(action.title, action: action.handler)
          .buttonStyle(.inlineAction)
      }
    }
    .frame(maxWidth: 320)
    .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .center)
    .padding(.horizontal)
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

struct VerseWatcherRow: View {
  let watcher: VerseWatcher
  @Binding var isEnabled: Bool
  let onEdit: (() -> Void)?
  let showsPausedState: Bool

  /// Stored profiles of the people the card shows, so it names them.
  @Query private var profiles: [RUserProfile]

  init(
    watcher: VerseWatcher, isEnabled: Binding<Bool>, showsPausedState: Bool = false,
    onEdit: (() -> Void)? = nil
  ) {
    self.watcher = watcher
    _isEnabled = isEnabled
    self.onEdit = onEdit
    self.showsPausedState = showsPausedState

    let publicKeys = watcher.summary.shownItems.compactMap { item -> String? in
      guard case .person(let publicKey) = item else { return nil }
      return publicKey
    }
    _profiles = Query(filter: #Predicate<RUserProfile> { publicKeys.contains($0.publicKey) })
  }

  var body: some View {
    HStack(spacing: 12) {
      if let onEdit {
        Button(action: onEdit) { label }
          .buttonStyle(.plain)
      } else {
        label
      }

      Toggle("", isOn: $isEnabled)
        .labelsHidden()
        .accessibilityLabel(title)
    }
    .contentShape(Rectangle())
  }

  private var title: String {
    watcher.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Watcher" : watcher.title
  }

  private var label: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title)
        .font(.body)
        .foregroundStyle(.primary)
      Text(summaryText)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(2)
      if showsPausedState && !watcher.isEnabled {
        Text("Paused")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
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
        cachedHashtagCounts = HashtagCompletion.cachedCounts()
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

private struct FeedEventSupplementTarget: Equatable {
  let rowID: String
  let eventID: String
  let isWaitingForOriginal: Bool

  init(_ item: FeedItem) {
    rowID = item.id
    eventID = item.eventId
    isWaitingForOriginal = item.unresolvedRepostReference != nil
  }

  static func matches(_ lhs: FeedItem, _ rhs: FeedItem) -> Bool {
    Self(lhs) == Self(rhs)
  }
}

@MainActor
final class FeedEventSupplementStore: ObservableObject {
  @Published private(set) var supplements: [String: FeedEventSupplement] = [:]

  private let managesVisibleZapReceiptTargets: Bool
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
  private var allowsExternalRelayReads = false
  /// Counts the reads made on demand, which outdate one in the background.
  private var refreshes = 0
  private var backgroundRefresh: Task<Void, Never>?
  private var needsBackgroundRefresh = false

  init(managesVisibleZapReceiptTargets: Bool = true) {
    self.managesVisibleZapReceiptTargets = managesVisibleZapReceiptTargets
  }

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
        self?.refreshInBackground()
      }
    }
  }

  func update(
    items: [FeedItem],
    cachedItems: [FeedItem] = [],
    selectedPublicKeyHex: String?,
    allowsExternalRelayReads: Bool = false
  ) {
    guard !visibleItems.elementsEqual(items, by: FeedEventSupplementTarget.matches)
      || !self.cachedItems.elementsEqual(cachedItems, by: FeedEventSupplementTarget.matches)
      || self.selectedPublicKeyHex != selectedPublicKeyHex
      || self.allowsExternalRelayReads != allowsExternalRelayReads
    else {
      return
    }

    self.visibleItems = items
    self.cachedItems = cachedItems
    self.selectedPublicKeyHex = selectedPublicKeyHex
    self.allowsExternalRelayReads = allowsExternalRelayReads
    if managesVisibleZapReceiptTargets {
      nostrData?.updateVisibleZapReceiptTargets(Set(items.map(\.eventId)))
    }
    refresh()
  }

  func updateSelectionPublicKey(_ publicKey: String?) {
    guard selectedPublicKeyHex != publicKey else { return }
    selectedPublicKeyHex = publicKey
    refresh()
  }

  func reset() {
    refreshes += 1
    storedEngagementTask?.cancel()
    storedEngagementTask = nil
    storedEngagement = EventEngagementReader.Engagement()
    storedEngagementIDs.removeAll()
    loadingStoredEngagementIDs = nil
    visibleItems.removeAll()
    cachedItems.removeAll()
    supplements = [:]
    if managesVisibleZapReceiptTargets { nostrData?.updateVisibleZapReceiptTargets([]) }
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

  /// Reads the store's reposts, replies and likes for these notes off the
  /// main thread; supplements are rebuilt only when the answer changed.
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
      self.refreshInBackground()
    }
  }

  private func refreshIfAffected(by items: [ActivityItem]) {
    let targetEventIDs = Set(presentedItems.map(\.eventId))
    guard items.contains(where: { item in
      item.relatedEventID.map(targetEventIDs.contains) == true
    }) else {
      return
    }
    refreshInBackground()
  }

  /// Everything a read needs, so that it can also run away from the main thread.
  fileprivate struct Request: @unchecked Sendable {
    let presentedItems: [FeedItem]
    let visibleItems: [FeedItem]
    let selectedPublicKeyHex: String?
    let storedEngagement: EventEngagementReader.Engagement
  }

  fileprivate struct Reading: @unchecked Sendable {
    let supplements: [String: FeedEventSupplement]
    let missingPublicKeys: [String]
    let unverifiedIdentifiers: [(publicKey: String, identifier: String)]
  }

  private func makeRequest() -> Request? {
    let presentedItems = presentedItems
    guard modelContainer != nil, !presentedItems.isEmpty else {
      if !supplements.isEmpty { supplements = [:] }
      return nil
    }
    // Reposts, replies and likes from the event store. A newly presented
    // note is read in the background and shown with its store counts once
    // they arrive.
    let targetEventIDs = Set(presentedItems.map(\.eventId))
    if targetEventIDs != storedEngagementIDs, targetEventIDs != loadingStoredEngagementIDs {
      loadStoredEngagement(for: targetEventIDs)
    }
    return Request(
      presentedItems: presentedItems, visibleItems: visibleItems,
      selectedPublicKeyHex: selectedPublicKeyHex, storedEngagement: storedEngagement)
  }

  /// Reads at once, for posts that are about to be shown.
  private func refresh() {
    refreshes += 1
    guard let request = makeRequest(), let modelContainer else { return }
    publish(FeedEventSupplementReader.read(request, in: ModelContext(modelContainer)))
  }

  /// Reads again after something was stored. Every row of a list may ask for
  /// this each time a name arrives, so it stays off the main thread, and
  /// changes that arrive during a read share the next one.
  private func refreshInBackground() {
    needsBackgroundRefresh = true
    guard backgroundRefresh == nil else { return }
    backgroundRefresh = Task { [weak self] in
      while let (request, container, ticket) = self?.nextBackgroundRequest() {
        let reading = await FeedEventSupplementReader.shared.read(request, from: container)
        guard let self else { return }
        // A newer read on demand already shows what is stored.
        if self.refreshes == ticket {
          self.publish(reading)
        } else {
          self.needsBackgroundRefresh = true
        }
      }
      self?.backgroundRefresh = nil
    }
  }

  private func nextBackgroundRequest() -> (Request, ModelContainer, Int)? {
    guard needsBackgroundRefresh else { return nil }
    needsBackgroundRefresh = false
    guard let request = makeRequest(), let modelContainer else { return nil }
    return (request, modelContainer, refreshes)
  }

  private func publish(_ reading: Reading) {
    if supplements != reading.supplements {
      supplements = reading.supplements
    }
    guard let nostrData else { return }
    if !reading.missingPublicKeys.isEmpty {
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: reading.missingPublicKeys,
        nostrData: nostrData,
        allowsExternalRelayReads: allowsExternalRelayReads
      )
    }
    for profile in reading.unverifiedIdentifiers {
      Task {
        await nostrData.verifyNIP05IfNeeded(
          forPublicKey: profile.publicKey,
          identifier: profile.identifier
        )
      }
    }
  }

  deinit {
    let nostrData = nostrData
    let activityObserverID = activityObserverID
    let profileObserverID = profileObserverID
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
    }
  }
}

/// Reads what the store holds about a set of posts. Background reads run one at
/// a time, however many rows ask.
private actor FeedEventSupplementReader {
  static let shared = FeedEventSupplementReader()

  func read(
    _ request: FeedEventSupplementStore.Request, from container: ModelContainer
  ) -> FeedEventSupplementStore.Reading {
    Self.read(request, in: ModelContext(container))
  }

  static func read(
    _ request: FeedEventSupplementStore.Request, in context: ModelContext
  ) -> FeedEventSupplementStore.Reading {
    let authorPublicKeys = Set(request.presentedItems.map(\.pubkey))
    let reposterPublicKeys = Set(request.presentedItems.compactMap(\.repost?.publicKey))
    let mentionPublicKeysByItemID = Dictionary(
      uniqueKeysWithValues: request.presentedItems.map { item in
        (
          item.id,
          Array(NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8))
        )
      }
    )
    let mentionPublicKeys = Set(mentionPublicKeysByItemID.values.joined())
    let replyParentPublicKeysByItemID: [String: String] = Dictionary(
      uniqueKeysWithValues: request.presentedItems.compactMap { item -> (String, String)? in
        guard let publicKey = ThreadReplyContext(feedItem: item)?.parentAuthorPublicKey else {
          return nil
        }
        return (item.id, publicKey)
      }
    )
    let replyParentPublicKeys = Set(replyParentPublicKeysByItemID.values)
    let targetEventIDs = Set(request.presentedItems.map(\.eventId))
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
    var orderedActiveKeys: [String] = request.visibleItems.map(\.pubkey)
    orderedActiveKeys.append(contentsOf: request.visibleItems.compactMap(\.repost?.publicKey))
    orderedActiveKeys.append(
      contentsOf: request.visibleItems.compactMap { ThreadReplyContext(feedItem: $0)?.parentAuthorPublicKey }
    )
    for item in request.visibleItems {
      orderedActiveKeys.append(
        contentsOf: NostrInlineText.profileMentionPublicKeys(in: item.content).prefix(8)
      )
      for receipt in zapReceiptsByEventID[item.eventId] ?? [] where !receipt.isAnonymous {
        orderedActiveKeys.append(receipt.senderPublicKey)
      }
    }
    var seenActiveKeys = Set<String>()
    let activeProfileKeys = orderedActiveKeys.compactMap { rawKey -> String? in
      let key = rawKey.lowercased()
      guard !key.isEmpty, seenActiveKeys.insert(key).inserted else { return nil }
      return key
    }

    let profilesByPublicKey = fetchProfiles(
      for: allProfileKeys,
      in: context
    )
    var updatedSupplements: [String: FeedEventSupplement] = [:]
    updatedSupplements.reserveCapacity(request.presentedItems.count)

    for item in request.presentedItems {
      let authorProfile = profilesByPublicKey[item.pubkey].map(FeedProfileSnapshot.init)
      let reposterProfile = item.repost.flatMap { repost in
        profilesByPublicKey[repost.publicKey].map(FeedProfileSnapshot.init)
      }

      let likerPublicKeys = request.storedEngagement.likerPublicKeys(of: item.eventId)
      let reposterPublicKeySet = request.storedEngagement.reposterPublicKeys(of: item.eventId)
      let commentIDs = request.storedEngagement.replyIDs(to: item.eventId)
      let selectedKey = request.selectedPublicKeyHex?.lowercased()
      let isCommentedBySelectedKey = selectedKey.map { key in
        request.storedEngagement.hasReply(to: item.eventId, by: key)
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
        isLikedBySelectedKey: selectedKey.map(likerPublicKeys.contains) ?? false,
        isCommentedBySelectedKey: isCommentedBySelectedKey,
        isRepostedBySelectedKey: selectedKey.map(reposterPublicKeySet.contains) ?? false,
        isZappedBySelectedKey: request.selectedPublicKeyHex.map { publicKey in
          let key = publicKey.lowercased()
          return zapReceipts.contains { !$0.isAnonymous && $0.senderPublicKey.lowercased() == key }
        } ?? false,
        replyParentProfile: replyParentPublicKeysByItemID[item.id]
          .flatMap { profilesByPublicKey[$0] }
          .map(FeedProfileSnapshot.init)
      )
    }

    return FeedEventSupplementStore.Reading(
      supplements: updatedSupplements,
      missingPublicKeys: activeProfileKeys.filter {
        profilesByPublicKey[$0]?.hasFeedDisplayMetadata != true
      },
      unverifiedIdentifiers: activeProfileKeys.compactMap { publicKey in
        guard let profile = profilesByPublicKey[publicKey] else { return nil }
        let identifier = profile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, NIP05.parse(identifier) != nil,
          NIP05VerificationPolicy.shouldRefresh(
            status: profile.nip05VerificationStatus,
            lastCheckedAt: profile.nip05LastCheckedAt)
        else { return nil }
        return (publicKey, identifier)
      }
    )
  }

  private static func fetchProfiles(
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

  private static func fetchZapReceipts(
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
}
