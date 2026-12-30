// a

import AVFoundation
import SwiftData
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
  @ObservedObject private var grid: VideoFeedController
  @ObservedObject private var likes: VideoLikeCounter
  @ObservedObject private var playability = VideoPlayabilityStore.shared
  @Query private var verseWatchers: [VerseWatcher]
  @State private var currentPage: VideoReelPage?
  @State private var isVerseEditorPresented = false

  /// Pages around the visible one whose engagement is kept current.
  private static let supplementWindow = 2

  init(controller: VideoReelFeedController) {
    _controller = ObservedObject(wrappedValue: controller)
    _grid = ObservedObject(wrappedValue: controller.grid)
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

          VideoReelTailPage(
            insets: proxy.safeAreaInsets,
            state: controller.tail,
            onLoadMore: { Task { await controller.extendGrid() } },
            onEditVerse: offersVerseEditor ? { isVerseEditorPresented = true } : nil
          )
            .containerRelativeFrame([.horizontal, .vertical])
            .id(VideoReelPage.tail)
        }
        .scrollTargetLayout()
      }
      .scrollTargetBehavior(.paging)
      .scrollPosition(id: $currentPage)
      .scrollIndicators(.hidden)
      .ignoresSafeArea(.container)
    }
    .background(Color.black.ignoresSafeArea())
    .environment(\.colorScheme, .dark)
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .toolbarBackground(.hidden, for: .navigationBar)
    .toolbar(.hidden, for: .tabBar)
    .feedEventPresentations(eventPresenter)
    .sheet(isPresented: $isVerseEditorPresented) {
      if let publicKey = keyManager.selectedPublicKeyHex {
        VerseWatchersEditor(ownerPublicKey: publicKey, onChange: {})
      }
    }
    .onAppear {
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      controller.checksPlayability = coordinator.selectedAttachmentLoadingMode == .automatically
      controller.start(nostrData: nostrData)
      updateSupplements()
      prepareNextVideo()
      advanceIfNeeded()
    }
    .onDisappear {
      controller.stop()
      EventVideoSessionStore.shared.releasePrepared()
    }
    .onChange(of: currentPage) { _, page in
      if page == .tail {
        controller.keepPages(through: controller.items.count - 1)
      } else if let index = controller.items.firstIndex(where: { $0.id == page?.videoID }) {
        controller.keepPages(through: index)
      }
      updateSupplements()
      advanceIfNeeded()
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
      advanceIfNeeded()
    }
    .onChange(of: controller.isLoading) { _, isLoading in
      if !isLoading { advanceIfNeeded() }
    }
    .onChange(of: coordinator.selectedAttachmentLoadingMode) { _, mode in
      controller.checksPlayability = mode == .automatically
      prepareNextVideo()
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

  private var offersVerseEditor: Bool {
    guard grid.source == .forYou, let publicKey = keyManager.selectedPublicKeyHex else { return false }
    return VideoFeedSource.sources(for: verseWatchers.filter { $0.ownerPublicKey == publicKey }) == [.forYou]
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
    if let preparedIndex = controller.items.firstIndex(where: { $0.id == items[index + 1].id }) {
      controller.keepPages(through: preparedIndex)
    }
    EventVideoSessionStore.shared.prepare(items[index + 1].videoURL)
  }

  private func advanceIfNeeded() {
    guard currentPage == .tail || (currentIndex != nil && currentIndex == visibleItems.indices.last)
    else { return }
    controller.advanceWithinGrid()
  }
}

enum VideoReelFooterMetrics {
  static let avatarSize: CGFloat = 36
  static let actionsWidth: CGFloat = 56
}

/// Darkens the bottom of a reel so white text reads over any picture. It goes
/// under the controls, which keep their full white.
struct VideoReelShade: View {
  var body: some View {
    LinearGradient(
      colors: [.clear, .black.opacity(0.7)],
      startPoint: .top,
      endPoint: .bottom
    )
    .frame(height: 280)
    .allowsHitTesting(false)
  }
}

enum VideoScrubberMetrics {
  static let touchHeight: CGFloat = 32
  static let restingLineHeight: CGFloat = 3
  static let scrubbingLineHeight: CGFloat = 8
  /// Clear of the screen edge, where the back swipe starts.
  static let horizontalPadding: CGFloat = 16

  static func bottomPadding(_ insets: EdgeInsets) -> CGFloat {
    max(insets.bottom - 8, 0)
  }
}

/// The line of a video's progress; thicker while a finger drags it.
struct VideoProgressBar: View {
  let progress: Double
  let isScrubbing: Bool

  var body: some View {
    GeometryReader { proxy in
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.3))
        Capsule()
          .fill(.white)
          .frame(width: proxy.size.width * progress)
      }
    }
    .frame(
      height: isScrubbing
        ? VideoScrubberMetrics.scrubbingLineHeight : VideoScrubberMetrics.restingLineHeight
    )
    .animation(.easeOut(duration: 0.15), value: isScrubbing)
  }
}

/// The progress bar of a video, draggable to seek. It alone follows the
/// player's clock, so playback redraws nothing else on the page.
struct VideoScrubber: View {
  let player: AVPlayer
  /// Whether the page wants the video playing; a finished drag resumes it then.
  let isPlaying: Bool
  /// A tap jumps to that place. Off on a reel, where the bar sits under the
  /// footer and a stray touch should only pause.
  var seeksOnTap = false
  /// So the page can clear its chrome while a finger is on the bar.
  let onScrubbingChange: (Bool) -> Void

  @StateObject private var model = VideoScrubberModel()
  @GestureState private var isDragging = false

  var body: some View {
    GeometryReader { proxy in
      VideoProgressBar(progress: model.progress, isScrubbing: model.isScrubbing)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .highPriorityGesture(
          DragGesture(minimumDistance: 0)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
              // Touching pauses; moving the finger picks another place.
              model.beginScrubbing()
              if seeksOnTap || value.translation.width != 0 {
                model.scrub(to: value.location.x / max(proxy.size.width, 1))
              }
            }
        )
    }
    .frame(height: VideoScrubberMetrics.touchHeight)
    .overlay(alignment: .top) {
      if model.isScrubbing {
        Text("\(Self.clock(model.time)) / \(Self.clock(model.duration))")
          .font(.subheadline.weight(.semibold))
          .monospacedDigit()
          .foregroundStyle(.white)
          .padding(.horizontal, 12)
          .padding(.vertical, 6)
          .background(.ultraThinMaterial, in: Capsule())
          .fixedSize()
          .offset(y: -36)
          .allowsHitTesting(false)
      }
    }
    .padding(.horizontal, VideoScrubberMetrics.horizontalPadding)
    .opacity(model.duration > 0 ? 1 : 0)
    .allowsHitTesting(model.duration > 0)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Video position")
    .accessibilityValue("\(Self.clock(model.time)) of \(Self.clock(model.duration))")
    .accessibilityAdjustableAction { direction in
      model.skip(by: direction == .increment ? 5 : -5)
    }
    // Also covers a drag the system cancels, which reports no end.
    .onChange(of: isDragging) { _, isDragging in
      if !isDragging { model.endScrubbing(resume: isPlaying) }
    }
    .onChange(of: model.isScrubbing) { _, isScrubbing in onScrubbingChange(isScrubbing) }
    .onAppear { model.attach(player) }
    .onChange(of: ObjectIdentifier(player)) { _, _ in model.attach(player) }
    .onDisappear {
      model.detach()
      onScrubbingChange(false)
    }
  }

  private static func clock(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))
  }
}

@MainActor
private final class VideoScrubberModel: ObservableObject {
  @Published private(set) var time: Double = 0
  @Published private(set) var duration: Double = 0
  @Published private(set) var isScrubbing = false

  private var player: AVPlayer?
  private var timeObserver: Any?
  /// The latest place asked for while a seek was still running.
  private var pendingTarget: Double?
  private var isSeeking = false

  var progress: Double {
    duration > 0 ? min(max(time / duration, 0), 1) : 0
  }

  func attach(_ player: AVPlayer) {
    detach()
    self.player = player
    update(player.currentTime())
    timeObserver = player.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 10), queue: .main
    ) { [weak self] time in
      MainActor.assumeIsolated { self?.update(time) }
    }
  }

  func detach() {
    if let timeObserver { player?.removeTimeObserver(timeObserver) }
    timeObserver = nil
    player = nil
    pendingTarget = nil
    isSeeking = false
    isScrubbing = false
    time = 0
    duration = 0
  }

  func beginScrubbing() {
    guard duration > 0, !isScrubbing else { return }
    isScrubbing = true
    player?.pause()
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
  }

  func scrub(to fraction: Double) {
    guard isScrubbing else { return }
    seek(to: min(max(fraction, 0), 1) * duration)
  }

  func endScrubbing(resume: Bool) {
    guard isScrubbing else { return }
    isScrubbing = false
    if resume { player?.play() }
  }

  func skip(by seconds: Double) {
    guard duration > 0 else { return }
    seek(to: min(max(time + seconds, 0), duration))
  }

  private func update(_ current: CMTime) {
    let total = player?.currentItem?.duration.seconds ?? 0
    let known = total.isFinite ? max(total, 0) : 0
    if known != duration { duration = known }
    if !isScrubbing, current.seconds.isFinite { time = current.seconds }
  }

  private func seek(to target: Double) {
    time = target
    pendingTarget = target
    seekToPendingTarget()
  }

  /// One seek at a time: a drag reports faster than the decoder can follow.
  private func seekToPendingTarget() {
    guard !isSeeking, let player, let target = pendingTarget else { return }
    pendingTarget = nil
    isSeeking = true
    let tolerance = CMTime(value: 1, timescale: 10)
    player.seek(
      to: CMTime(seconds: target, preferredTimescale: 600),
      toleranceBefore: tolerance, toleranceAfter: tolerance
    ) { [weak self] _ in
      Task { @MainActor in
        self?.isSeeking = false
        self?.seekToPendingTarget()
      }
    }
  }
}

enum VideoReelMediaLayout {
  static let fallbackAspectRatio: CGFloat = 9.0 / 16.0

  static func aspectRatio(of size: CGSize) -> CGFloat? {
    guard size.width > 0, size.height > 0 else { return nil }
    let ratio = size.width / size.height
    return ratio.isFinite && ratio > 0 ? ratio : nil
  }

  /// Fill the page width without stretching. Only media taller than the full
  /// viewport extends past its edges, equally above and below the midpoint.
  static func frame(in viewport: CGSize, aspectRatio: CGFloat) -> CGRect {
    let ratio = aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : fallbackAspectRatio
    let height = viewport.width / ratio
    return CGRect(x: 0, y: (viewport.height - height) / 2, width: viewport.width, height: height)
  }
}

struct VideoReelMediaPlane<Content: View>: View {
  var aspectRatio = VideoReelMediaLayout.fallbackAspectRatio
  @ViewBuilder let content: () -> Content

  var body: some View {
    GeometryReader { proxy in
      let frame = VideoReelMediaLayout.frame(in: proxy.size, aspectRatio: aspectRatio)
      content()
        .frame(width: frame.width, height: frame.height)
        .clipped()
        .position(x: frame.midX, y: frame.midY)
    }
    .clipped()
  }
}

struct VideoReelMediaSkeleton: View {
  var body: some View {
    Rectangle()
      .fill(SkeletonTone.soft)
      .skeletonShimmer()
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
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
    // Icons and text stay legible over bright pictures.
    .compositingGroup()
    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
    .padding(.leading, max(16, insets.leading))
    .padding(.trailing, max(8, insets.trailing))
    // The scrubber keeps the strip under the footer.
    .padding(.bottom, VideoScrubberMetrics.bottomPadding(insets) + VideoScrubberMetrics.touchHeight)
  }
}

private struct VideoReelTailPage: View {
  let insets: EdgeInsets
  let state: VideoReelFeedController.Tail
  let onLoadMore: () -> Void
  let onEditVerse: (() -> Void)?

  private var isLoading: Bool { state == .loading }

  var body: some View {
    ZStack(alignment: .bottom) {
      Color.black

      if isLoading {
        VideoReelMediaPlane {
          VideoReelMediaSkeleton()
        }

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
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading videos")
      } else {
        VStack(spacing: 8) {
          switch state {
          case .loading:
            EmptyView()
          case .loadMore:
            Button("Load More Videos", action: onLoadMore)
              .buttonStyle(.inlineAction)
          case .retry:
            Text("Couldn’t load more videos.")
              .foregroundStyle(.secondary)
            Button("Try Again", action: onLoadMore)
              .buttonStyle(.inlineAction)
          case .end:
            Text("No more videos for now.")
              .foregroundStyle(.secondary)
            if let onEditVerse {
              Button("Edit My Verse", action: onEditVerse)
                .buttonStyle(.inlineAction)
            }
          }
        }
        .font(.subheadline)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
  }
}
