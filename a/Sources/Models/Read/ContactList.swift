// a

import Foundation
import NostrKit
import SwiftData

@Model
class RContactList {
  @Attribute(.unique) var publicKey: String
  var following: [RUserProfile]
  var followedBy: [RUserProfile]
  var followingCount: Int = 0
  var followedByCount: Int = 0
  /// The complete ordered NIP-02 follow list. `following` is only the eager
  /// profile cache used by list rows and must never be used to publish kind 3.
  var followingPublicKeys: [String] = []
  /// Encoded NIP-02 `p` tags, including relay hints and petnames.
  var followingTagsData: Data?
  var followingEventID: String?
  var followingEventCreatedAt: Date?
  var followingRefreshedAt: Date?
  /// Every known follower; `followedBy` holds profiles for only the first of them.
  var followedByPublicKeys: [String] = []
  var followedByRefreshedAt: Date?
  /// The last refresh that rescanned every follower, which is the only kind
  /// that can drop people who unfollowed.
  var followedByFullScanAt: Date?
  
  init(
    publicKey: String,
    following: [RUserProfile] = [],
    followedBy: [RUserProfile] = [],
    followingCount: Int? = nil,
    followedByCount: Int? = nil
  ) {
    self.publicKey = publicKey
    self.following = following
    self.followedBy = followedBy
    self.followingCount = followingCount ?? following.count
    self.followedByCount = followedByCount ?? followedBy.count
  }

  var visibleFollowingCount: Int {
    max(followingCount, max(effectiveFollowingPublicKeys.count, following.count))
  }

  /// Whether the app has a usable following snapshot. An empty list is only
  /// authoritative after a completed refresh has been recorded.
  var hasResolvedFollowing: Bool {
    followingRefreshedAt != nil
      || followingEventID != nil
      || !effectiveFollowingPublicKeys.isEmpty
  }

  /// Backward-compatible until an authoritative NIP-02 refresh migrates an
  /// older local row that only stored profile relationships.
  var effectiveFollowingPublicKeys: [String] {
    if followingEventID != nil || !followingPublicKeys.isEmpty {
      return followingPublicKeys
    }
    return following.map(\.publicKey)
  }

  var followingTags: [EventTag] {
    if let followingTagsData,
      let tags = try? JSONDecoder().decode([EventTag].self, from: followingTagsData)
    {
      return tags
    }
    return effectiveFollowingPublicKeys.map {
      EventTag(id: "p", otherInformation: $0, "", "")
    }
  }

  func isFollowing(_ publicKey: String) -> Bool {
    effectiveFollowingPublicKeys.contains(publicKey.lowercased())
  }

  /// Applies one globally selected replaceable kind-3 event. The complete
  /// protocol list (keys and tags) is always retained. A bounded number of
  /// followed profiles is materialized for the screens that show this list;
  /// `materializesProfiles: false` is for lists read only to walk the social
  /// graph (Crew's wider circles), where hundreds of lists would otherwise
  /// insert empty profiles for every account they follow.
  @discardableResult
  func applyFollowingSnapshot(
    _ snapshot: NIP02FollowListSnapshot,
    refreshedAt: Date,
    in context: ModelContext,
    materializesProfiles: Bool = true
  ) -> Bool {
    guard snapshot.publicKey == publicKey.lowercased() else { return false }

    if let followingEventID, let followingEventCreatedAt {
      let stored = NIP02FollowListVersion(
        eventID: followingEventID,
        createdAt: followingEventCreatedAt
      )
      guard snapshot.version.isNewer(than: stored) else {
        self.followingRefreshedAt = refreshedAt
        return false
      }
    }

    followingPublicKeys = snapshot.publicKeys
    followingCount = snapshot.publicKeys.count
    followingTagsData = try? JSONEncoder().encode(snapshot.tags)
    followingEventID = snapshot.eventID
    followingEventCreatedAt = snapshot.createdAt
    followingRefreshedAt = refreshedAt

    guard materializesProfiles else {
      // Keep only the cached profiles that are still in the list.
      let publicKeys = Set(snapshot.publicKeys)
      following = following.filter { publicKeys.contains($0.publicKey) }
      return true
    }

    var profileCache = Dictionary(
      following.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    following = snapshot.publicKeys
      .prefix(Self.eagerFollowingProfileLimit)
      .map { key in
        if let profile = profileCache[key] {
          return profile
        }
        var descriptor = FetchDescriptor<RUserProfile>(
          predicate: #Predicate { $0.publicKey == key }
        )
        descriptor.fetchLimit = 1
        if let profile = try? context.fetch(descriptor).first {
          profileCache[key] = profile
          return profile
        }
        let profile = RUserProfile.createEmpty(withPublicKey: key)
        context.insert(profile)
        profileCache[key] = profile
        return profile
      }
    return true
  }

  var visibleFollowedByCount: Int {
    max(followedByCount, followedBy.count)
  }

  /// Whether the followers scan has completed, or legacy persisted follower
  /// rows already provide usable content.
  var hasResolvedFollowers: Bool {
    followedByRefreshedAt != nil || !effectiveFollowedByPublicKeys.isEmpty
  }

  /// No followers scan has completed yet, so the stored keys are only a lower
  /// bound and the count must be presented as "N+" instead of a final number.
  var isFollowersCountPartial: Bool {
    followedByRefreshedAt == nil && !effectiveFollowedByPublicKeys.isEmpty
  }

  /// Backward-compatible until a followers scan migrates an older local row
  /// that only stored profile relationships.
  var effectiveFollowedByPublicKeys: [String] {
    if !followedByPublicKeys.isEmpty {
      return followedByPublicKeys
    }
    return followedBy.map(\.publicKey)
  }

  static let followerProfileLimit = 300
  static let eagerFollowingProfileLimit = 300

  /// Stores the outcome of a followers refresh. Survivors keep their order so
  /// the profiles already attached to the list are reused.
  func mergeFollowerCandidates(
    _ publicKeys: Set<String>,
    in context: ModelContext
  ) {
    guard !publicKeys.isEmpty else { return }

    var followers = effectiveFollowedByPublicKeys
    var knownFollowers = Set(followers)
    for publicKey in publicKeys.sorted() where knownFollowers.insert(publicKey).inserted {
      followers.append(publicKey)
    }
    storeFollowers(followers, in: context)
  }

  func applyFollowers(
    _ publicKeys: Set<String>,
    replacingKnownFollowers: Bool,
    refreshedAt: Date,
    isFullScan: Bool,
    in context: ModelContext
  ) {
    let persistedFollowers = effectiveFollowedByPublicKeys
    var followers = replacingKnownFollowers
      ? persistedFollowers.filter(publicKeys.contains)
      : persistedFollowers
    var knownFollowers = Set(followers)
    for publicKey in publicKeys.sorted() where knownFollowers.insert(publicKey).inserted {
      followers.append(publicKey)
    }

    storeFollowers(followers, in: context)
    followedByRefreshedAt = refreshedAt
    if isFullScan {
      followedByFullScanAt = refreshedAt
    }
  }

  private func storeFollowers(_ followers: [String], in context: ModelContext) {
    followedByPublicKeys = followers
    followedByCount = followers.count

    let profileKeys = Array(followers.prefix(Self.followerProfileLimit))
    guard followedBy.map(\.publicKey) != profileKeys else { return }
    let existingProfiles = Dictionary(
      followedBy.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    followedBy = profileKeys.map { publicKey in
      if let profile = existingProfiles[publicKey] {
        return profile
      }
      var descriptor = FetchDescriptor<RUserProfile>(
        predicate: #Predicate { $0.publicKey == publicKey }
      )
      descriptor.fetchLimit = 1
      if let profile = try? context.fetch(descriptor).first {
        return profile
      }
      let profile = RUserProfile.createEmpty(withPublicKey: publicKey)
      context.insert(profile)
      return profile
    }
  }
}

/// Who Crew shows. Everyone the selected account follows is always included;
/// Circle of Trust adds the people several of them follow.
enum CrewReach: Int, CaseIterable, Identifiable, Sendable {
  case following = 1
  case circleOfTrust = 2

  var id: Int { rawValue }

  var title: String {
    switch self {
    case .following: return "Following"
    case .circleOfTrust: return "Circle of Trust"
    }
  }

  var detail: String {
    switch self {
    case .following:
      return "People you follow"
    case .circleOfTrust:
      return "Also people followed by at least \(CircleOfTrustPolicy.minimumSharedFollows) of them"
    }
  }
}

enum CrewReachPreferences {
  private static let defaultsKeyPrefix = "home.crew.reach"

  /// Earlier builds stored 2 (friends of friends) or 3 (an extended network):
  /// both now mean Circle of Trust.
  static func reach(for publicKey: String) -> CrewReach {
    let value = UserDefaults.standard.integer(forKey: defaultsKey(for: publicKey))
    return value >= CrewReach.circleOfTrust.rawValue ? .circleOfTrust : .following
  }

  static func setReach(_ reach: CrewReach, for publicKey: String) {
    UserDefaults.standard.set(reach.rawValue, forKey: defaultsKey(for: publicKey))
  }

  private static func defaultsKey(for publicKey: String) -> String {
    "\(defaultsKeyPrefix).\(publicKey.lowercased())"
  }
}

struct CrewGraphResolution: Equatable, Sendable {
  let ownerPublicKey: String
  let reach: CrewReach
  /// Everyone Crew shows: the account's follows and its trusted accounts.
  let authors: Set<String>
  let followingCount: Int
  let trustedCount: Int
  /// Follow lists that participate in trust scoring, and how many were
  /// actually available. A partial score must not be presented as final.
  let sourceCount: Int
  let resolvedSourceCount: Int
}

enum CrewGraphPolicy {
  static func normalizedKeys(_ publicKeys: [String], excluding ownerPublicKey: String) -> [String] {
    let owner = ownerPublicKey.lowercased()
    var seen = Set<String>()
    return publicKeys.compactMap { rawKey in
      let key = rawKey.lowercased()
      guard !key.isEmpty, key != owner, seen.insert(key).inserted else { return nil }
      return key
    }
  }
}

/// A web of trust one step out: the people the account's follows follow,
/// kept only when several of them agree. An account enters when at least
/// `minimumSharedFollows` follows follow it; the ones most of them follow
/// come first (ties by key, so the result is stable) and at most
/// `maximumTrustedAccounts` are kept. The cap drops the least-shared
/// accounts, never an arbitrary slice of the graph.
enum CircleOfTrustPolicy {
  static let minimumSharedFollows = 2
  static let maximumTrustedAccounts = 150
  /// Follow lists read per refresh. An account following more people still
  /// has all of them in Crew; only the trust count reads this many lists.
  static let maximumSources = 500

  static func trustedAccounts(
    sources: [String],
    followingByAuthor: [String: [String]],
    excluding following: Set<String>,
    ownerPublicKey: String
  ) -> [String] {
    let owner = ownerPublicKey.lowercased()
    var sharedFollows: [String: Int] = [:]
    for source in sources {
      // Each source vouches for an account once, however its list repeats it.
      let vouched = Set((followingByAuthor[source.lowercased()] ?? []).map { $0.lowercased() })
      for key in vouched where !key.isEmpty && key != owner && !following.contains(key) {
        sharedFollows[key, default: 0] += 1
      }
    }

    return sharedFollows
      .filter { $0.value >= minimumSharedFollows }
      .sorted { lhs, rhs in
        lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
      }
      .prefix(maximumTrustedAccounts)
      .map(\.key)
  }
}

struct NIP02FollowListVersion: Equatable {
  let eventID: String
  let createdAt: Date

  func isNewer(than other: Self) -> Bool {
    if createdAt != other.createdAt {
      return createdAt > other.createdAt
    }
    // NIP-01: for replaceable events with the same timestamp, the lowest ID wins.
    return eventID < other.eventID
  }
}

struct NIP02FollowListSnapshot {
  let eventID: String
  let publicKey: String
  let createdAt: Date
  let tags: [EventTag]

  init?(event: Event) {
    guard event.kind == .custom(3) else { return nil }
    eventID = event.id.lowercased()
    publicKey = event.publicKey.lowercased()
    createdAt = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
    tags = NIP02.normalizedFollowTags(event.tags)
  }

  init(eventID: String, publicKey: String, createdAt: Date, tags: [EventTag]) {
    self.eventID = eventID.lowercased()
    self.publicKey = publicKey.lowercased()
    self.createdAt = createdAt
    self.tags = NIP02.normalizedFollowTags(tags)
  }

  var publicKeys: [String] {
    NIP02.publicKeys(from: tags)
  }

  var version: NIP02FollowListVersion {
    NIP02FollowListVersion(eventID: eventID, createdAt: createdAt)
  }

  func isNewer(than other: Self) -> Bool {
    version.isNewer(than: other.version)
  }

  static func newest<S: Sequence>(in snapshots: S) -> Self? where S.Element == Self {
    snapshots.reduce(nil) { current, candidate in
      guard let current else { return candidate }
      return candidate.isNewer(than: current) ? candidate : current
    }
  }
}

struct NIP02FollowListFetchResult {
  let didCompleteAllRelays: Bool
  let snapshot: NIP02FollowListSnapshot?
  let completedRelayCount: Int
  let requestedRelayCount: Int
}

enum NIP02FollowListFetcher {
  private static let requestTimeout: TimeInterval = 10

  static func fetch(publicKey: String, relayURLs: [URL]) async -> NIP02FollowListFetchResult {
    let owner = publicKey.lowercased()
    var seenURLs = Set<String>()
    let urls = relayURLs.filter {
      seenURLs.insert($0.absoluteString.lowercased()).inserted
    }
    guard !urls.isEmpty else {
      return NIP02FollowListFetchResult(
        didCompleteAllRelays: false,
        snapshot: nil,
        completedRelayCount: 0,
        requestedRelayCount: 0
      )
    }

    let collected = await withTaskGroup(
      of: (didComplete: Bool, snapshots: [NIP02FollowListSnapshot]).self
    ) { group in
      for relayURL in urls {
        group.addTask {
          let result = await NostrOneShotQuery.events(
            matching: EventFilter(
              authors: [owner],
              eventKinds: [.custom(3)],
              limit: 1
            ),
            from: relayURL,
            timeout: requestTimeout
          )
          return (
            result.didComplete,
            result.events.compactMap(NIP02FollowListSnapshot.init(event:)).filter {
              $0.publicKey == owner
            }
          )
        }
      }

      var completedRelayCount = 0
      var snapshots: [NIP02FollowListSnapshot] = []
      for await result in group {
        if result.didComplete {
          completedRelayCount += 1
        }
        snapshots.append(contentsOf: result.snapshots)
      }
      return (completedRelayCount, snapshots)
    }

    return NIP02FollowListFetchResult(
      didCompleteAllRelays: collected.0 == urls.count,
      snapshot: NIP02FollowListSnapshot.newest(in: collected.1),
      completedRelayCount: collected.0,
      requestedRelayCount: urls.count
    )
  }
}

struct NIP02FollowListRelayQuery: Sendable {
  let relayURL: URL
  let authors: [String]
}

struct NIP02FollowListBatchFetchResult {
  let snapshotsByPublicKey: [String: NIP02FollowListSnapshot]
  let completedPublicKeys: Set<String>
}

/// Fetches replaceable kind-3 events for many authors without opening one
/// socket per author. Each author is accepted only when every relay query in
/// that author's plan completed, so global replaceable-event ordering remains
/// valid even when another relay times out.
enum NIP02FollowListBatchFetcher {
  static let maximumConcurrentQueries = 6
  private static let requestTimeout: TimeInterval = 10

  static func fetch(
    queries: [NIP02FollowListRelayQuery]
  ) async -> NIP02FollowListBatchFetchResult {
    guard !queries.isEmpty else {
      return NIP02FollowListBatchFetchResult(
        snapshotsByPublicKey: [:],
        completedPublicKeys: []
      )
    }

    var expectedQueryCounts: [String: Int] = [:]
    for query in queries {
      for author in query.authors {
        expectedQueryCounts[author.lowercased(), default: 0] += 1
      }
    }

    let collected = await withTaskGroup(
      of: (authors: [String], didComplete: Bool, snapshots: [NIP02FollowListSnapshot]).self
    ) { group in
      var pendingQueries = queries.makeIterator()
      for _ in 0..<min(maximumConcurrentQueries, queries.count) {
        guard let query = pendingQueries.next() else { break }
        group.addTask {
          await run(query)
        }
      }

      var completedQueryCounts: [String: Int] = [:]
      var snapshots: [NIP02FollowListSnapshot] = []
      while let result = await group.next() {
        if result.didComplete {
          for author in result.authors {
            completedQueryCounts[author, default: 0] += 1
          }
        }
        snapshots.append(contentsOf: result.snapshots)

        if let query = pendingQueries.next() {
          group.addTask {
            await run(query)
          }
        }
      }
      return (completedQueryCounts, snapshots)
    }

    let completedPublicKeys = Set(expectedQueryCounts.compactMap { publicKey, expectedCount in
      collected.0[publicKey] == expectedCount ? publicKey : nil
    })
    let snapshotsByPublicKey = Dictionary(
      grouping: collected.1.filter { completedPublicKeys.contains($0.publicKey) },
      by: \.publicKey
    )
    .compactMapValues(NIP02FollowListSnapshot.newest(in:))

    return NIP02FollowListBatchFetchResult(
      snapshotsByPublicKey: snapshotsByPublicKey,
      completedPublicKeys: completedPublicKeys
    )
  }

  private static func run(
    _ query: NIP02FollowListRelayQuery
  ) async -> (authors: [String], didComplete: Bool, snapshots: [NIP02FollowListSnapshot]) {
    let authors = query.authors.map { $0.lowercased() }
    let expectedAuthors = Set(authors)
    let result = await NostrOneShotQuery.events(
      matching: EventFilter(
        authors: authors,
        eventKinds: [.custom(3)],
        limit: authors.count
      ),
      from: query.relayURL,
      timeout: requestTimeout
    )
    return (
      authors,
      result.didComplete,
      result.events
        .compactMap(NIP02FollowListSnapshot.init(event:))
        .filter { expectedAuthors.contains($0.publicKey) }
    )
  }
}

@MainActor
enum NIP02FollowListBatchCoordinator {
  static let maximumDiscoveryRelays = 4
  static let authorChunkSize = 80

  static func refresh(
    publicKeys: [String],
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async {
    let authors = CrewGraphPolicy.normalizedKeys(publicKeys, excluding: "")
    guard !authors.isEmpty else { return }

    await AuthorOutboxFeed.prepareRelayListsIfNeeded(
      authors: authors,
      discoveryRelayURLs: discoveryRelayURLs,
      modelContainer: modelContainer
    )

    let sharedRelays = Array(
      PublishedRelayListPolicy.uniqueURLs(
        PublishedRelayListPolicy.indexerRelayURLs + discoveryRelayURLs
      )
      .prefix(maximumDiscoveryRelays)
    )
    let authorChunks = chunks(authors)
    var queries = sharedRelays.flatMap { relayURL in
      authorChunks.map { authors in
        NIP02FollowListRelayQuery(relayURL: relayURL, authors: authors)
      }
    }

    let writeRelayURLsByAuthor = Dictionary(
      uniqueKeysWithValues: authors.map { author in
        (
          author,
          PublishedRelayListStore.currentWriteURLs(
            ownerPublicKey: author,
            modelContainer: modelContainer
          )
        )
      }
    )
    let outboxGroups = AuthorOutboxFeed.relayGroups(
      authors: authors,
      writeRelayURLsByAuthor: writeRelayURLsByAuthor,
      excluding: sharedRelays
    )
    for group in outboxGroups {
      queries += chunks(group.authors).map {
        NIP02FollowListRelayQuery(relayURL: group.relayURL, authors: $0)
      }
    }
    guard !queries.isEmpty else { return }

    let result = await NIP02FollowListBatchFetcher.fetch(queries: queries)
    guard !result.completedPublicKeys.isEmpty else { return }

    let context = ModelContext(modelContainer)
    let now = Date()
    for publicKey in result.completedPublicKeys {
      let list = storedOrInsertedContactList(for: publicKey, in: context)
      if let snapshot = result.snapshotsByPublicKey[publicKey] {
        _ = list.applyFollowingSnapshot(
          snapshot,
          refreshedAt: now,
          in: context,
          materializesProfiles: false
        )
      } else {
        list.followingRefreshedAt = now
      }
    }
    try? context.save()
  }

  private static func chunks(_ authors: [String]) -> [[String]] {
    stride(from: 0, to: authors.count, by: authorChunkSize).map { start in
      Array(authors[start..<min(start + authorChunkSize, authors.count)])
    }
  }

  private static func storedOrInsertedContactList(
    for publicKey: String,
    in context: ModelContext
  ) -> RContactList {
    let owner = publicKey.lowercased()
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == owner }
    )
    descriptor.fetchLimit = 1
    if let list = try? context.fetch(descriptor).first {
      return list
    }
    let list = RContactList.createEmpty(withPublicKey: owner)
    context.insert(list)
    return list
  }
}

@MainActor
enum CrewGraphResolver {
  static let contactListFreshnessInterval: TimeInterval = 60 * 60 * 6

  static func resolve(
    ownerPublicKey: String,
    directFollowing: [String],
    reach: CrewReach,
    discoveryRelayURLs: [URL],
    allowsNetwork: Bool,
    modelContainer: ModelContainer
  ) async -> CrewGraphResolution {
    let owner = ownerPublicKey.lowercased()
    let following = CrewGraphPolicy.normalizedKeys(directFollowing, excluding: owner)
    let followingSet = Set(following)
    guard reach == .circleOfTrust, !following.isEmpty else {
      return CrewGraphResolution(
        ownerPublicKey: owner,
        reach: reach,
        authors: followingSet,
        followingCount: following.count,
        trustedCount: 0,
        sourceCount: 0,
        resolvedSourceCount: 0
      )
    }

    let sources = Array(following.prefix(CircleOfTrustPolicy.maximumSources))
    let cachedBeforeRefresh = storedLists(for: sources, modelContainer: modelContainer)
    let refreshKeys = sources.filter { source in
      guard let refreshedAt = cachedBeforeRefresh[source]?.followingRefreshedAt else {
        return true
      }
      return Date().timeIntervalSince(refreshedAt) >= contactListFreshnessInterval
    }
    if allowsNetwork, !refreshKeys.isEmpty, !Task.isCancelled {
      await NIP02FollowListBatchCoordinator.refresh(
        publicKeys: refreshKeys,
        discoveryRelayURLs: discoveryRelayURLs,
        modelContainer: modelContainer
      )
    }

    let lists = storedLists(for: sources, modelContainer: modelContainer)
    var followingByAuthor: [String: [String]] = [:]
    for source in sources {
      guard let list = lists[source], list.hasResolvedFollowing else { continue }
      followingByAuthor[source] = list.effectiveFollowingPublicKeys
    }
    let trusted = CircleOfTrustPolicy.trustedAccounts(
      sources: sources,
      followingByAuthor: followingByAuthor,
      excluding: followingSet,
      ownerPublicKey: owner
    )

    return CrewGraphResolution(
      ownerPublicKey: owner,
      reach: reach,
      authors: followingSet.union(trusted),
      followingCount: following.count,
      trustedCount: trusted.count,
      sourceCount: sources.count,
      resolvedSourceCount: followingByAuthor.count
    )
  }

  private static func storedLists(
    for publicKeys: [String],
    modelContainer: ModelContainer
  ) -> [String: RContactList] {
    let expected = Array(Set(publicKeys.map { $0.lowercased() }))
    guard !expected.isEmpty else { return [:] }
    let context = ModelContext(modelContainer)
    let lists = (try? context.fetch(
      FetchDescriptor<RContactList>(
        predicate: #Predicate { expected.contains($0.publicKey) }
      )
    )) ?? []
    return Dictionary(
      uniqueKeysWithValues: lists.map { ($0.publicKey, $0) }
    )
  }
}

struct FollowListMutationResult {
  let isFollowing: Bool
  let followingCount: Int
  let successfulRelayCount: Int
}

enum FollowListMutationError: LocalizedError {
  case alreadyUpdating
  case noRelays
  case incompleteRead
  case incompleteLocalSnapshot
  case signingFailed
  case publishFailed

  var errorDescription: String? {
    switch self {
    case .alreadyUpdating:
      return "Your follow list is already being updated."
    case .noRelays:
      return "Select at least one relay."
    case .incompleteRead:
      return "Couldn’t load your complete follow list. Try again before changing it."
    case .incompleteLocalSnapshot:
      return "Your saved follow list is incomplete. Refresh it before changing it."
    case .signingFailed, .publishFailed:
      return "Couldn’t update follow."
    }
  }
}

@MainActor
final class NIP02FollowListCoordinator {
  static let shared = NIP02FollowListCoordinator()

  private var refreshTasks: [String: Task<NIP02FollowListFetchResult, Never>] = [:]
  private var mutationOwners = Set<String>()

  func refresh(
    publicKey: String,
    relayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> NIP02FollowListFetchResult {
    let key = refreshKey(publicKey: publicKey, relayURLs: relayURLs)
    if let task = refreshTasks[key] {
      let result = await task.value
      persist(result, for: publicKey, in: modelContainer)
      return result
    }

    let task = Task {
      await NIP02FollowListFetcher.fetch(publicKey: publicKey, relayURLs: relayURLs)
    }
    refreshTasks[key] = task
    let result = await task.value
    refreshTasks[key] = nil

    persist(result, for: publicKey, in: modelContainer)
    return result
  }

  func mutate(
    ownerPublicKey: String,
    targetPublicKey: String,
    shouldFollow: Bool,
    privateKeyHex: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    contentSafety: ContentSafetyStore
  ) async throws -> FollowListMutationResult {
    let owner = ownerPublicKey.lowercased()
    let target = targetPublicKey.lowercased()
    guard mutationOwners.insert(owner).inserted else {
      throw FollowListMutationError.alreadyUpdating
    }
    defer { mutationOwners.remove(owner) }
    guard !relayURLs.isEmpty else { throw FollowListMutationError.noRelays }

    let refresh = await refresh(
      publicKey: owner,
      relayURLs: relayURLs,
      modelContainer: modelContainer
    )
    guard refresh.didCompleteAllRelays else {
      throw FollowListMutationError.incompleteRead
    }

    let context = ModelContext(modelContainer)
    let storedList = storedContactList(for: owner, in: context)
    let baseTags: [EventTag]
    if storedList?.followingEventID != nil {
      baseTags = storedList?.followingTags ?? []
    } else if let remote = refresh.snapshot {
      baseTags = remote.tags
    } else if storedList?.effectiveFollowingPublicKeys.isEmpty != false,
      storedList?.followingCount ?? 0 == 0
    {
      baseTags = []
    } else {
      throw FollowListMutationError.incompleteLocalSnapshot
    }

    let basePublicKeys = NIP02.publicKeys(from: baseTags)
    let alreadyHasTarget = basePublicKeys.contains(target)
    if alreadyHasTarget == shouldFollow {
      return FollowListMutationResult(
        isFollowing: shouldFollow,
        followingCount: basePublicKeys.count,
        successfulRelayCount: 0
      )
    }

    let draft = NIP02.followList(
      preserving: baseTags,
      targetPublicKey: target,
      shouldFollow: shouldFollow
    )
    let baseCreatedAt = storedList?.followingEventCreatedAt ?? refresh.snapshot?.createdAt
    let timestamp = max(Date(), baseCreatedAt?.addingTimeInterval(1) ?? .distantPast)
    guard let post = try? PostEventContent(
      privateKeyHex: privateKeyHex,
      draft: draft,
      timestamp: timestamp
    ) else {
      throw FollowListMutationError.signingFailed
    }

    let successfulRelayCount = await publish(
      post,
      to: relayURLs,
      contentSafety: contentSafety
    )
    guard successfulRelayCount > 0,
      let publishedSnapshot = NIP02FollowListSnapshot(event: post.event)
    else {
      throw FollowListMutationError.publishFailed
    }

    let savedList = storedOrInsertedContactList(for: owner, in: context)
    _ = savedList.applyFollowingSnapshot(publishedSnapshot, refreshedAt: Date(), in: context)
    try? context.save()
    return FollowListMutationResult(
      isFollowing: shouldFollow,
      followingCount: publishedSnapshot.publicKeys.count,
      successfulRelayCount: successfulRelayCount
    )
  }

  private func publish(
    _ post: PostEventContent,
    to relayURLs: [URL],
    contentSafety: ContentSafetyStore
  ) async -> Int {
    await withCheckedContinuation { continuation in
      var completedCount = 0
      var successfulCount = 0
      for relayURL in relayURLs {
        post.sendToNostr(relayUrl: relayURL, contentSafety: contentSafety) { result in
          completedCount += 1
          if case .success = result {
            successfulCount += 1
          }
          if completedCount == relayURLs.count {
            continuation.resume(returning: successfulCount)
          }
        }
      }
    }
  }

  private func refreshKey(publicKey: String, relayURLs: [URL]) -> String {
    let relays = relayURLs.map { $0.absoluteString.lowercased() }.sorted().joined(separator: "|")
    return "\(publicKey.lowercased())|\(relays)"
  }

  private func persist(
    _ result: NIP02FollowListFetchResult,
    for publicKey: String,
    in modelContainer: ModelContainer
  ) {
    guard result.snapshot != nil || result.didCompleteAllRelays else { return }
    let context = ModelContext(modelContainer)
    let list = storedOrInsertedContactList(for: publicKey, in: context)
    let refreshedAt = Date()
    if let snapshot = result.snapshot {
      _ = list.applyFollowingSnapshot(snapshot, refreshedAt: refreshedAt, in: context)
    } else {
      list.followingRefreshedAt = refreshedAt
    }
    try? context.save()
  }

  private func storedContactList(for publicKey: String, in context: ModelContext) -> RContactList? {
    let owner = publicKey.lowercased()
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == owner }
    )
    descriptor.fetchLimit = 1
    return try? context.fetch(descriptor).first
  }

  private func storedOrInsertedContactList(
    for publicKey: String,
    in context: ModelContext
  ) -> RContactList {
    if let list = storedContactList(for: publicKey, in: context) {
      return list
    }
    let list = RContactList.createEmpty(withPublicKey: publicKey.lowercased())
    context.insert(list)
    return list
  }
}

/// How much of a followers list to ask relays for. Followers are discovered
/// through every follow list that tags the person, so a full scan downloads
/// each follower's entire list; it is kept rare, and in between only lists
/// published since the last refresh are fetched.
enum FollowerRefreshPlan: Equatable {
  case skip
  case incremental(since: Date)
  case full

  static let freshness: TimeInterval = 30 * 60
  static let fullScanInterval: TimeInterval = 7 * 24 * 60 * 60
  /// Follow lists carry their author's clock.
  static let clockSkewMargin: TimeInterval = 10 * 60

  static func plan(refreshedAt: Date?, fullScanAt: Date?, now: Date, force: Bool) -> Self {
    guard let fullScanAt, now.timeIntervalSince(fullScanAt) < fullScanInterval else {
      return .full
    }
    let refreshedAt = max(refreshedAt ?? fullScanAt, fullScanAt)
    if !force, now.timeIntervalSince(refreshedAt) < freshness {
      return .skip
    }
    return .incremental(since: refreshedAt.addingTimeInterval(-clockSkewMargin))
  }
}

/// Collects one followers refresh across relays so it is written once, when
/// every relay has finished paging.
struct FollowerRefreshSession {
  let id = UUID()
  let startedAt: Date
  let isFullScan: Bool
  private(set) var pendingRelayURLs: Set<String>
  private(set) var publicKeys: Set<String> = []

  init(startedAt: Date, isFullScan: Bool, relayURLs: Set<String>) {
    self.startedAt = startedAt
    self.isFullScan = isFullScan
    self.pendingRelayURLs = relayURLs
  }

  var isComplete: Bool {
    pendingRelayURLs.isEmpty
  }

  mutating func record(_ publicKeys: Set<String>, from relayURL: String, isFinished: Bool) {
    self.publicKeys.formUnion(publicKeys)
    if isFinished {
      pendingRelayURLs.remove(relayURL)
    }
  }
}

@Model
class VerseWatcher {
  @Attribute(.unique) var id: String
  var ownerPublicKey: String
  var title: String
  var termsText: String
  var isEnabled: Bool
  var createdAt: Date
  var updatedAt: Date

  init(
    id: String = UUID().uuidString,
    ownerPublicKey: String,
    title: String = "My Verse",
    termsText: String = "",
    isEnabled: Bool = true,
    createdAt: Date = Date(),
    updatedAt: Date = Date()
  ) {
    self.id = id
    self.ownerPublicKey = ownerPublicKey
    self.title = title
    self.termsText = termsText
    self.isEnabled = isEnabled
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  var terms: [String] {
    Self.parseTerms(termsText)
  }

  var publicKeys: [String] {
    terms.compactMap(Self.normalizedPublicKey)
  }

  var hashtags: [String] {
    terms
      .filter { $0.hasPrefix("#") }
      .map { String($0.drop(while: { $0 == "#" })) }
      .filter { !$0.isEmpty }
      .uniqued()
  }

  /// What the watcher's row shows: its first hashtags and people in the
  /// order they were written, and how many are left out. Only hashtags and
  /// people filter My Verse, so words without `#` are not shown as if they did.
  var summary: Summary {
    Summary(terms: terms)
  }

  struct Summary: Equatable {
    enum Item: Equatable {
      case hashtag(String)
      case person(publicKey: String)
    }

    static let itemLimit = 3

    let shownItems: [Item]
    let moreCount: Int

    init(items: [Item]) {
      shownItems = Array(items.prefix(Self.itemLimit))
      moreCount = max(0, items.count - Self.itemLimit)
    }

    init(terms: [String]) {
      var items: [Item] = []
      for term in terms {
        let item: Item
        if let publicKey = VerseWatcher.normalizedPublicKey(term) {
          item = .person(publicKey: publicKey)
        } else if term.hasPrefix("#") {
          let hashtag = String(term.drop(while: { $0 == "#" }))
          guard !hashtag.isEmpty else { continue }
          item = .hashtag(hashtag)
        } else {
          continue
        }
        if !items.contains(item) {
          items.append(item)
        }
      }
      self.init(items: items)
    }

    var isEmpty: Bool { shownItems.isEmpty }

    var moreText: String? {
      moreCount > 0 ? "+\(moreCount) more" : nil
    }

    /// "#bitcoin" or "@name"; a person without a usable name shows a short npub.
    static func text(for item: Item, name: (String) -> String?) -> String {
      switch item {
      case .hashtag(let hashtag):
        return "#\(hashtag)"
      case .person(let publicKey):
        if let name = name(publicKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
          name.isValidName()
        {
          return "@\(name)"
        }
        return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8)
      }
    }

    /// "#bitcoin @fer #nostr +2 more"
    func plainText(name: (String) -> String? = { _ in nil }) -> String {
      guard !isEmpty else { return "No filters" }
      let items = shownItems.map { Self.text(for: $0, name: name) }
      return (items + [moreText].compactMap { $0 }).joined(separator: " ")
    }
  }

  /// The word at the caret while typing filters: a person's name, or a
  /// hashtag. Choosing a suggestion replaces it with the npub or the hashtag.
  struct TermQuery: Equatable {
    enum Kind: Equatable {
      case person
      case hashtag
    }

    let kind: Kind
    let range: Range<String.Index>
    /// The typed text without its leading `@` or `#`.
    let text: String
  }

  static let personQueryMinimumLength = 2

  /// Each term of the filters with where it is (UTF-16), in order.
  static func termTokens(in text: String) -> [(range: NSRange, token: String)] {
    var tokens: [(range: NSRange, token: String)] = []
    var start: String.Index?
    var index = text.startIndex
    while index <= text.endIndex {
      let isSeparator = index == text.endIndex || isTermSeparator(text[index])
      if isSeparator {
        if let tokenStart = start {
          tokens.append((NSRange(tokenStart..<index, in: text), String(text[tokenStart..<index])))
          start = nil
        }
      } else if start == nil {
        start = index
      }
      guard index < text.endIndex else { break }
      index = text.index(after: index)
    }
    return tokens
  }

  /// People (npub or hex key) in the filters: the field draws them as pills.
  static func personRanges(in text: String) -> [NSRange] {
    termTokens(in: text)
      .filter { normalizedPublicKey($0.token) != nil }
      .map(\.range)
  }

  /// Hashtags in the filters: the field draws them in the tint color.
  static func hashtagRanges(in text: String) -> [NSRange] {
    termTokens(in: text)
      .filter { $0.token.hasPrefix("#") && $0.token.count > 1 }
      .map(\.range)
  }

  private static func isTermSeparator(_ character: Character) -> Bool {
    character == "," || character.isWhitespace
  }

  static func termQuery(in text: String, caret: String.Index) -> TermQuery? {
    guard caret >= text.startIndex, caret <= text.endIndex else { return nil }
    if caret < text.endIndex, !isTermSeparator(text[caret]) { return nil }

    var start = caret
    while start > text.startIndex {
      let previous = text.index(before: start)
      if isTermSeparator(text[previous]) { break }
      start = previous
    }

    let token = String(text[start..<caret])
    if token.hasPrefix("#") {
      // A bare `#` already offers the most used hashtags.
      let hashtag = String(token.drop(while: { $0 == "#" }))
      return TermQuery(kind: .hashtag, range: start..<caret, text: hashtag.lowercased())
    }

    let name = token.hasPrefix("@") ? String(token.dropFirst()) : token
    guard name.count >= personQueryMinimumLength,
      normalizedPublicKey(token) == nil,
      !name.lowercased().hasPrefix("npub1")
    else {
      return nil
    }
    return TermQuery(kind: .person, range: start..<caret, text: name)
  }

  /// The filters with the typed word replaced by `term` and a space, and the
  /// caret's offset after it.
  static func replacing(
    _ query: TermQuery,
    in text: String,
    with term: String
  ) -> (text: String, caretOffset: Int) {
    let followsSeparator = query.range.upperBound < text.endIndex
      && isTermSeparator(text[query.range.upperBound])
    let insertion = followsSeparator ? term : term + " "
    var updated = text
    updated.replaceSubrange(query.range, with: insertion)
    let caretOffset = text.distance(from: text.startIndex, to: query.range.lowerBound)
      + insertion.count + (followsSeparator ? 1 : 0)
    return (updated, caretOffset)
  }

  static func defaultID(forPublicKey publicKey: String) -> String {
    "default:\(publicKey)"
  }

  static func parseTerms(_ rawTerms: String) -> [String] {
    rawTerms
      .components(separatedBy: CharacterSet(charactersIn: ",\n "))
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
      .uniqued()
  }

  static func normalizedPublicKey(_ rawTerm: String) -> String? {
    let token = rawTerm
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
      .lowercased()

    if case .pub(let publicKeyHex) = decode_bech32_key(token) {
      return publicKeyHex
    }

    guard token.count == 64,
      token.allSatisfy({ $0.isHexDigit }),
      hex_decode(token) != nil
    else {
      return nil
    }

    return token
  }
}

private extension Array where Element: Hashable {
  func uniqued() -> [Element] {
    var seen = Set<Element>()
    return filter { seen.insert($0).inserted }
  }
}

extension RContactList {

  static func createEmpty(withPublicKey publicKey: String) -> RContactList {
    return RContactList(publicKey: publicKey)
  }

  static let preview = RContactList(
    publicKey: "lasdfjenandlfieasdnf",
    following: [RUserProfile.preview],
    followedBy: [RUserProfile.preview]
  )
}
