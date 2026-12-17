// a

import Foundation
import NostrKit

/// Collects every event the app's relay connections receive and writes them to
/// the event store in batches, off the main thread.
///
/// `submit` only appends to a buffer, so the relay's main-queue parsing does
/// not wait for signatures or the database. A batch is written when it holds
/// `batchSize` events or `flushDelay` after its first event, whichever comes
/// first. Ids seen recently are skipped at once, because the same event
/// usually arrives from several relays; the store also skips ids it already
/// has before verifying anything.
final class RelayEventIngester: @unchecked Sendable {
  static let shared = RelayEventIngester(store: .shared)

  static let batchSize = 200
  static let flushDelay: TimeInterval = 0.3
  private static let recentLimit = 5_000

  private let store: NostrEventStore
  private let queue = DispatchQueue(label: "relay.event.ingester", qos: .utility)
  private let lock = NSLock()
  private var pending: [Event] = []
  private var recentIDs = Set<String>()
  private var recentOrder: [String] = []
  private var isFlushScheduled = false

  init(store: NostrEventStore) {
    self.store = store
  }

  func submit(_ event: Event) {
    lock.lock()
    guard recentIDs.insert(event.id).inserted else {
      lock.unlock()
      return
    }
    recentOrder.append(event.id)
    // Trimmed in halves, so the list is not shifted on every event.
    if recentOrder.count >= Self.recentLimit * 2 {
      recentOrder.prefix(Self.recentLimit).forEach { recentIDs.remove($0) }
      recentOrder.removeFirst(Self.recentLimit)
    }
    pending.append(event)
    let isFull = pending.count >= Self.batchSize
    let needsSchedule = !isFull && !isFlushScheduled
    if needsSchedule { isFlushScheduled = true }
    lock.unlock()

    if isFull {
      queue.async { self.flush() }
    } else if needsSchedule {
      queue.asyncAfter(deadline: .now() + Self.flushDelay) { self.flush() }
    }
  }

  /// Writes whatever is waiting now. Returns once the store has it, which is
  /// what tests and a scene going to the background need.
  func flushNow() async {
    let batch = takePending()
    guard !batch.isEmpty else { return }
    _ = try? await store.insert(batch)
  }

  private func takePending() -> [Event] {
    lock.lock()
    let batch = pending
    pending.removeAll(keepingCapacity: true)
    isFlushScheduled = false
    lock.unlock()
    return batch
  }

  private func flush() {
    let batch = takePending()
    guard !batch.isEmpty else { return }
    let store = store
    Task.detached(priority: .utility) {
      do {
        try await store.insert(batch)
      } catch {
        print("[EventStore] Could not store \(batch.count) relay events: \(error)")
      }
    }
  }
}
