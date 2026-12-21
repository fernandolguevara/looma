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
///
/// Batches are written one after another, in the order they were taken, and
/// a repost's embedded note is stored with it when its signature verifies.
/// Observers hear, on the main thread, about the events each write actually
/// added: that is how the feed learns about new rows without reading
/// SwiftData.
final class RelayEventIngester: @unchecked Sendable {
  static let shared = RelayEventIngester(store: .shared)

  static let batchSize = 200
  static let flushDelay: TimeInterval = 0.3
  private static let recentLimit = 5_000

  private let store: NostrEventStore
  private let queue = DispatchQueue(label: "relay.event.ingester", qos: .utility)
  private let lock = NSLock()
  private var pending: [NostrEventStore.Delivery] = []
  private var recentIDs = Set<String>()
  private var recentSourcedIDs = Set<String>()
  private var recentOrder: [String] = []
  private var isFlushScheduled = false
  /// The last write in the chain; each write waits for the one before it.
  private var lastWrite: Task<Void, Never>?
  private var observers: [UUID: @MainActor ([Event]) -> Void] = [:]

  init(store: NostrEventStore) {
    self.store = store
  }

  func submit(_ event: Event) {
    submit(event, from: nil)
  }

  func submit(_ event: Event, from relayURL: URL?) {
    let tracksSource = TextNoteFeedPolicy.originalPostKinds.contains(event.kind.integerValue)
      || NIP18.repostKinds.contains(event.kind.integerValue)
    let source = tracksSource ? relayURL.flatMap(NIP18.shareableRelayURL) : nil
    lock.lock()
    let isNew = recentIDs.insert(event.id).inserted
    let addsSource = source != nil && recentSourcedIDs.insert(event.id).inserted
    guard isNew || addsSource else {
      lock.unlock()
      return
    }
    if isNew { recentOrder.append(event.id) }
    // Trimmed in halves, so the list is not shifted on every event.
    if recentOrder.count >= Self.recentLimit * 2 {
      for id in recentOrder.prefix(Self.recentLimit) {
        recentIDs.remove(id)
        recentSourcedIDs.remove(id)
      }
      recentOrder.removeFirst(Self.recentLimit)
    }
    pending.append(NostrEventStore.Delivery(event: event, relayURL: source))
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

  /// Writes whatever is waiting now and returns once the store holds it and
  /// every batch taken before it. Reads that must see what the relays already
  /// delivered (the posts the new-posts counter promised) wait for this.
  func flushNow() async {
    await enqueuePendingWrite()?.value
  }

  func storeOwnReactionPage(
    _ events: [Event],
    from source: OwnReactionBackfill.Source,
    advancingTo progress: OwnReactionBackfill.Progress?
  ) async throws {
    let added = try await store.storeOwnReactionPage(events, from: source, advancingTo: progress)
    await notify(added)
  }

  /// Empties the event store, for Wipe Local Data: what was waiting is
  /// dropped, writes already taken finish first, and ids seen before can be
  /// stored again. Returns once the store is empty.
  func removeAll() async {
    let removal: Task<Void, Never> = lock.withLock {
      pending.removeAll()
      recentIDs.removeAll()
      recentSourcedIDs.removeAll()
      recentOrder.removeAll()
      isFlushScheduled = false
      let previous = lastWrite
      let store = store
      let removal = Task.detached(priority: .utility) {
        await previous?.value
        do {
          try await store.removeAll()
        } catch {
          print("[EventStore] Could not empty the store: \(error)")
        }
      }
      lastWrite = removal
      return removal
    }
    await removal.value
  }

  /// Calls `observer` on the main thread with the events each write added
  /// to the store, in the order they were written.
  @discardableResult
  func observeStoredEvents(_ observer: @escaping @MainActor ([Event]) -> Void) -> UUID {
    let id = UUID()
    lock.lock()
    observers[id] = observer
    lock.unlock()
    return id
  }

  func announceStoredEvents(_ events: [Event]) async {
    await notify(events)
  }

  func removeObserver(_ id: UUID) {
    lock.lock()
    observers.removeValue(forKey: id)
    lock.unlock()
  }

  private func flush() {
    enqueuePendingWrite()
  }

  /// Chains a write after the previous one and returns it; with nothing to
  /// write it returns the previous write, so waiting on it is still a barrier.
  @discardableResult
  private func enqueuePendingWrite() -> Task<Void, Never>? {
    lock.lock()
    defer { lock.unlock() }
    guard !pending.isEmpty else { return lastWrite }
    let batch = pending
    pending.removeAll(keepingCapacity: true)
    isFlushScheduled = false
    let previous = lastWrite
    let store = store
    let write = Task.detached(priority: .utility) { [weak self] in
      await previous?.value
      let deliveries = Self.withEmbeddedNotes(batch)
      do {
        var storedIDs = Set(try await store.insertDeliveries(deliveries))
        guard !storedIDs.isEmpty else { return }
        await self?.notify(deliveries.map(\.event).filter { storedIDs.remove($0.id) != nil })
      } catch {
        print("[EventStore] Could not store \(deliveries.count) relay events: \(error)")
      }
    }
    lastWrite = write
    return write
  }

  /// The batch plus the notes its reposts embed with a valid signature, so a
  /// reposted note is on the device even when no relay sent it on its own.
  private static func withEmbeddedNotes(_ batch: [NostrEventStore.Delivery]) -> [NostrEventStore.Delivery] {
    batch + batch.compactMap { delivery in
      let event = delivery.event
      guard NIP18.repostKinds.contains(event.kind.integerValue),
        let original = NIP18.embeddedRepostEvent(from: event)
      else { return nil }
      return NostrEventStore.Delivery(event: original)
    }
  }

  private func notify(_ events: [Event]) async {
    let observers = lock.withLock { Array(self.observers.values) }
    guard !observers.isEmpty, !events.isEmpty else { return }
    await MainActor.run {
      for observer in observers {
        observer(events)
      }
    }
  }
}
