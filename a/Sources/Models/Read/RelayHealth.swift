// a

import Foundation
import NostrKit

/// What the last finished check of a relay found.
enum RelayHealthStatus: String, Codable, Equatable {
  case working
  case slow
  /// It refuses reads. Whether it takes posts is known only from publishing.
  case writeOnly
  case notResponding
  case accessDenied

  static let slowResponseSeconds: TimeInterval = 3

  /// The status a finished query shows, or nil when it did not finish: a
  /// cancelled or deferred check says nothing about the relay. An answer with
  /// no events is an answer.
  init?(outcome: SourceOutcome, isWriteOnly: Bool, seconds: TimeInterval) {
    switch outcome {
    case .answered: self = seconds > Self.slowResponseSeconds ? .slow : .working
    case .refused: self = isWriteOnly ? .writeOnly : .accessDenied
    case .failed, .timedOut: self = .notResponding
    case .cancelled, .deferred: return nil
    }
  }

  var countsAsSuccess: Bool {
    switch self {
    case .working, .slow, .writeOnly: return true
    case .notResponding, .accessDenied: return false
    }
  }

  var title: String {
    switch self {
    case .working: return "Working"
    case .slow: return "Slow"
    case .writeOnly: return "Write only"
    case .notResponding: return "Not responding"
    case .accessDenied: return "Access denied"
    }
  }
}

struct RelayCheck: Codable, Equatable {
  let status: RelayHealthStatus
  let date: Date
  let seconds: TimeInterval
}

/// The relay's last explicit acknowledgement of a publication.
struct RelayPublication: Codable, Equatable {
  let accepted: Bool
  let date: Date
}

struct RelayDayCount: Codable, Equatable {
  var successes = 0
  var failures = 0
}

struct RelayFailure: Codable, Equatable, Identifiable {
  enum Operation: String, Codable {
    case check = "Check"
    case publish = "Publish"
  }

  var id: String { "\(relay)|\(operation.rawValue)|\(reason)" }
  let relay: String
  let operation: Operation
  let reason: String
  var date: Date
  var count: Int
}

/// Relay checks and failures of the last seven days, bounded in size. It holds
/// no events, messages or keys.
struct RelayHealthLog: Codable, Equatable {
  struct Relay: Codable, Equatable {
    var lastCheck: RelayCheck?
    var lastPublication: RelayPublication?
    /// Finished checks per day, keyed by the day's number since 1970.
    var days: [Int: RelayDayCount] = [:]
  }

  static let retentionDays = 7
  static let maximumFailures = 200
  static let maximumReasonLength = 160

  private(set) var relays: [String: Relay] = [:]
  /// Newest first. A repeated failure is one entry with a count.
  private(set) var failures: [RelayFailure] = []

  static func key(_ address: String) -> String {
    var key = address.lowercased()
    while key.hasSuffix("/") { key.removeLast() }
    return key
  }

  func relay(_ address: String) -> Relay? { relays[Self.key(address)] }

  func counts(_ address: String, now: Date) -> RelayDayCount {
    let firstDay = Self.day(now) - Self.retentionDays + 1
    return (relay(address)?.days ?? [:]).filter { $0.key >= firstDay }.values.reduce(
      into: RelayDayCount()
    ) {
      $0.successes += $1.successes
      $0.failures += $1.failures
    }
  }

  func failures(for address: String) -> [RelayFailure] {
    let key = Self.key(address)
    return failures.filter { $0.relay == key }
  }

  /// Whether the newest evidence says posting to the relay is not working. An
  /// answered read does not undo a rejected post.
  func isFailingToPublish(_ address: String, now: Date) -> Bool {
    guard let relay = relay(address) else { return false }
    let oldest = now.addingTimeInterval(-TimeInterval(Self.retentionDays) * 86_400)
    let publication = relay.lastPublication.flatMap { $0.date >= oldest ? $0 : nil }
    if publication?.accepted == false { return true }
    guard let check = relay.lastCheck, check.date >= oldest, !check.status.countsAsSuccess
    else { return false }
    return publication.map { check.date > $0.date } ?? true
  }

  /// The failing relays, only when they leave fewer than two to post to: with
  /// two or more working, one failure does not affect the person.
  func relaysPuttingPostsAtRisk(writeRelays: [String], now: Date) -> [String] {
    let failing = writeRelays.filter { isFailingToPublish($0, now: now) }
    return writeRelays.count - failing.count < 2 ? failing : []
  }

  mutating func record(_ check: RelayCheck, for address: String, reason: String? = nil) {
    let key = Self.key(address)
    var relay = relays[key] ?? Relay()
    relay.lastCheck = check
    var count = relay.days[Self.day(check.date)] ?? RelayDayCount()
    if check.status.countsAsSuccess {
      count.successes += 1
    } else {
      count.failures += 1
    }
    relay.days[Self.day(check.date)] = count
    relays[key] = relay
    if !check.status.countsAsSuccess {
      addFailure(key, .check, reason ?? check.status.title, at: check.date)
    }
    prune(now: check.date)
  }

  mutating func recordPublication(
    accepted: Bool?, for address: String, reason: String? = nil, at date: Date
  ) {
    let key = Self.key(address)
    if let accepted {
      var relay = relays[key] ?? Relay()
      relay.lastPublication = RelayPublication(accepted: accepted, date: date)
      relays[key] = relay
    }
    if accepted != true {
      addFailure(key, .publish, reason ?? (accepted == nil ? "Didn’t confirm the event" : "Rejected"), at: date)
    }
    prune(now: date)
  }

  mutating func clearFailures() {
    failures = []
  }

  mutating func prune(now: Date) {
    let firstDay = Self.day(now) - Self.retentionDays + 1
    relays = relays.mapValues { relay in
      var relay = relay
      relay.days = relay.days.filter { $0.key >= firstDay }
      return relay
    }
    let oldest = now.addingTimeInterval(-TimeInterval(Self.retentionDays) * 86_400)
    failures = Array(failures.filter { $0.date >= oldest }.prefix(Self.maximumFailures))
  }

  private mutating func addFailure(
    _ relay: String, _ operation: RelayFailure.Operation, _ reason: String, at date: Date
  ) {
    var entry = RelayFailure(
      relay: relay, operation: operation,
      reason: String(reason.prefix(Self.maximumReasonLength)), date: date, count: 1)
    if let index = failures.firstIndex(where: { $0.id == entry.id }) {
      entry.count += failures.remove(at: index).count
    }
    failures.insert(entry, at: 0)
  }

  private static func day(_ date: Date) -> Int {
    Int((date.timeIntervalSince1970 / 86_400).rounded(.down))
  }
}

/// Owns the device's relay health log and runs the checks Relay Manager asks
/// for. Nothing runs while no screen is asking.
@MainActor
final class RelayHealthStore: ObservableObject {
  static let shared = RelayHealthStore()

  /// A screen that appears again this soon shows the last result instead of
  /// checking, and counting, once more.
  static let recheckInterval: TimeInterval = 30
  private static let timeout: TimeInterval = 10
  private static let maximumConcurrentChecks = 3
  private static let defaultsKey = "relayHealth.v1"

  struct Target: Equatable {
    let address: String
    /// Set only for relays the app already signs in to (DM inbox).
    var authPrivateKeyHex: String? = nil
  }

  @Published private(set) var log: RelayHealthLog
  @Published private(set) var checking = Set<String>()
  /// Grows with each publication a relay did not accept, so the app can check
  /// right when it matters.
  @Published private(set) var publicationProblems = 0

  private let defaults: UserDefaults
  private var resetGeneration = 0

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    var log =
      defaults.data(forKey: Self.defaultsKey)
      .flatMap { try? JSONDecoder().decode(RelayHealthLog.self, from: $0) } ?? RelayHealthLog()
    log.prune(now: .now)
    self.log = log
  }

  func isChecking(_ address: String) -> Bool {
    checking.contains(RelayHealthLog.key(address))
  }

  /// Checks `targets`, a few at a time. Cancelling the caller's task stops the
  /// open queries, and a stopped check records nothing.
  func check(_ targets: [Target], force: Bool = false) async {
    guard NetworkPathMonitor.shared.isConnected else { return }
    let due = targets.filter { target in
      let key = RelayHealthLog.key(target.address)
      guard !checking.contains(key) else { return false }
      guard !force, let last = log.relay(key)?.lastCheck else { return true }
      return Date.now.timeIntervalSince(last.date) >= Self.recheckInterval
    }
    guard !due.isEmpty else { return }

    await withTaskGroup(of: Void.self) { group in
      var pending = due.makeIterator()
      for _ in 0..<Self.maximumConcurrentChecks {
        guard let target = pending.next() else { break }
        group.addTask { await self.check(target) }
      }
      while await group.next() != nil {
        guard !Task.isCancelled, let target = pending.next() else { continue }
        group.addTask { await self.check(target) }
      }
    }
  }

  /// The answer to an event this device sent to a saved relay.
  func recordPublication(to address: String, error: Error?) {
    // Without a connection the failure is the device's, not the relay's.
    guard error == nil || NetworkPathMonitor.shared.isConnected else { return }
    log.recordPublication(
      accepted: Self.acknowledgement(for: error),
      for: address, reason: error.map(Self.reason), at: .now)
    save()
    if error != nil { publicationProblems += 1 }
  }

  func clearFailures() {
    log.clearFailures()
    save()
  }

  func reset() {
    resetGeneration += 1
    log = RelayHealthLog()
    defaults.removeObject(forKey: Self.defaultsKey)
  }

  private func check(_ target: Target) async {
    guard let url = URL(string: target.address) else { return }
    let key = RelayHealthLog.key(target.address)
    guard !Task.isCancelled, checking.insert(key).inserted else { return }
    defer { checking.remove(key) }

    let start = Date.now
    let generation = resetGeneration
    let result = await NostrOneShotQuery.events(
      matching: EventFilter(eventKinds: [.custom(1)], limit: 1),
      from: url,
      timeout: Self.timeout,
      ingestReceivedEvents: false,
      authPrivateKeyHex: target.authPrivateKeyHex
    )
    let now = Date.now
    let seconds = now.timeIntervalSince(start)
    let readRestriction = result.closedReason?.lowercased() ?? ""
    let isWriteOnly = readRestriction.contains("does not accept reqs")
      || readRestriction.contains("write-only relay")
    guard !Task.isCancelled, generation == resetGeneration, NetworkPathMonitor.shared.isConnected,
      let status = RelayHealthStatus(
        outcome: result.outcome, isWriteOnly: isWriteOnly, seconds: seconds)
    else { return }

    let reason: String? =
      switch result.outcome {
      case .timedOut: "No response in \(Int(Self.timeout)) seconds"
      case .failed: "Couldn’t connect"
      default: nil
      }
    log.record(
      RelayCheck(status: status, date: now, seconds: seconds), for: key, reason: reason)
    save()
  }

  static func acknowledgement(for error: Error?) -> Bool? {
    guard let error else { return true }
    if let publicationError = error as? NostrPublishError,
      case .relayRejected = publicationError { return false }
    return nil
  }

  private static func reason(_ error: Error) -> String {
    switch error {
    case NostrPublishError.relayRejected: return "Relay rejected the event"
    case NostrPublishError.relayTimeout: return "Didn’t confirm the event"
    case NostrPublishError.relayClosed: return "Closed the connection"
    default: return "Couldn’t connect"
    }
  }

  private func save() {
    if let data = try? JSONEncoder().encode(log) {
      defaults.set(data, forKey: Self.defaultsKey)
    }
  }
}

/// NIP-11 relay information document returned over HTTP with `Accept: application/nostr+json`.
struct NIP11RelayDocument: Codable, Equatable, Sendable {
  struct Limitation: Codable, Equatable, Sendable {
    let paymentRequired: Bool?
    let authRequired: Bool?

    enum CodingKeys: String, CodingKey {
      case paymentRequired = "payment_required"
      case authRequired = "auth_required"
    }
  }

  let name: String?
  let description: String?
  let icon: String?
  let pubkey: String?
  let supportedNips: [Int]?
  let limitation: Limitation?
  let software: String?

  enum CodingKeys: String, CodingKey {
    case name
    case description
    case icon
    case pubkey
    case supportedNips = "supported_nips"
    case limitation
    case software
  }

  var iconURL: URL? {
    guard let raw = icon?.trimmingCharacters(in: .whitespacesAndNewlines),
      let url = URL(string: raw),
      let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http"
    else { return nil }
    return url
  }

  var trimmedName: String? {
    guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    return raw
  }

  var trimmedDescription: String? {
    guard let raw = description?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    return raw
  }
}

struct RelayMetadataSnapshot: Equatable, Sendable {
  let address: String
  let document: NIP11RelayDocument?
  let latencyMilliseconds: Int?
  let isReachable: Bool
}

/// Fetches and caches NIP-11 relay info (icon, name, description, limits) and
/// HTTP round-trip latency for onboarding and Relay Manager.
@MainActor
@Observable
final class RelayMetadataStore {
  static let shared = RelayMetadataStore()

  private(set) var snapshots: [String: RelayMetadataSnapshot] = [:]
  private(set) var loadingAddresses = Set<String>()
  @ObservationIgnored private var inFlightTasks: [String: Task<Void, Never>] = [:]

  func snapshot(for address: String) -> RelayMetadataSnapshot? {
    snapshots[RelayHealthLog.key(address)]
  }

  func isLoading(_ address: String) -> Bool {
    loadingAddresses.contains(RelayHealthLog.key(address))
  }

  func loadIfNeeded(addresses: [String]) {
    let missing = addresses.filter { address in
      let key = RelayHealthLog.key(address)
      return snapshots[key] == nil && inFlightTasks[key] == nil
    }
    guard !missing.isEmpty else { return }
    for address in missing {
      refresh(address: address)
    }
  }

  func refresh(address: String) {
    let key = RelayHealthLog.key(address)
    guard !key.isEmpty, inFlightTasks[key] == nil else { return }

    loadingAddresses.insert(key)
    let task = Task { @MainActor in
      defer {
        loadingAddresses.remove(key)
        inFlightTasks[key] = nil
      }
      let result = await Self.fetch(address: address)
      snapshots[key] = result
    }
    inFlightTasks[key] = task
  }

  static func httpInfoURL(for relayAddress: String) -> URL? {
    guard var components = URLComponents(string: relayAddress.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return nil }
    switch components.scheme?.lowercased() {
    case "wss": components.scheme = "https"
    case "ws": components.scheme = "http"
    case "https", "http": break
    default: return nil
    }
    return components.url
  }

  private static func fetch(address: String) async -> RelayMetadataSnapshot {
    guard let url = httpInfoURL(for: address) else {
      return RelayMetadataSnapshot(
        address: address, document: nil, latencyMilliseconds: nil, isReachable: false
      )
    }

    var request = URLRequest(url: url)
    request.timeoutInterval = 4
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.setValue("application/nostr+json", forHTTPHeaderField: "Accept")

    let start = ContinuousClock.now
    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      let elapsed = ContinuousClock.now - start
      let ms = max(1, Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
      let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
      let isReachable = (200..<500).contains(httpStatus)
      let document = try? JSONDecoder().decode(NIP11RelayDocument.self, from: data)
      return RelayMetadataSnapshot(
        address: address,
        document: document,
        latencyMilliseconds: isReachable ? ms : nil,
        isReachable: isReachable
      )
    } catch {
      return RelayMetadataSnapshot(
        address: address,
        document: nil,
        latencyMilliseconds: nil,
        isReachable: false
      )
    }
  }
}
