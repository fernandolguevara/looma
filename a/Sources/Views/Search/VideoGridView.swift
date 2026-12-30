// a

import SwiftUI

/// What a video screen may list: hidden notes, blocked authors, notes whose
/// content warning cannot be shown and videos known not to play are left out.
/// The grid and the reel use the same list, so a swipe never lands on a video
/// the grid hid. `keptID` stays even when it fails: the reel keeps the page in
/// view and shows its error there.
enum VideoFeedVisibility {
  @MainActor
  static func visibleItems(
    _ items: [VideoFeedItem],
    contentSafety: ContentSafetyStore,
    hideGeneralWarnings: Bool,
    playability: VideoPlayabilityStore,
    keeping keptID: String? = nil
  ) -> [VideoFeedItem] {
    items.filter { video in
      (video.id == keptID || !playability.isUnplayable(video.videoURL))
        && allows(video, contentSafety: contentSafety, hideGeneralWarnings: hideGeneralWarnings)
    }
  }

  @MainActor
  static func allows(
    _ video: VideoFeedItem,
    contentSafety: ContentSafetyStore,
    hideGeneralWarnings: Bool
  ) -> Bool {
    !contentSafety.shouldHide(
      eventID: video.item.eventId,
      authorPublicKey: video.item.pubkey,
      actorPublicKey: video.item.repost?.publicKey
    )
      && EventViewModel(feedItem: video.item)
        .contentPresentation(hideGeneralWarnings: hideGeneralWarnings) == .display
  }
}

/// The sources of the grid, one capsule each, after a button that edits the
/// interests they come from (My Verse), when there is an identity to own them.
struct VideoSourcePills: View {
  let sources: [VideoFeedSource]
  @Binding var selectedID: String
  var onEditInterests: (() -> Void)? = nil

  var body: some View {
    ScrollView(.horizontal) {
      HStack(spacing: 8) {
        if let onEditInterests {
          // Same style, shape and height as the pills beside it. An icon alone
          // is shorter than a line of text, so a zero-width text gives the
          // label the pills' line height at every Dynamic Type size.
          Button(action: onEditInterests) {
            HStack(spacing: 0) {
              Image(systemName: "slider.horizontal.3")
              Text("\u{200B}")
                .accessibilityHidden(true)
            }
            .font(.subheadline.weight(.semibold))
          }
          .buttonStyle(.bordered)
          .buttonBorderShape(.capsule)
          .tint(.secondary)
          .accessibilityLabel("Edit My Verse")
          .accessibilityHint("Add or change the interests shown here")
        }

        ForEach(sources) { source in
          FilterPill(title: source.title, isSelected: source.id == selectedID) {
            selectedID = source.id
          }
        }
      }
      .padding(.horizontal, 16)
    }
    .scrollIndicators(.hidden)
  }
}

/// One capsule of a row of filters, filled with the accent when chosen.
struct FilterPill: View {
  let title: String
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.subheadline.weight(isSelected ? .semibold : .regular))
        .lineLimit(1)
    }
    .buttonStyle(.bordered)
    .buttonBorderShape(.capsule)
    .tint(isSelected ? .accentColor : .secondary)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}

/// The resting Search screen: source pills over a three-column grid of video
/// notes. A tile opens the reel of the same list at that video.
struct VideoGridView: View {
  static let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

  let sources: [VideoFeedSource]
  @Binding var selectedSourceID: String
  @ObservedObject var controller: VideoFeedController
  @ObservedObject private var likes: VideoLikeCounter
  @ObservedObject private var playability = VideoPlayabilityStore.shared

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.editVerse) private var editVerse
  /// The feed's own pull to refresh, with the logo, so both lists refresh the
  /// same way.
  @StateObject private var pullRefresh = FeedPullRefresh()
  @State private var pullDistance: CGFloat = 0
  @State private var isScrollInteracting = false
  @State private var isHistoryButtonVisible = false
  @State private var canAutoLoadOnScroll = false
  @State private var isScrollingOlder = false

  init(
    sources: [VideoFeedSource],
    selectedSourceID: Binding<String>,
    controller: VideoFeedController
  ) {
    self.sources = sources
    _selectedSourceID = selectedSourceID
    _controller = ObservedObject(wrappedValue: controller)
    _likes = ObservedObject(wrappedValue: controller.likes)
  }

  private var visibleItems: [VideoFeedItem] {
    VideoFeedVisibility.visibleItems(
      controller.items,
      contentSafety: contentSafety,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings,
      playability: playability
    )
  }

  var body: some View {
    // The pills stay above the grid; the grid scrolls and refreshes under
    // them, so the pull's logo appears just below the pills.
    VStack(spacing: 8) {
      VideoSourcePills(
        sources: sources,
        selectedID: $selectedSourceID,
        onEditInterests: editVerse
      )
      .padding(.top, 4)

      gridScrollView
    }
    .task(id: controller.source.id) {
      controller.checksPlayability = coordinator.selectedAttachmentLoadingMode == .automatically
      controller.start(nostrData: nostrData) { [contentSafety, coordinator] video in
        VideoFeedVisibility.allows(
          video, contentSafety: contentSafety,
          hideGeneralWarnings: coordinator.hideGeneralContentWarnings
        )
      }
    }
    .onChange(of: coordinator.selectedAttachmentLoadingMode) { _, mode in
      controller.checksPlayability = mode == .automatically
    }
    .accessibilityAction(named: "Refresh Videos", startRefresh)
  }

  private var gridScrollView: some View {
    ScrollView {
      VStack(spacing: 12) {
        // While refreshing, the logo keeps a row of its own at the top of the
        // content, inside the scroll view: nothing is drawn outside it.
        if pullRefresh.isRefreshing {
          Color.clear
            .frame(height: FeedPullRefresh.indicatorMinimumHeight)
        }

        let items = visibleItems
        let loading = controller.isLoading || controller.outcome == .none
        if items.isEmpty && !loading {
          emptyContent
        } else {
          LazyVGrid(columns: Self.columns, spacing: 2) {
            ForEach(items) { video in
              NavigationLink(
                value: AppNavigation.Route.videoReel(
                  source: controller.source,
                  startEventID: video.id
                )
              ) {
                VideoGridTile(video: video, likeCount: likes.count(for: video.id))
              }
              .buttonStyle(.plain)
            }

            if loading && (items.isEmpty || !pullRefresh.isRefreshing) {
              let placeholders = Self.placeholderCount(after: items.count, target: controller.loadingTargetCount)
              ForEach(0..<placeholders, id: \.self) { index in
                VideoGridTileSkeleton()
                  .accessibilityHidden(index > 0)
                  .accessibilityLabel("Loading videos")
              }
            }
          }
          if !loading && controller.canLoadMore {
            historyButton
              .padding(.vertical, 8)
              .onScrollVisibilityChange(threshold: 0.25) { visible in
                isHistoryButtonVisible = visible
                loadOlderOnScroll()
              }
              .onDisappear { isHistoryButtonVisible = false }
          } else if controller.outcome == .reachedEnd && !loading {
            endOfVideos
          }
        }
      }
    }
    // While pulling, the logo draws in the space the pull opens above the
    // content.
    .overlay(alignment: .top) {
      // The scroll view starts under the pills, so the logo's top is just
      // below them. As on Home, the logo grows into one fixed row there and
      // keeps that place when the refresh starts, however far it was pulled,
      // so releasing never moves it.
      FeedRefreshIndicator(pullRefresh: pullRefresh)
        .frame(maxWidth: .infinity)
        .frame(
          height: FeedPullRefresh.indicatorMinimumHeight
            * (pullRefresh.isRefreshing ? 1 : min(max(pullRefresh.progress, 0), 1))
        )
        .allowsHitTesting(false)
    }
    // The pull is read from the scroll view itself: how far it is pulled past
    // the top, and whether a finger is still on it.
    .onScrollGeometryChange(for: CGFloat.self) { geometry in
      geometry.contentOffset.y + geometry.contentInsets.top
    } action: { previous, offset in
      let distance = max(0, -offset)
      if distance != pullDistance {
        pullDistance = distance
        pullRefresh.updatePull(distance: distance, isTracking: isScrollInteracting)
      }
      if canAutoLoadOnScroll {
        isScrollingOlder = offset > max(0, previous)
        loadOlderOnScroll()
      }
    }
    .onScrollPhaseChange { oldPhase, newPhase in
      isScrollInteracting = newPhase == .interacting
      if newPhase == .interacting || newPhase == .idle {
        canAutoLoadOnScroll = newPhase == .interacting
        isScrollingOlder = false
      }
      pullRefresh.updatePull(distance: pullDistance, isTracking: isScrollInteracting)
      if oldPhase == .interacting, newPhase != .interacting, pullRefresh.dragEnded() == .refresh {
        startRefresh()
      }
    }
  }

  private func startRefresh() {
    pullRefresh.refresh {
      await controller.refresh()
    }
  }

  private func loadOlderOnScroll() {
    guard canAutoLoadOnScroll, isScrollingOlder, isHistoryButtonVisible,
      controller.canLoadMore, controller.canLoadAutomatically, !pullRefresh.isRefreshing
    else { return }
    canAutoLoadOnScroll = false
    controller.loadMore()
  }

  static func placeholderCount(after items: Int, target: Int) -> Int {
    let columnCount = columns.count
    let lastRowEnd = ((target + columnCount - 1) / columnCount) * columnCount
    return max(0, lastRowEnd - items)
  }

  @ViewBuilder
  private var emptyContent: some View {
    switch controller.outcome {
    case .unavailable:
      if !nostrData.isNetworkEnabled {
        ContentUnavailableView(
          "Offline",
          systemImage: "wifi.slash",
          description: Text("Turn network access on to see videos.")
        )
      } else {
        ContentUnavailableView(
          "No Read Relays",
          systemImage: "network.slash",
          description: Text("Enable reading on a relay to see videos.")
        )
      }
    case .noneInRecentPosts:
      ContentUnavailableView {
        Label("No Videos in These Posts", systemImage: "play.rectangle")
      } description: {
        Text("Search farther back for videos on your relays.")
      } actions: {
        historyButton
      }
    case .incomplete:
      ContentUnavailableView {
        Label("Couldn’t Search for Videos", systemImage: "wifi.exclamationmark")
      } description: {
        Text("Some relays didn’t finish responding.")
      } actions: {
        historyButton
      }
    case .reachedEnd:
      if controller.source.isVerse {
        ContentUnavailableView {
          Label("No Videos in This Verse", systemImage: "play.rectangle")
        } description: {
          Text("No posts from this watcher's people or hashtags have a video.")
        } actions: {
          if let editVerse {
            Button("Edit My Verse", systemImage: "slider.horizontal.3", action: editVerse)
              .buttonStyle(.inlineAction)
          }
        }
      } else {
        endOfVideos
      }
    case .none, .found:
      ContentUnavailableView {
        Label("No Videos to Show", systemImage: "play.rectangle")
      } actions: {
        if controller.canLoadMore { historyButton }
      }
    }
  }

  private var endOfVideos: some View {
    VStack(spacing: 8) {
      Text("No more videos for now.")
        .foregroundStyle(.secondary)
      if controller.source == .forYou, sources.count == 1, let editVerse {
        Button("Edit My Verse", action: editVerse)
          .buttonStyle(.inlineAction)
      }
    }
    .font(.subheadline)
    .multilineTextAlignment(.center)
    .padding()
    .frame(maxWidth: .infinity)
  }

  private var historyButton: some View {
    let retrying = controller.outcome == .incomplete || controller.outcome == .unavailable
    return Button(
      retrying ? "Try Again" : "Search Older Posts",
      systemImage: retrying ? "arrow.clockwise" : "clock.arrow.circlepath"
    ) {
      controller.loadMore()
    }
    .buttonStyle(.inlineAction)
    .disabled(!controller.canLoadMore)
  }
}

/// Opens My Verse settings from Search, when the screen offers it.
private struct EditVerseKey: EnvironmentKey {
  static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
  var editVerse: (() -> Void)? {
    get { self[EditVerseKey.self] }
    set { self[EditVerseKey.self] = newValue }
  }
}

/// One video of the grid: its first frame and the likes it has. The poster is
/// downloaded only when attachments load automatically, and is blurred when
/// loaded media is always blurred; otherwise the tile keeps its skeleton.
struct VideoGridTile: View {
  let video: VideoFeedItem
  let likeCount: Int

  @EnvironmentObject private var coordinator: Coordinator
  @Environment(\.displayScale) private var displayScale
  @State private var poster: UIImage?

  private static let posterPixelWidth: CGFloat = 360

  private var loadsPoster: Bool {
    coordinator.selectedAttachmentLoadingMode == .automatically
  }

  var body: some View {
    Color.clear
      .aspectRatio(3.0 / 4.0, contentMode: .fit)
      .overlay {
        if loadsPoster, let poster {
          Image(uiImage: poster)
            .resizable()
            .scaledToFill()
            .blur(radius: coordinator.blurredImages ? 18 : 0)
        } else {
          Rectangle()
            .fill(SkeletonTone.soft)
            .skeletonShimmer(isActive: loadsPoster)
        }
      }
      .overlay(alignment: .bottom) {
        LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
          .frame(height: 44)
          .allowsHitTesting(false)
      }
      .overlay(alignment: .bottomLeading) {
        Label(likeCount.compactFormatted, systemImage: "heart")
          .font(.caption.weight(.semibold))
          .monospacedDigit()
          .foregroundStyle(.white)
          .labelStyle(.titleAndIcon)
          .padding(6)
      }
      .clipped()
      .contentShape(Rectangle())
      .accessibilityElement(children: .ignore)
      .accessibilityLabel("Video, \(likeCount) likes")
      .accessibilityHint("Opens the video")
      .task(id: loadsPoster ? video.videoURL : nil) {
        await loadPoster()
      }
  }

  private func loadPoster() async {
    guard loadsPoster, poster == nil else { return }
    if let stored = ChatMediaDerivativeStore.shared.storedPoster(for: video.videoURL),
      let cached = ChatAttachmentImageStore.shared.cachedImage(for: stored.url)
    {
      poster = cached
      return
    }
    let pixelSize = Self.posterPixelWidth * displayScale
    let derived: ChatVideoPoster
    switch await ChatMediaDerivativeStore.shared.posterResult(for: video.videoURL, maxPixelSize: pixelSize) {
    case .success(let result):
      derived = result
    case .failure(let error):
      VideoPlayabilityStore.shared.recordFailure(error, for: video.videoURL)
      return
    }
    guard let image = await ChatAttachmentImageStore.shared.image(for: derived.url, maxPixelSize: pixelSize)
    else {
      return
    }
    poster = image
  }
}

private struct VideoGridTileSkeleton: View {
  var body: some View {
    Rectangle()
      .fill(SkeletonTone.soft)
      .aspectRatio(3.0 / 4.0, contentMode: .fit)
      .skeletonShimmer()
  }
}
