// a

import Foundation
import Observation

// MARK: - Source outcomes

/// How one source (a relay, a store) ended a request.
enum SourceOutcome: String, Sendable, Codable, Equatable {
  /// It finished its answer (EOSE).
  case answered
  /// It refused the request (CLOSED), for example because it requires AUTH.
  case refused
  /// The connection failed before it finished.
  case failed
  /// It had not finished when the watchdog fired.
  case timedOut
  /// A recent failure put this route on a short retry pause.
  case deferred
  /// Nobody needed the answer any more, so the request was stopped.
  case cancelled
}

/// The result of looking for one thing in several sources.
///
/// "Not found" is a claim about every source that was asked: each one
/// finished its answer without the thing. A timeout or a failure is never
/// "not found", because the thing may be on the source that did not answer.
enum LookupResult<Value> {
  case found(Value)
  /// Every source that was asked answered without it.
  case notFound
  /// At least one source did not answer, or none could be asked.
  case couldNotLoad

  init(_ value: Value?, sourceOutcomes: [SourceOutcome]) {
    if let value {
      self = .found(value)
    } else if !sourceOutcomes.isEmpty, sourceOutcomes.allSatisfy({ $0 == .answered }) {
      self = .notFound
    } else {
      self = .couldNotLoad
    }
  }

  var value: Value? {
    if case .found(let value) = self { return value }
    return nil
  }
}

extension LookupResult: Equatable where Value: Equatable {}

// MARK: - Jobs

/// A job's stable identity. Two requests with the same key share one run.
struct JobKey: Hashable, Sendable, Codable, CustomStringConvertible {
  let rawValue: String

  init(_ rawValue: String) {
    self.rawValue = rawValue
  }

  var description: String { rawValue }
}

/// How a job ended.
enum JobOutcome: String, Sendable, Codable, Equatable {
  /// Every step finished and every source answered.
  case complete
  /// The job finished, but some source did not answer, so the result may be
  /// missing something.
  case incomplete
  /// The job could not do its work.
  case failed
  /// Nobody needed the result any more.
  case cancelled
}

/// What a running job reports. The UI, logs and tests read the same events;
/// progress text is built from them and never estimated.
enum JobEvent: Sendable, Equatable {
  /// A step started, for example "Reading follow lists".
  case stepStarted(String)
  /// `done` of `total` units of the current step are finished.
  case progress(done: Int, total: Int)
  /// A source ended its part of the current step.
  case source(String, SourceOutcome)
  case finished(JobOutcome)
}

/// The observable state of one run, built only from its events.
@MainActor
@Observable
final class JobState {
  let key: JobKey
  private(set) var step: String?
  private(set) var done = 0
  private(set) var total = 0
  private(set) var sourceOutcomes: [String: SourceOutcome] = [:]
  private(set) var outcome: JobOutcome?

  init(key: JobKey) {
    self.key = key
  }

  var isRunning: Bool { outcome == nil }

  /// Sources of the current step that ended without answering: they timed
  /// out, failed or refused. A source that was cancelled is not counted.
  var unansweredSourceCount: Int {
    sourceOutcomes.values.filter { $0 != .answered && $0 != .cancelled }.count
  }

  func apply(_ event: JobEvent) {
    switch event {
    case .stepStarted(let step):
      self.step = step
      done = 0
      total = 0
      sourceOutcomes = [:]
    case .progress(let done, let total):
      self.done = done
      self.total = total
    case .source(let source, let outcome):
      sourceOutcomes[source] = outcome
    case .finished(let outcome):
      self.outcome = outcome
    }
  }
}

/// What a job uses to report while it runs.
@MainActor
final class JobContext {
  let state: JobState

  fileprivate init(state: JobState) {
    self.state = state
  }

  func report(_ event: JobEvent) {
    state.apply(event)
  }
}

/// A unit of work the app runs on behalf of a screen: a lookup, a refresh, a
/// graph walk. It reads the device first and the network second, and reports
/// what it does as `JobEvent`s.
@MainActor
protocol Job {
  associatedtype Output
  var key: JobKey { get }
  /// Runs the job. It checks `Task.isCancelled` between steps, because a
  /// cancelled run means no screen needs its result any more.
  func run(_ context: JobContext) async -> Output
}

/// Runs jobs and shares each run between every caller that asks for the same
/// key while it runs.
///
/// A run is cancelled when the last caller waiting for it is cancelled, for
/// example when the last screen that showed it goes away. A caller that is
/// cancelled while others still wait gets the shared result when it is ready.
/// A finished run is forgotten: asking again runs the job again, which is how
/// a retry works. Results worth keeping belong in the caches and stores the
/// job writes to, not here.
@MainActor
final class JobRunner {
  static let shared = JobRunner()

  /// One run and the callers waiting for it.
  @MainActor
  private final class Run<Output> {
    let state: JobState
    var task: Task<Void, Never>?
    var output: Output?
    var continuations: [CheckedContinuation<Output, Never>] = []
    var waiters = 0
    /// Removes the run from the runner once nobody waits for it, so the next
    /// caller starts a new run instead of joining a cancelled one.
    var detach: (@MainActor () -> Void)?

    init(state: JobState) {
      self.state = state
    }

    func wait(_ continuation: CheckedContinuation<Output, Never>) {
      if let output {
        continuation.resume(returning: output)
      } else {
        continuations.append(continuation)
      }
    }

    func finish(with output: Output) {
      self.output = output
      detach = nil
      let waiting = continuations
      continuations.removeAll()
      waiting.forEach { $0.resume(returning: output) }
    }

    func releaseWaiter() {
      waiters -= 1
      if waiters <= 0, output == nil {
        detach?()
        detach = nil
        task?.cancel()
      }
    }
  }

  private var runs: [JobKey: AnyObject] = [:]
  private var states: [JobKey: JobState] = [:]

  /// The state of the run for `key`, while it runs.
  func state(for key: JobKey) -> JobState? {
    states[key]
  }

  func run<J: Job>(_ job: J) async -> J.Output {
    await run(job, observing: { _ in })
  }

  /// Runs `job` and hands its state to `observing` before waiting, so a
  /// screen can show the run's progress while it runs.
  func run<J: Job>(_ job: J, observing: (JobState) -> Void) async -> J.Output {
    let run = sharedRun(for: job)
    observing(run.state)
    run.waiters += 1
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        run.wait(continuation)
      }
    } onCancel: {
      Task { @MainActor in
        run.releaseWaiter()
      }
    }
  }

  private func sharedRun<J: Job>(for job: J) -> Run<J.Output> {
    if let existing = runs[job.key] as? Run<J.Output> {
      return existing
    }

    let key = job.key
    let state = JobState(key: key)
    let run = Run<J.Output>(state: state)
    let context = JobContext(state: state)
    runs[key] = run
    states[key] = state
    run.detach = { [weak self, weak run] in
      guard let self, let run, self.runs[key] === run else { return }
      self.runs[key] = nil
      self.states[key] = nil
    }
    run.task = Task { @MainActor [weak self] in
      let output = await job.run(context)
      if state.outcome == nil {
        state.apply(.finished(Task.isCancelled ? .cancelled : .complete))
      }
      if let self, self.runs[key] === run {
        self.runs[key] = nil
        self.states[key] = nil
      }
      run.finish(with: output)
    }
    return run
  }
}
