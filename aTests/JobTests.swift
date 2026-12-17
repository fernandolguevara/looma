import Foundation
import NostrKit
import XCTest

@testable import a

final class JobTests: XCTestCase {
  // MARK: Lookup results

  func testNotFoundOnlyWhenEverySourceAnswered() {
    XCTAssertEqual(LookupResult<Int>(7, sourceOutcomes: [.timedOut]), .found(7))
    XCTAssertEqual(LookupResult<Int>(nil, sourceOutcomes: [.answered, .answered]), .notFound)
    XCTAssertEqual(LookupResult<Int>(nil, sourceOutcomes: [.answered, .timedOut]), .couldNotLoad)
    XCTAssertEqual(LookupResult<Int>(nil, sourceOutcomes: [.answered, .refused]), .couldNotLoad)
    XCTAssertEqual(LookupResult<Int>(nil, sourceOutcomes: [.failed]), .couldNotLoad)
    // Nobody was asked, so nothing can be claimed about the thing.
    XCTAssertEqual(LookupResult<Int>(nil, sourceOutcomes: []), .couldNotLoad)
  }

  // MARK: Runner

  @MainActor
  func testCallersOfTheSameKeyShareOneRun() async {
    let runner = JobRunner()
    let counter = RunCounter()
    let gate = Gate()
    let job = GatedJob(key: JobKey("shared"), counter: counter, gate: gate)

    let first = Task { await runner.run(job) }
    let second = Task { await runner.run(job) }
    while counter.runs == 0 { await Task.yield() }
    for _ in 0..<10 { await Task.yield() }
    gate.open()

    let firstOutput = await first.value
    let secondOutput = await second.value
    XCTAssertEqual(firstOutput, 1)
    XCTAssertEqual(secondOutput, 1)
    XCTAssertEqual(counter.runs, 1)
  }

  @MainActor
  func testAFinishedRunIsForgottenSoAskingAgainRetries() async {
    let runner = JobRunner()
    let counter = RunCounter()
    let gate = Gate()
    gate.open()
    let job = GatedJob(key: JobKey("retry"), counter: counter, gate: gate)

    let firstOutput = await runner.run(job)
    XCTAssertNil(runner.state(for: job.key))
    let secondOutput = await runner.run(job)

    XCTAssertEqual(firstOutput, 1)
    XCTAssertEqual(secondOutput, 2)
  }

  @MainActor
  func testCancellingTheLastCallerCancelsTheRun() async {
    let runner = JobRunner()
    let key = JobKey("until-cancelled")
    let caller = Task { await runner.run(StoppableJob(key: key, waitsUntilCancelled: true)) }
    while runner.state(for: key) == nil { await Task.yield() }
    let state = runner.state(for: key)

    caller.cancel()
    let wasCancelled = await caller.value

    XCTAssertTrue(wasCancelled)
    XCTAssertEqual(state?.outcome, .cancelled)
    XCTAssertNil(runner.state(for: key))
  }

  @MainActor
  func testACallerAfterTheLastCancellationStartsANewRun() async {
    let runner = JobRunner()
    let key = JobKey("restart")
    let first = Task { await runner.run(StoppableJob(key: key, waitsUntilCancelled: true)) }
    while runner.state(for: key) == nil { await Task.yield() }

    first.cancel()
    while runner.state(for: key) != nil { await Task.yield() }
    let secondWasCancelled = await runner.run(StoppableJob(key: key, waitsUntilCancelled: false))
    let firstWasCancelled = await first.value

    XCTAssertTrue(firstWasCancelled)
    XCTAssertFalse(secondWasCancelled)
  }

  @MainActor
  func testStateIsBuiltOnlyFromReportedEvents() {
    let state = JobState(key: JobKey("state"))

    state.apply(.stepStarted("Reading follow lists"))
    state.apply(.progress(done: 318, total: 412))
    state.apply(.source("wss://a.example", .answered))
    state.apply(.source("wss://b.example", .timedOut))
    state.apply(.source("wss://c.example", .cancelled))
    XCTAssertEqual(state.step, "Reading follow lists")
    XCTAssertEqual(state.done, 318)
    XCTAssertEqual(state.total, 412)
    XCTAssertEqual(state.unansweredSourceCount, 1)
    XCTAssertTrue(state.isRunning)

    state.apply(.stepStarted("Ranking"))
    XCTAssertEqual(state.done, 0)
    XCTAssertEqual(state.unansweredSourceCount, 0)

    state.apply(.finished(.incomplete))
    XCTAssertFalse(state.isRunning)
    XCTAssertEqual(state.outcome, .incomplete)
  }

  // MARK: One-shot queries

  func testUnreachableRelayFailsInsteadOfAnswering() async {
    let result = await NostrOneShotQuery.events(
      matchingFilterJSON: "{\"ids\":[\"\(String(repeating: "a", count: 64))\"]}",
      from: URL(string: "wss://127.0.0.1:1")!,
      timeout: 10
    )

    XCTAssertEqual(result.outcome, .failed)
    XCTAssertFalse(result.didComplete)
  }

  /// The task inherits the main actor, so it cannot start before it is
  /// cancelled: the query must answer without opening a socket.
  @MainActor
  func testCancelledQueryStopsWithoutWaitingForItsTimeout() async {
    let query = Task {
      await NostrOneShotQuery.events(
        matchingFilterJSON: "{\"ids\":[\"\(String(repeating: "a", count: 64))\"]}",
        from: URL(string: "wss://127.0.0.1:1")!,
        timeout: 60
      )
    }
    query.cancel()
    let result = await query.value

    XCTAssertEqual(result.outcome, .cancelled)
    XCTAssertTrue(result.events.isEmpty)
  }
}

@MainActor
private final class RunCounter {
  var runs = 0
}

@MainActor
private final class Gate {
  private var isOpen = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    guard !isOpen else { return }
    await withCheckedContinuation { waiting.append($0) }
  }

  func open() {
    isOpen = true
    waiting.forEach { $0.resume() }
    waiting.removeAll()
  }
}

private struct GatedJob: Job {
  let key: JobKey
  let counter: RunCounter
  let gate: Gate

  func run(_ context: JobContext) async -> Int {
    counter.runs += 1
    let run = counter.runs
    context.report(.stepStarted("waiting"))
    await gate.wait()
    return run
  }
}

/// Returns whether it was cancelled; it waits for that only when asked to.
private struct StoppableJob: Job {
  let key: JobKey
  let waitsUntilCancelled: Bool

  func run(_ context: JobContext) async -> Bool {
    while waitsUntilCancelled, !Task.isCancelled {
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return Task.isCancelled
  }
}
