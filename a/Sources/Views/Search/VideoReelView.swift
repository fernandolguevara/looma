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
  @State private var currentID: String?

  /// Pages around the visible one whose engagement is kept current.
  private static let supplementWindow = 2
  /// How close to the end a page starts the next load.
  private static let loadAheadPages = 3

  init(controller: VideoReelFeedController) {
    _controller = ObservedObject(wrappedValue: controller)
    _likes = ObservedObject(wrappedValue: controller.likes)
    _currentID = State(initialValue: controller.seed.id)
  }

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
          ForEach(items) { video in
            FeedEventView(
              feedItem: video.item,
              supplement: supplement(for: video),
              style: .reel(insets: proxy.safeAreaInsets)
            )
            .containerRelativeFrame([.horizontal, .vertical])
            .id(video.id)
          }
        }
        .scrollTargetLayout()
      }
      .scrollTargetBehavior(.paging)
      .scrollPosition(id: $currentID)
      .scrollIndicators(.hidden)
      .ignoresSafeArea()
      .overlay {
        if items.isEmpty {
          ContentUnavailableView(
            "Video Unavailable",
            systemImage: "play.slash",
            description: Text("This video is hidden or no longer in the list.")
          )
        }
      }
    }
    .background(Color.black.ignoresSafeArea())
    .environment(\.colorScheme, .dark)
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.hidden, for: .navigationBar)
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
    .onChange(of: currentID) { _, id in
      if let index = controller.items.firstIndex(where: { $0.id == id }) {
        controller.didShowPage(at: index)
      }
      updateSupplements()
      loadMoreIfNeeded()
      prepareNextVideo()
    }
    .onChange(of: controller.items.count) { _, _ in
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
    guard coordinator.selectedAttachmentLoadingMode == .automatically else {
      EventVideoSessionStore.shared.releasePrepared()
      return
    }
    let items = visibleItems
    guard let index = currentIndex, index + 1 < items.count else { return }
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
