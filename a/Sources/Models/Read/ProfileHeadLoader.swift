import Combine
import Foundation
import NostrKit

/// Asks every permitted relay once for what the top of a profile shows: its
/// details (kind 0) and its public pin list (kind 10001).
///
/// Both are replaceable but shown differently. Details are saved as each relay
/// answers. The pin list is read from the store only after the whole run, so
/// `load` returns when every relay has finished or failed.
@MainActor
final class ProfileHeadLoader: ObservableObject {
  nonisolated static let kinds = [0, ProfilePins.kind]
  /// How long an answered run is reused when the profile is shown again.
  static let reuseInterval: TimeInterval = 60 * 10

  /// What one run covered. Callers that see the same `runID` have already
  /// read its result.
  struct Coverage: Equatable {
    var runID = 0
    var relays: [URL] = []
    /// At least one relay finished its answer.
    var answered = false
  }

  /// Where a run reads and saves. Tests replace it.
  struct Source {
    var showStored: () async -> Void
    /// One configured relay, on the connection the app already has open.
    var configured: (_ author: String, _ relay: URL) async -> EmbeddedEventLookup.QueryResult
    /// One relay outside the configured set, on a connection of its own.
    var external: (_ filterJSON: String, _ relay: URL) async -> EmbeddedEventLookup.QueryResult
    var saveDetails: ([Event]) -> Void
  }

  private struct Run {
    let id: Int
    let scope: ProfileSectionScope
    let task: Task<Coverage, Never>
    var finished: (coverage: Coverage, date: Date)?
  }

  /// The relays the current run asks, as far as they are known.
  private(set) var askedRelays: [URL] = []
  private var run: Run?
  private var lastRunID = 0
  private let now: () -> Date

  init(now: @escaping () -> Date = Date.init) {
    self.now = now
  }

  /// Joins the run for `scope`, or starts one when there is none to reuse.
  func load(
    _ scope: ProfileSectionScope, source: Source,
    relayPlan: @escaping (ProfileSectionScope) async -> [URL]
  ) async -> Coverage {
    await start(scope, source: source, relayPlan: relayPlan).value
  }

  /// Starts at once, so what is loaded next in the same pass joins this run.
  @discardableResult
  func start(
    _ scope: ProfileSectionScope, refresh: Bool = false, source: Source,
    relayPlan: @escaping (ProfileSectionScope) async -> [URL]
  ) -> Task<Coverage, Never> {
    if !refresh, let run, run.scope == scope, isReusable(run) { return run.task }
    run?.task.cancel()
    lastRunID += 1
    let id = lastRunID
    askedRelays = PublishedRelayListPolicy.uniqueURLs(scope.activeRelays)
    let task = Task { [weak self] in
      let coverage = await Self.read(id: id, scope: scope, source: source, relayPlan: relayPlan) { relays in
        if let self, self.run?.id == id { self.askedRelays = relays }
      }
      // A run that was cut short proves nothing about the newest list.
      let result = Task.isCancelled ? Coverage(runID: id) : coverage
      if let self, self.run?.id == id { self.run?.finished = (result, self.now()) }
      return result
    }
    run = Run(id: id, scope: scope, task: task)
    return task
  }

  /// Stops a run nobody is looking at. A finished one stays reusable.
  func cancelUnfinished() {
    guard let run, run.finished == nil else { return }
    run.task.cancel()
    self.run = nil
  }

  private func isReusable(_ run: Run) -> Bool {
    guard let finished = run.finished else { return true }
    return finished.coverage.answered && now().timeIntervalSince(finished.date) < Self.reuseInterval
  }

  // Configured relays can answer while NIP-65 discovery is still running.
  private static func read(
    id: Int, scope: ProfileSectionScope, source: Source,
    relayPlan: (ProfileSectionScope) async -> [URL], onPlan: @escaping ([URL]) -> Void
  ) async -> Coverage {
    await source.showStored()
    let author = scope.author.lowercased()
    guard scope.canUseNetwork, !Task.isCancelled,
      let filter = EmbeddedEventLookup.filterJSON(["authors": [author], "kinds": kinds])
    else { return Coverage(runID: id) }

    func finish(_ result: EmbeddedEventLookup.QueryResult) -> Bool {
      let details = result.events.filter {
        $0.kind.integerValue == 0 && $0.publicKey.lowercased() == author
          && NostrEventVerifier.shared.isValid($0)
      }
      if !details.isEmpty, !Task.isCancelled { source.saveDetails(details) }
      return result.sourceOutcomes.contains(.answered)
    }

    let gate = RequestGate(limit: EmbeddedEventLookup.maximumConcurrentRelays)
    return await withTaskGroup(of: Bool.self) { group in
      var coverage = Coverage(
        runID: id, relays: PublishedRelayListPolicy.uniqueURLs(scope.activeRelays))
      for relay in coverage.relays {
        group.addTask { @MainActor in finish(await source.configured(author, relay)) }
      }
      if scope.allowsExternalRelayReads {
        let plan = RelayReadPlan.classify(
          trustedRelayURLs: coverage.relays, candidateRelayURLs: await relayPlan(scope))
        coverage.relays = plan.allRelayURLs
        onPlan(coverage.relays)
        for relay in plan.externalRelayURLs {
          group.addTask { @MainActor in
            await gate.acquire()
            var answered = false
            if !Task.isCancelled { answered = finish(await source.external(filter, relay)) }
            await gate.release()
            return answered
          }
        }
      }
      for await answered in group { coverage.answered = coverage.answered || answered }
      return coverage
    }
  }
}

extension NostrData {
  /// The relays `scope` may ask for what its author published.
  @MainActor
  func profileRelays(for scope: ProfileSectionScope) async -> [URL] {
    let plan = await AuthorOutboxLookup.relayReadPlan(
      authorPublicKey: scope.allowsExternalRelayReads ? scope.author : nil,
      hintRelayURLs: [], trustedRelayURLs: scope.activeRelays,
      discoveryRelayURLs: scope.activeRelays, modelContainer: modelContainer
    )
    return scope.allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
  }

  @MainActor
  func profileHeadSource(publicKey: String) -> ProfileHeadLoader.Source {
    ProfileHeadLoader.Source(
      showStored: { [weak self] in _ = await self?.loadStoredProfiles(publicKeys: [publicKey]) },
      configured: { [weak self] author, relay in
        await self?.queryProfileHead(of: author, on: relay)
          ?? EmbeddedEventLookup.QueryResult(events: [], sourceOutcomes: [.cancelled])
      },
      external: { filter, relay in
        await EmbeddedEventLookup.query(filterJSON: filter, relays: [relay], stopsAtFirstEvent: false)
      },
      saveDetails: { [weak self] events in _ = self?.applyProfileMetadata(events) }
    )
  }

  /// Uses the shared connection to a configured relay instead of opening
  /// another socket for one request.
  @MainActor
  private func queryProfileHead(of author: String, on relayURL: URL) async -> EmbeddedEventLookup.QueryResult {
    let key = PublishedRelayListPolicy.normalizedString(relayURL)
    func connection() -> NostrRelay? {
      nostrRelays.first {
        URL(string: $0.urlString).map(PublishedRelayListPolicy.normalizedString) == key
      }
    }
    // Connects when needed. A relay waiting to reconnect keeps its own
    // schedule, and the request is sent if it opens before the deadline.
    bootstrapRelays(relay: relayURL.absoluteString)
    guard !Task.isCancelled, let relay = connection() else {
      return EmbeddedEventLookup.QueryResult(
        events: [], sourceOutcomes: [Task.isCancelled ? .cancelled : .failed])
    }

    let subscriptionID = UUID().uuidString
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        relay.subscribeProfileSearch(
          query: ProfileSearchRelayQuery(
            mode: .publicKey(author), limit: 1, kinds: ProfileHeadLoader.kinds),
          subscriptionID: subscriptionID,
          timeout: EmbeddedEventLookup.requestTimeout
        ) { events, outcome in
          continuation.resume(
            returning: EmbeddedEventLookup.QueryResult(events: events, sourceOutcomes: [outcome]))
        }
      }
    } onCancel: {
      Task { @MainActor in relay.cancelProfileSearch(subscriptionID: subscriptionID) }
    }
  }
}
