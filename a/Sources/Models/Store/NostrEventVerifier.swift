// a

import Foundation
import NostrKit

/// Checks that an event's id is the hash of its content and that its
/// signature verifies (NIP-01), and remembers the pairs of id and signature it
/// has verified, because the same event arrives from several relays.
///
/// A remembered pair still has its id recomputed: the id commits to the
/// content, so a copy that changed anything is rejected, while the costly
/// Schnorr check runs once per event.
final class NostrEventVerifier: @unchecked Sendable {
  static let shared = NostrEventVerifier()

  private static let capacity = 20_000
  private let lock = NSLock()
  private var verified = Set<String>()
  private var order: [String] = []

  func isValid(_ event: Event) -> Bool {
    let key = event.id + event.signature
    lock.lock()
    let isKnown = verified.contains(key)
    lock.unlock()
    if isKnown {
      return NostrEventFactory.hasValidEventID(event)
    }

    guard (try? NostrEventFactory.validateEventSignature(event)) != nil else { return false }
    lock.lock()
    if verified.insert(key).inserted {
      order.append(key)
      // Trimmed in halves, so the list is not shifted on every event.
      if order.count >= Self.capacity * 2 {
        order.prefix(Self.capacity).forEach { verified.remove($0) }
        order.removeFirst(Self.capacity)
      }
    }
    lock.unlock()
    return true
  }
}
