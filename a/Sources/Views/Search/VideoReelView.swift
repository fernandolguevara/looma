// a

import SwiftUI

/// The reel a grid tile opens: the tapped video, then related ones
/// (`VideoReelFeedController`), one per page, swiped vertically. Each page is
/// the feed card in its reel layout, so the actions are the feed's own.
struct VideoReelView: View {
  private let controller: VideoReelFeedController?

  init(source: VideoFeedSource, startEventID: String) {
    controller = VideoFeedStore.shared.reelController(for: source, seedID: startEventID)
  }

  var body: some View {
    if let controller {
      VideoReelPages(controller: controller)
    } else {
      ContentUnavailableView(
        "Video Unavailable",
        systemImage: "play.slash",
        description: Text("This video is no longer in the grid. Go back and choose another one.")
      )
    }
  }
}

enum VideoReelPage: Hashable {
  case video(String)
  case tail

  var videoID: String? {
    if case .video(let id) = self { return id }
    return nil
  }

  /// If the viewer reached the placeholder, land on the first result after
  /// the previously available pages. A visibility change alone leaves it there.
  func fillingTail(previousIDs: [String], updatedIDs: [String]) -> VideoReelPage {
    guard self == .tail else { return self }
    let previous = Set(previousIDs)
    let start = updatedIDs.lastIndex(where: { previous.contains($0) }).map { $0 + 1 } ?? 0
    return updatedIDs.dropFirst(start).first.map(Self.video) ?? self
  }
}

private extension VideoFeedItem {
  var reelPage: VideoReelPage { .video(id) }
}

private struct VideoReelPages: View {
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var keyManager: KeyManager

  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @ObservedObject private var controller: VideoReelFeedController
  @ObservedObject private var likes: VideoLikeCounter
  @ObservedObject private var playability = VideoPlayabilityStore.shared
  @State private var currentPage: VideoReelPage?

  /// Pages around the visible one whose engagement is kept current.
  private static let supplementWindow = 2
  /// How close to the end a page starts the next load.
  private static let loadAheadPages = 3

  init(controller: VideoReelFeedController) {
    _controller = ObservedObject(wrappedValue: controller)
    _likes = ObservedObject(wrappedValue: controller.likes)
    _currentPage = State(initialValue: .video(controller.seed.id))
  }

  private var currentID: String? { currentPage?.videoID }

  private var visibleItems: [VideoFeedItem] {
    VideoFeedVisibility.visibleItems(
      controller.items,
      contentSafety: contentSafety,
      hideGeneralWarnings: coordinator.hideGeneralContentWarnings,
      playability: playability,
      keeping: currentID
    )
  }

  var body: some View {
    GeometryReader { proxy in
      let items = visibleItems
      ScrollView(.vertical) {
        LazyVStack(spacing: 0) {
          ForEach(items, id: \.reelPage) { video in
            FeedEventView(
              feedItem: video.item,
              supplement: supplement(for: video),
              style: .reel(insets: proxy.safeAreaInsets)
            )
            .containerRelativeFrame([.horizontal, .vertical])
            .id(video.reelPage)
          }

          VideoReelTailPage(insets: proxy.safeAreaInsets, isLoading: controller.isLoadingMore)
            .containerRelativeFrame([.horizontal, .vertical])
            .id(VideoReelPage.tail)
        }
        .scrollTargetLayout()
      }
      .scrollTargetBehavior(.paging)
      .scrollPosition(id: $currentPage)
      .scrollIndicators(.hidden)
      .ignoresSafeArea()
    }
    .background(Color.black.ignoresSafeArea())
    .environment(\.colorScheme, .dark)
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.hidden, for: .navigationBar)
    .toolbar(.hidden, for: .tabBar)
    .feedEventPresentations(eventPresenter)
    .onAppear {
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      controller.checksPlayability = coordinator.selectedAttachmentLoadingMode == .automatically
      controller.start(nostrData: nostrData)
      updateSupplements()
      prepareNextVideo()
    }
    .onDisappear {
      EventVideoSessionStore.shared.releasePrepared()
    }
    .onChange(of: currentPage) { _, page in
      if page == .tail {
        controller.loadMore()
      } else if let index = controller.items.firstIndex(where: { $0.id == page?.videoID }) {
        controller.didShowPage(at: index)
      }
      updateSupplements()
      loadMoreIfNeeded()
      prepareNextVideo()
    }
    .onChange(of: visibleItems.map(\.id)) { previous, updated in
      if let currentPage {
        let nextPage = currentPage.fillingTail(previousIDs: previous, updatedIDs: updated)
        if nextPage != currentPage {
          // Move to the arriving video without animating past it to the tail.
          var transaction = Transaction(animation: nil)
          transaction.disablesAnimations = true
          withTransaction(transaction) { self.currentPage = nextPage }
          return
        }
      }
      updateSupplements()
      prepareNextVideo()
      // A load that added videos while the person is near the end reads on;
      // one that found none stops until they move.
      loadMoreIfNeeded()
    }
    .onChange(of: keyManager.selectedPublicKeyHex) { _, publicKey in
      supplementStore.updateSelectionPublicKey(publicKey)
    }
  }

  /// The cached engagement of the note, with the likes the grid counted when
  /// they are more: both screens show the same number.
  private func supplement(for video: VideoFeedItem) -> FeedEventSupplement? {
    supplementStore.supplement(for: video.item)?
      .withLikeCount(atLeast: likes.count(for: video.id))
  }

  private var currentIndex: Int? {
    visibleItems.firstIndex { $0.id == currentID }
  }

  /// Keeps the cached engagement of the page in view and its neighbors.
  private func updateSupplements() {
    let items = visibleItems
    guard let index = currentIndex ?? (items.isEmpty ? nil : 0) else { return }
    let lower = max(0, index - Self.supplementWindow)
    let upper = min(items.count, index + Self.supplementWindow + 1)
    supplementStore.update(
      items: items[lower..<upper].map(\.item),
      selectedPublicKeyHex: keyManager.selectedPublicKeyHex,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  /// Buffers the beginning of the next page's video, so the swipe to it starts
  /// on a ready frame. Only when attachments load on their own: with Ask First
  /// nothing is fetched before the person asks.
  private func prepareNextVideo() {
    let items = visibleItems
    guard coordinator.selectedAttachmentLoadingMode == .automatically,
      let index = currentIndex, index + 1 < items.count
    else {
      EventVideoSessionStore.shared.releasePrepared()
      return
    }
    EventVideoSessionStore.shared.prepare(items[index + 1].videoURL)
  }

  private func loadMoreIfNeeded() {
    guard let index = currentIndex,
      index >= visibleItems.count - Self.loadAheadPages,
      controller.hasMore
    else {
      return
    }
    controller.loadMore()
  }
}

enum VideoReelFooterMetrics {
  static let avatarSize: CGFloat = 36
  static let actionsWidth: CGFloat = 56
}

/// Keeps the author above the same two-line caption area on loaded reels and
/// the loading page, including at larger Dynamic Type sizes.
struct VideoReelFooter<Author: View, Caption: View, Actions: View>: View {
  let insets: EdgeInsets
  @ViewBuilder let author: () -> Author
  @ViewBuilder let caption: () -> Caption
  @ViewBuilder let actions: () -> Actions

  var body: some View {
    HStack(alignment: .bottom, spacing: 12) {
      VStack(alignment: .leading, spacing: 8) {
        ZStack(alignment: .leading) {
          HStack {
            Text(" ").font(.subheadline.weight(.semibold))
            Text(" ").font(.caption.weight(.semibold)).padding(.vertical, 5)
          }
          .hidden()
          .accessibilityHidden(true)

          author().lineLimit(1)
        }
        Text(" ")
          .font(.subheadline)
          .lineLimit(2, reservesSpace: true)
          .hidden()
          .accessibilityHidden(true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .overlay(alignment: .topLeading, content: caption)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .foregroundStyle(.white)

      actions()
        .frame(width: VideoReelFooterMetrics.actionsWidth)
    }
    .padding(.leading, max(16, insets.leading))
    .padding(.trailing, max(8, insets.trailing))
    .padding(.bottom, insets.bottom + 12)
  }
}

private struct VideoReelTailPage: View {
  let insets: EdgeInsets
  let isLoading: Bool

  var body: some View {
    ZStack(alignment: .bottom) {
      Color.black

      if isLoading {
        Rectangle()
          .fill(SkeletonTone.soft)
          .skeletonShimmer()
          .aspectRatio(9.0 / 16.0, contentMode: .fit)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(.top, insets.top)
          .padding(.bottom, insets.bottom)

        VideoReelFooter(insets: insets) {
          HStack(spacing: 10) {
            Circle()
              .fill(SkeletonTone.strong)
              .frame(width: VideoReelFooterMetrics.avatarSize, height: VideoReelFooterMetrics.avatarSize)
            Capsule()
              .fill(SkeletonTone.strong)
              .frame(maxWidth: 96)
              .frame(height: 12)
          }
        } caption: {
          VStack(alignment: .leading, spacing: 6) {
            Capsule().fill(SkeletonTone.medium).frame(maxWidth: 148).frame(height: 8)
            Capsule().fill(SkeletonTone.medium).frame(maxWidth: 86).frame(height: 8)
          }
          .padding(.top, 4)
        } actions: {
          Color.clear.frame(height: 0)
        }
        .skeletonShimmer()
      } else {
        Text("No more videos to show. Try again later.")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .padding(.horizontal, 24)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .accessibilityElement(children: isLoading ? .ignore : .combine)
    .accessibilityLabel(isLoading ? Text("Loading videos") : Text("No more videos to show. Try again later."))
  }
}
