// a

import Combine
import Foundation
import NostrKit

/// Reposts and replies the event store holds, keyed by the note they repost
/// or answer.
///
/// The same rules as the SwiftData rows: a repost counts for the note its
/// first `e` tag names, a reply for the note it answers directly (NIP-10
/// markers, positional `e` tags otherwise). The store keeps other people's
/// events for 30 days; callers merge older rows that only SwiftData holds.
enum EventEngagementReader {
  struct Engagement: Equatable, Sendable {
    /// Note id to the keys that reposted it, lowercased.
    var reposters: [String: Set<String>] = [:]
    /// Note id to its direct replies: reply id to author key, lowercased.
    var replies: [String: [String: String]] = [:]

    func reposterPublicKeys(of eventID: String) -> Set<String> {
      reposters[eventID] ?? []
    }

    func replyIDs(to eventID: String) -> Set<String> {
      Set((replies[eventID] ?? [:]).keys)
    }

    func hasReply(to eventID: String, by publicKey: String) -> Bool {
      (replies[eventID] ?? [:]).values.contains(publicKey.lowercased())
    }
  }

  /// The most reposts and replies one read returns, newest first, so a very
  /// busy note cannot hold up the screen that asked.
  static let maximumEvents = 2_000

  static func engagement(
    for eventIDs: Set<String>,
    store: NostrEventStore = .shared
  ) -> Engagement {
    guard !eventIDs.isEmpty else { return Engagement() }
    let events = store.eventsNow(matching: StoreFilter(
      kinds: [1, 6],
      tags: ["e": Array(eventIDs)],
      limit: maximumEvents
    ))
    return engagement(in: events, for: eventIDs)
  }

  /// The reposts and replies among `events` that point at `eventIDs`.
  static func engagement(in events: [Event], for eventIDs: Set<String>) -> Engagement {
    var result = Engagement()
    for event in events {
      switch event.kind.integerValue {
      case 6:
        if let target = RRepost.targetEventID(from: event), eventIDs.contains(target) {
          result.reposters[target, default: []].insert(event.publicKey.lowercased())
        }
      case 1:
        let parent = RTextNote.replyTargets(from: event).reply
        if eventIDs.contains(parent) {
          result.replies[parent, default: [:]][event.id] = event.publicKey.lowercased()
        }
      default:
        break
      }
    }
    return result
  }

  /// Whether any of `events` reposts or answers one of `eventIDs`: what a
  /// screen showing those notes listens for before reading again.
  static func touches(_ events: [Event], eventIDs: Set<String>) -> Bool {
    guard !eventIDs.isEmpty else { return false }
    return events.contains { event in
      let kind = event.kind.integerValue
      guard kind == 1 || kind == 6 else { return false }
      return event.tags.contains {
        $0.id == "e" && $0.otherInformation.first.map(eventIDs.contains) == true
      }
    }
  }
}

/// Reposts and replies the event store holds for one note, read again only
/// when the store adds an event that reposts or answers it.
@MainActor
final class StoredEngagementModel: ObservableObject {
  @Published private(set) var engagement = EventEngagementReader.Engagement()

  private let store: NostrEventStore
  private let ingester: RelayEventIngester
  private var eventID: String?
  private var observerID: UUID?

  init(store: NostrEventStore = .shared, ingester: RelayEventIngester = .shared) {
    self.store = store
    self.ingester = ingester
  }

  func track(_ eventID: String) {
    guard self.eventID != eventID else { return }
    self.eventID = eventID
    if observerID == nil {
      observerID = ingester.observeStoredEvents { [weak self] events in
        self?.receive(events)
      }
    }
    reload()
  }

  private func receive(_ events: [Event]) {
    guard let eventID, EventEngagementReader.touches(events, eventIDs: [eventID]) else { return }
    reload()
  }

  private func reload() {
    guard let eventID else { return }
    let next = EventEngagementReader.engagement(for: [eventID], store: store)
    if next != engagement {
      engagement = next
    }
  }

  deinit {
    if let observerID {
      ingester.removeObserver(observerID)
    }
  }
}
