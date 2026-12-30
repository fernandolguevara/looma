// a

import SwiftData
import SwiftUI

/// The feed of posts carrying one hashtag: a single-tag twin of the My Verse
/// section, opened by tapping a #tag anywhere in a post. Tapping the
/// "Add to My Verse" button lists the owner's watchers so the tag joins a
/// watcher the user chose.
struct HashtagFeedView: View {
  private static let rowSpacing: CGFloat = 16
  private static let contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 16, trailing: 0)

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @Environment(\.modelContext) private var modelContext
  @Environment(\.scenePhase) private var scenePhase

  let hashtag: String

  @StateObject private var feedController = HomeFeedController(ownsHomeLiveCollection: false)
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var pullRefresh = FeedPullRefresh()

  @Query private var verseWatchers: [VerseWatcher]
  @State private var isVisible = false
  @State private var showAddToVerseSheet = false
  @State private var scrollToTopRequestID = 0
  @State private var loadedOwner: String?

  init(hashtag: String) {
    self.hashtag = NostrInlineText.normalizedHashtagName(hashtag)
  }

  private var verseOwnerPublicKey: String? {
    keyManager.selectedPublicKeyHex
      ?? PublicKeyIdentity.publicKeyHex(from: keyManager.pendingPublicKey)
  }

  private var ownerWatchers: [VerseWatcher] {
    guard let owner = verseOwnerPublicKey else { return [] }
    return verseWatchers.filter { $0.ownerPublicKey == owner }
  }

  private var isInMyVerse: Bool {
    ownerWatchers.contains { $0.isEnabled && $0.hashtags.contains(hashtag) }
  }

  private var hashtagScope: FeedScope {
    .verse(authors: [], hashtags: [hashtag])
  }

  private struct LoadScope: Equatable {
    let epoch: Int
    let owner: String?
    let allowsExternalRelayReads: Bool
    let active: Bool
  }

  private var loadScope: LoadScope {
    LoadScope(
      epoch: nostrData.localDataEpoch,
      owner: verseOwnerPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
      active: isVisible && scenePhase == .active
    )
  }

  private var textNotes: [FeedItem] {
    feedController.visibleItems.filter { item in
      !contentSafety.shouldHide(feedItem: item)
    }
  }

  private var visibleItemIDs: [String] {
    feedController.visibleItems.map(\.id)
  }

  private var pendingNewerItemsForCounter: [FeedItem] {
    feedController.pendingNewerItems.filter { item in
      !contentSafety.shouldHide(feedItem: item)
    }
  }

  private var nextReadyPost: FeedItem? { pendingNewerItemsForCounter.last }

  private func updateFeedScroll(offset: CGFloat) {
    let bucket = Int(max(0, offset) / 12)
    feedController.recordScrollOffset(points: bucket * 12)
  }

  private func loadNewPostsFromCounter(_ pendingItems: [FeedItem]) {
    guard !pullRefresh.isRefreshing,
      feedController.canPresentPendingNewerItems,
      feedController.presentPendingNewerItems(pendingItems) > 0
    else { return }
    scrollToTopRequestID += 1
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

  var body: some View {
    Group {
      FeedRefreshContainer(pullRefresh: pullRefresh) {
        FeedCollectionView(
          header: HeaderState(
            hasOwner: verseOwnerPublicKey != nil,
            isInMyVerse: isInMyVerse
          ),
          rows: textNotes.map { item in
            FeedRow(item: item, supplement: supplementStore.supplement(for: item))
          },
          footer: FooterState(
            pageState: feedController.footerPageState(isEmpty: textNotes.isEmpty),
            isEmpty: textNotes.isEmpty,
            initialLoadFailed: feedController.didFailInitialLoad
          ),
          scrollToTopRequest: scrollToTopRequestID,
          contentIdentity: feedController.listIdentity,
          rowSpacing: Self.rowSpacing,
          contentInsets: Self.contentInsets,
          headerContent: { state in
            headerContent(state)
              .feedCellEnvironment(cellEnvironment)
          },
          rowContent: { row in
            VStack(spacing: EventCardLayoutMetrics.dividerSpacing) {
              FeedEventView(feedItem: row.item, supplement: row.supplement)
                .equatable()
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal)
              Divider()
            }
            .feedCellEnvironment(cellEnvironment)
          },
          footerContent: { state in
            footerContent(state)
              .feedCellEnvironment(cellEnvironment)
          },
          onNearEnd: { loadOlder(automatically: true) },
          onScrollOffsetChange: { updateFeedScroll(offset: $0) },
          onPull: pullRefresh.updatePull,
          onDragEnded: {
            if pullRefresh.dragEnded() == .refresh {
              refreshFeed()
            }
          },
          onPrefetchRows: { rows in
            EventRenderCache.shared.prerender(rows.map { EventViewModel(feedItem: $0.item) })
          }
        )
        .ignoresSafeArea(.container, edges: .vertical)
      }
      .feedEventPresentations(eventPresenter)
      .overlay(alignment: .top) {
        let pendingItems = pendingNewerItemsForCounter
        let showsCounter = !pendingItems.isEmpty
          && pullRefresh.progress == 0
          && !pullRefresh.isRefreshing
          && feedController.canPresentPendingNewerItems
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
    .navigationTitle("#\(hashtag)")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityAction(named: "Refresh", refreshFeed)
    .sheet(isPresented: $showAddToVerseSheet) {
      if let owner = verseOwnerPublicKey {
        VerseWatcherPickerSheet(ownerPublicKey: owner, hashtag: hashtag)
      }
    }
    .task(id: loadScope) {
      let scope = loadScope
      feedController.setViewportActive(scope.active)
      guard scope.active else { return }
      if loadedOwner != scope.owner {
        feedController.resetForIdentityChange()
        supplementStore.reset()
        loadedOwner = scope.owner
      }
      feedController.configure(
        nostrData: nostrData,
        allowsExternalRelayReads: scope.allowsExternalRelayReads
      )
      feedController.setViewportActive(true)
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      feedController.setDisplayedItemFilter { [contentSafety] item in
        !contentSafety.shouldHide(feedItem: item)
      }
      feedController.setScope(hashtagScope, owner: scope.owner, bootstrapImmediately: false)
      refreshFeedSupplements()
      await feedController.bootstrapLatestPage()
      if !Task.isCancelled { refreshFeedSupplements() }
    }
    .onChange(of: visibleItemIDs) { _, _ in
      refreshFeedSupplements()
    }
    .onChange(of: verseOwnerPublicKey) { _, _ in
      showAddToVerseSheet = false
    }
    .onChange(of: nextReadyPost?.id) { _, _ in
      refreshFeedSupplements()
    }
    .onChange(of: keyManager.requiresAuthenticationForExternalRelayReads) { _, requiresAuthentication in
      feedController.setAllowsExternalRelayReads(!requiresAuthentication)
      refreshFeedSupplements()
    }
    .onAppear {
      isVisible = true
    }
    .onDisappear {
      isVisible = false
      pullRefresh.reset()
      feedController.setViewportActive(false)
    }
  }

  // MARK: - Content

  private struct HeaderState: Equatable {
    let hasOwner: Bool
    let isInMyVerse: Bool
  }

  private struct FooterState: Equatable {
    let pageState: FeedOlderPageState
    let isEmpty: Bool
    let initialLoadFailed: Bool
  }

  private struct FeedRow: Identifiable, Equatable {
    let item: FeedItem
    let supplement: FeedEventSupplement?

    var id: String { item.id }
  }

  @ViewBuilder
  private func headerContent(_ state: HeaderState) -> some View {
    if state.hasOwner {
      Button {
        showAddToVerseSheet = true
      } label: {
        Label(state.isInMyVerse ? "In My Verse" : "Add to My Verse",
          systemImage: state.isInMyVerse ? "checkmark" : "plus")
      }
        .buttonStyle(.inlineAction)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
  }

  @ViewBuilder
  private func footerContent(_ state: FooterState) -> some View {
    switch state.pageState {
    case .available where state.isEmpty && state.initialLoadFailed,
      .retry where state.isEmpty && state.initialLoadFailed:
      PlaceholderStatusView(
        message: Text("Couldn’t load posts."),
        minHeight: 140,
        action: PlaceholderAction(title: "Try Again") {
          pullRefresh.refresh {
            await feedController.bootstrapLatestPage()
            refreshFeedSupplements()
          }
        }
      )
    case .available where state.isEmpty:
      PlaceholderStatusView(
        message: Text("No recent posts with #\(hashtag)."),
        minHeight: 140,
        action: PlaceholderAction(title: "Search Earlier") { loadOlder() }
      )
    case .reachedEnd where state.isEmpty:
      PlaceholderStatusView(message: Text("No posts with #\(hashtag)."), minHeight: 140)
    case .loading:
      EventCardSkeleton(accessibilityLabel: "Loading posts", fadesBottom: true)
        .padding(.horizontal)
        .opacity(0.9)
    case .available, .continueManually, .retry:
      Button(state.pageState == .retry ? "Retry Loading Earlier Posts" : "Load Earlier Posts") {
        loadOlder()
      }
      .buttonStyle(.inlineAction)
      .frame(maxWidth: .infinity)
      .padding(.vertical, 4)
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

  // MARK: - Loading

  private func refreshFeed() {
    pullRefresh.refresh {
      if textNotes.isEmpty {
        await feedController.bootstrapLatestPage()
      } else {
        await feedController.refreshProfilePosts()
      }
      refreshFeedSupplements()
    }
  }

  private func loadOlder(automatically: Bool = false) {
    guard isVisible,
      !automatically || !textNotes.isEmpty,
      feedController.canLoadOlder,
      !feedController.isLoadingOlder
    else {
      return
    }

    feedController.loadOlder(
      trigger: automatically ? "hashtag-near-end" : "hashtag-footer",
      automatically: automatically
    )
  }

  private func refreshFeedSupplements() {
    guard loadScope.active else { return }
    supplementStore.update(
      items: feedController.visibleItems,
      cachedItems: nextReadyPost.map { [$0] } ?? [],
      selectedPublicKeyHex: verseOwnerPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }
}

/// The "Add to My Verse" sheet: the owner's watchers, one toggle each, with a
/// "New Watcher" row. The toggle controls tag membership in that watcher.
struct VerseWatcherPickerSheet: View {
  let ownerPublicKey: String
  let hashtag: String

  @Environment(\.dismiss) private var dismiss
  @Environment(\.modelContext) private var modelContext

  @Query private var watchers: [VerseWatcher]

  init(ownerPublicKey: String, hashtag: String) {
    self.ownerPublicKey = ownerPublicKey
    self.hashtag = hashtag

    let owner = ownerPublicKey
    let descriptor = FetchDescriptor<VerseWatcher>(
      predicate: #Predicate { $0.ownerPublicKey == owner },
      sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
    )
    _watchers = Query(descriptor)
  }

  private var sortedWatchers: [VerseWatcher] {
    watchers.sorted { first, second in
      if first.updatedAt == second.updatedAt {
        return first.title < second.title
      }
      return first.updatedAt > second.updatedAt
    }
  }

  private func hasTag(_ watcher: VerseWatcher) -> Bool {
    watcher.hashtags.contains(hashtag)
  }

  var body: some View {
    NavigationStack {
      List {
        if sortedWatchers.isEmpty {
          Section {
            Text("No watchers yet. Create one to add this tag to My Verse.")
          }
        }

        ForEach(sortedWatchers, id: \.id) { watcher in
          VerseWatcherRow(
            watcher: watcher,
            isEnabled: Binding(get: { hasTag(watcher) }, set: { toggle(watcher, isOn: $0) }),
            showsPausedState: true
          )
        }

        Section {
          Button {
            createWatcher()
          } label: {
            Label("New Watcher", systemImage: "plus")
          }
        } footer: {
          Text("My Verse shows hashtags from enabled watchers.")
        }
      }
      .navigationTitle("Add #\(hashtag) to My Verse")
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

  private func toggle(_ watcher: VerseWatcher, isOn: Bool) {
    guard watcher.setHashtag(hashtag, isOn: isOn) else { return }

    try? modelContext.save()
    afterChange()
    EfimerousManager.shared.showMessage(
      isOn ? "Added #\(hashtag) to My Verse" : "Removed #\(hashtag) from My Verse"
    )
  }

  private func createWatcher() {
    let watcher = VerseWatcher(
      ownerPublicKey: ownerPublicKey,
      title: "#\(hashtag)",
      termsText: "#\(hashtag)",
      isEnabled: true
    )
    modelContext.insert(watcher)
    try? modelContext.save()
    afterChange()
    EfimerousManager.shared.showMessage("Added #\(hashtag) to My Verse")
  }

  private func afterChange() {
    NotificationCenter.default.post(name: .verseSourceChanged, object: ownerPublicKey)
  }
}
