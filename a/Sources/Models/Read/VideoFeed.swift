// a

import AVFoundation
import Foundation
import NostrKit
import SwiftData

/// Where the Search grid reads its videos from: every recent note of this
/// device's relays ("For you"), or one My Verse watcher.
enum VideoFeedSource: Hashable, Sendable, Identifiable {
  case forYou
  case verse(id: String, title: String, authors: Set<String>, hashtags: Set<String>)

  var id: String {
    switch self {
    case .forYou:
      return "for-you"
    case .verse(let id, _, let authors, let hashtags):
      // Editing a watcher's terms makes it a different source.
      return "verse:\(id):\(authors.sorted().joined(separator: ",")):\(hashtags.sorted().joined(separator: ","))"
    }
  }

  var title: String {
    switch self {
    case .forYou: return "For you"
    case .verse(_, let title, _, _): return title
    }
  }

  /// The feed scope whose notes are read. "For you" is the Global scope: no
  /// ranking or personalization.
  var scope: FeedScope {
    switch self {
    case .forYou:
      return .global
    case .verse(_, _, let authors, let hashtags):
      return .verse(authors: authors, hashtags: hashtags)
    }
  }

  var isVerse: Bool {
    if case .verse = self { return true }
    return false
  }

  /// "For you", then one source per enabled watcher that has authors or
  /// hashtags, in the order given.
  static func sources(for watchers: [VerseWatcher]) -> [VideoFeedSource] {
    [.forYou]
      + watchers.compactMap { watcher in
        guard watcher.isEnabled else { return nil }
        let authors = Set(watcher.publicKeys)
        let hashtags = Set(watcher.hashtags)
        guard !authors.isEmpty || !hashtags.isEmpty else { return nil }
        let title = watcher.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return .verse(
          id: watcher.id,
          title: title.isEmpty ? "My Verse" : title,
          authors: authors,
          hashtags: hashtags
        )
      }
  }
}

/// A note of the grid and the video its card plays.
struct VideoFeedItem: Identifiable, Hashable, Sendable {
  let item: FeedItem
  let videoURL: URL

  /// The note's own id: a repost of it is the same video.
  var id: String { item.eventId }
}

enum VideoNoteDetection {
  private static let linkDetector = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue
  )

  /// A cheap first pass before the note is rendered: an `imeta` that declares a
  /// video, or a link whose extension is a video file. The rendered
  /// presentation decides; this only avoids rendering notes that cannot have one.
  static func mayContainVideo(content: String, tags: [NostrTag]) -> Bool {
    let declaresVideo = tags.contains { tag in
      tag.id.lowercased() == "imeta"
        && tag.values.contains { $0.lowercased().hasPrefix("m video/") }
    }
    if declaresVideo { return true }

    guard content.localizedCaseInsensitiveContains("http"), let linkDetector else { return false }
    let range = NSRange(content.startIndex..<content.endIndex, in: content)
    return linkDetector.matches(in: content, range: range).contains { match in
      match.url.map { $0.isVideoType() } == true
    }
  }

  /// The video the note's card plays, or nil. Using the rendered presentation
  /// keeps the grid from listing a note the reel cannot play.
  static func videoURL(for item: FeedItem) -> URL? {
    if LookupOnlyEventKind.isShortVideoKind(item.kind), case .video(let video) = item.typedContent {
      return video.youTube == nil ? video.url : nil
    }
    guard item.poll == nil, mayContainVideo(content: item.content, tags: item.tags) else { return nil }
    return EventRenderCache.shared.rendered(
      id: item.eventId,
      content: item.content,
      tags: item.tags
    ).videoUrl
  }

  /// Video notes of `items`, newest first, one per note.
  static func videoItems(in items: [FeedItem]) -> [VideoFeedItem] {
    var seen = Set<String>()
    return items
      .sorted { $0.createdAtTimestamp > $1.createdAtTimestamp }
      .compactMap { item in
        guard !seen.contains(item.eventId),
          let url = videoURL(for: item)
        else {
          return nil
        }
        seen.insert(item.eventId)
        return VideoFeedItem(item: item, videoURL: url)
      }
  }

  /// `existing` with the new videos merged in: one per note, newest first.
  static func merged(_ existing: [VideoFeedItem], adding newItems: [VideoFeedItem]) -> [VideoFeedItem] {
    var seen = Set<String>()
    return (existing + newItems)
      .sorted {
        if $0.item.createdAtTimestamp == $1.item.createdAtTimestamp {
          return $0.id < $1.id
        }
        return $0.item.createdAtTimestamp > $1.item.createdAtTimestamp
      }
      .filter { seen.insert($0.id).inserted }
  }
}

extension VideoNoteDetection {
  /// The note's hashtags, lowercased without `#`, in order, once each.
  static func hashtags(of item: FeedItem) -> [String] {
    var seen = Set<String>()
    return item.hashtags
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .map { String($0.drop(while: { $0 == "#" })) }
      .filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// `videos` most related first: by how many of `hashtags` they share, then
  /// newest first.
  static func related(_ videos: [VideoFeedItem], sharingHashtags hashtags: Set<String>) -> [VideoFeedItem] {
    func shared(_ video: VideoFeedItem) -> Int {
      Set(Self.hashtags(of: video.item)).intersection(hashtags).count
    }
    return videos.sorted { lhs, rhs in
      let lhsShared = shared(lhs)
      let rhsShared = shared(rhs)
      if lhsShared != rhsShared { return lhsShared > rhsShared }
      return lhs.item.createdAtTimestamp > rhs.item.createdAtTimestamp
    }
  }
}

/// How relevant a reel video is to the tapped one: the earlier stage it came
/// from first (shared hashtags, then the author, then the source), then how
/// many of the tapped video's hashtags it shares, then the newest.
struct VideoReelRank: Comparable {
  let stage: Int
  let sharedHashtags: Int
  let createdAt: Int64

  init(video: VideoFeedItem, stage: Int, seedHashtags: Set<String>) {
    self.stage = stage
    sharedHashtags = Set(VideoNoteDetection.hashtags(of: video.item)).intersection(seedHashtags).count
    createdAt = video.item.createdAtTimestamp
  }

  static func < (lhs: VideoReelRank, rhs: VideoReelRank) -> Bool {
    if lhs.stage != rhs.stage { return lhs.stage < rhs.stage }
    if lhs.sharedHashtags != rhs.sharedHashtags { return lhs.sharedHashtags > rhs.sharedHashtags }
    return lhs.createdAt > rhs.createdAt
  }

  /// `existing` with `newItems` joined, once each: the first `fixedCount`
  /// pages keep their place; the rest, old and new, are ordered by rank.
  static func ordered(
    _ existing: [VideoFeedItem],
    adding newItems: [VideoFeedItem],
    fixedCount: Int,
    limit: Int,
    rank: (VideoFeedItem) -> VideoReelRank
  ) -> [VideoFeedItem] {
    let fixed = Array(existing.prefix(max(0, fixedCount)))
    var seen = Set(fixed.map(\.id))
    var pool: [VideoFeedItem] = []
    for video in existing.dropFirst(fixed.count) + newItems where seen.insert(video.id).inserted {
      pool.append(video)
    }
    let ranked = pool
      .map { (video: $0, rank: rank($0)) }
      .sorted { $0.rank < $1.rank }
      .map(\.video)
    return Array((fixed + ranked).prefix(limit))
  }
}

/// Bounds the rounds of relay history read during one action.
struct VideoFeedLoadBudget: Equatable {
  let pagesPerLoad: Int
  let targetPerLoad: Int
  private(set) var pagesRead = 0
  private(set) var videosAdded = 0

  init(pagesPerLoad: Int = 6, targetPerLoad: Int = 18) {
    self.pagesPerLoad = max(1, pagesPerLoad)
    self.targetPerLoad = max(1, targetPerLoad)
  }

  var remaining: Int { max(0, targetPerLoad - videosAdded) }

  mutating func recordPage() {
    pagesRead += 1
  }

  mutating func recordVideos(_ count: Int) {
    videosAdded += max(0, count)
  }

  /// Whether to read another page after the last one.
  func shouldContinue(hasMoreHistory: Bool) -> Bool {
    hasMoreHistory && pagesRead < pagesPerLoad && remaining > 0
  }
}

/// A relay keeps its own position in Search history, even if another relay
/// answers faster or returns newer notes. Only a completed page can move it.
struct VideoFeedHistory {
  private let initialCursor: FeedCursor
  private var cursors: [String: FeedCursor] = [:]
  private var exhaustedRelays: Set<String> = []

  init(through date: Date = Date()) {
    initialCursor = FeedCursor(date: date)
  }

  func pending(_ relays: Set<String>, excluding stalled: Set<String> = []) -> [String: FeedCursor] {
    relays.subtracting(exhaustedRelays).subtracting(stalled).reduce(into: [:]) { pending, relay in
      pending[relay] = cursors[relay] ?? initialCursor
    }
  }

  /// True if this page advanced or finished this relay's scan.
  mutating func record(_ page: FeedPage<FeedItem>, from relay: String) -> Bool {
    guard !page.hasUnansweredSources else { return false }
    if page.exhausted {
      exhaustedRelays.insert(relay)
      return true
    }
    guard let next = page.cursor, next.until < (cursors[relay] ?? initialCursor).until else {
      return false
    }
    cursors[relay] = next
    return true
  }
}

/// Candidate videos left over from completed pages. Consuming only the next
/// group preserves the remainder when a grid batch fills or is interrupted.
struct VideoGridBacklog {
  private(set) var items: [VideoFeedItem] = []

  var isEmpty: Bool { items.isEmpty }

  mutating func enqueue(_ candidates: [VideoFeedItem]) {
    guard !candidates.isEmpty else { return }
    items = VideoNoteDetection.merged(items, adding: candidates)
  }

  func next(limit: Int) -> [VideoFeedItem] {
    Array(items.prefix(limit))
  }

  mutating func consume(_ count: Int) {
    items.removeFirst(count)
  }
}

/// The reel starts at a tapped tile and walks the remaining tiles in grid
/// order. Only an explicit extension can add tiles beyond its snapshot.
struct VideoReelSeedQueue {
  private(set) var gridIDs: Set<String>
  private var pending: ArraySlice<VideoFeedItem>
  private var lastGridID: String

  init(grid: [VideoFeedItem], startingAt index: Int) {
    gridIDs = Set(grid.map(\.id))
    pending = ArraySlice(grid.dropFirst(index + 1))
    lastGridID = grid[grid.count - 1].id
  }

  func additionalSeeds(in grid: [VideoFeedItem]) -> [VideoFeedItem] {
    guard let anchor = grid.firstIndex(where: { $0.id == lastGridID }) else { return [] }
    return grid.dropFirst(anchor + 1).filter { !gridIDs.contains($0.id) }
  }

  mutating func extend(from grid: [VideoFeedItem]) {
    let added = additionalSeeds(in: grid)
    guard let last = added.last else { return }
    gridIDs.formUnion(added.map(\.id))
    pending.append(contentsOf: added)
    lastGridID = last.id
  }

  mutating func popNext(where isEligible: (VideoFeedItem) -> Bool) -> VideoFeedItem? {
    while let video = pending.popFirst() {
      if isEligible(video) { return video }
    }
    return nil
  }

  func hasNext(where isEligible: (VideoFeedItem) -> Bool) -> Bool {
    pending.contains(where: isEligible)
  }
}

/// Distinct people who liked each note, from stored reactions and from a
/// targeted query. A like is a kind 7 whose content is `+` or a heart, for the
/// note named by its last `e` tag (NIP-25). Counts are lower bounds.
struct VideoLikeTally: Equatable {
  private(set) var likersByEventID: [String: Set<String>] = [:]

  func count(for eventID: String) -> Int {
    likersByEventID[eventID]?.count ?? 0
  }

  mutating func recordLike(eventID: String, reactorPublicKey: String) {
    likersByEventID[eventID, default: []].insert(reactorPublicKey.lowercased())
  }

  /// Records `event` when it is a like of one of `eventIDs`.
  mutating func record(_ event: Event, among eventIDs: Set<String>) {
    guard event.kind.integerValue == 7,
      Self.isLike(event.content),
      let reactedID = event.tags.last(where: { $0.id == "e" })?.otherInformation.first,
      eventIDs.contains(reactedID)
    else {
      return
    }
    recordLike(eventID: reactedID, reactorPublicKey: event.publicKey)
  }

  static func isLike(_ content: String) -> Bool {
    content == "+" || content == "\u{2764}" || content == "\u{2764}\u{FE0F}"
  }
}

/// Like counts of the notes a screen shows, asked for in batches: one query per
/// relay for up to `chunkSize` notes, never one per tile. The relays' answers
/// reach the event store; the tally itself is kept for the session in memory.
@MainActor
final class VideoLikeCounter: ObservableObject {
  static let chunkSize = 40
  nonisolated static let reactionLimitPerQuery = 500

  @Published private(set) var tally = VideoLikeTally()
  private var requestedIDs = Set<String>()

  func count(for eventID: String) -> Int {
    tally.count(for: eventID)
  }

  /// Adds the likes already stored on this device, then asks the relays for
  /// the notes not asked yet this session. Their replies and reposts are asked
  /// for too, and go to the event store, which the screens count them from.
  func request(eventIDs: [String], nostrData: NostrData) {
    let newIDs = eventIDs.filter { !requestedIDs.contains($0) }
    guard !newIDs.isEmpty else { return }
    requestedIDs.formUnion(newIDs)

    recordStoredLikes(for: Set(newIDs))

    guard nostrData.isNetworkEnabled else { return }
    let relayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    guard !relayURLs.isEmpty else { return }

    for start in stride(from: 0, to: newIDs.count, by: Self.chunkSize) {
      let chunk = Array(newIDs[start..<min(start + Self.chunkSize, newIDs.count)])
      Task { [weak self] in
        guard let filterJSON = Self.filterJSON(eventIDs: chunk) else { return }
        let events = await EmbeddedEventLookup.query(
          filterJSON: filterJSON,
          relays: relayURLs,
          stopsAtFirstEvent: false
        ).events
        guard let self else { return }
        let ids = Set(chunk)
        var tally = self.tally
        for event in events {
          tally.record(event, among: ids)
        }
        self.tally = tally
      }
      Task {
        guard let filterJSON = Self.replyAndRepostFilterJSON(eventIDs: chunk) else { return }
        let events = await EmbeddedEventLookup.query(
          filterJSON: filterJSON,
          relays: relayURLs,
          stopsAtFirstEvent: false
        ).events
        events.forEach { RelayEventIngester.shared.submit($0) }
      }
    }
  }

  /// The likes the event store already holds for these notes, read off the
  /// main thread.
  private func recordStoredLikes(for eventIDs: Set<String>) {
    Task { [weak self] in
      let events = (try? await NostrEventStore.shared.events(matching: StoreFilter(
        kinds: [7],
        tags: ["e": Array(eventIDs)],
        limit: EventEngagementReader.maximumEvents
      ))) ?? []
      guard let self else { return }
      var tally = self.tally
      for event in events {
        tally.record(event, among: eventIDs)
      }
      self.tally = tally
    }
  }

  /// Pure, so it is usable from any context (tests included).
  nonisolated static func filterJSON(eventIDs: [String]) -> String? {
    filterJSON(kinds: [7], eventIDs: eventIDs)
  }

  /// A query of its own, so a much-liked note cannot use up the limit that
  /// its replies need.
  nonisolated static func replyAndRepostFilterJSON(eventIDs: [String]) -> String? {
    filterJSON(
      kinds: [1, 1111, LookupOnlyEventKind.voiceReply] + NIP18.repostKinds,
      eventIDs: eventIDs
    )
  }

  private nonisolated static func filterJSON(kinds: [Int], eventIDs: [String]) -> String? {
    let object: [String: Any] = [
      "kinds": kinds,
      "#e": eventIDs,
      "limit": reactionLimitPerQuery,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }
}

/// Whether a failed video will fail again. Only a permanent failure hides a
/// video: its host does not exist, the server answers that the file is gone or
/// forbidden, or the device cannot read its format. Being offline, a timeout or
/// a server error passes, so those videos stay and are tried again.
enum VideoFailureKind: Equatable {
  case permanent
  case transient
}

/// The file loads, but this device cannot show its picture: it has no video
/// track, or none this device can decode (AV1 or VP9 where there is no decoder
/// for them, as in the Simulator). Played anyway it would be sound under a
/// still poster, so it counts as a video that does not play.
struct VideoPictureUnavailableError: Error {}

enum VideoTrackCheck {
  /// `VideoPictureUnavailableError` when the asset's picture cannot be shown,
  /// nil when it can or when the asset does not say. A stream (HLS) lists no
  /// tracks before it plays, so an asset with neither video nor audio tracks
  /// is not judged.
  static func failure(in asset: AVAsset) async -> Error? {
    if let videoTracks = try? await asset.loadTracks(withMediaType: .video), !videoTracks.isEmpty {
      for track in videoTracks {
        if (try? await track.load(.isDecodable)) != false { return nil }
      }
      return VideoPictureUnavailableError()
    }

    if let audioTracks = try? await asset.loadTracks(withMediaType: .audio), !audioTracks.isEmpty {
      return VideoPictureUnavailableError()
    }
    return nil
  }

  static func failure(at url: URL) async -> Error? {
    await failure(in: AVURLAsset(url: url))
  }
}

enum VideoFailureClassifier {
  /// CoreMedia's codes for an HTTP answer while loading media.
  static let coreMediaErrorDomain = "CoreMediaErrorDomain"
  static let coreMediaHTTPForbidden = -12660
  static let coreMediaHTTPNotFound = -12938

  static func kind(of error: Error) -> VideoFailureKind {
    if error is VideoPictureUnavailableError { return .permanent }
    for nsError in chain(of: error) {
      if let kind = kind(domain: nsError.domain, code: nsError.code) {
        return kind
      }
    }
    // Unknown causes are treated as passing: hiding a working video is worse
    // than trying a dead one again.
    return .transient
  }

  static func kind(domain: String, code: Int) -> VideoFailureKind? {
    switch domain {
    case NSURLErrorDomain:
      switch code {
      case NSURLErrorCannotFindHost, NSURLErrorBadURL, NSURLErrorUnsupportedURL,
        NSURLErrorFileDoesNotExist, NSURLErrorResourceUnavailable,
        NSURLErrorCannotDecodeContentData, NSURLErrorCannotDecodeRawData:
        return .permanent
      case NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut,
        NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
        NSURLErrorDNSLookupFailed, NSURLErrorDataNotAllowed,
        NSURLErrorInternationalRoamingOff, NSURLErrorCallIsActive,
        NSURLErrorSecureConnectionFailed, NSURLErrorCancelled:
        return .transient
      default:
        return nil
      }
    case coreMediaErrorDomain:
      switch code {
      case coreMediaHTTPForbidden, coreMediaHTTPNotFound:
        return .permanent
      default:
        return nil
      }
    case AVFoundationErrorDomain:
      switch code {
      case AVError.Code.fileFormatNotRecognized.rawValue,
        AVError.Code.fileFailedToParse.rawValue,
        AVError.Code.decoderNotFound.rawValue:
        return .permanent
      default:
        return nil
      }
    default:
      return nil
    }
  }

  /// The error and every error under it, outermost first.
  static func chain(of error: Error) -> [NSError] {
    var result: [NSError] = []
    var pending: [NSError] = [error as NSError]
    while let next = pending.first, result.count < 16 {
      pending.removeFirst()
      result.append(next)
      if let underlying = next.userInfo[NSUnderlyingErrorKey] as? NSError {
        pending.append(underlying)
      }
      if let multiple = next.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
        pending.append(contentsOf: multiple)
      }
    }
    return result
  }
}

/// The videos known not to play, so screens do not offer them. A permanent
/// failure is remembered on disk for `permanentFailureLifetime`, so a dead
/// link is not tried on every launch and comes back if it revives; a passing
/// failure is never remembered.
@MainActor
final class VideoPlayabilityStore: ObservableObject {
  static let shared = VideoPlayabilityStore()
  static let permanentFailureLifetime: TimeInterval = 3 * 24 * 60 * 60
  static let maximumEntries = 500
  static let defaultsKey = "unplayableVideoURLs"

  /// Video address to the date its failure expires.
  @Published private(set) var expirations: [String: Date]
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard, now: Date = Date()) {
    self.defaults = defaults
    let stored = defaults.dictionary(forKey: Self.defaultsKey) as? [String: Date] ?? [:]
    expirations = stored.filter { $0.value > now }
  }

  func isUnplayable(_ url: URL, now: Date = Date()) -> Bool {
    guard let expiration = expirations[url.absoluteString] else { return false }
    return expiration > now
  }

  /// Records why `url` failed. Returns the kind, so a caller can tell whether
  /// the video stays.
  @discardableResult
  func recordFailure(_ error: Error, for url: URL, now: Date = Date()) -> VideoFailureKind {
    let kind = VideoFailureClassifier.kind(of: error)
    guard kind == .permanent else { return kind }
    var updated = expirations.filter { $0.value > now }
    updated[url.absoluteString] = now.addingTimeInterval(Self.permanentFailureLifetime)
    if updated.count > Self.maximumEntries {
      // Keep the failures that expire last.
      updated = Dictionary(
        uniqueKeysWithValues: updated.sorted { $0.value > $1.value }.prefix(Self.maximumEntries).map { ($0.key, $0.value) }
      )
    }
    expirations = updated
    defaults.set(updated, forKey: Self.defaultsKey)
    return kind
  }

  /// The video played or gave a poster: whatever was remembered is wrong now.
  func recordPlayable(_ url: URL) {
    guard expirations[url.absoluteString] != nil else { return }
    expirations[url.absoluteString] = nil
    defaults.set(expirations, forKey: Self.defaultsKey)
  }

  func removeAll() {
    expirations = [:]
    defaults.removeObject(forKey: Self.defaultsKey)
  }
}
