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

  let hashtag: String

  @StateObject private var feedController = HomeFeedController(ownsHomeLiveCollection: false)
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var pullRefresh = FeedPullRefresh()

  @Query private var verseWatchers: [VerseWatcher]
  @State private var isVisible = false
  @State private var showAddToVerseSheet = false
  @State private var scrollToTopRequestID = 0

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
            hashtag: hashtag,
            hasOwner: verseOwnerPublicKey != nil,
            isInMyVerse: isInMyVerse
          ),
          rows: textNotes.map { item in
            FeedRow(item: item, supplement: supplementStore.supplement(for: item))
          },
          footer: FooterState(
            pageState: feedController.footerPageState(isEmpty: textNotes.isEmpty),
            isEmpty: textNotes.isEmpty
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
    .task(id: "\(hashtag)|\(nostrData.localDataEpoch)") {
      feedController.configure(
        nostrData: nostrData,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
      )
      feedController.setViewportActive(true)
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      feedController.setDisplayedItemFilter { [contentSafety] item in
        !contentSafety.shouldHide(feedItem: item)
      }
      feedController.setScope(hashtagScope, bootstrapImmediately: false)
      await feedController.bootstrapLatestPage()
      refreshFeedSupplements()
    }
    .onChange(of: visibleItemIDs) { _, _ in
      refreshFeedSupplements()
    }
    .onChange(of: verseOwnerPublicKey) { _, _ in
      supplementStore.updateSelectionPublicKey(verseOwnerPublicKey)
    }
    .onAppear {
      isVisible = true
      feedController.setViewportActive(true)
    }
    .onDisappear {
      isVisible = false
      pullRefresh.reset()
      feedController.setViewportActive(false)
    }
  }

  // MARK: - Content

  private struct HeaderState: Equatable {
    let hashtag: String
    let hasOwner: Bool
    let isInMyVerse: Bool
  }

  private struct FooterState: Equatable {
    let pageState: FeedOlderPageState
    let isEmpty: Bool
  }

  private struct FeedRow: Identifiable, Equatable {
    let item: FeedItem
    let supplement: FeedEventSupplement?

    var id: String { item.id }
  }

  private func headerContent(_ state: HeaderState) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("#\(state.hashtag)")
        .font(.title2.weight(.bold))
        .accessibilityAddTraits(.isHeader)

      Text("Posts tagged #\(state.hashtag) from your relays")
        .font(.footnote)
        .foregroundStyle(.secondary)

      if state.hasOwner {
        Button {
          showAddToVerseSheet = true
        } label: {
          Label(state.isInMyVerse ? "In My Verse" : "Add to My Verse",
            systemImage: state.isInMyVerse ? "checkmark.seal" : "sparkles")
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .buttonStyle(.inlineAction)
        .accessibilityHint(state.isInMyVerse
          ? "Tap to choose which watcher shows this tag"
          : "Tap to choose a My Verse watcher for this tag")
      }

      Divider()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal)
    .padding(.top, 12)
    .padding(.bottom, 12)
  }

  @ViewBuilder
  private func footerContent(_ state: FooterState) -> some View {
    switch state.pageState {
    case .available where state.isEmpty:
      VStack(spacing: 10) {
        Text("No posts with #\(hashtag)")
          .font(.footnote)
          .foregroundStyle(.secondary)

        Button("Search Earlier") {
          loadOlder()
        }
        .buttonStyle(.inlineAction)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 18)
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
      let refreshedPosts = await feedController.refreshProfilePosts()
      _ = refreshedPosts
      refreshFeedSupplements()
    }
  }

  private func loadOlder(automatically: Bool = false) {
    guard isVisible,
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
    supplementStore.update(
      items: feedController.visibleItems,
      selectedPublicKeyHex: verseOwnerPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }
}

/// The "Add to My Verse" sheet: the owner's watchers, one toggle each, with a
/// "New Watcher" row. Toggling a watcher on adds #hashtag to it (enabling the
/// watcher if it was off); toggling off removes the tag. The tag then shows
/// in My Verse whenever a watcher carrying it is enabled.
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
    watcher.isEnabled && watcher.hashtags.contains(hashtag)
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
          VerseWatcherPickerRow(
            watcher: watcher,
            hashtag: hashtag,
            isOn: hasTag(watcher),
            onToggle: { on in toggle(watcher, isOn: on) }
          )
        }

        Section {
          Button {
            createWatcher()
          } label: {
            Label("New Watcher", systemImage: "plus")
          }
        } footer: {
          Text("Toggling a watcher on adds #\(hashtag) to it and turns the watcher on. Toggling off removes the tag. My Verse shows the posts of enabled watchers; empty watchers are kept for later.")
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

private struct VerseWatcherPickerRow: View {
  let watcher: VerseWatcher
  let hashtag: String
  let isOn: Bool
  let onToggle: (Bool) -> Void

  /// Stored profiles of the people the card shows, so it names them.
  @Query private var profiles: [RUserProfile]

  init(
    watcher: VerseWatcher,
    hashtag: String,
    isOn: Bool,
    onToggle: @escaping (Bool) -> Void
  ) {
    self.watcher = watcher
    self.hashtag = hashtag
    self.isOn = isOn
    self.onToggle = onToggle

    let publicKeys = watcher.summary.shownItems.compactMap { item -> String? in
      guard case .person(let publicKey) = item else { return nil }
      return publicKey
    }
    _profiles = Query(filter: #Predicate<RUserProfile> { publicKeys.contains($0.publicKey) })
  }

  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(watcher.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Watcher" : watcher.title)
          .font(.body)
          .foregroundStyle(.primary)

        Text(watcher.summary.plainText { key in
          profiles.first { $0.publicKey == key }?.name
        })
        .font(.footnote)
        .foregroundStyle(.secondary)
        .lineLimit(2)
      }
      .frame(maxWidth: .infinity, alignment: .leading)

      Toggle("", isOn: Binding(
        get: { isOn },
        set: { on in onToggle(on) }
      ))
      .labelsHidden()
      .accessibilityLabel(
        watcher.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Watcher" : watcher.title
      )
      .accessibilityValue(isOn ? "Added" : "Not added")
      .accessibilityHint("Toggle this watcher for #\(hashtag)")
    }
    .contentShape(Rectangle())
  }
}
