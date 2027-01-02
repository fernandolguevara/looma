// a

import Combine
import Foundation
import NostrKit

enum EventParticipantKind: Hashable, Sendable {
  case reactions
  case reposts
}

enum ParticipantStatus: Equatable, Sendable {
  case loading, complete, limited, unavailable

  static func relayResult(_ outcomes: [SourceOutcome], largestPage: Int) -> Self {
    guard !outcomes.isEmpty, outcomes.allSatisfy({ $0 == .answered }) else { return .unavailable }
    return largestPage >= VideoLikeCounter.reactionLimitPerQuery ? .limited : .complete
  }
}

/// Reposts, replies and likes the event store holds, keyed by the note they
/// point at.
///
/// A repost counts for the note its first `e` tag names, and a NIP-25 reaction
/// for the note its last one names. An empty reaction, `+` or a heart is a like; the
/// others, such as emoji, are reactions but not likes. A reply counts for
/// the note it answers directly: a note by NIP-10 (markers, positional `e`
/// tags otherwise), a NIP-22 comment by its parent `e` tag. The store keeps
/// other people's events for 30 days.
enum EventEngagementReader {
  /// What one person did with a note: their newest repost or reaction.
  struct Participant: Equatable, Hashable, Identifiable, Sendable {
    /// Lowercased.
    let publicKey: String
    let date: Date
    /// The content of a reaction (`+`, `-`, an emoji); nil for a repost.
    var reaction: String? = nil

    var id: String { publicKey }
  }

  struct Engagement: Equatable, Sendable {
    var localStatus: [EventParticipantKind: ParticipantStatus] = [.reposts: .complete, .reactions: .complete]
    /// Note id to who reposted it, by key.
    var reposters: [String: [String: Participant]] = [:]
    /// Note id to who reacted to it in any way, by key.
    var reactors: [String: [String: Participant]] = [:]
    /// Note id to its direct replies: reply id to author key, lowercased.
    var replies: [String: [String: String]] = [:]
    /// Note id to the keys that liked it, lowercased.
    var likers: [String: Set<String>] = [:]

    func reposterPublicKeys(of eventID: String) -> Set<String> {
      Set((reposters[eventID] ?? [:]).keys)
    }

    /// Everyone who reposted the note, newest first.
    func reposters(of eventID: String) -> [Participant] {
      Self.newestFirst(reposters[eventID])
    }

    /// Everyone who reacted to the note, newest first, each with their newest
    /// reaction.
    func reactors(to eventID: String) -> [Participant] {
      Self.newestFirst(reactors[eventID])
    }

    private static func newestFirst(_ participants: [String: Participant]?) -> [Participant] {
      (participants ?? [:]).values.sorted {
        $0.date == $1.date ? $0.publicKey < $1.publicKey : $0.date > $1.date
      }
    }

    fileprivate static func record(
      _ participant: Participant, for eventID: String,
      in participants: inout [String: [String: Participant]]
    ) {
      if let known = participants[eventID]?[participant.publicKey], known.date >= participant.date {
        return
      }
      participants[eventID, default: [:]][participant.publicKey] = participant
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
    store: NostrEventStore = .shared, limit: Int = maximumEvents
  ) async -> Engagement {
    guard !eventIDs.isEmpty else { return Engagement() }
    let ids = Array(eventIDs)
    // One extra row distinguishes an exact count from a truncated store read.
    func page(_ kinds: [Int]) async -> ([Event], ParticipantStatus) {
      do {
        var events = try await store.events(matching: StoreFilter(
          kinds: kinds, tags: ["e": ids], limit: limit + 1
        ))
        guard events.count > limit else { return (events, .complete) }
        events.removeLast()
        return (events, .limited)
      } catch {
        return ([], .unavailable)
      }
    }
    let (posts, repostStatus) = await page([1, 1111, LookupOnlyEventKind.voiceReply] + NIP18.repostKinds)
    let (reactions, reactionStatus) = await page([7])
    var result = engagement(in: posts + reactions, for: eventIDs)
    result.localStatus = [.reposts: repostStatus, .reactions: reactionStatus]
    return result
  }

  /// The reposts, replies and likes among `events` that point at `eventIDs`.
  static func engagement(in events: [Event], for eventIDs: Set<String>) -> Engagement {
    var result = Engagement()
    for event in events {
      switch event.kind.integerValue {
      case let kind where NIP18.repostKinds.contains(kind):
        if let target = NIP18.repostTargetEventID(from: event), eventIDs.contains(target) {
          Engagement.record(
            Participant(
              publicKey: event.publicKey.lowercased(),
              date: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp))
            ),
            for: target, in: &result.reposters
          )
        }
      case 1:
        let parent = NIP10.replyTargets(from: event).reply
        if eventIDs.contains(parent) {
          result.replies[parent, default: [:]][event.id] = event.publicKey.lowercased()
        }
      case 7:
        if let reaction = NostrReaction(event: event),
          eventIDs.contains(reaction.reactedEventId)
        {
          let publicKey = reaction.reactorPublicKey.lowercased()
          if reaction.isLike {
            result.likers[reaction.reactedEventId, default: []].insert(publicKey)
          }
          Engagement.record(
            Participant(publicKey: publicKey, date: reaction.createdAt, reaction: reaction.content),
            for: reaction.reactedEventId, in: &result.reactors
          )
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

  /// Asks the account's own relays who reacted to and reposted one note, for
  /// the screen that lists them. The answers reach the event store through the
  /// ingester, and every screen counting them reads them from there. Reactions
  /// and reposts are separate queries, so a much-liked note cannot use up the
  /// limit its reposts need.
  static func requestParticipants(
    _ kind: EventParticipantKind, of eventID: String, relays: [URL]
  ) async -> ParticipantStatus {
    let kinds = kind == .reactions ? [7] : NIP18.repostKinds
    guard !relays.isEmpty,
      let filter = VideoLikeCounter.filterJSON(kinds: kinds, eventIDs: [eventID])
    else { return .unavailable }
    let result = await EmbeddedEventLookup.query(
      filterJSON: filter, relays: relays, stopsAtFirstEvent: false
    )
    return .relayResult(result.sourceOutcomes, largestPage: result.largestSourceCount)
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

  @Published private var relayStatus: [EventParticipantKind: ParticipantStatus] = [:]

  func people(for kind: EventParticipantKind) -> [EventEngagementReader.Participant] {
    guard let eventID else { return [] }
    switch kind {
    case .reactions: return engagement.reactors(to: eventID)
    case .reposts: return engagement.reposters(of: eventID)
    }
  }

  func status(for kind: EventParticipantKind) -> ParticipantStatus {
    let remote = relayStatus[kind] ?? .loading
    guard remote == .complete else { return remote }
    return engagement.localStatus[kind] ?? .loading
  }

  func loadParticipants(for id: String, relays: [URL]) async {
    track(id)
    relayStatus = [:]
    async let reactions: Void = load(.reactions, for: id, relays: relays)
    async let reposts: Void = load(.reposts, for: id, relays: relays)
    _ = await (reactions, reposts)
  }

  private func load(_ kind: EventParticipantKind, for id: String, relays: [URL]) async {
    let status = await EventEngagementReader.requestParticipants(kind, of: id, relays: relays)
    await ingester.flushNow()
    // A write notification can replace an in-flight read. Wait for its successor too.
    while let read = pendingRead {
      await read.value
      if read == pendingRead { break }
    }
    guard eventID == id, !Task.isCancelled else { return }
    relayStatus[kind] = status
  }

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
    relayStatus = [:]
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
