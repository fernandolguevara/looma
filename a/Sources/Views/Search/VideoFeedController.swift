// a

import Foundation
import SwiftData

/// The video notes of one source of the Search grid: at most `maximumItems`
/// tiles, like other video grids. The cache answers first; then the newest
/// relay pages of the source are read with the feed's own pagination and only
/// notes with a video are kept. Each tile opens its own reel
/// (`VideoReelFeedController`).
@MainActor
final class VideoFeedController: ObservableObject {
  enum LoadOutcome: Equatable {
    /// Nothing has been read yet.
    case none
    /// The last load added videos.
    case found
    /// The last load read its page budget without finding a video; older
    /// posts remain.
    case noneInRecentPosts
    /// The relays have no older posts.
    case reachedEnd
    /// The network is off or no relay is active.
    case unavailable
  }

  static let pageSize = 40
  static let maximumItems = 15
  private static let cacheScanLimit = 400
  /// Posters made at once while checking a batch of videos.
  static let maximumConcurrentChecks = 4
  /// The poster size the check stores: a grid tile at 3x, reused by the reel
  /// until the full player draws.
  static let posterPixelSize: CGFloat = 1_080

  let source: VideoFeedSource
  let likes = VideoLikeCounter()

  @Published private(set) var items: [VideoFeedItem] = []
  @Published private(set) var isLoading = false
  @Published private(set) var outcome: LoadOutcome = .none

  /// Whether a video must give a poster before it is listed. Set by the screen
  /// from the attachment setting: with Ask First nothing is downloaded, so
  /// nothing is checked and failures show on the reel page instead.
  var checksPlayability = true

  private weak var nostrData: NostrData?
  private var cursor: FeedCursor?
  private var loadTask: Task<Void, Never>?
  private var generation = 0

  init(source: VideoFeedSource) {
    self.source = source
  }

  var canLoadMore: Bool {
    !isLoading && outcome != .reachedEnd && outcome != .unavailable && items.count < Self.maximumItems
  }

  /// Shows what the cache has, then rebuilds the grid from the newest relay
  /// pages, once.
  func start(nostrData: NostrData) {
    guard self.nostrData == nil else { return }
    self.nostrData = nostrData
    showCachedVideos()
    load(replacing: true)
  }

  /// Reads up to one load budget of older relay pages.
  func loadMore() {
    load(replacing: false)
  }

  /// `replacing` builds a new list from the newest posts and swaps it in once
  /// the load is done (pull to refresh); otherwise videos join the list as
  /// they are found.
  private func load(replacing: Bool) {
    guard replacing ? !isLoading : canLoadMore, let nostrData else { return }
    guard nostrData.isNetworkEnabled,
      !nostrData.storedRelays.activeRelayAddresses.isEmpty
    else {
      outcome = .unavailable
      return
    }

    isLoading = true
    let generation = self.generation
    let scope = source.scope
    loadTask = Task { [weak self] in
      var budget = VideoFeedLoadBudget()
      var reachedEnd = false
      var collected: [VideoFeedItem] = []

      while let self, !Task.isCancelled {
        // Video sources are Global or My Verse, which read only the
        // configured relays; no profile routing to allow.
        let page = await nostrData.fetchOlderFeedPage(
          scope: scope,
          cursor: self.cursor,
          limit: Self.pageSize,
          allowsExternalRelayReads: false
        )
        guard generation == self.generation, !Task.isCancelled else { return }

        let admitted = await self.admitted(VideoNoteDetection.videoItems(in: page.items))
        guard generation == self.generation, !Task.isCancelled else { return }

        let base = replacing ? collected : self.items
        let merged = Array(VideoNoteDetection.merged(base, adding: admitted).prefix(Self.maximumItems))
        if replacing {
          collected = merged
        } else {
          self.items = merged
        }
        budget.record(videosAdded: merged.count - base.count)
        // The feed's cursor never passes a relay whose page has not completed.
        self.cursor = page.cursor ?? self.cursor
        reachedEnd = page.exhausted

        guard budget.shouldContinue(relaysExhausted: page.exhausted, hasCursor: page.cursor != nil)
        else { break }
      }

      guard let self, generation == self.generation else { return }
      if replacing, !collected.isEmpty {
        self.items = collected
      }
      self.isLoading = false
      if budget.videosAdded > 0 {
        self.outcome = .found
      } else {
        self.outcome = reachedEnd ? .reachedEnd : .noneInRecentPosts
      }
      self.requestLikes()
    }
  }

  /// Pull to refresh: the whole grid is rebuilt from the newest posts, as in
  /// other video grids, and swapped in at once. What is shown stays until the
  /// new list is ready, and stays if nothing new comes back.
  func refresh() async {
    loadTask?.cancel()
    generation += 1
    cursor = nil
    isLoading = false
    if outcome == .reachedEnd || outcome == .unavailable {
      outcome = .found
    }
    load(replacing: true)
    await loadTask?.value
  }

  /// Like counts for the notes shown, asked for in one batch.
  func requestLikes() {
    guard let nostrData else { return }
    likes.request(eventIDs: items.map(\.id), nostrData: nostrData)
  }

  /// Cached videos already checked (their poster is on disk) show at once;
  /// the others join in one update once their check is done.
  private func showCachedVideos() {
    guard nostrData != nil else { return }
    let cached = VideoNoteDetection.videoItems(
      in: HomeFeedController.cachedItems(
        scope: source.scope,
        through: Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew),
        limit: Self.cacheScanLimit,
        fetchLimit: Self.cacheScanLimit * 2
      )
    )
    let playability = VideoPlayabilityStore.shared
    let candidates = cached.filter { !playability.isUnplayable($0.videoURL) }
    let ready = checksPlayability
      ? candidates.filter { ChatMediaDerivativeStore.shared.storedPoster(for: $0.videoURL) != nil }
      : candidates
    items = Array(VideoNoteDetection.merged(items, adding: ready).prefix(Self.maximumItems))
    requestLikes()

    let unchecked = candidates.filter { candidate in !ready.contains { $0.id == candidate.id } }
    guard !unchecked.isEmpty else { return }
    let generation = self.generation
    Task { [weak self] in
      guard let self else { return }
      let admitted = await self.admitted(unchecked)
      guard generation == self.generation, !admitted.isEmpty else { return }
      self.items = Array(
        VideoNoteDetection.merged(self.items, adding: admitted).prefix(Self.maximumItems)
      )
      self.requestLikes()
    }
  }

  private func admitted(_ candidates: [VideoFeedItem]) async -> [VideoFeedItem] {
    await VideoAdmission.admitted(candidates, checksPlayability: checksPlayability)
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
  static func admitted(_ candidates: [VideoFeedItem], checksPlayability: Bool) async -> [VideoFeedItem] {
    let playability = VideoPlayabilityStore.shared
    let fresh = candidates.filter { !playability.isUnplayable($0.videoURL) }
    guard checksPlayability, !fresh.isEmpty else { return fresh }

    let pixelSize = VideoFeedController.posterPixelSize
    let outcomes = await withTaskGroup(of: (Int, Result<ChatVideoPoster, Error>).self) { group in
      var pending = Array(fresh.enumerated())[...]
      func startNext() {
        guard let (index, video) = pending.popFirst() else { return }
        group.addTask {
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
        startNext()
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

/// The reel a grid tile opens. Like other video apps, every tile opens its own
/// reel: the tapped video first, then videos that share its hashtags, then the
/// author's other videos, then more of the grid's source. Videos the grid
/// shows are left out, so each reel brings new ones. Nothing is invented to
/// fill it: when the relays have no more, the reel ends.
///
/// It is never empty past the first page for long: the cache answers each
/// stage first, at once, and relay pages follow. Videos join as soon as their
/// check passes, a few at a time. Pages not seen yet stay ordered by relevance
/// (`VideoReelRank`), so a better match that arrives late goes ahead of weaker
/// ones still to come; pages already seen, and the next one, never move.
@MainActor
final class VideoReelFeedController: ObservableObject {
  enum Stage: Equatable {
    case hashtags([String])
    case author(String)
    case source
  }

  static let pageSize = 40
  /// Pages one load reads at most, and the videos after which it stops.
  static let pagesPerLoad = 6
  static let videosPerLoad = 8
  static let maximumItems = 200
  /// Cached notes each stage reads when the reel opens.
  static let cacheScanLimit = 300

  let seed: VideoFeedItem
  let source: VideoFeedSource
  let stages: [Stage]
  let likes = VideoLikeCounter()

  @Published private(set) var items: [VideoFeedItem]
  @Published private(set) var isLoading = false
  @Published private var isCheckingCachedVideos = false
  /// Whether a stage still has older posts to read.
  @Published private(set) var hasMore = true

  /// As in the grid: with Ask First nothing is downloaded, so nothing is
  /// checked ahead.
  var checksPlayability = true

  var isLoadingMore: Bool { isLoading || isCheckingCachedVideos }

  private let seedHashtags: Set<String>
  private let excludedIDs: Set<String>
  /// The earliest stage each listed video was found in.
  private var stageOfVideo: [String: Int] = [:]
  /// Pages from the start that may no longer move: those seen and the next.
  private var fixedCount = 2
  private weak var nostrData: NostrData?
  private var stageIndex = 0
  private var cursor: FeedCursor?
  private var loadTask: Task<Void, Never>?

  init(seed: VideoFeedItem, source: VideoFeedSource, excluding excludedIDs: Set<String>) {
    self.seed = seed
    self.source = source
    self.excludedIDs = excludedIDs.subtracting([seed.id])
    items = [seed]
    let hashtags = Array(VideoNoteDetection.hashtags(of: seed.item).prefix(16))
    seedHashtags = Set(hashtags)
    stages = (hashtags.isEmpty ? [] : [.hashtags(hashtags)]) + [.author(seed.item.pubkey), .source]
  }

  func start(nostrData: NostrData) {
    guard self.nostrData == nil else { return }
    self.nostrData = nostrData
    showCachedVideos()
    requestLikes()
    loadMore()
  }

  /// The page in view: it, the pages before it and the next one keep their
  /// place from now on.
  func didShowPage(at index: Int) {
    fixedCount = max(fixedCount, index + 2)
  }

  /// Reads up to one load of the current stage from the relays, moving to the
  /// next stage when its relays have no older posts.
  func loadMore() {
    guard !isLoading, hasMore, items.count < Self.maximumItems, let nostrData else { return }
    guard nostrData.isNetworkEnabled, !nostrData.storedRelays.activeRelayAddresses.isEmpty else {
      return
    }

    isLoading = true
    loadTask = Task { [weak self] in
      var pagesRead = 0
      var videosAdded = 0

      while let self, !Task.isCancelled,
        self.stageIndex < self.stages.count,
        pagesRead < Self.pagesPerLoad,
        videosAdded < Self.videosPerLoad
      {
        let stageIndex = self.stageIndex
        let page = await nostrData.fetchOlderFeedPage(
          scope: self.scope(for: self.stages[stageIndex]),
          cursor: self.cursor,
          limit: Self.pageSize,
          allowsExternalRelayReads: false
        )
        guard !Task.isCancelled else { return }
        pagesRead += 1

        videosAdded += await self.admit(
          VideoNoteDetection.videoItems(in: page.items),
          stage: stageIndex
        )
        guard !Task.isCancelled else { return }

        if page.exhausted || page.cursor == nil {
          self.stageIndex += 1
          self.cursor = nil
        } else {
          self.cursor = page.cursor
        }
      }

      guard let self else { return }
      self.isLoading = false
      self.hasMore = self.stageIndex < self.stages.count && self.items.count < Self.maximumItems
      self.requestLikes()
    }
  }

  func requestLikes() {
    guard let nostrData else { return }
    likes.request(eventIDs: items.map(\.id), nostrData: nostrData)
  }

  /// Each stage's cached videos. Those already checked (their poster is on
  /// disk) join at once; the others are checked like relay results.
  private func showCachedVideos() {
    guard nostrData != nil else { return }
    let cutoff = Date().addingTimeInterval(TextNoteFeedPolicy.maximumFutureSkew)
    var pending: [(videos: [VideoFeedItem], stage: Int)] = []

    for (index, stage) in stages.enumerated() {
      let videos = VideoNoteDetection.videoItems(
        in: HomeFeedController.cachedItems(
          scope: scope(for: stage),
          through: cutoff,
          limit: Self.cacheScanLimit,
          fetchLimit: Self.cacheScanLimit * 2
        )
      )
      let candidates = newCandidates(videos)
      let ready = checksPlayability
        ? candidates.filter { ChatMediaDerivativeStore.shared.storedPoster(for: $0.videoURL) != nil }
        : candidates
      insert(ready, stage: index)
      let readyIDs = Set(ready.map(\.id))
      let unchecked = candidates.filter { !readyIDs.contains($0.id) }
      if !unchecked.isEmpty { pending.append((unchecked, index)) }
    }

    guard !pending.isEmpty else { return }
    isCheckingCachedVideos = true
    Task { [weak self] in
      defer { self?.isCheckingCachedVideos = false }
      for entry in pending {
        guard let self, !Task.isCancelled else { return }
        _ = await self.admit(entry.videos, stage: entry.stage)
      }
      self?.requestLikes()
    }
  }

  /// Checks videos a few at a time and lists each group as soon as it passes.
  /// Returns how many joined.
  private func admit(_ videos: [VideoFeedItem], stage: Int) async -> Int {
    let candidates = newCandidates(videos)
    let groupSize = VideoFeedController.maximumConcurrentChecks
    var added = 0
    var start = 0
    while start < candidates.count, items.count < Self.maximumItems {
      let group = Array(candidates[start..<min(start + groupSize, candidates.count)])
      start += groupSize
      let admitted = await VideoAdmission.admitted(group, checksPlayability: checksPlayability)
      guard !Task.isCancelled else { return added }
      added += insert(admitted, stage: stage)
    }
    return added
  }

  /// Videos not listed and not in the grid.
  private func newCandidates(_ videos: [VideoFeedItem]) -> [VideoFeedItem] {
    let listed = Set(items.map(\.id))
    return videos.filter { !excludedIDs.contains($0.id) && !listed.contains($0.id) }
  }

  @discardableResult
  private func insert(_ videos: [VideoFeedItem], stage: Int) -> Int {
    guard !videos.isEmpty else { return 0 }
    for video in videos where stageOfVideo[video.id].map({ stage < $0 }) ?? true {
      stageOfVideo[video.id] = stage
    }
    let before = items.count
    let stages = stageOfVideo
    let hashtags = seedHashtags
    items = VideoReelRank.ordered(
      items,
      adding: videos,
      fixedCount: fixedCount,
      limit: Self.maximumItems
    ) { video in
      VideoReelRank(video: video, stage: stages[video.id] ?? Int.max, seedHashtags: hashtags)
    }
    return items.count - before
  }

  private func scope(for stage: Stage) -> FeedScope {
    switch stage {
    case .hashtags(let hashtags):
      return .verse(authors: [], hashtags: Set(hashtags))
    case .author(let publicKey):
      return .verse(authors: [publicKey], hashtags: [])
    case .source:
      return source.scope
    }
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
    guard let seed = grid.items.first(where: { $0.id == seedID }) else { return nil }
    let reel = VideoReelFeedController(seed: seed, source: source, excluding: Set(grid.items.map(\.id)))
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
