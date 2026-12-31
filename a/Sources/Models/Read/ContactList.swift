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
  /// insert empty profiles for every account they follow. A nil `refreshedAt`
  /// stores a list that is not confirmed yet without marking it checked, so it
  /// stays due for the confirmation that can still bring a newer version.
  @discardableResult
  func applyFollowingSnapshot(
    _ snapshot: NIP02FollowListSnapshot,
    refreshedAt: Date?,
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
        if let refreshedAt { self.followingRefreshedAt = refreshedAt }
        return false
      }
    }

    followingPublicKeys = snapshot.publicKeys
    followingCount = snapshot.publicKeys.count
    followingTagsData = try? JSONEncoder().encode(snapshot.tags)
    followingEventID = snapshot.eventID
    followingEventCreatedAt = snapshot.createdAt
    if let refreshedAt { followingRefreshedAt = refreshedAt }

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
    followedByRefreshedAt != nil || hasKnownFollowers
  }

  /// No followers scan has completed yet, so the stored keys are only a lower
  /// bound and the count must be presented as "N+" instead of a final number.
  var isFollowersCountPartial: Bool {
    followedByRefreshedAt == nil && hasKnownFollowers
  }

  /// Asked on every redraw of a profile, so the count answers first: the keys
  /// can be thousands and are decoded each time they are read.
  private var hasKnownFollowers: Bool {
    followedByCount > 0 || !effectiveFollowedByPublicKeys.isEmpty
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

    let followers = effectiveFollowedByPublicKeys
    let newFollowers = publicKeys.subtracting(followers)
    guard !newFollowers.isEmpty else { return }
    storeFollowers(followers + newFollowers.sorted(), in: context)
  }

  func applyFollowers(
    _ publicKeys: Set<String>,
    completion: FollowerRefreshSession.Completion,
    refreshedAt: Date,
    in context: ModelContext
  ) {
    if completion != .full {
      mergeFollowerCandidates(publicKeys, in: context)
      if completion == .incremental {
        followedByRefreshedAt = refreshedAt
      }
      return
    }

    let persistedFollowers = effectiveFollowedByPublicKeys
    var followers = persistedFollowers.filter(publicKeys.contains)
    var knownFollowers = Set(followers)
    for publicKey in publicKeys.sorted() where knownFollowers.insert(publicKey).inserted {
      followers.append(publicKey)
    }

    storeFollowers(followers, in: context)
    followedByRefreshedAt = refreshedAt
    followedByFullScanAt = refreshedAt
  }

  private func storeFollowers(_ followers: [String], in context: ModelContext) {
    if followedByPublicKeys != followers { followedByPublicKeys = followers }
    if followedByCount != followers.count { followedByCount = followers.count }

    let profileKeys = Array(followers.prefix(Self.followerProfileLimit))
    guard followedBy.map(\.publicKey) != profileKeys else { return }
    let existingProfiles = Dictionary(
      followedBy.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let missingKeys = Set(profileKeys.filter { existingProfiles[$0] == nil })
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { missingKeys.contains($0.publicKey) }
    )
    let storedProfiles = missingKeys.isEmpty ? [] : (try? context.fetch(descriptor)) ?? []
    let profiles = existingProfiles.merging(
      Dictionary(storedProfiles.map { ($0.publicKey, $0) }, uniquingKeysWith: { first, _ in first }),
      uniquingKeysWith: { first, _ in first }
    )
    followedBy = profileKeys.map { publicKey in
      if let profile = profiles[publicKey] { return profile }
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
  struct Entry: Codable, Equatable, Sendable {
    let publicKey: String
    let sharedCount: Int
  }

  struct Ranking {
    let owner: String
    let following: Set<String>
    private var votes: [String: Int] = [:]

    init(owner: String, following: Set<String>) {
      self.owner = owner.lowercased()
      self.following = following
    }

    mutating func count(_ keys: [String]) {
      for key in Set(keys.map { $0.lowercased() })
      where !key.isEmpty && key != owner && !following.contains(key) {
        votes[key, default: 0] += 1
      }
    }

    var entries: [Entry] {
      votes.lazy.filter { $0.value >= minimumSharedFollows }
        .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        .prefix(maximumTrustedAccounts)
        .map { Entry(publicKey: $0.key, sharedCount: $0.value) }
    }
  }

  static func trustedAccounts(
    sources: [String],
    followingByAuthor: [String: [String]],
    excluding following: Set<String>,
    ownerPublicKey: String
  ) -> [String] {
    var ranking = Ranking(owner: ownerPublicKey, following: following)
    for source in CrewGraphPolicy.normalizedKeys(sources, excluding: ownerPublicKey) {
      ranking.count(followingByAuthor[source] ?? [])
    }
    return ranking.entries.map(\.publicKey)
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
  /// The newest list of each confirmed author: every relay query in its plan
  /// completed, so no relay can still hold a newer one.
  let snapshotsByPublicKey: [String: NIP02FollowListSnapshot]
  let completedPublicKeys: Set<String>
  /// The newest list received for every author, confirmed or not. A relay
  /// that did not answer may still hold a newer one.
  var receivedSnapshotsByPublicKey: [String: NIP02FollowListSnapshot] = [:]
}

/// Fetches replaceable kind-3 events for many authors without opening one
/// socket per author. An author is confirmed only when every relay query in
/// that author's plan completed, so global replaceable-event ordering remains
/// valid even when another relay times out. The newest list received so far is
/// reported for every author, so a slow relay does not discard what arrived.
enum NIP02FollowListBatchFetcher {
  static let maximumConcurrentQueries = 6
  private static let requestTimeout: TimeInterval = 10

  /// `onSettled` receives the running number of authors whose every planned
  /// query has returned, completed or not, as each relay query finishes.
  /// `onRelay` receives how each relay query ended.
  static func fetch(
    queries: [NIP02FollowListRelayQuery],
    onSettled: (@Sendable (Int) async -> Void)? = nil,
    onRelay: (@Sendable (URL, SourceOutcome) async -> Void)? = nil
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

    let collected = await withTaskGroup(of: RelayQueryResult.self) { group in
      var pendingQueries = queries.makeIterator()
      for _ in 0..<min(maximumConcurrentQueries, queries.count) {
        guard let query = pendingQueries.next() else { break }
        group.addTask {
          await run(query)
        }
      }

      var completedQueryCounts: [String: Int] = [:]
      var returnedQueryCounts: [String: Int] = [:]
      var settled = 0
      var snapshots: [NIP02FollowListSnapshot] = []
      while let result = await group.next() {
        if let onRelay {
          await onRelay(result.relayURL, result.outcome)
        }
        var newlySettled = 0
        for author in result.authors {
          if result.outcome == .answered { completedQueryCounts[author, default: 0] += 1 }
          returnedQueryCounts[author, default: 0] += 1
          if returnedQueryCounts[author] == expectedQueryCounts[author] { newlySettled += 1 }
        }
        if newlySettled > 0, let onSettled {
          settled += newlySettled
          await onSettled(settled)
        }
        snapshots.append(contentsOf: result.snapshots)

        if !Task.isCancelled, let query = pendingQueries.next() {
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
    let receivedSnapshotsByPublicKey = Dictionary(grouping: collected.1, by: \.publicKey)
      .compactMapValues(NIP02FollowListSnapshot.newest(in:))

    return NIP02FollowListBatchFetchResult(
      snapshotsByPublicKey: receivedSnapshotsByPublicKey.filter {
        completedPublicKeys.contains($0.key)
      },
      completedPublicKeys: completedPublicKeys,
      receivedSnapshotsByPublicKey: receivedSnapshotsByPublicKey
    )
  }

  private struct RelayQueryResult {
    let relayURL: URL
    let authors: [String]
    let outcome: SourceOutcome
    let snapshots: [NIP02FollowListSnapshot]
  }

  private static func run(_ query: NIP02FollowListRelayQuery) async -> RelayQueryResult {
    let authors = query.authors.map { $0.lowercased() }
    let expectedAuthors = Set(authors)
    let result = await CrewRelayCooldown.shared.events(
      matching: EventFilter(
        authors: authors,
        eventKinds: [.custom(3)],
        limit: authors.count
      ),
      from: query.relayURL,
      for: .followLists,
      timeout: requestTimeout
    )
    return RelayQueryResult(
      relayURL: query.relayURL,
      authors: authors,
      outcome: result.outcome,
      snapshots: result.events
        .compactMap(NIP02FollowListSnapshot.init(event:))
        .filter { expectedAuthors.contains($0.publicKey) }
    )
  }
}

struct FollowListMutationResult {
  let isFollowing: Bool
  let followingCount: Int
  let successfulRelayCount: Int
}

/// Whether a follow change may build on the follow list the relays returned.
/// A kind 3 list is replaced whole, so a relay that did not answer may hold a
/// newer list (made in another app) that publishing would overwrite.
enum FollowListReadDecision: Equatable {
  case proceed
  /// Some relays answered and some did not; the person decides.
  case needsConfirmation(answeredRelayCount: Int, requestedRelayCount: Int)
  /// No relay answered: there is nothing to build on.
  case unavailable

  init(result: NIP02FollowListFetchResult, acceptsIncompleteRead: Bool) {
    if result.didCompleteAllRelays {
      self = .proceed
    } else if result.completedRelayCount == 0 {
      self = .unavailable
    } else if acceptsIncompleteRead {
      self = .proceed
    } else {
      self = .needsConfirmation(
        answeredRelayCount: result.completedRelayCount,
        requestedRelayCount: result.requestedRelayCount
      )
    }
  }
}

enum FollowListMutationError: LocalizedError {
  case noRelays
  /// Some relays did not return the list; publishing needs confirmation.
  case incompleteRead(answeredRelayCount: Int, requestedRelayCount: Int)
  case noRelayAnswered
  case incompleteLocalSnapshot
  case signingFailed
  case publishFailed

  var errorDescription: String? {
    switch self {
    case .noRelays:
      return "Select at least one relay."
    case .incompleteRead(let answered, let requested):
      return "\(requested - answered) of \(requested) relays didn’t return your follow list."
    case .noRelayAnswered:
      return "None of your relays returned your follow list. Try again."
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
  /// Follow changes waiting for their owner's next publish, in the order
  /// they were made. Each is a delta on the list the device knew then.
  private var pendingChanges: [String: [PendingFollowChange]] = [:]
  /// What the next publish for each owner signs and sends with: the latest
  /// request's key, relays and stores.
  private var publishContexts: [String: FollowListPublishContext] = [:]
  /// Owners whose changes are being published right now.
  private var publishingOwners = Set<String>()

  private struct PendingFollowChange {
    let targetPublicKey: String
    var shouldFollow: Bool
    /// The person confirmed building on an incomplete read (Follow Anyway).
    var acceptsIncompleteRead: Bool
    var waiters: [CheckedContinuation<FollowListMutationResult, Error>]
  }

  private struct FollowListPublishContext {
    let privateKeyHex: String
    let relayURLs: [URL]
    let modelContainer: ModelContainer
    let contentSafety: ContentSafetyStore
  }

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

  /// Follows or unfollows `targetPublicKey` for `ownerPublicKey`.
  ///
  /// Changes are queued per owner and published together: one made while
  /// another is publishing joins the next publish instead of failing. Each
  /// publish is a three-way merge: the queued changes are deltas on the list
  /// the device knew when they were made, and they are applied to the
  /// newest list the relays return now. A key the person changed takes the
  /// change; every other key keeps the newest version, whichever app wrote it.
  /// Changing the same key twice before it is published keeps the last change.
  func mutate(
    ownerPublicKey: String,
    targetPublicKey: String,
    shouldFollow: Bool,
    privateKeyHex: String,
    relayURLs: [URL],
    acceptsIncompleteRead: Bool,
    modelContainer: ModelContainer,
    contentSafety: ContentSafetyStore
  ) async throws -> FollowListMutationResult {
    let owner = ownerPublicKey.lowercased()
    let target = targetPublicKey.lowercased()
    guard !relayURLs.isEmpty else { throw FollowListMutationError.noRelays }

    publishContexts[owner] = FollowListPublishContext(
      privateKeyHex: privateKeyHex,
      relayURLs: relayURLs,
      modelContainer: modelContainer,
      contentSafety: contentSafety
    )
    return try await withCheckedThrowingContinuation { continuation in
      var changes = pendingChanges[owner] ?? []
      if let index = changes.firstIndex(where: { $0.targetPublicKey == target }) {
        changes[index].shouldFollow = shouldFollow
        changes[index].acceptsIncompleteRead = acceptsIncompleteRead
        changes[index].waiters.append(continuation)
      } else {
        changes.append(PendingFollowChange(
          targetPublicKey: target,
          shouldFollow: shouldFollow,
          acceptsIncompleteRead: acceptsIncompleteRead,
          waiters: [continuation]
        ))
      }
      pendingChanges[owner] = changes
      guard publishingOwners.insert(owner).inserted else { return }
      Task { @MainActor in
        await self.publishPendingChanges(for: owner)
      }
    }
  }

  /// Publishes the owner's queued changes, one publish at a time, until no
  /// change is left; changes queued during a publish go out in the next one.
  private func publishPendingChanges(for owner: String) async {
    defer { publishingOwners.remove(owner) }
    while let changes = pendingChanges.removeValue(forKey: owner), !changes.isEmpty {
      guard let context = publishContexts[owner] else {
        changes.forEach { finish($0, with: .failure(FollowListMutationError.publishFailed)) }
        continue
      }
      await publish(changes, for: owner, context: context)
    }
  }

  private func publish(
    _ changes: [PendingFollowChange],
    for owner: String,
    context: FollowListPublishContext
  ) async {
    let refresh = await refresh(
      publicKey: owner,
      relayURLs: context.relayURLs,
      modelContainer: context.modelContainer
    )

    // A relay that did not answer may hold a newer list. Only the changes the
    // person confirmed (Follow Anyway) build on what the others returned.
    var accepted = changes
    switch FollowListReadDecision(result: refresh, acceptsIncompleteRead: false) {
    case .proceed:
      break
    case .needsConfirmation(let answered, let requested):
      let error = FollowListMutationError.incompleteRead(
        answeredRelayCount: answered,
        requestedRelayCount: requested
      )
      changes.filter { !$0.acceptsIncompleteRead }.forEach { finish($0, with: .failure(error)) }
      accepted = changes.filter(\.acceptsIncompleteRead)
    case .unavailable:
      changes.forEach { finish($0, with: .failure(FollowListMutationError.noRelayAnswered)) }
      return
    }
    guard !accepted.isEmpty else { return }

    let modelContext = ModelContext(context.modelContainer)
    let storedList = storedContactList(for: owner, in: modelContext)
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
      accepted.forEach { finish($0, with: .failure(FollowListMutationError.incompleteLocalSnapshot)) }
      return
    }

    let basePublicKeys = NIP02.publicKeys(from: baseTags)
    let baseSet = Set(basePublicKeys)
    let effective = accepted.filter { baseSet.contains($0.targetPublicKey) != $0.shouldFollow }
    guard !effective.isEmpty else {
      // The newest list already says what every change asked for.
      accepted.forEach {
        finish($0, with: .success(FollowListMutationResult(
          isFollowing: $0.shouldFollow,
          followingCount: basePublicKeys.count,
          successfulRelayCount: 0
        )))
      }
      return
    }

    let draft = NIP02.followList(
      preserving: baseTags,
      applying: accepted.map { ($0.targetPublicKey, $0.shouldFollow) }
    )
    let baseCreatedAt = storedList?.followingEventCreatedAt ?? refresh.snapshot?.createdAt
    let timestamp = max(Date(), baseCreatedAt?.addingTimeInterval(1) ?? .distantPast)
    guard let post = try? PostEventContent(
      privateKeyHex: context.privateKeyHex,
      draft: draft,
      timestamp: timestamp
    ) else {
      accepted.forEach { finish($0, with: .failure(FollowListMutationError.signingFailed)) }
      return
    }

    let successfulRelayCount = await publish(
      post,
      to: context.relayURLs,
      contentSafety: context.contentSafety
    )
    guard successfulRelayCount > 0,
      let publishedSnapshot = NIP02FollowListSnapshot(event: post.event)
    else {
      accepted.forEach { finish($0, with: .failure(FollowListMutationError.publishFailed)) }
      return
    }

    let savedList = storedOrInsertedContactList(for: owner, in: modelContext)
    let changed = savedList.applyFollowingSnapshot(publishedSnapshot, refreshedAt: Date(), in: modelContext)
    if (try? modelContext.save()) != nil, changed {
      savedList.notifyCrewSourceChange(in: context.modelContainer)
    }
    accepted.forEach {
      finish($0, with: .success(FollowListMutationResult(
        isFollowing: $0.shouldFollow,
        followingCount: publishedSnapshot.publicKeys.count,
        successfulRelayCount: successfulRelayCount
      )))
    }
  }

  private func finish(
    _ change: PendingFollowChange,
    with result: Result<FollowListMutationResult, Error>
  ) {
    change.waiters.forEach { $0.resume(with: result) }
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
    let changed: Bool
    if let snapshot = result.snapshot {
      changed = list.applyFollowingSnapshot(snapshot, refreshedAt: refreshedAt, in: context)
    } else {
      changed = !list.hasResolvedFollowing
      list.followingRefreshedAt = refreshedAt
    }
    if (try? context.save()) != nil, changed { list.notifyCrewSourceChange(in: modelContainer) }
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

enum FollowerRelayPageState: Equatable {
  case morePages
  case exhausted
  case incomplete
}

/// Collects one followers refresh until each relay has exhausted its pages
/// or has stopped early.
struct FollowerRefreshSession {
  enum Completion: Equatable {
    case incomplete
    case incremental
    case full
  }

  let id = UUID()
  let startedAt: Date
  let isFullScan: Bool
  private(set) var pendingRelayURLs: Set<String>
  private(set) var publicKeys: Set<String> = []
  private(set) var unpublishedPublicKeys: Set<String> = []
  private var hasIncompleteRelay = false

  init(startedAt: Date, isFullScan: Bool, relayURLs: Set<String>) {
    self.startedAt = startedAt
    self.isFullScan = isFullScan
    self.pendingRelayURLs = relayURLs
  }

  var isComplete: Bool {
    pendingRelayURLs.isEmpty
  }

  var completion: Completion {
    guard isComplete, !hasIncompleteRelay else { return .incomplete }
    return isFullScan ? .full : .incremental
  }

  mutating func markCandidatesPublished() {
    unpublishedPublicKeys.removeAll(keepingCapacity: true)
  }

  mutating func record(_ publicKeys: Set<String>, from relayURL: String, state: FollowerRelayPageState) {
    guard pendingRelayURLs.contains(relayURL) else { return }
    for publicKey in publicKeys where self.publicKeys.insert(publicKey).inserted {
      unpublishedPublicKeys.insert(publicKey)
    }
    if state != .morePages {
      pendingRelayURLs.remove(relayURL)
    }
    if state == .incomplete {
      hasIncompleteRelay = true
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

/// Pure hashtag membership rules for My Verse watchers, shared by the
/// editor and by the hashtag feed's "Add to My Verse" path. Terms are the
/// parsed, lowercased, deduplicated terms of a watcher; a `#`-marked term
/// is a hashtag and any other term is a person.
extension VerseWatcher {
  /// `terms` with `tag` added. Already present → unchanged (same array order
  /// and identity), so the caller can tell whether anything changed.
  static func terms(withHashtag tag: String, in terms: [String]) -> [String] {
    let normalized = NostrInlineText.normalizedHashtagName(tag)
    guard !normalized.isEmpty else { return terms }
    guard !terms.contains(where: {
      $0.hasPrefix("#") && NostrInlineText.normalizedHashtagName($0) == normalized
    }) else {
      return terms
    }
    return terms + ["#\(normalized)"]
  }

  /// `terms` without `tag`. A tag absent already leaves the terms alone;
  /// person terms never match, even if their normalized form looks like the
  /// tag (a bare `npub1`-style term is person identity, not a hashtag).
  static func terms(withoutHashtag tag: String, in terms: [String]) -> [String] {
    let normalized = NostrInlineText.normalizedHashtagName(tag)
    guard !normalized.isEmpty else { return terms }
    return terms.filter {
      !$0.hasPrefix("#") || NostrInlineText.normalizedHashtagName($0) != normalized
    }
  }
}

extension VerseWatcher {
  /// Adds or removes `tag` while preserving whether this watcher is paused.
  @discardableResult
  func setHashtag(_ tag: String, isOn: Bool) -> Bool {
    let currentTerms = terms
    let newTerms = isOn
      ? Self.terms(withHashtag: tag, in: currentTerms)
      : Self.terms(withoutHashtag: tag, in: currentTerms)
    guard newTerms != currentTerms else { return false }
    termsText = newTerms.joined(separator: " ")
    updatedAt = Date()
    return true
  }
}

extension Notification.Name {
  /// Posted when the owner's watchers change outside the My Verse settings
  /// sheet (the hashtag feed's "Add to My Verse" path), so Home refreshes
  /// the My Verse section when the user pops back to it.
  static let verseSourceChanged = Notification.Name("verseSourceChanged")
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
