// a

import Combine
import Foundation
import NostrKit

/// Reposts, replies and likes the event store holds, keyed by the note they
/// point at.
///
/// A repost counts for the note its first `e` tag names, and so does a like
/// (a NIP-25 reaction of `+` or a heart). A reply counts for
/// the note it answers directly: a note by NIP-10 (markers, positional `e`
/// tags otherwise), a NIP-22 comment by its parent `e` tag. The store keeps
/// other people's events for 30 days.
enum EventEngagementReader {
  struct Engagement: Equatable, Sendable {
    /// Note id to the keys that reposted it, lowercased.
    var reposters: [String: Set<String>] = [:]
    /// Note id to its direct replies: reply id to author key, lowercased.
    var replies: [String: [String: String]] = [:]
    /// Note id to the keys that liked it, lowercased.
    var likers: [String: Set<String>] = [:]

    func reposterPublicKeys(of eventID: String) -> Set<String> {
      reposters[eventID] ?? []
    }

    func likerPublicKeys(of eventID: String) -> Set<String> {
      likers[eventID] ?? []
    }

    func replyIDs(to eventID: String) -> Set<String> {
      Set((replies[eventID] ?? [:]).keys)
    }

    func hasReply(to eventID: String, by publicKey: String) -> Bool {
      (replies[eventID] ?? [:]).values.contains(publicKey.lowercased())
    }
  }

  /// The most reposts and replies, and separately the most reactions, one
  /// read returns, newest first, so a very busy note cannot hold up the screen
  /// that asked.
  static let maximumEvents = 2_000

  /// Read asynchronously, so the screen asking never waits on the store's
  /// connections while background work holds them.
  static func engagement(
    for eventIDs: Set<String>,
    store: NostrEventStore = .shared
  ) async -> Engagement {
    guard !eventIDs.isEmpty else { return Engagement() }
    let ids = Array(eventIDs)
    let repostsAndReplies = (try? await store.events(matching: StoreFilter(
      kinds: [1, 1111, LookupOnlyEventKind.voiceReply] + NIP18.repostKinds,
      tags: ["e": ids],
      limit: maximumEvents
    ))) ?? []
    let reactions = (try? await store.events(matching: StoreFilter(
      kinds: [7],
      tags: ["e": ids],
      limit: maximumEvents
    ))) ?? []
    return engagement(in: repostsAndReplies + reactions, for: eventIDs)
  }

  /// The reposts, replies and likes among `events` that point at `eventIDs`.
  static func engagement(in events: [Event], for eventIDs: Set<String>) -> Engagement {
    var result = Engagement()
    for event in events {
      switch event.kind.integerValue {
      case let kind where NIP18.repostKinds.contains(kind):
        if let target = NIP18.repostTargetEventID(from: event), eventIDs.contains(target) {
          result.reposters[target, default: []].insert(event.publicKey.lowercased())
        }
      case 1:
        let parent = NIP10.replyTargets(from: event).reply
        if eventIDs.contains(parent) {
          result.replies[parent, default: [:]][event.id] = event.publicKey.lowercased()
        }
      case 7:
        if let reaction = NostrReaction(event: event), reaction.isLike,
          eventIDs.contains(reaction.reactedEventId)
        {
          result.likers[reaction.reactedEventId, default: []]
            .insert(reaction.reactorPublicKey.lowercased())
        }
      case 1111, LookupOnlyEventKind.voiceReply:
        if let parent = ThreadItem(event: event)?.parent?.eventID, eventIDs.contains(parent) {
          result.replies[parent, default: [:]][event.id] = event.publicKey.lowercased()
        }
      default:
        break
      }
    }
    return result
  }

  /// Confirmed like reactions (`kind: 7`) authored by `publicKey` targeting `eventID`.
  static func likeReferences(
    for eventID: String,
    by publicKey: String,
    store: NostrEventStore = .shared
  ) async -> [NostrEventReference] {
    let author = publicKey.lowercased()
    let reactions = (try? await store.events(matching: StoreFilter(
      authors: [author],
      kinds: [7],
      tags: ["e": [eventID]]
    ))) ?? []
    return reactions.compactMap { event in
      guard let reaction = NostrReaction(event: event),
        reaction.isLike,
        reaction.reactedEventId == eventID
      else {
        return nil
      }
      return NostrEventReference(
        id: event.id,
        kind: event.kind.integerValue,
        publicKey: event.publicKey
      )
    }
  }

  /// Whether any of `events` reposts, answers, reacts to or deletes engagement
  /// of `eventIDs`: what a screen showing those notes listens for before reading again.
  static func touches(_ events: [Event], eventIDs: Set<String>) -> Bool {
    guard !eventIDs.isEmpty else { return false }
    return events.contains { event in
      let kind = event.kind.integerValue
      if kind == 5 {
        let deletedKinds = event.tags
          .filter { $0.id == "k" }
          .compactMap { $0.otherInformation.first.flatMap(Int.init) }
        return deletedKinds.isEmpty || deletedKinds.contains {
          [1, 7, 1111, LookupOnlyEventKind.voiceReply].contains($0)
            || NIP18.repostKinds.contains($0)
        }
      }
      guard [1, 7, 1111, LookupOnlyEventKind.voiceReply].contains(kind)
        || NIP18.repostKinds.contains(kind) else { return false }
      return event.tags.contains {
        $0.id == "e" && $0.otherInformation.first.map(eventIDs.contains) == true
      }
    }
  }
}

/// Reposts, replies and likes the event store holds for one note, read again
/// only when the store adds an event that reposts, answers or reacts to it. Reads are
/// asynchronous: the card shows what it had until the answer arrives.
@MainActor
final class StoredEngagementModel: ObservableObject {
  @Published private(set) var engagement = EventEngagementReader.Engagement()

  private let store: NostrEventStore
  private let ingester: RelayEventIngester
  private var eventID: String?
  private var observerID: UUID?
  /// The read in flight, if any; tests wait on it.
  private(set) var pendingRead: Task<Void, Never>?

  init(store: NostrEventStore = .shared, ingester: RelayEventIngester = .shared) {
    self.store = store
    self.ingester = ingester
  }

  func track(_ eventID: String) {
    guard self.eventID != eventID else { return }
    self.eventID = eventID
    engagement = EventEngagementReader.Engagement()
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
    pendingRead?.cancel()
    let store = store
    pendingRead = Task { [weak self] in
      let next = await EventEngagementReader.engagement(for: [eventID], store: store)
      guard !Task.isCancelled, let self, self.eventID == eventID else { return }
      if next != self.engagement {
        self.engagement = next
      }
    }
  }

  deinit {
    pendingRead?.cancel()
    if let observerID {
      ingester.removeObserver(observerID)
    }
  }
}
