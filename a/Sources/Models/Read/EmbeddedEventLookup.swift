// a

import Foundation
import NostrKit
import SwiftData

/// Resolves what an embed needs and the feed does not request: an article or
/// another addressable event (`naddr`), a lookup-only event (poll, voice
/// message) and a poll's responses.
///
/// Each lookup is a one-shot query per relay, from the reference's hints, the
/// author's published write relays and this device's relays, in that order. A
/// relay limit bounds how many run at once, never which relays are asked.
/// Every event a lookup finds is written to the device's event store, and a
/// lookup by id reads the store before the network. Bounded session caches
/// keep the parsed results for synchronous reads during layout.
@MainActor
enum EmbeddedEventLookup {
  /// A watchdog per relay: a relay that has not answered by then has failed.
  static let requestTimeout: TimeInterval = 6
  static let maximumConcurrentRelays = 6

  private final class Box<Value> {
    let value: Value
    init(_ value: Value) { self.value = value }
  }

  private static let articles: NSCache<NSString, Box<NostrArticle>> = bounded(200)
  private static let addressables: NSCache<NSString, Box<NostrAddressableSummary>> = bounded(200)
  private static let lookupOnlyEvents: NSCache<NSString, Box<LookupOnlyEvent>> = bounded(200)

  private static func bounded<Value>(_ limit: Int) -> NSCache<NSString, Box<Value>> {
    let cache = NSCache<NSString, Box<Value>>()
    cache.countLimit = limit
    return cache
  }

  // MARK: Articles

  static func cachedArticle(for reference: NostrAddressReference) -> NostrArticle? {
    articles.object(forKey: reference.coordinate as NSString)?.value
  }

  /// The newest version of the article that the asked relays return. Replaceable
  /// events are selected after every relay has answered or timed out, so a
  /// slow relay holding a newer version is not skipped.
  static func article(
    for reference: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> NostrArticle? {
    if let cached = cachedArticle(for: reference) { return cached }
    guard reference.isArticle else { return nil }

    let newest = await newestEvent(
      for: reference,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    guard let article = newest.flatMap(NostrArticle.init(event:)) else { return nil }
    articles.setObject(Box(article), forKey: reference.coordinate as NSString)
    return article
  }

  // MARK: Other addressable events

  static func cachedAddressable(for reference: NostrAddressReference) -> NostrAddressableSummary? {
    addressables.object(forKey: reference.coordinate as NSString)?.value
  }

  /// What the generic card shows for the newest version of an addressable
  /// event that has no card of its own. The event is only read to draw the
  /// card: it is never stored and never enters a feed.
  static func addressable(
    for reference: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> NostrAddressableSummary? {
    if let cached = cachedAddressable(for: reference) { return cached }
    guard reference.usesSummaryCard else { return nil }

    guard
      let newest = await newestEvent(
        for: reference,
        activeRelayURLs: activeRelayURLs,
        modelContainer: modelContainer,
        allowsExternalRelayReads: allowsExternalRelayReads
      )
    else {
      return nil
    }
    let summary = NostrAddressableSummary(event: newest)
    addressables.setObject(Box(summary), forKey: reference.coordinate as NSString)
    return summary
  }

  /// The newest version of an addressable event that the asked relays return.
  /// Replaceable events are selected after every relay has answered or timed
  /// out, so a slow relay holding a newer version is not skipped.
  private static func newestEvent(
    for reference: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> Event? {
    guard let filterJSON = reference.filterJSON else { return nil }

    let plan = await relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    let events = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false).events

    let versions = events.filter(reference.matches)
    let newest = versions.max(by: { $0.createdAt.timestamp < $1.createdAt.timestamp })
    if let newest {
      // Addressable events can change, so they are always asked for; the
      // store keeps the newest version for the readers that come next.
      _ = try? await NostrEventStore.shared.insert([newest])
    }
    return newest
  }

  // MARK: Lookup-only events

  static func cachedLookupOnlyEvent(for reference: NostrEventReference) -> LookupOnlyEvent? {
    lookupOnlyEvents.object(forKey: reference.id as NSString)?.value
  }

  /// The event with `reference.id`, if it is a lookup-only kind that parses.
  /// An id names exactly one event, so the first valid answer wins. It is not
  /// found only when every asked relay finished its answer without it.
  static func lookupOnlyEvent(
    for reference: NostrEventReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<LookupOnlyEvent> {
    if let cached = cachedLookupOnlyEvent(for: reference) { return .found(cached) }
    if let kind = reference.kind, !LookupOnlyEventKind.contains(kind) { return .notFound }
    guard let filterJSON = LookupOnlyEventKind.filterJSON(id: reference.id) else { return .notFound }

    // An id names one event that never changes: one on the device is the answer.
    if let stored = try? await NostrEventStore.shared.event(id: reference.id),
      Self.matches(stored, reference),
      let event = LookupOnlyEvent(event: stored)
    {
      remember(event)
      return .found(event)
    }

    let plan = await relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    let result = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: true)

    let matching = result.events.first { Self.matches($0, reference) }
    if let matching {
      // The event exists. One that does not parse is unsupported, not missing
      // from a relay that did not answer.
      guard let event = LookupOnlyEvent(event: matching) else { return .notFound }
      _ = try? await NostrEventStore.shared.insert([matching])
      remember(event)
      return .found(event)
    }
    return LookupResult(nil, sourceOutcomes: result.sourceOutcomes)
  }

  private static func matches(_ event: Event, _ reference: NostrEventReference) -> Bool {
    event.id == reference.id
      && (reference.publicKey == nil
        || event.publicKey.lowercased() == reference.publicKey?.lowercased())
  }

  /// Keyed by the event's id, which is the id every reference to it names.
  static func remember(_ event: LookupOnlyEvent) {
    lookupOnlyEvents.setObject(Box(event), forKey: event.id as NSString)
  }

  // MARK: Poll responses

  /// Responses (kind 1018) to `poll`, merged by id from the poll's relays and
  /// this device's.
  static func pollResponses(
    to poll: NostrPoll,
    activeRelayURLs: [URL],
    allowsExternalRelayReads: Bool
  ) async -> [Event] {
    guard let filterJSON = poll.responsesFilterJSON else { return [] }

    let hinted = poll.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    let relays = PublishedRelayListPolicy.uniqueURLs(
      (allowsExternalRelayReads ? hinted : []) + activeRelayURLs
    )
    return await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false).events
  }

  // MARK: Relays and queries

  static func relayReadPlan(
    hints: [String],
    authorPublicKey: String?,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> RelayReadPlan {
    await AuthorOutboxLookup.relayReadPlan(
      authorPublicKey: authorPublicKey,
      hintRelayURLs: hints.compactMap(PublishedRelayListPolicy.normalizedRelayURL),
      trustedRelayURLs: activeRelayURLs,
      discoveryRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
  }

  /// What a set of relays returned for one filter, merged by id, and how each
  /// asked relay ended.
  struct QueryResult {
    let events: [Event]
    let sourceOutcomes: [SourceOutcome]
  }

  /// Runs `filterJSON` against every relay, at most `maximumConcurrentRelays`
  /// at a time, and returns the events merged by id. With `stopsAtFirstEvent`
  /// it returns as soon as any relay answers with one and cancels the others.
  /// The limit bounds how many run at once, never which relays are asked.
  static func query(
    filterJSON: String,
    relays: [URL],
    stopsAtFirstEvent: Bool
  ) async -> QueryResult {
    guard !relays.isEmpty else { return QueryResult(events: [], sourceOutcomes: []) }

    // Read before the group: child tasks run off the main actor.
    let timeout = requestTimeout
    let concurrency = min(maximumConcurrentRelays, relays.count)

    return await withTaskGroup(of: NostrOneShotResult.self) { group in
      var pending = relays[...]
      func startNext() {
        guard let relayURL = pending.popFirst() else { return }
        group.addTask {
          await NostrOneShotQuery.events(
            matchingFilterJSON: filterJSON,
            from: relayURL,
            timeout: timeout
          )
        }
      }

      for _ in 0..<concurrency { startNext() }

      var eventsByID: [String: Event] = [:]
      var sourceOutcomes: [SourceOutcome] = []
      while let result = await group.next() {
        sourceOutcomes.append(result.outcome)
        for event in result.events { eventsByID[event.id] = event }
        if stopsAtFirstEvent, !eventsByID.isEmpty {
          group.cancelAll()
          break
        }
        startNext()
      }
      return QueryResult(events: Array(eventsByID.values), sourceOutcomes: sourceOutcomes)
    }
  }
}

// MARK: - Event references

/// What a reference to an event resolves to: a quote, the note a reply
/// answers, or a repost's original.
enum EventReferenceResolution {
  case note(FeedItem)
  case lookupOnly(LookupOnlyEvent)
  /// Not on this device's relays, and External Relay Reads protection asks
  /// before these relays are contacted.
  case needsExternalRelayApproval([URL])
  /// Every relay that was asked answered without it.
  case notFound
  /// A relay did not answer, or none could be asked, so it may exist.
  case couldNotLoad
}

/// Resolves one event reference. Every card that shows the same reference at
/// the same time shares one run, and leaving the last of them cancels it.
///
/// A reference that names a lookup-only kind goes straight to that lookup. One
/// that names no kind is a note until no note answers, then a lookup-only
/// event. It is not found only when every lookup it took found nothing on
/// relays that all answered.
struct EventReferenceLookupJob: Job {
  let reference: NostrEventReference
  let allowsExternalRelayReads: Bool
  let nostrData: NostrData

  var key: JobKey {
    JobKey(
      "event-reference:\(reference.id):\(allowsExternalRelayReads ? "external" : "configured")"
    )
  }

  func run(_ context: JobContext) async -> EventReferenceResolution {
    let resolution = await resolve(context)
    switch resolution {
    case .note, .lookupOnly, .notFound:
      context.report(.finished(.complete))
    case .needsExternalRelayApproval, .couldNotLoad:
      context.report(.finished(.incomplete))
    }
    return resolution
  }

  private func resolve(_ context: JobContext) async -> EventReferenceResolution {
    if let kind = reference.kind, LookupOnlyEventKind.contains(kind) {
      context.report(.stepStarted("lookup-only event"))
      switch await lookUpLookupOnlyEvent() {
      case .found(let event):
        return .lookupOnly(event)
      case .notFound:
        return await externalRelayApproval() ?? .notFound
      case .couldNotLoad:
        return await externalRelayApproval() ?? .couldNotLoad
      }
    }

    context.report(.stepStarted("note"))
    let note = await nostrData.lookUpTextNote(
      reference: reference,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    if case .found(let item) = note { return .note(item) }
    guard !Task.isCancelled else { return .couldNotLoad }
    if let approval = await externalRelayApproval() { return approval }

    guard reference.kind == nil else {
      if case .notFound = note { return .notFound }
      return .couldNotLoad
    }

    context.report(.stepStarted("lookup-only event"))
    switch await lookUpLookupOnlyEvent() {
    case .found(let event):
      return .lookupOnly(event)
    case .notFound:
      if case .notFound = note { return .notFound }
      return .couldNotLoad
    case .couldNotLoad:
      return .couldNotLoad
    }
  }

  private func lookUpLookupOnlyEvent() async -> LookupResult<LookupOnlyEvent> {
    await EmbeddedEventLookup.lookupOnlyEvent(
      for: reference,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
  }

  /// With External Relay Reads protected and not yet approved, external
  /// relays that could still hold the event are offered for approval.
  private func externalRelayApproval() async -> EventReferenceResolution? {
    guard !allowsExternalRelayReads, !Task.isCancelled else { return nil }
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    guard !plan.externalRelayURLs.isEmpty else { return nil }
    return .needsExternalRelayApproval(plan.externalRelayURLs)
  }

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }
}
