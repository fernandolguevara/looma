import Combine
import CryptoKit
import Foundation
import Observation
import SwiftData

/// Derived data only. The authoritative kind-3 lists remain in RContactList.
@Model
final class RCrewSnapshot {
  @Attribute(.unique) var owner: String
  var payload: Data

  init(owner: String, payload: Data) {
    self.owner = owner
    self.payload = payload
  }
}

struct CrewRequest: Equatable, Sendable {
  let owner: String
  let following: Set<String>
  let relayAddresses: [String]
  let online: Bool

  func sameGraph(as other: Self?) -> Bool {
    owner == other?.owner && following == other?.following
  }
}

struct CrewSnapshot: Codable, Equatable, Sendable {
  static let algorithm = 1
  static let freshness: TimeInterval = 6 * 3600

  struct Source: Codable, Equatable, Sendable {
    let version: String
    let checked: Date?
  }

  let algorithmVersion: Int
  let membership: Data
  let entries: [CircleOfTrustPolicy.Entry]
  let calculatedAt: Date?
  var sources: [String: Source]
  var pending: Set<String>
  // Older snapshots are validated once to populate their schedule.
  var schedule: Schedule? = nil

  struct Schedule: Codable, Equatable, Sendable {
    let nextRefreshAt: Date?
    let nextRetryAt: Date?
    let retryDelay: TimeInterval
    let failed: Bool

    var nextCheck: Date {
      min(nextRefreshAt ?? .distantFuture, nextRetryAt ?? .distantFuture)
    }
  }

  static func digest(_ keys: Set<String>) -> Data {
    Data(SHA256.hash(data: Data(keys.sorted().joined(separator: "\n").utf8)))
  }
}

/// What a refresh of some authors' follow lists reports while it runs.
enum CrewListRefreshEvent: Sendable, Equatable {
  /// This many of the authors have settled: every relay planned for them
  /// answered or failed.
  case settled(Int)
  /// A relay ended its follow-list query.
  case relay(URL, SourceOutcome)
}

/// What a pass over the Crew graph reports while it runs.
enum CrewGraphProgress: Sendable, Equatable {
  /// This many of the request's follow lists are checked: fresh, or settled
  /// on every relay planned for them.
  case checked(Int)
  /// A relay ended its follow-list query.
  case relay(URL, SourceOutcome)
  /// Every list is read; the shared follows are being counted.
  case ranking
}

/// All contexts are created and consumed on this actor. Each batch releases
/// its contact lists before the next one starts, including during scoring.
actor CrewGraphStore {
  static let batchSize = 80
  /// Lists for these authors, from these discovery relays, into this store.
  /// The last argument receives how many authors have settled and how each
  /// relay ended.
  typealias Refresh = @Sendable (
    [String], [URL], ModelContainer, @escaping @Sendable (CrewListRefreshEvent) async -> Void
  ) async throws -> Set<String>
  private let container: ModelContainer
  private let refresh: Refresh

  init(container: ModelContainer, refresh: @escaping Refresh = {
    try await CrewGraphStore.refreshLists(authors: $0, discovery: $1, container: $2, onEvent: $3)
  }) {
    self.container = container
    self.refresh = refresh
  }

  private func row(_ owner: String, in context: ModelContext) throws -> RCrewSnapshot? {
    var query = FetchDescriptor<RCrewSnapshot>(predicate: #Predicate { $0.owner == owner })
    query.fetchLimit = 1
    return try context.fetch(query).first
  }

  func load(_ request: CrewRequest) throws -> CrewSnapshot? {
    let context = ModelContext(container)
    guard let saved = try row(request.owner, in: context) else { return nil }
    guard !request.following.isEmpty,
      let snapshot = try? JSONDecoder().decode(CrewSnapshot.self, from: saved.payload),
      snapshot.algorithmVersion == CrewSnapshot.algorithm,
      snapshot.membership == CrewSnapshot.digest(request.following)
    else {
      try Task.checkCancellation()
      context.delete(saved)
      try context.save()
      return nil
    }
    return snapshot
  }

  func remove(owner: String?) throws {
    let context = ModelContext(container)
    if let owner {
      if let saved = try row(owner, in: context) { context.delete(saved) }
    } else {
      try context.delete(model: RCrewSnapshot.self)
    }
    try context.save()
  }

  private func lists(_ keys: [String], in context: ModelContext, metadataOnly: Bool) throws -> [RContactList] {
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    )
    if metadataOnly {
      descriptor.propertiesToFetch = [
        \.publicKey, \.followingEventID, \.followingRefreshedAt
      ]
    }
    return try context.fetch(descriptor)
  }

  private func source(_ list: RContactList) -> CrewSnapshot.Source? {
    if let version = list.followingEventID {
      return .init(version: version, checked: list.followingRefreshedAt)
    }
    // Older stores can have keys or profile relationships without a version.
    guard list.hasResolvedFollowing else { return nil }
    let digest = CrewSnapshot.digest(Set(list.effectiveFollowingPublicKeys))
    return .init(version: digest.base64EncodedString(), checked: list.followingRefreshedAt)
  }

  func resolve(
    _ request: CrewRequest, previous: CrewSnapshot?, force: Bool,
    validateOnly: Bool = false,
    now: @Sendable () -> Date = { Date() },
    progress: @escaping @Sendable (CrewGraphProgress) async -> Void
  ) async throws -> CrewSnapshot? {
    let keys = request.following.sorted()
    guard !keys.isEmpty else { return nil }
    let urls = request.relayAddresses.compactMap(URL.init(string:))
    var sources: [String: CrewSnapshot.Source] = [:]
    let prior = previous?.schedule
    // Validation re-reads stored lists after another writer changed one. It
    // never contacts relays, so it cannot count as a retry attempt either.
    let fetches = request.online && !validateOnly
    let retryDue = force || (prior?.nextRetryAt ?? .distantPast) <= now()
    var pending = previous?.pending ?? []
    var refreshed = 0
    let starts = stride(from: 0, to: keys.count, by: Self.batchSize)
    func batch(_ start: Int) -> [String] {
      Array(keys[start..<min(start + Self.batchSize, keys.count)])
    }

    for start in starts {
      try Task.checkCancellation()
      let authors = batch(start)
      let context = ModelContext(container)
      for list in try lists(authors, in: context, metadataOnly: true) {
        sources[list.publicKey] = source(list)
      }
      let date = now()
      let stale = authors.filter { key in
        if pending.contains(key) { return retryDue }
        if force { return true }
        guard let checked = sources[key]?.checked else { return true }
        return date.timeIntervalSince(checked) >= CrewSnapshot.freshness
      }
      if !validateOnly { pending.formUnion(stale) }
      // Lists still fresh count as checked at once; each stale one counts
      // when every relay planned for it has answered or failed.
      let checkedBefore = start + authors.count - (fetches ? stale.count : 0)
      await progress(.checked(checkedBefore))
      if fetches, !stale.isEmpty {
        let completed = try await refresh(stale, urls, container) { event in
          switch event {
          case .settled(let settled):
            await progress(.checked(checkedBefore + min(settled, stale.count)))
          case .relay(let relayURL, let outcome):
            await progress(.relay(relayURL, outcome))
          }
        }
        try Task.checkCancellation()
        refreshed += completed.count
        pending.subtract(completed)
        // Read every requested list back: a confirmed one, and one received
        // but not confirmed yet, which the ranking can already use.
        let updated = ModelContext(container)
        for list in try lists(stale, in: updated, metadataOnly: true) {
          sources[list.publicKey] = source(list)
        }
      }
      await progress(.checked(start + authors.count))
    }

    try Task.checkCancellation()
    let changed = previous?.sources.mapValues(\.version) != sources.mapValues(\.version)
    // A manual pass failed only when it confirmed nothing and read nothing new.
    let manualFailure = force && refreshed == 0 && !changed
    var snapshot: CrewSnapshot
    // Fewer stored lists than the saved ranking used keeps that ranking, unless
    // a surviving source changed or a manual pass refreshed something.
    let regressed = sources.count < (previous?.sources.count ?? 0)
    let survivorChanged = previous.map { old in
      sources.contains { key, source in old.sources[key].map { $0.version != source.version } ?? false }
    } ?? false
    let keepsRegressed = regressed && !survivorChanged && !(force && refreshed > 0)
    if var cached = previous, (manualFailure || (!force && !changed) || keepsRegressed) {
      if !manualFailure && !regressed { cached.sources = sources }
      cached.pending = pending
      snapshot = cached
    } else if sources.isEmpty {
      snapshot = CrewSnapshot(
        algorithmVersion: CrewSnapshot.algorithm, membership: CrewSnapshot.digest(request.following),
        entries: [], calculatedAt: nil, sources: [:], pending: pending
      )
    } else {
      await progress(.ranking)
      var ranking = CircleOfTrustPolicy.Ranking(owner: request.owner, following: request.following)
      for start in starts {
        try Task.checkCancellation()
        let context = ModelContext(container)
        for list in try lists(batch(start), in: context, metadataOnly: false) {
          guard let current = source(list) else { continue }
          sources[list.publicKey] = current
          ranking.count(list.effectiveFollowingPublicKeys)
        }
      }
      snapshot = CrewSnapshot(
        algorithmVersion: CrewSnapshot.algorithm, membership: CrewSnapshot.digest(request.following),
        entries: ranking.entries, calculatedAt: now(), sources: sources, pending: pending
      )
    }
    // A stale pending source must never wake the regular refresh ahead of its retry.
    let oldest = sources.compactMap { pending.contains($0.key) ? nil : $0.value.checked }.min()
    var delay = prior?.retryDelay ?? 0
    var retryAt = prior?.nextRetryAt
    if pending.isEmpty {
      delay = 0
      retryAt = nil
    } else if fetches && retryDue {
      delay = min(max(60, delay * 2), 3600)
      retryAt = now().addingTimeInterval(delay)
    } else if retryAt == nil, !validateOnly {
      retryAt = now() // Offline work is due immediately on reconnect.
    }
    snapshot.schedule = .init(
      nextRefreshAt: oldest?.addingTimeInterval(CrewSnapshot.freshness),
      nextRetryAt: retryAt, retryDelay: delay,
      failed: manualFailure || snapshot.calculatedAt == nil
    )
    guard snapshot != previous else { return previous }
    let context = ModelContext(container)
    let payload = try JSONEncoder().encode(snapshot)
    if let existing = try row(request.owner, in: context) {
      existing.payload = payload
    } else {
      context.insert(RCrewSnapshot(owner: request.owner, payload: payload))
    }
    try Task.checkCancellation()
    try context.save()
    return snapshot
  }

  static func refreshLists(
    authors: [String], discovery: [URL], container: ModelContainer,
    onEvent: @escaping @Sendable (CrewListRefreshEvent) async -> Void = { _ in }
  ) async throws -> Set<String> {
    let discovered = await AuthorOutboxFeed.prepareRelayListsIfNeeded(
      authors: authors, discoveryRelayURLs: discovery, modelContainer: container
    )
    try Task.checkCancellation()
    let shared = Array(PublishedRelayListPolicy.uniqueURLs(
      PublishedRelayListPolicy.indexerRelayURLs + discovery
    ).prefix(AuthorOutboxFeed.maximumDiscoveryRelays))
    let routes = Dictionary(uniqueKeysWithValues: authors.map {
      ($0, PublishedRelayListStore.currentWriteURLs(ownerPublicKey: $0, modelContainer: container))
    })
    var queries = shared.map { NIP02FollowListRelayQuery(relayURL: $0, authors: authors) }
    for group in AuthorOutboxFeed.relayGroups(
      authors: authors, writeRelayURLsByAuthor: routes, excluding: shared
    ) {
      queries.append(.init(relayURL: group.relayURL, authors: group.authors))
    }
    let result = await NIP02FollowListBatchFetcher.fetch(
      queries: queries,
      onSettled: { await onEvent(.settled($0)) },
      onRelay: { await onEvent(.relay($0, $1)) }
    )
    try Task.checkCancellation()
    // Confirmed: every planned relay answered and the author's relays are known.
    let completed = result.completedPublicKeys.intersection(discovered)
    // Received but not confirmed: used for the ranking now, without being
    // marked checked, so the author stays pending until confirmed.
    let unconfirmed = Set(result.receivedSnapshotsByPublicKey.keys)
      .intersection(authors)
      .subtracting(completed)
    guard !completed.isEmpty || !unconfirmed.isEmpty else { return [] }
    let context = ModelContext(container)
    let keys = Array(completed.union(unconfirmed))
    let lists = try context.fetch(FetchDescriptor<RContactList>(
      predicate: #Predicate { keys.contains($0.publicKey) }
    ))
    let stored = Dictionary(uniqueKeysWithValues: lists.map { ($0.publicKey, $0) })
    let date = Date()
    for key in keys {
      let list = stored[key] ?? RContactList.createEmpty(withPublicKey: key)
      if stored[key] == nil { context.insert(list) }
      if completed.contains(key) {
        if let snapshot = result.snapshotsByPublicKey[key] {
          _ = list.applyFollowingSnapshot(
            snapshot, refreshedAt: date, in: context, materializesProfiles: false
          )
        } else {
          list.followingRefreshedAt = date
        }
      } else if let snapshot = result.receivedSnapshotsByPublicKey[key] {
        _ = list.applyFollowingSnapshot(
          snapshot, refreshedAt: nil, in: context, materializesProfiles: false
        )
      }
    }
    try Task.checkCancellation()
    try context.save()
    return completed
  }
}

/// One pass over an account's Crew graph. It runs through `JobRunner`, so
/// what Settings shows while it runs comes from the events it reports.
struct CrewGraphRefreshJob: Job {
  enum Step: String {
    /// Reading the follow lists of everyone the account follows.
    case readingFollowLists = "crew.reading-follow-lists"
    /// Counting shared follows.
    case ranking = "crew.ranking"
  }

  let request: CrewRequest
  let previous: CrewSnapshot?
  let force: Bool
  let validateOnly: Bool
  let store: CrewGraphStore
  let now: @Sendable () -> Date

  var key: JobKey { JobKey("crew-graph:\(request.owner)") }

  func run(_ context: JobContext) async -> Result<CrewSnapshot?, Error> {
    let total = request.following.count
    context.report(.stepStarted(Step.readingFollowLists.rawValue))
    context.report(.progress(done: 0, total: total))
    do {
      let snapshot = try await store.resolve(
        request, previous: previous, force: force, validateOnly: validateOnly, now: now
      ) { progress in
        await Self.report(progress, total: total, to: context)
      }
      if snapshot?.schedule?.failed == true {
        context.report(.finished(.failed))
      } else if snapshot?.pending.isEmpty == false {
        context.report(.finished(.incomplete))
      } else {
        context.report(.finished(.complete))
      }
      return .success(snapshot)
    } catch {
      context.report(.finished(Task.isCancelled ? .cancelled : .failed))
      return .failure(error)
    }
  }

  private static func report(_ progress: CrewGraphProgress, total: Int, to context: JobContext) {
    switch progress {
    case .checked(let checked):
      context.report(.progress(done: checked, total: total))
    case .relay(let relayURL, let outcome):
      context.report(.source(relayURL.absoluteString, outcome))
    case .ranking:
      // Every list has been read by the time ranking starts.
      context.report(.stepStarted(Step.ranking.rawValue))
      context.report(.progress(done: total, total: total))
    }
  }
}

/// A single job per container, independent of the settings sheet's lifetime.
@MainActor @Observable
final class CrewGraphCoordinator {
  private(set) var request: CrewRequest?
  private var cached: CrewSnapshot?
  var snapshot: CrewSnapshot? { cached?.calculatedAt == nil ? nil : cached }
  var isBusy: Bool { job != nil }
  /// The running pass that shows progress: due or requested work only.
  /// Validating a changed source is local and silent, so it has none.
  private(set) var activity: JobState?
  /// Follow lists checked so far by the visible pass.
  var progress: Int? { activity?.done }
  private(set) var failed = false
  private let store: CrewGraphStore
  private let runner = JobRunner()
  private(set) var job: Task<Void, Never>?
  @ObservationIgnored private var wake: Task<Void, Never>?
  private let now: @Sendable () -> Date
  @ObservationIgnored private var needsValidation = false

  @ObservationIgnored private var changes: AnyCancellable?

  init(
    container: ModelContainer, now: @escaping @Sendable () -> Date = { Date() },
    refresh: CrewGraphStore.Refresh? = nil
  ) {
    self.now = now
    store = refresh.map { CrewGraphStore(container: container, refresh: $0) }
      ?? CrewGraphStore(container: container)
    changes = NotificationCenter.default.publisher(for: .crewSourceChanged, object: container)
      .compactMap { $0.userInfo?["key"] as? String }
      .sink { [weak self] key in
        Task { @MainActor in self?.sourceChanged(key) }
      }
  }

  func select(_ next: CrewRequest?) {
    guard next != request else { return }
    job?.cancel()
    wake?.cancel()
    job = nil
    activity = nil
    failed = false
    needsValidation = false
    if next?.sameGraph(as: request) != true { cached = nil }
    request = next
    if next != nil { start() }
  }

  func sourceChanged(_ key: String) {
    guard request?.following.contains(key) == true else { return }
    if job != nil { needsValidation = true } else { start(validate: true) }
  }

  private var due: Bool {
    (cached?.schedule?.nextCheck ?? .distantPast) <= now()
  }

  func resume() {
    guard request?.online == true, due else { return }
    start()
  }

  func recalculate() {
    guard request?.online == true, request?.following.isEmpty == false else { return }
    start(force: true)
  }

  func remove(owner: String?) {
    if owner == nil || request?.owner == owner { select(nil) }
    Task {
      do { try await store.remove(owner: owner) }
      catch { print("Could not remove saved Crew data: \(error)") }
    }
  }

  private func start(force: Bool = false, validate: Bool = false) {
    guard let request, job == nil else { return }
    wake?.cancel()
    failed = false
    job = Task {
      do {
        try Task.checkCancellation()
        if cached == nil {
          let saved = try await store.load(request)
          try Task.checkCancellation()
          cached = saved
        }
        // Only due or requested work shows progress. Validating a changed
        // source is local and silent, as the feed contract requires.
        let scheduled = force || cached?.schedule == nil || (request.online && due)
        if scheduled || validate {
          let pass = CrewGraphRefreshJob(
            request: request, previous: cached, force: force,
            validateOnly: !scheduled, store: store, now: now
          )
          let result = await runner.run(pass) { [weak self] state in
            if scheduled { self?.activity = state }
          }
          try Task.checkCancellation()
          let updated = try result.get()
          if updated != cached { cached = updated }
        }
        failed = cached?.schedule?.failed ?? false
      } catch {
        guard !Task.isCancelled else { return }
        failed = true
      }
      job = nil
      activity = nil
      if needsValidation {
        needsValidation = false
        start(validate: true)
      } else if request.online && !request.following.isEmpty {
        let delay = cached?.schedule?.nextCheck.timeIntervalSince(now()) ?? 0
        schedule(after: delay > 0 ? delay : (failed ? 60 : 1))
      }
    }
  }

  private func schedule(after delay: TimeInterval) {
    wake = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      self?.start()
    }
  }
}

extension Notification.Name {
  static let crewSourceChanged = Notification.Name("crewSourceChanged")
}

extension RContactList {
  /// Notify only after a successful save by a writer outside the graph scan.
  func notifyCrewSourceChange(in container: ModelContainer) {
    NotificationCenter.default.post(
      name: .crewSourceChanged, object: container, userInfo: ["key": publicKey]
    )
  }
}
