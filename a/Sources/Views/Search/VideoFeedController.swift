// a

import Foundation
import SwiftData

/// The video grid of one Search source. Only the newest scan can prepend;
/// history extends the grid without moving tiles already in view.
@MainActor
final class VideoFeedController: ObservableObject {
  enum LoadOutcome: Equatable {
    case none, found, noneInRecentPosts, reachedEnd, incomplete, unavailable
  }

  private enum Load: Equatable {
    case initial, older, refresh

    @MainActor var target: Int {
      self == .older ? VideoFeedController.olderBatchSize : VideoFeedController.initialBatchSize
    }
  }

  static let pageSize = 40
  static let initialBatchSize = 15
  static let olderBatchSize = 12
  private nonisolated static let cacheScanLimit = 400
  static let maximumConcurrentChecks = 4
  static let posterPixelSize: CGFloat = 1_080

  let source: VideoFeedSource
  let likes = VideoLikeCounter()

  @Published private(set) var items: [VideoFeedItem] = []
  @Published private(set) var isLoading = false
  @Published private(set) var outcome: LoadOutcome = .none
  @Published private(set) var canLoadAutomatically = false
  private(set) var loadingTargetCount = VideoFeedController.initialBatchSize

  /// With Ask First, media is only checked when the viewer asks to load it.
  var checksPlayability = true

  private weak var nostrData: NostrData?
  private var history = VideoFeedHistory()
  private var backlog = VideoGridBacklog()
  private var canShowVideo: (VideoFeedItem) -> Bool = { _ in true }
  private var loadTask: Task<Void, Never>?
  private var generation = 0

  init(source: VideoFeedSource) {
    self.source = source
  }

  var canLoadMore: Bool {
    !isLoading && outcome != .reachedEnd
  }

  func start(nostrData: NostrData, canShowVideo: @escaping (VideoFeedItem) -> Bool = { _ in true }) {
    self.canShowVideo = canShowVideo
    guard self.nostrData == nil else { return }
    self.nostrData = nostrData
    history = VideoFeedHistory()
    load(.initial)
  }

  func loadMore() {
    guard canLoadMore else { return }
    load(.older)
  }

  /// A Reel can join a grid load already in progress.
  func loadMoreAndWait() async {
    loadMore()
    await loadTask?.value
  }

  func refresh() async {
    load(.refresh)
    await loadTask?.value
  }

  /// Each load first drains unconsumed videos from prior pages. Taking a
  /// bounded batch can never drop other candidates from a completed relay page.
  private func load(_ mode: Load) {
    guard let nostrData else { return }
    let previousTask = loadTask
    previousTask?.cancel()
    generation += 1
    let generation = self.generation
    let visibleCount = mode == .older ? items.lazy.filter(isVisibleCandidate).count : 0
    loadingTargetCount = visibleCount + mode.target
    isLoading = true

    loadTask = Task { [weak self] in
      await previousTask?.value
      guard let self, self.generation == generation, !Task.isCancelled else { return }

      if mode == .initial {
        // Stored videos are listed even if a refresh replaced this load: the
        // refresh waits for this task and then starts from them.
        await self.showCachedVideos()
        guard self.generation == generation, !Task.isCancelled else { return }
      }

      let refreshing = mode == .refresh
      let refreshFloor = refreshing ? self.items.first?.item.createdAtTimestamp : nil
      let initialCount = mode == .initial ? self.items.count : 0
      var budget = VideoFeedLoadBudget(targetPerLoad: mode.target)
      budget.recordVideos(initialCount)
      var refreshHistory = VideoFeedHistory()
      var refreshBacklog = VideoGridBacklog()
      var collected: [VideoFeedItem] = []
      var listed = Set(self.items.map(\.id))
      var stalled: Set<String> = []
      var finishedRecentRange: Set<String> = []
      var madeProgress = false

      if nostrData.isNetworkEnabled { nostrData.bootstrapConfiguredRelays() }
      let relayIDs = Set(nostrData.storedRelays.readRelayAddresses)
      let canRead = nostrData.isNetworkEnabled && !relayIDs.isEmpty

      while budget.remaining > 0 {
        let pending = refreshing ? refreshBacklog : self.backlog
        let batch = pending.next(limit: min(budget.remaining, Self.maximumConcurrentChecks))
        if !batch.isEmpty {
          let admitted = await VideoAdmission.admitted(
            batch.filter { !listed.contains($0.id) && self.isVisibleCandidate($0) },
            checksPlayability: self.checksPlayability
          )
          guard self.generation == generation, !Task.isCancelled else { return }
          if refreshing {
            refreshBacklog.consume(batch.count)
            collected += admitted
          } else {
            self.backlog.consume(batch.count)
            if !admitted.isEmpty { self.items += admitted }
          }
          listed.formUnion(admitted.map(\.id))
          budget.recordVideos(admitted.count)
          continue
        }

        let cursors = (refreshing ? refreshHistory : self.history)
          .pending(relayIDs, excluding: stalled.union(finishedRecentRange))
        guard canRead, budget.shouldContinue(hasMoreHistory: !cursors.isEmpty) else { break }
        let pages = await nostrData.fetchOlderVideoFeedPages(
          scope: self.source.scope, cursors: cursors, limit: Self.pageSize
        )
        guard self.generation == generation, !Task.isCancelled else { return }

        for relay in cursors.keys {
          if let page = pages[relay],
            (refreshing ? refreshHistory.record(page, from: relay) : self.history.record(page, from: relay))
          {
            madeProgress = true
            if let refreshFloor, let cursor = page.cursor, cursor.until < refreshFloor {
              finishedRecentRange.insert(relay)
            }
          } else {
            stalled.insert(relay)
          }
        }
        // Even a partial page may have arrived with useful videos. Its relay
        // will retry from the same cursor, and already listed IDs are skipped.
        let candidates = VideoNoteDetection.videoItems(
          in: pages.values.flatMap(\.items).filter(self.source.scope.shows)
        ).filter { !listed.contains($0.id) && self.isVisibleCandidate($0) }
        if refreshing {
          if let refreshFloor {
            refreshBacklog.enqueue(candidates.filter { $0.item.createdAtTimestamp >= refreshFloor })
            self.backlog.enqueue(candidates.filter { $0.item.createdAtTimestamp < refreshFloor })
          } else {
            refreshBacklog.enqueue(candidates)
          }
        } else {
          self.backlog.enqueue(candidates)
        }
        budget.recordPage()
      }

      if refreshing {
        if !collected.isEmpty {
          self.items = VideoNoteDetection.merged([], adding: collected) + self.items
        }
        self.backlog.enqueue(refreshBacklog.items)
      }

      let added = budget.videosAdded - initialCount
      let filledBatch = budget.remaining == 0
      let hasHistory = !self.history.pending(relayIDs).isEmpty
      if !self.backlog.isEmpty {
        self.outcome = .found
      } else if !canRead {
        self.outcome = .unavailable
      } else if !hasHistory {
        self.outcome = .reachedEnd
      } else if added > 0 || (mode == .initial && filledBatch) {
        self.outcome = .found
      } else {
        self.outcome = madeProgress ? .noneInRecentPosts : .incomplete
      }

      // A sparse or stalled batch falls back to an explicit action. Even a
      // full batch requires another gesture at the bottom to auto-extend.
      if !refreshing || filledBatch {
        self.canLoadAutomatically = filledBatch && self.outcome == .found
      }
      self.isLoading = false
      self.loadTask = nil
      self.requestLikes()
    }
  }

  private func requestLikes() {
    guard let nostrData else { return }
    likes.request(eventIDs: items.map(\.id), nostrData: nostrData)
  }

  private func showCachedVideos() async {
    let stored = await Self.storedVideos(scope: source.scope, checksPosters: checksPlayability)
    let candidates = stored.filter { isVisibleCandidate($0.video) }
    let ready = candidates.filter(\.isReady).map(\.video)
    items = Array(VideoNoteDetection.merged(items, adding: ready).prefix(Self.initialBatchSize))
    let listed = Set(items.map(\.id))
    backlog.enqueue(candidates.map(\.video).filter { !listed.contains($0.id) })
    requestLikes()
  }

  struct StoredVideo: Sendable {
    let video: VideoFeedItem
    /// It can be listed at once: its poster is on disk, or posters are not checked.
    let isReady: Bool
  }

  /// The videos of the newest stored notes. Reading, decoding and scanning
  /// hundreds of notes takes long enough to freeze the screen, so it never
  /// runs on the main thread.
  nonisolated static func storedVideos(
    scope: FeedScope,
    checksPosters: Bool,
    store: NostrEventStore = .shared
  ) async -> [StoredVideo] {
    await Task.detached(priority: .userInitiated) {
      VideoNoteDetection.videoItems(
        in: HomeFeedController.cachedItems(
          scope: scope,
          through: Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew),
          limit: cacheScanLimit,
          fetchLimit: cacheScanLimit * 2,
          store: store
        )
      ).map { video in
        StoredVideo(
          video: video,
          isReady: !checksPosters || ChatMediaDerivativeStore.shared.storedPoster(for: video.videoURL) != nil
        )
      }
    }.value
  }

  func isVisibleCandidate(_ video: VideoFeedItem) -> Bool {
    canShowVideo(video) && !VideoPlayabilityStore.shared.isUnplayable(video.videoURL)
  }

  #if DEBUG
    func seedItemsForTesting(_ items: [VideoFeedItem]) {
      self.items = items
      self.outcome = .found
    }
  #endif
}

/// Which videos of a batch may be listed: not known to be dead, and, when
/// checking, with a picture this device shows (`VideoTrackCheck`) and a poster.
/// A permanent failure is remembered and the video left out; a passing one
/// (offline, a timeout) keeps it. Shared by the grid and the reels.
@MainActor
enum VideoAdmission {
  static func admitted(
    _ candidates: [VideoFeedItem],
    checksPlayability: Bool,
    acceptsCachedPoster: Bool = false
  ) async -> [VideoFeedItem] {
    let playability = VideoPlayabilityStore.shared
    let fresh = candidates.filter { !playability.isUnplayable($0.videoURL) }
    guard checksPlayability, !fresh.isEmpty else { return fresh }

    let pixelSize = VideoFeedController.posterPixelSize
    let outcomes = await withTaskGroup(of: (Int, Result<ChatVideoPoster, Error>).self) { group in
      var pending = Array(fresh.enumerated())[...]
      func startNext() {
        guard let (index, video) = pending.popFirst() else { return }
        group.addTask {
          if acceptsCachedPoster, let poster = ChatMediaDerivativeStore.shared.storedPoster(for: video.videoURL) {
            return (index, .success(poster))
          }
          if let failure = await VideoTrackCheck.failure(at: video.videoURL) {
            return (index, .failure(failure))
          }
          return (index, await ChatMediaDerivativeStore.shared.posterResult(for: video.videoURL, maxPixelSize: pixelSize))
        }
      }
      for _ in 0..<min(VideoFeedController.maximumConcurrentChecks, fresh.count) { startNext() }

      var outcomes: [Int: Result<ChatVideoPoster, Error>] = [:]
      while let (index, result) = await group.next() {
        outcomes[index] = result
        if !Task.isCancelled { startNext() }
      }
      return outcomes
    }

    return fresh.enumerated().compactMap { index, video in
      switch outcomes[index] {
      case .success?:
        playability.recordPlayable(video.videoURL)
        return video
      case .failure(let error)?:
        return playability.recordFailure(error, for: video.videoURL) == .permanent ? nil : video
      case nil:
        return video
      }
    }
  }
}

/// A reel walks the loaded grid from the selected tile. Each seed opens a
/// bounded group of related videos before the next still-unseen grid tile.
@MainActor
final class VideoReelFeedController: ObservableObject {
  enum Tail: Equatable {
    case loading, loadMore, retry, end
  }

  private static let sectionSize = 10
  private static let cacheScanLimit = 300

  let seed: VideoFeedItem
  let grid: VideoFeedController
  let likes = VideoLikeCounter()

  @Published private(set) var items: [VideoFeedItem]
  @Published private(set) var isLoading = false

  var checksPlayability = true

  var tail: Tail {
    let eligible = seedEligibility
    if isLoading || !sectionComplete || seeds.hasNext(where: eligible) {
      return .loading
    }
    if seeds.additionalSeeds(in: grid.items).contains(where: eligible) { return .loadMore }
    switch grid.outcome {
    case .reachedEnd: return .end
    case .incomplete, .unavailable: return .retry
    case .none, .found, .noneInRecentPosts: return .loadMore
    }
  }

  private var seeds: VideoReelSeedQueue
  private var sectionStart = 0
  private var sectionComplete = false
  /// Pages already seen and the next prepared page may not be reordered.
  private var fixedCount = 1
  private weak var nostrData: NostrData?
  private var sectionTask: Task<Void, Never>?
  private var isActive = false

  init(grid: VideoFeedController, seedIndex: Int) {
    self.grid = grid
    seed = grid.items[seedIndex]
    items = [seed]
    seeds = VideoReelSeedQueue(grid: grid.items, startingAt: seedIndex)
  }

  func start(nostrData: NostrData) {
    isActive = true
    guard self.nostrData == nil else { return }
    self.nostrData = nostrData
    likes.request(eventIDs: [seed.id], nostrData: nostrData)
    loadSection(for: seed)
  }

  func stop() {
    isActive = false
    sectionTask?.cancel()
  }

  func keepPages(through index: Int) {
    fixedCount = max(fixedCount, min(items.count, index + 1))
  }

  /// Prepares the next grid tile as the viewer reaches the end of this
  /// section. The snapshot itself never expands from scrolling.
  @discardableResult
  func advanceWithinGrid() -> Bool {
    let eligible = seedEligibility
    guard isActive, !isLoading, sectionComplete,
      let next = seeds.popNext(where: eligible)
    else { return false }
    sectionStart = items.count
    sectionComplete = false
    items.append(next)
    fixedCount = items.count
    loadSection(for: next)
    return true
  }

  func extendGrid() async {
    guard !isLoading, sectionComplete, tail == .loadMore || tail == .retry else { return }
    isLoading = true
    seeds.extend(from: grid.items)
    if !seeds.hasNext(where: seedEligibility) {
      await grid.loadMoreAndWait()
      seeds.extend(from: grid.items)
    }
    isLoading = false
    advanceWithinGrid()
  }

  private var seedEligibility: (VideoFeedItem) -> Bool {
    let listed = Set(items.map(\.id))
    return { [grid] in !listed.contains($0.id) && grid.isVisibleCandidate($0) }
  }

  private func loadSection(for seed: VideoFeedItem) {
    guard let nostrData else { return }
    isLoading = true
    let hashtags = Set(VideoNoteDetection.hashtags(of: seed.item).prefix(16))
    let scopes: [FeedScope] = (hashtags.isEmpty ? [] : [.verse(authors: [], hashtags: hashtags)])
      + [.verse(authors: [seed.item.pubkey], hashtags: []), grid.source.scope]

    sectionTask = Task { [weak self] in
      guard let self else { return }
      defer {
        self.sectionComplete = true
        self.isLoading = false
        self.sectionTask = nil
        if !Task.isCancelled {
          self.likes.request(eventIDs: self.items.dropFirst(self.sectionStart).map(\.id), nostrData: nostrData)
        }
      }

      var excluded = self.seeds.gridIDs.union(self.items.map(\.id))
      var stageByID: [String: Int] = [:]
      let cutoff = Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew)

      @MainActor func admit(_ candidates: [VideoFeedItem], stage: Int, fromCache: Bool = false) async {
        let ranked = VideoNoteDetection.related(candidates, sharingHashtags: hashtags)
        var pending = ranked.filter { !excluded.contains($0.id) && self.grid.isVisibleCandidate($0) }[...]
        while self.sectionRemaining > 0, !pending.isEmpty, !Task.isCancelled {
          let batch = pending.prefix(min(self.sectionRemaining, VideoFeedController.maximumConcurrentChecks))
          pending = pending.dropFirst(batch.count)
          let admitted = await VideoAdmission.admitted(
            Array(batch), checksPlayability: self.checksPlayability, acceptsCachedPoster: fromCache
          )
          guard !Task.isCancelled else { return }
          if admitted.isEmpty { continue }
          for video in admitted { stageByID[video.id] = stage }
          excluded.formUnion(admitted.map(\.id))
          self.insert(admitted, seedHashtags: hashtags, stageByID: stageByID)
        }
      }

      // Use cached videos before asking for more related notes on the relays.
      // A sparse stage reads a bounded number of pages before moving on.
      for (stage, scope) in scopes.enumerated() where self.sectionRemaining > 0 {
        guard !Task.isCancelled else { return }
        let cached = HomeFeedController.cachedItems(
          scope: scope, through: cutoff, limit: Self.cacheScanLimit, fetchLimit: Self.cacheScanLimit * 2
        )
        await admit(VideoNoteDetection.videoItems(in: cached), stage: stage, fromCache: true)
      }

      guard self.sectionRemaining > 0, nostrData.isNetworkEnabled else { return }
      nostrData.bootstrapConfiguredRelays()
      let relays = Set(nostrData.storedRelays.readRelayAddresses)
      var stalled: Set<String> = []
      let newest = VideoFeedHistory()
      for (stage, scope) in scopes.enumerated() where self.sectionRemaining > 0 {
        let cursors = newest.pending(relays, excluding: stalled)
        guard !cursors.isEmpty, !Task.isCancelled else { break }
        let pages = await nostrData.fetchOlderVideoFeedPages(
          scope: scope, cursors: cursors, limit: VideoFeedController.pageSize
        )
        stalled.formUnion(cursors.keys.filter { pages[$0]?.hasUnansweredSources != false })
        let rows = pages.values.flatMap(\.items).filter(scope.shows)
        await admit(VideoNoteDetection.videoItems(in: rows), stage: stage)
      }
    }
  }

  private var sectionRemaining: Int {
    Self.sectionSize - (items.count - sectionStart)
  }

  private func insert(_ videos: [VideoFeedItem], seedHashtags: Set<String>, stageByID: [String: Int]) {
    let section = VideoReelRank.ordered(
      Array(items.dropFirst(sectionStart)),
      adding: videos,
      fixedCount: fixedCount - sectionStart,
      limit: Self.sectionSize
    ) { video in
      VideoReelRank(video: video, stage: stageByID[video.id] ?? Int.max, seedHashtags: seedHashtags)
    }
    items.replaceSubrange(sectionStart..., with: section)
  }
}

/// Keeps one grid controller per source for the session, so the grid comes
/// back where it was, and the last few reels, so going back to one (from a
/// post) finds it where it was.
@MainActor
final class VideoFeedStore {
  static let shared = VideoFeedStore()
  static let keptReels = 4

  private var controllers: [String: VideoFeedController] = [:]
  private var reels: [String: VideoReelFeedController] = [:]
  private var reelOrder: [String] = []
  /// The pill last chosen in Search.
  var selectedSourceID = VideoFeedSource.forYou.id

  func controller(for source: VideoFeedSource) -> VideoFeedController {
    if let controller = controllers[source.id] { return controller }
    let controller = VideoFeedController(source: source)
    controllers[source.id] = controller
    return controller
  }

  /// The reel of a tile of `source`'s grid, or nil when the grid no longer
  /// lists that video.
  func reelController(for source: VideoFeedSource, seedID: String) -> VideoReelFeedController? {
    let key = "\(source.id)|\(seedID)"
    if let reel = reels[key] {
      reelOrder.removeAll { $0 == key }
      reelOrder.append(key)
      return reel
    }

    let grid = controller(for: source)
    guard let index = grid.items.firstIndex(where: { $0.id == seedID }) else { return nil }
    let reel = VideoReelFeedController(grid: grid, seedIndex: index)
    reels[key] = reel
    reelOrder.append(key)
    while reelOrder.count > Self.keptReels {
      reels.removeValue(forKey: reelOrder.removeFirst())
    }
    return reel
  }

  /// Local data was wiped or the identity changed.
  func reset() {
    controllers.removeAll()
    reels.removeAll()
    reelOrder.removeAll()
    selectedSourceID = VideoFeedSource.forYou.id
  }
}
