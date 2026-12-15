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
/// Results are remembered for the session in bounded caches, never persisted.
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
    let events = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false)

    let versions = events.filter(reference.matches)
    return versions.max(by: { $0.createdAt.timestamp < $1.createdAt.timestamp })
  }

  // MARK: Lookup-only events

  static func cachedLookupOnlyEvent(for reference: NostrEventReference) -> LookupOnlyEvent? {
    lookupOnlyEvents.object(forKey: reference.id as NSString)?.value
  }

  /// The event with `reference.id`, if it is a poll or voice message that
  /// parses. An id names exactly one event, so the first valid answer wins.
  static func lookupOnlyEvent(
    for reference: NostrEventReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> LookupOnlyEvent? {
    if let cached = cachedLookupOnlyEvent(for: reference) { return cached }
    if let kind = reference.kind, !LookupOnlyEventKind.contains(kind) { return nil }
    guard let filterJSON = LookupOnlyEventKind.filterJSON(id: reference.id) else { return nil }

    let plan = await relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    let events = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: true)

    guard
      let event =
        events
        .first(where: {
          $0.id == reference.id
            && (reference.publicKey == nil
              || $0.publicKey.lowercased() == reference.publicKey?.lowercased())
        })
        .flatMap(LookupOnlyEvent.init(event:))
    else {
      return nil
    }
    remember(event)
    return event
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
    return await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false)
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

  /// Runs `filterJSON` against every relay, at most `maximumConcurrentRelays`
  /// at a time, and returns the events merged by id. With `stopsAtFirstEvent`
  /// it returns as soon as any relay answers with one. The limit bounds how
  /// many run at once, never which relays are asked.
  static func query(
    filterJSON: String,
    relays: [URL],
    stopsAtFirstEvent: Bool
  ) async -> [Event] {
    guard !relays.isEmpty else { return [] }

    // Read before the group: child tasks run off the main actor.
    let timeout = requestTimeout
    let concurrency = min(maximumConcurrentRelays, relays.count)

    return await withTaskGroup(of: [Event].self) { group in
      var pending = relays[...]
      func startNext() {
        guard let relayURL = pending.popFirst() else { return }
        group.addTask {
          await NostrOneShotQuery.events(
            matchingFilterJSON: filterJSON,
            from: relayURL,
            timeout: timeout
          ).events
        }
      }

      for _ in 0..<concurrency { startNext() }

      var eventsByID: [String: Event] = [:]
      while let relayEvents = await group.next() {
        for event in relayEvents { eventsByID[event.id] = event }
        if stopsAtFirstEvent, !eventsByID.isEmpty {
          group.cancelAll()
          break
        }
        startNext()
      }
      return Array(eventsByID.values)
    }
  }
}
