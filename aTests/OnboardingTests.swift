import NostrKit
import SwiftData
import SwiftUI
import XCTest

@testable import a

@MainActor
final class OnboardingTests: XCTestCase {
  func testEmptyRelaySelectionRemainsEmptyUntilExplicitActivation() throws {
    try withIsolatedStoredRelayDefaults { ownerPublicKey in
      let storedRelays = try makeStoredRelays()
      storedRelays.activate(ownerPublicKey: ownerPublicKey)
      storedRelays.deleteAllItems()

      storedRelays.loadData()
      XCTAssertTrue(storedRelays.relayItems.isEmpty)
      XCTAssertTrue(storedRelays.activeRelayAddresses.isEmpty)

      let recommendedRelay = try XCTUnwrap(NostrData.recommendedRelayURLs.first)
      XCTAssertTrue(storedRelays.activateOrAdd(address: recommendedRelay))
      XCTAssertEqual(storedRelays.activeRelayAddresses, [recommendedRelay])

      XCTAssertTrue(storedRelays.activateOrAdd(address: recommendedRelay))
      XCTAssertEqual(storedRelays.relayItems.count, 1)
    }
  }

  func testCustomRelayUsesTheSameNormalizationAndPersistencePath() throws {
    try withIsolatedStoredRelayDefaults { ownerPublicKey in
      let storedRelays = try makeStoredRelays()
      storedRelays.activate(ownerPublicKey: ownerPublicKey)
      storedRelays.deleteAllItems()

      XCTAssertTrue(storedRelays.activateOrAdd(address: " Relay.Example.COM "))
      XCTAssertEqual(storedRelays.activeRelayAddresses, ["wss://relay.example.com"])

      XCTAssertFalse(storedRelays.activateOrAdd(address: "http://relay.example.com"))
      XCTAssertEqual(storedRelays.relayItems.count, 1)
    }
  }

  func testCommaSeparatedRelayInputNormalizesAndDeduplicatesValidRelays() {
    let relays = PublishedRelayListPolicy.normalizedRelayURLs(
      from: " Relay.One.COM, https://relay.two.com/, ws://insecure.example, relay.one.com "
    )

    XCTAssertEqual(
      relays.map(\.absoluteString),
      ["wss://relay.one.com", "wss://relay.two.com"]
    )
  }

  func testDefaultRecommendedRelaysSelectFirstTwoCandidates() {
    let candidates = [
      WelcomeRelayCandidate(address: "wss://one.example", reads: true, writes: true, isDMInbox: false),
      WelcomeRelayCandidate(address: "wss://two.example", reads: true, writes: true, isDMInbox: true),
      WelcomeRelayCandidate(address: "wss://three.example", reads: true, writes: true, isDMInbox: false),
    ]

    XCTAssertEqual(
      WelcomeRelaySelectionPolicy.defaultSelectedAddresses(from: candidates),
      ["wss://one.example", "wss://two.example"]
    )
  }

  func testDefaultRecommendedRelaysIncludeFirstPostRelayWhenFirstTwoAreInboxOnly() {
    let candidates = [
      WelcomeRelayCandidate(address: "wss://dm-one.example", reads: false, writes: false, isDMInbox: true),
      WelcomeRelayCandidate(address: "wss://dm-two.example", reads: false, writes: false, isDMInbox: true),
      WelcomeRelayCandidate(address: "wss://posts.example", reads: true, writes: true, isDMInbox: false),
    ]

    XCTAssertEqual(
      WelcomeRelaySelectionPolicy.defaultSelectedAddresses(from: candidates),
      ["wss://dm-one.example", "wss://dm-two.example", "wss://posts.example"]
    )
  }

  func testStarterWatcherTermsAreNormalizedAndScopedByIdentity() {
    let ownerPublicKey = String(repeating: "a", count: 64)
    let watcher = VerseWatcher(
      id: VerseWatcher.defaultID(forPublicKey: ownerPublicKey),
      ownerPublicKey: ownerPublicKey,
      title: "My Interests",
      termsText: "#BTC #cars #btc"
    )

    XCTAssertEqual(watcher.ownerPublicKey, ownerPublicKey)
    XCTAssertEqual(watcher.hashtags, ["btc", "cars"])
    XCTAssertEqual(watcher.id, "default:\(ownerPublicKey)")
  }

  func testEmptyOnboardingInterestsKeepGlobalPreview() {
    XCTAssertEqual(OnboardingFeedPreview.scope(for: []), .global)
  }

  func testOnboardingInterestsCreateNormalizedVersePreview() {
    XCTAssertEqual(
      OnboardingFeedPreview.scope(for: ["#BTC", " cars ", "btc"]),
      .verse(authors: [], hashtags: ["btc", "cars"])
    )
  }

  private func makeStoredRelays() throws -> StoredRelays {
    let schema = Schema([RelayItem.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    return StoredRelays(modelContainer: container)
  }

  private func withIsolatedStoredRelayDefaults<T>(
    operation: (_ ownerPublicKey: String) throws -> T
  ) rethrows -> T {
    let ownerPublicKey = String(repeating: "c", count: 64)
    let keys = [
      "storedRelays.items.v1",
      "storedRelays.items.v1.owner",
      "storedRelays.activeOwner.v2",
      "storedRelays.items.v2.\(ownerPublicKey)",
      "storedRelays.adoptedPublishedRelayOwners.v1",
    ]
    let defaults = UserDefaults.standard
    let savedValues = keys.map { (key: $0, value: defaults.object(forKey: $0)) }

    keys.forEach(defaults.removeObject(forKey:))
    defer {
      for (key, value) in savedValues {
        if let value {
          defaults.set(value, forKey: key)
        } else {
          defaults.removeObject(forKey: key)
        }
      }
    }

    return try operation(ownerPublicKey)
  }
}

@MainActor
final class NavigationContractTests: XCTestCase {
  func testThemeModeMapsAutoLightAndDarkWithoutAStaleFallback() {
    XCTAssertNil(Coordinator.preferredColorScheme(for: 0))
    XCTAssertEqual(Coordinator.preferredColorScheme(for: 1), .light)
    XCTAssertEqual(Coordinator.preferredColorScheme(for: 2), .dark)
    XCTAssertNil(Coordinator.preferredColorScheme(for: 99))
  }

  func testAccessNavigationResetsOnlyWhenReadyStateBecomesIncomplete() {
    XCTAssertTrue(
      AppAccessState.shouldResetNavigation(
        from: .readySigned,
        to: .onboarding(needsRelay: true, needsIdentity: false)
      )
    )
    XCTAssertFalse(
      AppAccessState.shouldResetNavigation(
        from: .onboarding(needsRelay: true, needsIdentity: true),
        to: .onboarding(needsRelay: false, needsIdentity: true)
      )
    )
    XCTAssertFalse(
      AppAccessState.shouldResetNavigation(
        from: .readySigned,
        to: .readyReadOnly
      )
    )
  }

  func testPrimaryChromeRequiresRelayAndIdentitySetupToBeComplete() {
    XCTAssertFalse(
      AppAccessState.onboarding(needsRelay: true, needsIdentity: false).allowsPrimaryChrome
    )
    XCTAssertFalse(
      AppAccessState.onboarding(needsRelay: false, needsIdentity: true).allowsPrimaryChrome
    )
    XCTAssertTrue(AppAccessState.readyReadOnly.allowsPrimaryChrome)
    XCTAssertTrue(AppAccessState.readySigned.allowsPrimaryChrome)
  }

  func testCompactSidebarDestinationsUseTypedRoutesOverHome() {
    XCTAssertNil(SelectedView.home.compactRoute)
    XCTAssertEqual(SelectedView.notifications.compactRoute, .notifications)
    XCTAssertEqual(SelectedView.keyManager.compactRoute, .keyManager)
    XCTAssertEqual(SelectedView.relays.compactRoute, .relays)
    XCTAssertEqual(SelectedView.settings.compactRoute, .settings)
  }

  func testPoppingCompactDestinationReturnsToHomeRoot() {
    let navigation = AppNavigation()

    navigation.push(.messages)
    XCTAssertFalse(navigation.isAtRoot)

    navigation.popToRoot()
    XCTAssertTrue(navigation.isAtRoot)
  }

  func testMessagingScopeSurvivesPushingChatsAndChangesAfterLeaving() {
    let navigation = AppNavigation()
    let contact = String(repeating: "ab", count: 32)

    navigation.push(.messages)
    let inboxScope = navigation.messagingAccessScope
    navigation.push(.newChat)
    navigation.push(.chat(publicKey: contact))
    XCTAssertEqual(navigation.messagingAccessScope, inboxScope)

    navigation.path = [.messages]
    XCTAssertEqual(navigation.messagingAccessScope, inboxScope)
    navigation.popToRoot()
    navigation.push(.profile(publicKey: contact))
    navigation.push(.chat(publicKey: contact))
    let directChatScope = navigation.messagingAccessScope
    XCTAssertNotEqual(directChatScope, inboxScope)

    navigation.path = [.profile(publicKey: contact)]
    XCTAssertNotEqual(navigation.messagingAccessScope, directChatScope)
  }

  func testProfileOnTopIsRecognizedWhateverTheKeyCase() {
    let navigation = AppNavigation()
    let publicKey = String(repeating: "ab", count: 32)

    XCTAssertFalse(navigation.isShowingProfile(publicKey))

    navigation.push(.profile(publicKey: publicKey))
    XCTAssertTrue(navigation.isShowingProfile(publicKey.uppercased()))
    XCTAssertFalse(navigation.isShowingProfile(String(repeating: "cd", count: 32)))

    navigation.push(.messages)
    XCTAssertFalse(navigation.isShowingProfile(publicKey))
  }

  func testProfileTabRootMatchesSamePublicKeyRegardlessOfCase() {
    let navigation = AppNavigation()
    let publicKey = String(repeating: "ab", count: 32)
    let otherPublicKey = String(repeating: "cd", count: 32)

    navigation.rootProfilePublicKey = publicKey
    XCTAssertTrue(navigation.isShowingProfile(publicKey.uppercased()))
    XCTAssertFalse(navigation.isShowingProfile(otherPublicKey))

    navigation.push(.profile(publicKey: otherPublicKey))
    XCTAssertFalse(navigation.isShowingProfile(publicKey))
    XCTAssertTrue(navigation.isShowingProfile(otherPublicKey))
  }

  func testPrimaryTabSetIncludesHomeActivityMessagesProfileAndSearch() {
    XCTAssertEqual(
      PrimaryTab.allCases,
      [.home, .notifications, .messages, .profile, .search]
    )
  }

  func testFeedCollectionViewRegistersAsContentScrollViewInsideFeedSectionPager() {
    let diagRows = (0..<30).map { DiagnosticFeedRow(id: "\($0)") }
    let homeTab = Tab("Home", systemImage: "house", value: 0) {
      NavigationStack {
        FeedSectionPager(
          sections: [0, 1],
          selection: 0,
          isEnabled: true,
          showsHeaderBackdrop: true,
          onCommit: { _, _ in }
        ) { _, isActive, _ in
          FeedCollectionView(
            rows: diagRows,
            footer: 0,
            rowSpacing: 16,
            contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
            isInteractive: isActive,
            registersAsContentScrollView: isActive,
            rowContent: { row in Text(row.id).frame(height: 120) },
            footerContent: { _ in EmptyView() },
            onNearEnd: {}
          )
          .ignoresSafeArea(.container, edges: .vertical)
        }
        .navigationTitle("Home")
        .toolbarVisibility(.automatic, for: .tabBar)
      }
    }
    let host = UIHostingController(
      rootView: TabView(selection: .constant(0)) {
        homeTab
        Tab("Search", systemImage: "magnifyingglass", value: 1, role: .search) {
          Text("Search")
        }
      }
      .tabBarMinimizeBehavior(.onScrollDown)
    )

    let scene = try? XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    guard let scene else { return }
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))

    func find<T: UIView>(_ type: T.Type, in view: UIView?) -> T? {
      guard let view else { return nil }
      if let match = view as? T { return match }
      for sub in view.subviews {
        if let found = find(type, in: sub) { return found }
      }
      return nil
    }
    func findVC<T: UIViewController>(_ type: T.Type, in vc: UIViewController?) -> T? {
      guard let vc else { return nil }
      if let match = vc as? T { return match }
      for child in vc.children {
        if let found = findVC(type, in: child) { return found }
      }
      return nil
    }

    let tbc = findVC(UITabBarController.self, in: host)
    let nav = findVC(UINavigationController.self, in: host)
    let topVC = nav?.topViewController
    let cv = find(UICollectionView.self, in: host.view)

    XCTAssertNotNil(cv)
    XCTAssertEqual(cv?.topEdgeEffect.isHidden, true)
    XCTAssertEqual(cv?.bottomEdgeEffect.isHidden, false)
    XCTAssertEqual(tbc?.tabBarMinimizeBehavior, .onScrollDown)
    XCTAssertTrue(topVC?.contentScrollView(for: .bottom) === cv)
    XCTAssertTrue(topVC?.contentScrollView(for: .top) === cv)
    XCTAssertTrue(tbc?.selectedViewController?.contentScrollView(for: .bottom) === cv)
  }

  func testInertPreviewFeedCollectionViewDoesNotStealContentScrollView() {
    let diagRows = (0..<12).map { DiagnosticFeedRow(id: "\($0)") }
    let homeTab = Tab("Home", systemImage: "house", value: 0) {
      NavigationStack {
        ZStack {
          FeedCollectionView(
            rows: diagRows,
            footer: 0,
            rowSpacing: 16,
            contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
            rowContent: { row in Text(row.id).frame(height: 120) },
            footerContent: { _ in EmptyView() },
            onNearEnd: {}
          )

          FeedCollectionView(
            rows: diagRows,
            footer: 0,
            rowSpacing: 16,
            contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
            registersAsContentScrollView: false,
            rowContent: { row in Text(row.id).frame(height: 120) },
            footerContent: { _ in EmptyView() },
            onNearEnd: {}
          )
        }
        .navigationTitle("Home")
      }
    }
    let host = UIHostingController(
      rootView: TabView(selection: .constant(0)) {
        homeTab
      }
      .tabBarMinimizeBehavior(.onScrollDown)
    )

    let scene = try? XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    guard let scene else { return }
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    RunLoop.main.run(until: Date().addingTimeInterval(0.35))

    func findAll<T: UIView>(_ type: T.Type, in view: UIView?) -> [T] {
      guard let view else { return [] }
      var matches: [T] = []
      if let match = view as? T { matches.append(match) }
      for sub in view.subviews {
        matches.append(contentsOf: findAll(type, in: sub))
      }
      return matches
    }
    func findVC<T: UIViewController>(_ type: T.Type, in vc: UIViewController?) -> T? {
      guard let vc else { return nil }
      if let match = vc as? T { return match }
      for child in vc.children {
        if let found = findVC(type, in: child) { return found }
      }
      return nil
    }

    let topVC = findVC(UINavigationController.self, in: host)?.topViewController
    let collectionViews = findAll(UICollectionView.self, in: host.view)
    XCTAssertEqual(collectionViews.count, 2)
    XCTAssertTrue(topVC?.contentScrollView(for: .bottom) === collectionViews.first)
  }

  func testSearchTabPushWithHiddenTabBarDoesNotFreeze() async throws {
    let nostrData = NostrData.shared.initPreview()
    let keyManager = KeyManager()
    let coordinator = Coordinator()
    let contentSafety = ContentSafetyStore()
    let moderation = ModerationStore()
    let mediaPresenter = EventMediaPresenter()
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )

    let privateKey = String(repeating: "1", count: 64)
    let videoURL = URL(string: "https://media.example/clip.mp4")!
    let rawEvent = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey,
      kind: .textNote,
      tags: [],
      content: "Clip \(videoURL.absoluteString)",
      createdAt: Timestamp(timestamp: 1_700_000_000)
    )
    let feedItem = try XCTUnwrap(FeedItem(networkEvent: rawEvent))
    let videoItem = VideoFeedItem(item: feedItem, videoURL: videoURL)
    let gridController = VideoFeedStore.shared.controller(for: .forYou)
    gridController.seedItemsForTesting([videoItem])

    let searchNavigation = AppNavigation()
    let content = TabView(selection: .constant(PrimaryTab.search)) {
      Tab("Home", systemImage: "house", value: PrimaryTab.home) {
        Text("Home")
      }
      Tab("Search", systemImage: "magnifyingglass", value: PrimaryTab.search, role: .search) {
        NavigationStack(path: Binding(get: { searchNavigation.path }, set: { searchNavigation.path = $0 })) {
          SearchView(onMenuTap: {}, onNewPostTap: {})
            .navigationDestination(for: AppNavigation.Route.self) { route in
              AppRouteDestination(route: route)
            }
        }
        .environmentObject(searchNavigation)
      }
    }
    .tabBarMinimizeBehavior(.onScrollDown)
    .environmentObject(nostrData)
    .environmentObject(keyManager)
    .environmentObject(coordinator)
    .environmentObject(contentSafety)
    .environmentObject(moderation)
    .environmentObject(mediaPresenter)
    .modelContainer(nostrData.modelContainer)

    let host = UIHostingController(rootView: content)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      VideoFeedStore.shared.reset()
    }

    try await Task.sleep(for: .milliseconds(200))

    let route = AppNavigation.Route.videoReel(source: .forYou, startEventID: rawEvent.id)
    let pushStarted = Date()
    searchNavigation.push(route)
    try await Task.sleep(for: .milliseconds(400))

    XCTAssertEqual(searchNavigation.path, [route])
    XCTAssertLessThan(Date().timeIntervalSince(pushStarted), 5.0)
  }

  /// The search field stays in reach on every visit to the Search tab, not
  /// only on the first one.
  func testSearchFieldStaysVisibleAfterReturningToTheSearchTab() async throws {
    let nostrData = NostrData.shared.initPreview()
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )
    VideoFeedStore.shared.controller(for: .forYou).seedItemsForTesting([])

    let tabs = TabSelectionBox()
    let host = UIHostingController(
      rootView: TabSelectionHost(tabs: tabs) {
        SearchView(onMenuTap: {}, onNewPostTap: {})
      }
      .environmentObject(nostrData)
      .environmentObject(KeyManager())
      .environmentObject(Coordinator())
      .environmentObject(ContentSafetyStore())
      .environmentObject(ModerationStore())
      .environmentObject(EventMediaPresenter())
      .modelContainer(nostrData.modelContainer)
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      VideoFeedStore.shared.reset()
    }
    try await Task.sleep(for: .milliseconds(400))

    tabs.selected = .search
    let firstFrame = try await settledSearchFieldFrame(in: window)
    let firstVisit = try XCTUnwrap(firstFrame, "The search field never appeared.")
    XCTAssertGreaterThan(firstVisit.height, 30)

    for _ in 0..<2 {
      tabs.selected = .home
      let hidden = try await waitForSearchFieldToHide(in: window)
      XCTAssertTrue(hidden, "The search field stayed visible after leaving Search: \(String(describing: searchFieldFrame(in: window)))")
      tabs.selected = .search
      let nextFrame = try await settledSearchFieldFrame(in: window)
      let nextVisit = try XCTUnwrap(
        nextFrame, "The search field is gone after returning to Search."
      )
      XCTAssertEqual(nextVisit.height, firstVisit.height, accuracy: 1)
      XCTAssertEqual(nextVisit.minY, firstVisit.minY, accuracy: 1)
    }
  }

  /// iPad cancels an empty search when its suggestions scroll: the list stays
  /// until it is closed. On iPhone only Cancel ends it, and the grid returns.
  func testSuggestionsOutliveTheSearchFieldOnlyInRegularWidth() {
    var regular = PeopleSearchPresentation()
    regular.setFieldActive(false, isRegularWidth: true)
    XCTAssertFalse(regular.showsPeople, "the grid is the resting screen")
    regular.setFieldActive(true, isRegularWidth: true)
    XCTAssertTrue(regular.showsPeople)
    XCTAssertFalse(regular.isBrowsingSuggestions)
    // The system reports the cancellation twice.
    regular.setFieldActive(false, isRegularWidth: true)
    regular.setFieldActive(false, isRegularWidth: true)
    XCTAssertTrue(regular.showsPeople)
    XCTAssertTrue(regular.isBrowsingSuggestions)
    regular.close()
    XCTAssertFalse(regular.showsPeople)

    var compact = PeopleSearchPresentation()
    compact.setFieldActive(true, isRegularWidth: false)
    XCTAssertTrue(compact.showsPeople)
    compact.setFieldActive(false, isRegularWidth: false)
    XCTAssertFalse(compact.showsPeople)
  }

  /// Waits for the search field to collapse or leave the window after switching
  /// away from Search, matching `settledSearchFieldFrame`'s tolerance for busy CI runners.
  private func waitForSearchFieldToHide(in window: UIWindow) async throws -> Bool {
    for _ in 0..<60 {
      if searchFieldFrame(in: window) == nil { return true }
      try await Task.sleep(for: .milliseconds(100))
    }
    return false
  }

  /// The visible search field once it holds still for five reads, or nil when
  /// it does not within sixty. Reads are counted instead of time, because the
  /// app's own launch work can hold the main thread for seconds.
  private func settledSearchFieldFrame(in window: UIWindow) async throws -> CGRect? {
    var last: CGRect?
    var steadyReads = 0
    for _ in 0..<60 {
      let frame = searchFieldFrame(in: window)
      steadyReads = frame != nil && frame == last ? steadyReads + 1 : 0
      if steadyReads == 5 { return frame }
      last = frame
      try await Task.sleep(for: .milliseconds(100))
    }
    return nil
  }

  /// The part of the search field a person can see, or nil when it is
  /// collapsed, hidden or out of the window.
  private func searchFieldFrame(in window: UIWindow) -> CGRect? {
    func fields(in view: UIView) -> [UISearchTextField] {
      ((view as? UISearchTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields(in:))
    }
    for field in fields(in: window) {
      var visible = field.convert(field.bounds, to: window).intersection(window.bounds)
      var ancestor: UIView? = field
      while let view = ancestor {
        if view.isHidden || view.alpha < 0.01 { visible = .null }
        if view.clipsToBounds { visible = visible.intersection(view.convert(view.bounds, to: window)) }
        ancestor = view.superview
      }
      if !visible.isNull, visible.height > 1 { return visible }
    }
    return nil
  }

  func testProfilePrincipalAvatarHidesOnlyWhenTabRootAlreadyShowsAccountMenuAvatar() {
    XCTAssertFalse(
      ProfileDetailView.showsPrincipalAvatar(
        isTabRoot: true,
        hasMenuAction: true,
        isCurrentUser: true
      )
    )
    XCTAssertTrue(
      ProfileDetailView.showsPrincipalAvatar(
        isTabRoot: false,
        hasMenuAction: false,
        isCurrentUser: true
      )
    )
    XCTAssertTrue(
      ProfileDetailView.showsPrincipalAvatar(
        isTabRoot: true,
        hasMenuAction: false,
        isCurrentUser: true
      )
    )
    XCTAssertTrue(
      ProfileDetailView.showsPrincipalAvatar(
        isTabRoot: true,
        hasMenuAction: true,
        isCurrentUser: false
      )
    )
  }

  @MainActor
  func testIconOnlyTabBarSelectsNativeTabsWithoutVisibleLabels() async throws {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )

    @MainActor
    final class SelectionBox: ObservableObject {
      var selected: PrimaryTab = .home {
        didSet { onChange?() }
      }
      var onChange: (() -> Void)?
    }

    struct Shell: View {
      let box: SelectionBox
      @State private var selected: PrimaryTab = .home

      var body: some View {
        TabView(selection: $selected) {
          Tab(value: PrimaryTab.home) {
            NavigationStack { Text("Home") }.tint(.orange)
          } label: {
            PrimaryTabLabel(title: "Home", systemImage: "house", isSelected: selected == .home)
          }
          Tab(value: PrimaryTab.notifications) {
            NavigationStack { Text("Activity") }.tint(.orange)
          } label: {
            PrimaryTabLabel(title: "Activity", systemImage: "heart", isSelected: selected == .notifications)
          }
          Tab(value: PrimaryTab.messages) {
            NavigationStack { Text("Messages") }.tint(.orange)
          } label: {
            PrimaryTabLabel(title: "Messages", systemImage: "message", isSelected: selected == .messages)
          }
          Tab(value: PrimaryTab.profile) {
            NavigationStack { Text("Profile") }.tint(.orange)
          } label: {
            PrimaryTabLabel(title: "Profile", systemImage: "person", isSelected: selected == .profile)
          }
          Tab(value: PrimaryTab.search, role: .search) {
            NavigationStack { Text("Search") }.tint(.orange)
          } label: {
            PrimaryTabLabel(title: "Search", systemImage: "magnifyingglass", isSelected: selected == .search)
          }
        }
        .tint(.primary)
        .tabBarMinimizeBehavior(.onScrollDown)
        .onAppear {
          box.onChange = {
            selected = box.selected
          }
        }
      }
    }

    let box = SelectionBox()
    let host = UIHostingController(rootView: Shell(box: box))
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.overrideUserInterfaceStyle = .dark
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true }

    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(350))

    func findTabBar(in vc: UIViewController?) -> UITabBarController? {
      guard let vc else { return nil }
      if let tab = vc as? UITabBarController { return tab }
      for child in vc.children {
        if let found = findTabBar(in: child) { return found }
      }
      return nil
    }

    func visibleLabelTexts(in view: UIView) -> [String] {
      var texts: [String] = []
      if let label = view as? UILabel, let text = label.text, !text.isEmpty, !label.isHidden, label.alpha > 0.01 {
        texts.append(text)
      }
      for sub in view.subviews {
        texts.append(contentsOf: visibleLabelTexts(in: sub))
      }
      return texts
    }

    let tabBar = try XCTUnwrap(findTabBar(in: host))
    let viewControllers = try XCTUnwrap(tabBar.viewControllers)
    XCTAssertEqual(viewControllers.count, 5)
    for vc in viewControllers.dropLast() {
      XCTAssertEqual(vc.tabBarItem.title ?? "", "")
    }
    XCTAssertEqual(visibleLabelTexts(in: tabBar.tabBar), [])
    let unselectedIcon = try XCTUnwrap(
      PrimaryTabLabel.unselectedSymbolImage(systemImage: "magnifyingglass", colorScheme: .dark)
    )
    XCTAssertEqual(unselectedIcon.renderingMode, .alwaysOriginal)
    XCTAssertEqual(tabBar.selectedIndex, 0)

    box.selected = .notifications
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(350))

    XCTAssertEqual(tabBar.selectedIndex, 1)
    XCTAssertEqual(visibleLabelTexts(in: tabBar.tabBar), [])
  }

  @MainActor
  func testFeedCollectionViewCellShrinkDoesNotLeaveTopGap() async throws {
    let scene = try XCTUnwrap(
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    )

    let alicePriv = String(repeating: "1", count: 64)
    let note1 = try NostrEventFactory.signedEvent(
      privateKeyHex: alicePriv,
      kind: .textNote,
      tags: [],
      content: "First post",
      createdAt: Timestamp(timestamp: 100)
    )
    let quotedWithCarousel = try NostrEventFactory.signedEvent(
      privateKeyHex: alicePriv,
      kind: .textNote,
      tags: [],
      content: "Quoted carousel\nhttps://example.com/1.jpg\nhttps://example.com/2.jpg\nhttps://example.com/3.jpg\nhttps://example.com/4.jpg\nhttps://example.com/5.jpg",
      createdAt: Timestamp(timestamp: 95)
    )
    let quotedLink = NostrEventReference(
      id: quotedWithCarousel.id,
      relayHints: [],
      kind: 1,
      publicKey: quotedWithCarousel.publicKey
    ).canonicalLink
    let note2 = try NostrEventFactory.signedEvent(
      privateKeyHex: alicePriv,
      kind: .textNote,
      tags: [],
      content: "Quoting post\n\(quotedLink)",
      createdAt: Timestamp(timestamp: 90)
    )
    let item1 = try XCTUnwrap(FeedItem(networkEvent: note1))
    let quotedItem = try XCTUnwrap(FeedItem(networkEvent: quotedWithCarousel))
    let item2 = try XCTUnwrap(FeedItem(networkEvent: note2))

    struct WrapperRow: Identifiable, Equatable {
      let item: FeedItem
      var id: String { item.id }
    }

    let nostrData = NostrData.shared
    nostrData.forgetTextNote(eventID: quotedItem.eventId)
    let keyManager = KeyManager()
    let coordinator = Coordinator()
    let navigation = AppNavigation()
    let contentSafety = ContentSafetyStore()
    let mediaPresenter = EventMediaPresenter()
    let eventPresenter = FeedEventPresenter()
    let cellEnv = FeedCellEnvironment(
      nostrData: nostrData,
      navigation: navigation,
      keyManager: keyManager,
      coordinator: coordinator,
      contentSafety: contentSafety,
      mediaPresenter: mediaPresenter,
      eventPresenter: eventPresenter,
      modelContext: nostrData.modelContainer.mainContext
    )

    let rows = [WrapperRow(item: item1), WrapperRow(item: item2)]
    let host = UIHostingController(
      rootView: FeedCollectionView(
        rows: rows,
        footer: 0,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in
          VStack(spacing: 20) {
            FeedEventView(feedItem: row.item)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal)
            Divider()
          }
          .feedCellEnvironment(cellEnv)
        },
        footerContent: { _ in EmptyView() },
        onNearEnd: {}
      )
    )
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      nostrData.forgetTextNote(eventID: quotedItem.eventId)
      window.isHidden = true
    }

    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    nostrData.rememberTextNote(quotedItem)
    try await Task.sleep(for: .milliseconds(450))
    host.view.layoutIfNeeded()

    func findCollectionView(in view: UIView) -> UICollectionView? {
      if let cv = view as? UICollectionView { return cv }
      for sub in view.subviews {
        if let found = findCollectionView(in: sub) { return found }
      }
      return nil
    }

    func findPageViewWidth(in view: UIView) -> CGFloat? {
      if NSStringFromClass(type(of: view)).contains("Page") {
        return view.bounds.width
      }
      for sub in view.subviews {
        if let w = findPageViewWidth(in: sub), w > 10 { return w }
      }
      return nil
    }

    func contentTopInset(in cell: UICollectionViewCell) -> CGFloat? {
      var minY: CGFloat?
      func walk(_ view: UIView) {
        if !view.subviews.isEmpty {
          for sub in view.subviews {
            walk(sub)
          }
        }
        // Leaf rendered layers (text/image/divider, non-empty frame smaller than cell).
        if view !== cell.contentView,
          view.frame.height > 0,
          view.frame.height < cell.bounds.height - 1
        {
          let rect = view.convert(view.bounds, to: cell.contentView)
          if rect.height >= 1 {
            minY = min(minY ?? rect.minY, rect.minY)
          }
        }
      }
      walk(cell.contentView)
      return minY
    }

    let cv = try XCTUnwrap(findCollectionView(in: host.view))
    let c0 = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)))
    let c1 = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 1, section: 0)))
    let pageWidth = findPageViewWidth(in: c1)
    let c0Top = contentTopInset(in: c0)
    let c1Top = contentTopInset(in: c1)
    XCTAssertEqual(c1.frame.minY - c0.frame.maxY, 20.0, accuracy: 1.0)
    if let c0Top, let c1Top {
      XCTAssertEqual(c1Top, c0Top, accuracy: 4.0)
    }
    if let pageWidth {
      XCTAssertGreaterThan(pageWidth, 200)
    }

    // Also test an in-place row shrink (e.g. image aspect refinement or collapsed state):
    let tallNote = try NostrEventFactory.signedEvent(
      privateKeyHex: alicePriv,
      kind: .textNote,
      tags: [],
      content: (1...12).map { "Line \($0) of a tall note before shrink" }.joined(separator: "\n"),
      createdAt: Timestamp(timestamp: 80)
    )
    let shortNote = try NostrEventFactory.signedEvent(
      privateKeyHex: alicePriv,
      kind: .textNote,
      tags: [],
      content: "Single short line after shrink",
      createdAt: Timestamp(timestamp: 80)
    )
    struct ToggleRow: Identifiable, Equatable {
      let id: String
      let item: FeedItem
    }
    let tallItem = try XCTUnwrap(FeedItem(networkEvent: tallNote))
    let shortItem = try XCTUnwrap(FeedItem(networkEvent: shortNote))
    let host2 = UIHostingController(
      rootView: FeedCollectionView(
        rows: [ToggleRow(id: "a", item: item1), ToggleRow(id: "b", item: tallItem)],
        footer: 0,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in
          VStack(spacing: 20) {
            FeedEventView(feedItem: row.item)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal)
            Divider()
          }
          .feedCellEnvironment(cellEnv)
        },
        footerContent: { _ in EmptyView() },
        onNearEnd: {}
      )
    )
    window.rootViewController = host2
    host2.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))

    host2.rootView = FeedCollectionView(
      rows: [ToggleRow(id: "a", item: item1), ToggleRow(id: "b", item: shortItem)],
      footer: 0,
      rowSpacing: 20,
      contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
      rowContent: { row in
        VStack(spacing: 20) {
          FeedEventView(feedItem: row.item)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
          Divider()
        }
        .feedCellEnvironment(cellEnv)
      },
      footerContent: { _ in EmptyView() },
      onNearEnd: {}
    )
    host2.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    host2.view.layoutIfNeeded()

    let cv2 = try XCTUnwrap(findCollectionView(in: host2.view))
    let r0 = try XCTUnwrap(cv2.cellForItem(at: IndexPath(item: 0, section: 0)))
    let r1 = try XCTUnwrap(cv2.cellForItem(at: IndexPath(item: 1, section: 0)))
    let r0Top = try XCTUnwrap(contentTopInset(in: r0))
    let r1Top = try XCTUnwrap(contentTopInset(in: r1))
    XCTAssertEqual(r1.frame.minY - r0.frame.maxY, 20.0, accuracy: 1.0)
    XCTAssertEqual(r1Top, r0Top, accuracy: 2.0, "r0Top=\(r0Top) r1Top=\(r1Top) r1.frame=\(r1.frame)")

    // Also test internal @ObservableObject / @State shrink (without snapshot apply), e.g. image aspect ratio refinement:
    final class ShrinkModel: ObservableObject {
      @Published var isTall = true
    }
    struct InternalShrinkRow: View {
      @ObservedObject var model: ShrinkModel
      let tallItem: FeedItem
      let shortItem: FeedItem
      var body: some View {
        VStack(spacing: 20) {
          FeedEventView(feedItem: model.isTall ? tallItem : shortItem)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
          Divider()
        }
      }
    }
    let shrinkModel = ShrinkModel()
    let host3 = UIHostingController(
      rootView: FeedCollectionView(
        rows: [ToggleRow(id: "a", item: item1), ToggleRow(id: "b", item: shortItem)],
        footer: 0,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in
          Group {
            if row.id == "b" {
              InternalShrinkRow(model: shrinkModel, tallItem: tallItem, shortItem: shortItem)
            } else {
              VStack(spacing: 20) {
                FeedEventView(feedItem: row.item)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(.horizontal)
                Divider()
              }
            }
          }
          .feedCellEnvironment(cellEnv)
        },
        footerContent: { _ in EmptyView() },
        onNearEnd: {}
      )
    )
    window.rootViewController = host3
    host3.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    let cv3 = try XCTUnwrap(findCollectionView(in: host3.view))
    let beforeS1Frame = try XCTUnwrap(cv3.cellForItem(at: IndexPath(item: 1, section: 0))).frame
    shrinkModel.isTall = false
    try await Task.sleep(for: .milliseconds(250))
    host3.view.layoutIfNeeded()

    let s0 = try XCTUnwrap(cv3.cellForItem(at: IndexPath(item: 0, section: 0)))
    let s1 = try XCTUnwrap(cv3.cellForItem(at: IndexPath(item: 1, section: 0)))
    let s0Top = try XCTUnwrap(contentTopInset(in: s0))
    let s1Top = try XCTUnwrap(contentTopInset(in: s1))
    XCTAssertEqual(s1.frame.minY - s0.frame.maxY, 20.0, accuracy: 1.0)
    XCTAssertEqual(
      s1Top,
      s0Top,
      accuracy: 2.0,
      "Internal @State shrink left top gap s0Top=\(s0Top) s1Top=\(s1Top) before=\(beforeS1Frame) after=\(s1.frame)"
    )
    XCTAssertLessThan(
      s1.frame.height,
      beforeS1Frame.height - 100,
      "Cell failed to shrink: before=\(beforeS1Frame) after=\(s1.frame)"
    )

    // Also test cell recycling across tall & short rows after scrolling:
    let mixedRows = (0..<20).map { index in
      ToggleRow(id: "row-\(index)", item: index.isMultiple(of: 2) ? tallItem : shortItem)
    }
    let host4 = UIHostingController(
      rootView: FeedCollectionView(
        rows: mixedRows,
        footer: 0,
        rowSpacing: 20,
        contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
        rowContent: { row in
          VStack(spacing: 20) {
            FeedEventView(feedItem: row.item)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal)
            Divider()
          }
          .feedCellEnvironment(cellEnv)
        },
        footerContent: { _ in EmptyView() },
        onNearEnd: {}
      )
    )
    window.rootViewController = host4
    host4.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    let cv4 = try XCTUnwrap(findCollectionView(in: host4.view))
    cv4.contentOffset.y = 1800
    cv4.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(150))
    cv4.layoutIfNeeded()

    let visiblePaths = cv4.indexPathsForVisibleItems
      .filter { $0.section == 0 && $0.item < mixedRows.count }
      .sorted()
    XCTAssertGreaterThanOrEqual(visiblePaths.count, 2)
    for idx in 0..<(visiblePaths.count - 1) {
      let prevPath = visiblePaths[idx]
      let nextPath = visiblePaths[idx + 1]
      if nextPath.item == prevPath.item + 1,
        let prevCell = cv4.cellForItem(at: prevPath),
        let nextCell = cv4.cellForItem(at: nextPath),
        let prevTop = contentTopInset(in: prevCell),
        let nextTop = contentTopInset(in: nextCell)
      {
        XCTAssertEqual(nextCell.frame.minY - prevCell.frame.maxY, 20.0, accuracy: 1.0)
        XCTAssertEqual(nextTop, prevTop, accuracy: 2.0, "prevTop=\(prevTop) nextTop=\(nextTop)")
      }
    }
  }
}

private struct DiagnosticFeedRow: Identifiable, Equatable {
  let id: String
}

/// Drives a real tab bar from a test, as a tap on its items does.
@MainActor
@Observable
private final class TabSelectionBox {
  var selected: PrimaryTab = .home
}

/// Home and Search as `RootView` builds them on iPhone.
private struct TabSelectionHost<SearchContent: View>: View {
  @Bindable var tabs: TabSelectionBox
  @ViewBuilder let search: SearchContent

  var body: some View {
    TabView(selection: $tabs.selected) {
      Tab("Home", systemImage: "house", value: PrimaryTab.home) {
        NavigationStack { Text("Home") }
      }
      Tab("Search", systemImage: "magnifyingglass", value: PrimaryTab.search, role: .search) {
        NavigationStack { search }
      }
    }
    .tabBarMinimizeBehavior(.onScrollDown)
    .environment(\.horizontalSizeClass, .compact)
  }
}
