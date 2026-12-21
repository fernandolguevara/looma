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
          swipe: FeedSectionSwipe(),
          isEnabled: true,
          onCommit: { _ in }
        ) {
          FeedCollectionView(
            rows: diagRows,
            footer: 0,
            rowSpacing: 16,
            contentInsets: NSDirectionalEdgeInsets(top: 16, leading: 0, bottom: 16, trailing: 0),
            rowContent: { row in Text(row.id).frame(height: 120) },
            footerContent: { _ in EmptyView() },
            onNearEnd: {}
          )
          .ignoresSafeArea(.container, edges: .vertical)
        } preview: { _ in EmptyView() }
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
  func testIconOnlyTabBarHidesLabelsAndPreservesAccessibility() async throws {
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

    func sampleMaxLuminance(in bar: UITabBar, xMinFrac: CGFloat, xMaxFrac: CGFloat) -> CGFloat {
      let renderer = UIGraphicsImageRenderer(size: bar.bounds.size)
      let img = renderer.image { _ in
        bar.drawHierarchy(in: bar.bounds, afterScreenUpdates: true)
      }
      guard let cg = img.cgImage, let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) else {
        return 0
      }
      let bpp = cg.bitsPerPixel / 8
      let bpr = cg.bytesPerRow
      let w = cg.width
      let h = cg.height
      var best: CGFloat = 0
      for y in 0..<h {
        for x in Int(CGFloat(w) * xMinFrac)..<Int(CGFloat(w) * xMaxFrac) {
          let o = y * bpr + x * bpp
          let r = CGFloat(ptr[o]) / 255.0
          let g = CGFloat(ptr[o + 1]) / 255.0
          let b = CGFloat(ptr[o + 2]) / 255.0
          best = max(best, (r + g + b) / 3.0)
        }
      }
      return best
    }

    let tabBar = try XCTUnwrap(findTabBar(in: host))
    let viewControllers = try XCTUnwrap(tabBar.viewControllers)
    XCTAssertEqual(viewControllers.count, 5)
    for vc in viewControllers.dropLast() {
      XCTAssertEqual(vc.tabBarItem.title ?? "", "")
    }
    XCTAssertEqual(visibleLabelTexts(in: tabBar.tabBar), [])
    XCTAssertNotNil(PrimaryTabLabel.unselectedSymbolImage(systemImage: "magnifyingglass", colorScheme: .dark))

    let initialLum0 = sampleMaxLuminance(in: tabBar.tabBar, xMinFrac: 0.05, xMaxFrac: 0.20)
    let initialLum1 = sampleMaxLuminance(in: tabBar.tabBar, xMinFrac: 0.22, xMaxFrac: 0.40)
    XCTAssertGreaterThan(initialLum0, 0.85)
    XCTAssertGreaterThan(initialLum1, 0.40)
    XCTAssertLessThan(initialLum1, initialLum0 - 0.25)

    box.selected = .notifications
    host.view.layoutIfNeeded()
    try await Task.sleep(for: .milliseconds(350))

    let updatedLum0 = sampleMaxLuminance(in: tabBar.tabBar, xMinFrac: 0.05, xMaxFrac: 0.20)
    let updatedLum1 = sampleMaxLuminance(in: tabBar.tabBar, xMinFrac: 0.22, xMaxFrac: 0.40)
    XCTAssertLessThan(updatedLum0, 0.70)
    XCTAssertGreaterThan(updatedLum1, 0.85)
  }
}

private struct DiagnosticFeedRow: Identifiable, Equatable {
  let id: String
}
