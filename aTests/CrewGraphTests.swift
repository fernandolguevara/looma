import Foundation
import SwiftData
import SwiftUI
import XCTest

@testable import a

final class CrewGraphTests: XCTestCase {
  private func crewContainer(url: URL? = nil, legacy: Bool = false) throws -> ModelContainer {
    var types: [any PersistentModel.Type] = [RContactList.self, RUserProfile.self]
    if !legacy { types.append(RCrewSnapshot.self) }
    let schema = Schema(types)
    let configuration = url.map { ModelConfiguration(schema: schema, url: $0) }
      ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelContainer(for: schema, configurations: [configuration])
  }

  private actor CrewRelayStub {
    var batches: [[String]] = []
    var missing = Set<String>()
    /// Lists that arrive but are not confirmed: a relay in their plan did
    /// not answer, so they are stored without being marked checked.
    var unconfirmed = Set<String>()
    var date = Date(timeIntervalSince1970: 1_800_000_000)

    func reset(missing: Set<String> = [], unconfirmed: Set<String> = [], date: Date) {
      batches = []
      self.missing = missing
      self.unconfirmed = unconfirmed
      self.date = date
    }

    func refresh(_ authors: [String], in container: ModelContainer) throws -> Set<String> {
      batches.append(authors)
      let completed = Set(authors).subtracting(missing).subtracting(unconfirmed)
      let context = ModelContext(container)
      let existing = try context.fetch(FetchDescriptor<RContactList>(
        predicate: #Predicate { authors.contains($0.publicKey) }
      ))
      let stored = Dictionary(uniqueKeysWithValues: existing.map { ($0.publicKey, $0) })
      for author in completed {
        let list = stored[author] ?? RContactList(publicKey: author)
        if stored[author] == nil {
          context.insert(list)
          list.followingEventID = "version-\(author)"
          list.followingPublicKeys = ["0001", "owner", "single-\(author)"]
          if ["0001", "0501", "2000"].contains(author) {
            list.followingPublicKeys += ["trusted", "TRUSTED"]
          }
        }
        list.followingRefreshedAt = date
      }
      for author in Set(authors).intersection(unconfirmed) where stored[author] == nil {
        let list = RContactList(publicKey: author)
        context.insert(list)
        list.followingEventID = "version-\(author)"
        list.followingPublicKeys = ["0001", "owner", "trusted"]
      }
      try context.save()
      return completed
    }
  }

  func testCrewGraphRanksAListThatArrivedButIsNotConfirmedYet() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let store = CrewGraphStore(container: container) { keys, _, container, _ in try await relay.refresh(keys, in: container) }
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let now = await relay.date
    await relay.reset(unconfirmed: ["0501"], date: now)

    let result = try await store.resolve(request, previous: nil, force: false, now: { now }) { _ in }
    let saved = try XCTUnwrap(result)

    // 0501's list counts for the ranking at once (trusted: 0001 and 0501)...
    XCTAssertEqual(saved.sources.count, 2)
    XCTAssertEqual(saved.entries, [.init(publicKey: "trusted", sharedCount: 2)])
    // ...but stays pending, unchecked, until every relay in its plan answers.
    XCTAssertEqual(saved.pending, ["0501"])
    XCTAssertNil(saved.sources["0501"]?.checked)
    XCTAssertNotNil(saved.schedule?.nextRetryAt)
  }

  func testCrewGraphBatchesEverySourceAndReusesFreshRanking() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let store = CrewGraphStore(container: container) { keys, _, container, _ in try await relay.refresh(keys, in: container) }
    let keys = Set((1...2000).map { String(format: "%04d", $0) })
    let request = CrewRequest(owner: "owner", following: keys, relayAddresses: [], online: true)
    let now = await relay.date
    let result = try await store.resolve(request, previous: nil, force: false, now: { now }) { _ in }
    let saved = try XCTUnwrap(result)
    let batches = await relay.batches
    XCTAssertEqual(batches.count, 25)
    XCTAssertEqual(batches.flatMap { $0 }, keys.sorted())
    XCTAssertEqual(saved.sources.count, 2000)
    XCTAssertEqual(saved.entries, [.init(publicKey: "trusted", sharedCount: 3)])
    XCTAssertTrue(saved.pending.isEmpty)
    let later = now.addingTimeInterval(100)
    await relay.reset(date: later)
    let cached = try await store.resolve(request, previous: saved, force: false, now: { later }) { _ in }
    XCTAssertEqual(cached, saved)
    let calls = await relay.batches
    XCTAssertTrue(calls.isEmpty)
  }

  func testCrewGraphPartialRetryExpiryAndForcedRefresh() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let store = CrewGraphStore(container: container) { keys, _, container, _ in try await relay.refresh(keys, in: container) }
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let now = await relay.date
    await relay.reset(missing: ["0501"], date: now)
    let partial = try await store.resolve(request, previous: nil, force: false, now: { now }) { _ in }
    XCTAssertEqual(partial?.pending, ["0501"])
    XCTAssertEqual(partial?.entries, [])
    let retry = now.addingTimeInterval(60)
    await relay.reset(date: retry)
    let early = try await store.resolve(request, previous: partial, force: false, now: { now }) { _ in }
    XCTAssertEqual(early, partial)
    let full = try await store.resolve(request, previous: partial, force: false, now: { retry }) { _ in }
    let retried = await relay.batches
    XCTAssertEqual(retried, [["0501"]])
    XCTAssertEqual(full?.entries.first?.sharedCount, 2)
    let expiry = retry.addingTimeInterval(CrewSnapshot.freshness)
    await relay.reset(date: expiry)
    let checked = try await store.resolve(request, previous: full, force: false, now: { expiry }) { _ in }
    XCTAssertEqual(checked?.calculatedAt, retry)
    XCTAssertEqual(checked?.sources["0501"]?.checked, expiry)
    let manual = expiry.addingTimeInterval(30)
    await relay.reset(date: manual)
    let forced = try await store.resolve(request, previous: checked, force: true, now: { manual }) { _ in }
    let forcedBatches = await relay.batches
    XCTAssertEqual(forcedBatches, [["0001", "0501"]])
    XCTAssertEqual(forced?.calculatedAt, manual)
    await relay.reset(missing: request.following, date: manual)
    _ = try await store.resolve(request, previous: forced, force: true, now: { manual }) { _ in }
    let restored = try await store.load(request)
    XCTAssertEqual(restored?.entries, forced?.entries)
    XCTAssertEqual(restored?.calculatedAt, forced?.calculatedAt)
    XCTAssertEqual(restored?.schedule?.failed, true)
    XCTAssertEqual(restored?.schedule?.nextRetryAt, manual.addingTimeInterval(60))
    XCTAssertNil(restored?.schedule?.nextRefreshAt)
  }

  func testCrewRegularExpiryDoesNotResetPendingRetry() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    await relay.reset(date: now.addingTimeInterval(30 - CrewSnapshot.freshness))
    _ = try await relay.refresh(["0001"], in: container)
    let store = CrewGraphStore(container: container) { keys, _, container, _ in try await relay.refresh(keys, in: container) }
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    await relay.reset(missing: ["0501"], date: now)
    let saved = try await store.resolve(request, previous: nil, force: false, now: { now }) { _ in }
    let expiry = now.addingTimeInterval(30)
    XCTAssertEqual(saved?.schedule?.nextCheck, expiry)
    await relay.reset(date: expiry)
    let result = try await store.resolve(request, previous: saved, force: false, now: { expiry }) { _ in }
    let calls = await relay.batches
    XCTAssertEqual(calls, [["0001"]])
    XCTAssertEqual(result?.pending, ["0501"])
    XCTAssertEqual(result?.schedule?.nextCheck, now.addingTimeInterval(60))
    XCTAssertEqual(result?.schedule?.retryDelay, 60)
  }

  @MainActor
  func testCrewSwitchAndRelaunchRespectSavedDeadlines() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    let a = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let b = CrewRequest(owner: "other", following: ["2000"], relayAddresses: [], online: true)
    func coordinator(at date: Date) -> CrewGraphCoordinator {
      CrewGraphCoordinator(container: container, now: { date }) { keys, _, container, _ in
        try await relay.refresh(keys, in: container)
      }
    }
    await relay.reset(missing: ["0501"], date: now)
    let graph = coordinator(at: now)
    graph.select(a)
    await graph.job?.value
    let saved = try XCTUnwrap(graph.snapshot)
    XCTAssertEqual(saved.schedule?.nextRefreshAt, now.addingTimeInterval(CrewSnapshot.freshness))
    XCTAssertEqual(saved.schedule?.nextRetryAt, now.addingTimeInterval(60))
    graph.select(b)
    await graph.job?.value
    XCTAssertNil(graph.snapshot?.schedule?.nextRetryAt)
    graph.select(a)
    XCTAssertNil(graph.progress)
    await graph.job?.value
    XCTAssertEqual(graph.snapshot, saved)
    graph.resume()
    XCTAssertNil(graph.job)
    graph.select(nil)
    let firstCalls = await relay.batches
    XCTAssertEqual(firstCalls, [["0001", "0501"], ["2000"]])

    let retry = now.addingTimeInterval(60)
    await relay.reset(missing: ["0501"], date: retry)
    let relaunched = coordinator(at: retry)
    relaunched.select(a)
    await relaunched.job?.value
    let attempts = await relay.batches
    XCTAssertEqual(attempts, [["0501"]])
    XCTAssertEqual(relaunched.snapshot?.schedule?.nextRetryAt, retry.addingTimeInterval(120))
    XCTAssertEqual(relaunched.snapshot?.calculatedAt, saved.calculatedAt)
    relaunched.select(nil)

    let early = coordinator(at: retry.addingTimeInterval(90))
    await relay.reset(date: retry.addingTimeInterval(90))
    early.select(a)
    await early.job?.value
    let skipped = await relay.batches
    XCTAssertTrue(skipped.isEmpty)
    early.recalculate()
    await early.job?.value
    let manual = await relay.batches
    XCTAssertEqual(manual, [["0001", "0501"]])
    XCTAssertNil(early.snapshot?.schedule?.nextRetryAt)
    early.select(nil)
  }

  @MainActor
  func testCrewFailedFirstPassPersistsRetryWithoutCalculation() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    let request = CrewRequest(owner: "owner", following: ["0001"], relayAddresses: [], online: true)
    await relay.reset(missing: request.following, date: now)
    let graph = CrewGraphCoordinator(container: container, now: { now }) { keys, _, container, _ in
      try await relay.refresh(keys, in: container)
    }
    for _ in 0..<2 {
      graph.select(request)
      await graph.job?.value
      XCTAssertTrue(graph.failed)
      XCTAssertNil(graph.snapshot)
      graph.select(nil)
    }
    let attempts = await relay.batches
    XCTAssertEqual(attempts, [["0001"]])
  }

  func testCrewGraphMigratesReopensAndIsolatesAccounts() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    // SwiftData can retain SQLite handles after the test returns. Let the system clean tmp.
    let url = directory.appendingPathComponent("crew.store")
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: false)
    let other = CrewRequest(owner: "other", following: request.following, relayAddresses: [], online: false)
    let relay = CrewRelayStub()
    let checked = await relay.date
    do {
      let old = try crewContainer(url: url, legacy: true)
      _ = try await relay.refresh(Array(request.following), in: old)
    }
    do {
      let store = CrewGraphStore(container: try crewContainer(url: url))
      let result = try await store.resolve(request, previous: nil, force: false, now: { checked }) { _ in }
      XCTAssertEqual(result?.entries.first?.publicKey, "trusted")
      let empty = try await store.load(other)
      XCTAssertNil(empty)
      _ = try await store.resolve(other, previous: nil, force: false, now: { checked }) { _ in }
    }
    let reopened = try crewContainer(url: url)
    let store = CrewGraphStore(container: reopened)
    let saved = try await store.load(request)
    XCTAssertEqual(saved?.entries.first?.sharedCount, 2)
    XCTAssertEqual(saved?.schedule?.nextRefreshAt, checked.addingTimeInterval(CrewSnapshot.freshness))
    let context = ModelContext(reopened)
    let list = try XCTUnwrap(context.fetch(FetchDescriptor<RContactList>()).first)
    list.followingEventID = "new"
    list.followingPublicKeys = []
    try context.save()
    let changed = try await store.resolve(request, previous: saved, force: false, now: { checked }) { _ in }
    XCTAssertEqual(changed?.entries, [])
    let unfollowed = CrewRequest(owner: "owner", following: ["0001"], relayAddresses: [], online: false)
    let invalidated = try await store.load(unfollowed)
    XCTAssertNil(invalidated)
    let untouched = try await store.load(other)
    XCTAssertEqual(untouched?.entries.first?.sharedCount, 2)
    try await store.remove(owner: other.owner)
    let removed = try await store.load(other)
    XCTAssertNil(removed)
  }

  @MainActor
  func testCrewCoordinatorCoalescesManualWorkAndCancelsAnOldAccount() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    await relay.reset(date: Date())
    let graph = CrewGraphCoordinator(container: container, refresh: { keys, _, container, _ in try await relay.refresh(keys, in: container) })
    let a = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let b = CrewRequest(owner: "other", following: ["2000"], relayAddresses: [], online: true)
    graph.select(a)
    graph.select(a)
    await graph.job?.value
    XCTAssertEqual(graph.snapshot?.entries.first?.sharedCount, 2)
    graph.recalculate()
    graph.recalculate()
    await graph.job?.value
    let calls = await relay.batches
    XCTAssertEqual(calls.count, 2)
    let saved = graph.snapshot
    graph.recalculate()
    let obsolete = graph.job
    graph.select(b)
    XCTAssertNil(graph.snapshot)
    await obsolete?.value
    await graph.job?.value
    XCTAssertEqual(graph.snapshot?.entries, [])
    XCTAssertEqual(graph.snapshot?.sources.count, 1)
    graph.select(a)
    await graph.job?.value
    XCTAssertEqual(graph.snapshot, saved)
    XCTAssertNil(graph.progress)
    graph.select(nil)
    XCTAssertNil(graph.snapshot)
  }

  func testCrewRankingUsesGlobalVotesAfterTheLastBatch() {
    let candidates = (0..<180).map { String(format: "key-%03d", $0) }
    var ranking = CircleOfTrustPolicy.Ranking(owner: "owner", following: ["friend"])
    ranking.count(candidates + ["owner", "friend"])
    ranking.count(candidates.reversed() + ["owner", "friend"])
    ranking.count(["key-179", "key-179", "friend"])
    XCTAssertEqual(ranking.entries.count, 150)
    XCTAssertEqual(ranking.entries.first, .init(publicKey: "key-179", sharedCount: 3))
    XCTAssertEqual(ranking.entries.last?.publicKey, "key-148")
  }

  func testCrewGraphNormalizesFollowsWithoutTheOwner() {
    let owner = String(repeating: "0", count: 64)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)

    XCTAssertEqual(
      CrewGraphPolicy.normalizedKeys([alice.uppercased(), bob, alice, owner], excluding: owner),
      [alice, bob]
    )
  }

  func testCircleOfTrustKeepsAccountsSeveralFollowsAgreeOnMostSharedFirst() {
    let owner = String(repeating: "0", count: 64)
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)
    let carol = String(repeating: "c", count: 64)
    let dave = String(repeating: "d", count: 64)
    let erin = String(repeating: "e", count: 64)
    let frank = String(repeating: "f", count: 64)

    let trusted = CircleOfTrustPolicy.trustedAccounts(
      sources: [alice, bob, carol],
      followingByAuthor: [
        // A list repeating an account still vouches for it once.
        alice: [owner, bob, dave, dave, erin, frank.uppercased()],
        bob: [dave, erin],
        carol: [dave, frank],
      ],
      excluding: [alice, bob, carol],
      ownerPublicKey: owner
    )

    // dave: 3 sources; erin, frank: 2; the owner and direct follows never count.
    XCTAssertEqual(trusted, [dave, erin, frank])
  }

  func testCircleOfTrustNeedsAtLeastTwoSourcesAndIsCapped() {
    let owner = String(repeating: "0", count: 64)
    let sources = ["1", "2"].map { String(repeating: $0, count: 64) }
    let shared = (0..<(CircleOfTrustPolicy.maximumTrustedAccounts + 10)).map {
      String(format: "%064x", $0 + 100)
    }
    let single = String(repeating: "9", count: 64)

    let trusted = CircleOfTrustPolicy.trustedAccounts(
      sources: sources,
      followingByAuthor: [sources[0]: shared + [single], sources[1]: shared],
      excluding: Set(sources),
      ownerPublicKey: owner
    )

    XCTAssertEqual(CircleOfTrustPolicy.minimumSharedFollows, 2)
    XCTAssertEqual(trusted.count, CircleOfTrustPolicy.maximumTrustedAccounts)
    XCTAssertFalse(trusted.contains(single))
    XCTAssertEqual(trusted, Array(shared.sorted().prefix(CircleOfTrustPolicy.maximumTrustedAccounts)))
  }

  // MARK: Relay list discovery

  private func relayList(_ author: String) -> PublishedRelayListEvent {
    PublishedRelayListEvent(
      eventID: "list-\(author)", publicKey: author, kind: PublishedRelayListPolicy.outboxKind,
      createdAt: Date(timeIntervalSince1970: 1_800_000_000), tags: []
    )
  }

  func testDiscoveryCountsEveryAuthorWhenOneRelayCompletes() {
    let found = AuthorOutboxFeed.discoveredAuthors(
      results: [(didComplete: true, events: []), (didComplete: false, events: [])],
      expected: ["a", "b"]
    )
    XCTAssertEqual(found, ["a", "b"])
  }

  func testDiscoveryCountsAnAuthorWhoseListArrivedFromATimedOutRelay() {
    let found = AuthorOutboxFeed.discoveredAuthors(
      results: [(didComplete: false, events: [relayList("A")]), (didComplete: false, events: [])],
      expected: ["a", "b"]
    )
    XCTAssertEqual(found, ["a"])
  }

  func testDiscoveryLeavesAuthorsUnresolvedWhenNoRelayCompletes() {
    let found = AuthorOutboxFeed.discoveredAuthors(
      results: [(didComplete: false, events: []), (didComplete: false, events: [])],
      expected: ["a", "b"]
    )
    XCTAssertTrue(found.isEmpty)
  }

  // MARK: Validation and coverage

  @MainActor
  func testCrewSourceChangeValidatesSilentlyWithoutRelays() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let graph = CrewGraphCoordinator(container: container, now: { now }) { keys, _, container, _ in
      try await relay.refresh(keys, in: container)
    }
    graph.select(request)
    await graph.job?.value
    XCTAssertEqual(graph.snapshot?.entries.first?.publicKey, "trusted")
    await relay.reset(date: now)

    let context = ModelContext(container)
    let list = try XCTUnwrap(context.fetch(FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == "0501" }
    )).first)
    list.followingEventID = "changed"
    list.followingPublicKeys = []
    try context.save()
    graph.sourceChanged("0501")
    graph.sourceChanged("0001")
    XCTAssertNil(graph.progress)
    await graph.job?.value
    await graph.job?.value

    let calls = await relay.batches
    XCTAssertTrue(calls.isEmpty)
    XCTAssertNil(graph.progress)
    XCTAssertEqual(graph.snapshot?.entries, [])
    XCTAssertTrue(graph.snapshot?.pending.isEmpty ?? false)
    graph.select(nil)
  }

  func testManualRecalculateRescoresAfterCoverageDrops() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let store = CrewGraphStore(container: container) { keys, _, container, _ in try await relay.refresh(keys, in: container) }
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let now = await relay.date
    let first = try await store.resolve(request, previous: nil, force: false, now: { now }) { _ in }
    let saved = try XCTUnwrap(first)
    XCTAssertEqual(saved.entries.first?.sharedCount, 2)

    let context = ModelContext(container)
    for list in try context.fetch(FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == "0501" }
    )) {
      context.delete(list)
    }
    try context.save()
    let later = now.addingTimeInterval(60)
    await relay.reset(missing: ["0501"], date: later)

    let automatic = try await store.resolve(request, previous: saved, force: false, now: { later }) { _ in }
    XCTAssertEqual(automatic?.entries, saved.entries)
    let manual = try await store.resolve(request, previous: automatic, force: true, now: { later }) { _ in }
    XCTAssertEqual(manual?.entries, [])
    XCTAssertEqual(manual?.calculatedAt, later)
  }

  private actor ProgressLog {
    var values: [Int] = []
    func record(_ value: Int) { values.append(value) }
  }

  func testCrewProgressCountsEachSettledListWithinABatch() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    let keys = (1...100).map { String(format: "%04d", $0) }
    // The first ten are fresh and count as checked without a request.
    _ = try await relay.refresh(Array(keys.prefix(10)), in: container)
    let store = CrewGraphStore(container: container) { authors, _, container, report in
      for index in authors.indices { await report(.settled(index + 1)) }
      return try await relay.refresh(authors, in: container)
    }
    let request = CrewRequest(owner: "owner", following: Set(keys), relayAddresses: [], online: true)
    let log = ProgressLog()
    _ = try await store.resolve(request, previous: nil, force: false, now: { now }) { progress in
      if case .checked(let checked) = progress { await log.record(checked) }
    }
    let values = await log.values
    XCTAssertEqual(values.first, 10)
    XCTAssertEqual(values, values.sorted())
    XCTAssertEqual(Set(values), Set(10...100))
    XCTAssertEqual(values.last, 100)
  }

  @MainActor
  private final class ObservedPass {
    var state: JobState?
    var stepDuringRead: String?
    var doneDuringRead: Int?
    var unansweredDuringRead: Int?

    func captureRead() {
      stepDuringRead = state?.step
      doneDuringRead = state?.done
      unansweredDuringRead = state?.unansweredSourceCount
    }
  }

  @MainActor
  func testCrewPassReportsWhatItIsDoing() async throws {
    let container = try crewContainer()
    let relay = CrewRelayStub()
    let now = await relay.date
    await relay.reset(missing: ["0501"], date: now)
    let observed = ObservedPass()
    let store = CrewGraphStore(container: container) { authors, _, container, report in
      await report(.relay(URL(string: "wss://slow.example.com")!, .timedOut))
      await report(.settled(authors.count))
      await MainActor.run { observed.captureRead() }
      return try await relay.refresh(authors, in: container)
    }
    let request = CrewRequest(owner: "owner", following: ["0001", "0501"], relayAddresses: [], online: true)
    let pass = CrewGraphRefreshJob(
      request: request, previous: nil, force: false, validateOnly: false, store: store, now: { now }
    )

    let result = await JobRunner().run(pass) { observed.state = $0 }

    XCTAssertNotNil(try result.get())
    // While reading: the real count and the relay that did not answer.
    XCTAssertEqual(observed.stepDuringRead, CrewGraphRefreshJob.Step.readingFollowLists.rawValue)
    XCTAssertEqual(observed.doneDuringRead, 2)
    XCTAssertEqual(observed.unansweredDuringRead, 1)
    // Then ranking, and an incomplete pass because one list is still pending.
    XCTAssertEqual(observed.state?.step, CrewGraphRefreshJob.Step.ranking.rawValue)
    XCTAssertEqual(observed.state?.done, 2)
    XCTAssertEqual(observed.state?.total, 2)
    XCTAssertEqual(observed.state?.outcome, .incomplete)
  }
}
