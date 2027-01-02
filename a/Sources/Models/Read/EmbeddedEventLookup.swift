// a

import Foundation
import NostrKit
import SwiftData

/// Resolves articles, typed posts by ID and poll responses.
///
/// Each lookup is a one-shot query per relay, from the reference's hints, the
/// author's published write relays and this device's relays, in that order. A
/// relay limit bounds how many run at once, never which relays are asked.
/// Every event a lookup finds is written to the device's event store, and a
/// lookup by id reads the store before the network. Bounded session caches
/// keep the parsed results for synchronous reads during layout.
@MainActor
enum EmbeddedEventLookup {
  static let publicCacheRelay = URL(string: "wss://cache2.primal.net/v1")!
  /// A watchdog per relay: a relay that has not answered by then has failed.
  static let requestTimeout: TimeInterval = 6
  static let maximumConcurrentRelays = 6
  /// Each lookup opens its own socket, and relays reject a burst of them: a
  /// screen full of cards must take turns on every relay.
  static let maximumLookupsPerRelay = 4
  private static var relayGates: [URL: RequestGate] = [:]

  private static func gate(for relayURL: URL) -> RequestGate {
    if let gate = relayGates[relayURL] { return gate }
    let gate = RequestGate(limit: maximumLookupsPerRelay)
    relayGates[relayURL] = gate
    return gate
  }

  private final class Box<Value> {
    let value: Value
    init(_ value: Value) { self.value = value }
  }

  private static let articles: NSCache<NSString, Box<ReferencedArticle>> = bounded(200)
  private static let lookupOnlyEvents: NSCache<NSString, Box<LookupOnlyEvent>> = bounded(200)

  /// The edition each video address resolved to, by coordinate.
  private static let videos: NSCache<NSString, Box<NostrEventReference>> = bounded(200)

  private static let zaps: NSCache<NSString, Box<ReferencedZap>> = bounded(200)

  static func cachedZap(for reference: NostrEventReference) -> ReferencedZap? {
    guard reference.kind == nil || reference.kind == ZapReceiptParser.kind,
      let zap = zaps.object(forKey: reference.id as NSString)?.value,
      !NIP40.hasExpired(zap.expiresAt),
      reference.publicKey == nil || zap.signerPublicKey == reference.publicKey?.lowercased()
    else { return nil }
    return zap
  }

  static func remember(_ zap: ReferencedZap) {
    zaps.setObject(Box(zap), forKey: zap.eventID as NSString)
  }

  private static func bounded<Value>(_ limit: Int) -> NSCache<NSString, Box<Value>> {
    let cache = NSCache<NSString, Box<Value>>()
    cache.countLimit = limit
    return cache
  }

  // MARK: Articles

  static func cachedArticle(for reference: NostrAddressReference) -> ReferencedArticle? {
    guard let article = articles.object(forKey: reference.coordinate as NSString)?.value,
      !NIP40.hasExpired(article.expiresAt)
    else { return nil }
    return article
  }

  /// The newest version of the article that the asked relays return. Replaceable
  /// events are selected after every relay has answered or timed out, so a
  /// slow relay holding a newer version is not skipped.
  static func article(
    for reference: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<ReferencedArticle> {
    if let cached = cachedArticle(for: reference) { return .found(cached) }
    guard reference.isArticle else { return .notFound }

    let result = await newestEvent(
      for: reference,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    let article = result.flatMap { ReferencedArticle(event: $0, relayHints: reference.relayHints) }
    if let found = article.value {
      articles.setObject(Box(found), forKey: reference.coordinate as NSString)
    }
    return article
  }

  /// The signed event the article reader opens: the newest edition for an
  /// address, or exactly the named edition. The device's own copy answers
  /// first, so a stored article opens without waiting for a relay.
  static func storedArticleEvent(for target: ArticleReaderTarget) async -> Event? {
    switch target {
    case .address(let reference):
      guard reference.isArticle else { return nil }
      return await storedNewestEvent(for: reference)
    case .version(let reference):
      guard let event = try? await NostrEventStore.shared.event(id: reference.id),
        event.kind.integerValue == NostrAddressReference.articleKind
      else { return nil }
      return event
    }
  }

  static func articleEvent(
    for target: ArticleReaderTarget,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> Event? {
    switch target {
    case .address(let reference):
      guard reference.isArticle else { return nil }
      return await newestEvent(
        for: reference, activeRelayURLs: activeRelayURLs, modelContainer: modelContainer,
        allowsExternalRelayReads: allowsExternalRelayReads
      ).value
    case .version(let reference):
      let hints = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
      let relays = PublishedRelayListPolicy.uniqueURLs(
        allowsExternalRelayReads ? activeRelayURLs + hints : activeRelayURLs
      )
      let lookup = NostrEventReference(
        id: reference.id, relayHints: reference.relayHints,
        kind: NostrAddressReference.articleKind, publicKey: reference.publicKey
      )
      return await lookupExactEvent(lookup, relays: relays).value
    }
  }

  /// The card of the device's own copy, shown while relays are asked. It is
  /// not cached: a relay may still hold a newer version.
  static func storedArticle(for reference: NostrAddressReference) async -> ReferencedArticle? {
    guard reference.isArticle else { return nil }
    return await storedNewestEvent(for: reference).flatMap {
      ReferencedArticle(event: $0, relayHints: reference.relayHints)
    }
  }

  private static func storedNewestEvent(for reference: NostrAddressReference) async -> Event? {
    let events = (try? await NostrEventStore.shared.events(matching: StoreFilter(
      authors: [reference.publicKey], kinds: [reference.kind],
      tags: ["d": [reference.identifier]], limit: 10
    ))) ?? []
    return events.filter(reference.matches).max {
      $0.createdAt.timestamp < $1.createdAt.timestamp
    }
  }

  /// The newest version of an addressable event that the asked relays return.
  /// Replaceable events are selected after every relay has answered or timed
  /// out, so a slow relay holding a newer version is not skipped.
  private static func newestEvent(
    for reference: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<Event> {
    guard let filterJSON = reference.filterJSON else { return .notFound }

    let plan = await relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs,
      modelContainer: modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    let result = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false)

    let versions = result.events.filter(reference.matches)
    let newest = versions.max(by: { $0.createdAt.timestamp < $1.createdAt.timestamp })
    if let newest {
      // Addressable events can change, so they are always asked for; the
      // store keeps the newest version for the readers that come next.
      _ = try? await NostrEventStore.shared.insert([newest])
    }
    return LookupResult(newest, sourceOutcomes: result.sourceOutcomes)
  }

  // MARK: Addressable videos

  /// The edition relays already confirmed this session, while its post is
  /// still cached, so a row that comes back is measured with its video.
  static func cachedVideo(for address: NostrAddressReference) -> NostrEventReference? {
    guard let edition = videos.object(forKey: address.coordinate as NSString)?.value,
      cachedLookupOnlyEvent(for: edition) != nil
    else { return nil }
    return edition
  }

  /// The edition of a video address the device has, ready for the exact-event
  /// card. The store keeps the newest one and applies its author's deletions.
  static func storedVideo(
    for address: NostrAddressReference, store: NostrEventStore = .shared
  ) async -> NostrEventReference? {
    guard address.isVideo,
      let event = try? await store.events(matching: StoreFilter(
        authors: [address.publicKey], kinds: [address.kind], tags: ["d": [address.identifier]], limit: 1
      )).first(where: address.matches),
      let video = LookupOnlyEvent(event: event), video.post != nil
    else { return nil }
    remember(video)
    return NostrEventReference(
      id: event.id, relayHints: address.relayHints, kind: address.kind, publicKey: address.publicKey)
  }

  /// The newest edition after every permitted relay answered or timed out.
  static func video(
    for address: NostrAddressReference,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer,
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<NostrEventReference> {
    guard address.isVideo else { return .notFound }
    if let cached = cachedVideo(for: address) { return .found(cached) }
    let newest = await newestEvent(
      for: address, activeRelayURLs: activeRelayURLs, modelContainer: modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads)
    guard !Task.isCancelled else { return .couldNotLoad }
    // Read back from the store, which may hold a newer edition or a deletion.
    guard let edition = await storedVideo(for: address) else { return newest.flatMap { _ in nil } }
    if newest.value != nil {
      videos.setObject(Box(edition), forKey: address.coordinate as NSString)
    }
    return .found(edition)
  }

  // MARK: Lookup-only events

  static func cachedLookupOnlyEvent(for reference: NostrEventReference) -> LookupOnlyEvent? {
    guard let event = lookupOnlyEvents.object(forKey: reference.id as NSString)?.value,
      !NIP40.hasExpired(event.expiresAt),
      reference.kind == nil || event.kind == reference.kind,
      reference.publicKey == nil || event.publicKey == reference.publicKey?.lowercased()
    else { return nil }
    return event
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

    let relays: [URL]
    if allowsExternalRelayReads {
      relays = await relayReadPlan(
        hints: reference.relayHints, authorPublicKey: reference.publicKey,
        activeRelayURLs: activeRelayURLs, modelContainer: modelContainer
      ).allRelayURLs
    } else {
      relays = PublishedRelayListPolicy.uniqueURLs(activeRelayURLs)
    }
    let result = await query(
      filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: true,
      accepting: { Self.matches($0, reference) }
    )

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

  nonisolated static func matches(_ event: Event, _ reference: NostrEventReference) -> Bool {
    event.id == reference.id
      && (reference.kind == nil || event.kind.integerValue == reference.kind)
      && (reference.publicKey == nil
        || event.publicKey.lowercased() == reference.publicKey?.lowercased())
  }

  /// Keyed by the event's id, which is the id every reference to it names.
  static func remember(_ event: LookupOnlyEvent) {
    lookupOnlyEvents.setObject(Box(event), forKey: event.id as NSString)
  }

  // MARK: Poll responses

  /// The responses to `poll` the device already holds.
  static func storedPollResponses(to poll: NostrPoll) async -> [Event] {
    (try? await NostrEventStore.shared.events(matching: StoreFilter(
      kinds: [NostrPoll.responseKind], tags: ["e": [poll.id]]
    ))) ?? []
  }

  /// Responses (kind 1018) to `poll`, merged by id from the device's store, the
  /// poll's relays and this device's.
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
    let fetched = await query(filterJSON: filterJSON, relays: relays, stopsAtFirstEvent: false).events
    let responses = await storedPollResponses(to: poll) + fetched
    return Array(Dictionary(responses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values)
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

  nonisolated static func filterJSON(_ filter: [String: Any]) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys]) else {
      return nil
    }
    return String(decoding: data, as: UTF8.self)
  }

  /// A relay may have a repost that carries the verified original even when
  /// it has no standalone copy. Match the same id, kind and author.
  static func recoverSignedCopy(for reference: NostrEventReference, relays: [URL]) async -> LookupResult<Event> {
    guard !Task.isCancelled, let filter = filterJSON(["kinds": NIP18.repostKinds, "#e": [reference.id]])
    else { return .couldNotLoad }
    let copies = await query(
      filterJSON: filter, relays: relays, stopsAtFirstEvent: true,
      accepting: { NIP18.recoveredOriginal(from: $0, matching: reference) != nil }
    )
    guard !Task.isCancelled else { return .couldNotLoad }
    let original = try? await NostrEventStore.shared.recoverOriginal(matching: reference, from: copies.events)
    return LookupResult(original, sourceOutcomes: copies.sourceOutcomes)
  }

  static func canUsePublicCache(for reference: NostrEventReference) -> Bool {
    reference.isRepost || supportsSignedCopyRecovery(for: reference)
  }

  static func supportsSignedCopyRecovery(for reference: NostrEventReference) -> Bool {
    reference.kind.map(TextNoteFeedPolicy.repostableKinds.contains) ?? true
  }

  static func externalCacheRelayURLs(for reference: NostrEventReference, activeRelayURLs: [URL]) -> [URL] {
    guard canUsePublicCache(for: reference) else { return [] }
    return RelayReadPlan.classify(trustedRelayURLs: activeRelayURLs, candidateRelayURLs: [publicCacheRelay])
      .externalRelayURLs
  }

  /// Describes the known external destinations without opening sockets or
  /// harvesting the author's relay list before the lookup is authorized.
  static func externalEventRelayApproval(
    for reference: NostrEventReference, activeRelayURLs: [URL], modelContainer: ModelContainer
  ) -> [URL]? {
    let outboxRelays = reference.publicKey.map {
      PublishedRelayListStore.currentWriteURLs(ownerPublicKey: $0, modelContainer: modelContainer)
    }
    let candidates = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL) + (outboxRelays ?? [])
    let external = PublishedRelayListPolicy.uniqueURLs(
      externalCacheRelayURLs(for: reference, activeRelayURLs: activeRelayURLs)
        + RelayReadPlan.classify(trustedRelayURLs: activeRelayURLs, candidateRelayURLs: candidates).externalRelayURLs
    )
    // An empty list can still require approval to discover the author's outbox.
    return !external.isEmpty || outboxRelays?.isEmpty == true ? external : nil
  }

  /// This endpoint supports an ordinary NIP-01 request by id and follows the
  /// same authorization policy as other relays outside the account's list.
  static func lookupOnPublicCache(
    _ reference: NostrEventReference,
    activeRelayURLs: [URL],
    allowsExternalRelayReads: Bool
  ) async -> LookupResult<Event> {
    guard !Task.isCancelled, canUsePublicCache(for: reference),
      allowsExternalRelayReads || externalCacheRelayURLs(for: reference, activeRelayURLs: activeRelayURLs).isEmpty
    else { return .couldNotLoad }
    return await lookupExactEvent(reference, relays: [publicCacheRelay])
  }

  static func lookupExactEvent(_ reference: NostrEventReference, relays: [URL]) async -> LookupResult<Event> {
    var queryFilter: [String: Any] = ["ids": [reference.id], "limit": 1]
    if let kind = reference.kind { queryFilter["kinds"] = [kind] }
    guard !Task.isCancelled, let filter = filterJSON(queryFilter) else { return .couldNotLoad }
    let page = await query(
      filterJSON: filter, relays: relays, stopsAtFirstEvent: true,
      finishOnMatchingEvent: true,
      accepting: { matches($0, reference) }
    )
    if let event = page.events.first {
      await RelayEventIngester.shared.flushNow()
      // The exact signed response can establish expiration, even when the
      // normal store reader intentionally omits expired content.
      if NIP40.hasExpired(NIP40.expiration(of: event)) { return .found(event) }
      if let stored = try? await NostrEventStore.shared.event(id: event.id) { return .found(stored) }
    }
    return LookupResult(nil, sourceOutcomes: page.sourceOutcomes)
  }

  /// Runs `filterJSON` against every relay, at most `maximumConcurrentRelays`
  /// at a time, and returns the events merged by id. With `stopsAtFirstEvent`
  /// it returns as soon as any relay answers with one and cancels the others.
  /// The limit bounds how many run at once, never which relays are asked.
  static func query(
    filterJSON: String,
    relays: [URL],
    stopsAtFirstEvent: Bool,
    timeout: TimeInterval? = nil,
    finishOnMatchingEvent: Bool = false,
    accepting: @escaping @Sendable (Event) -> Bool = { _ in true }
  ) async -> QueryResult {
    guard !relays.isEmpty else { return QueryResult(events: [], sourceOutcomes: []) }
    let finishWhen: (@Sendable (Event) -> Bool)? = finishOnMatchingEvent ? accepting : nil

    // Read before the group: child tasks run off the main actor.
    let timeout = timeout ?? requestTimeout
    let concurrency = min(maximumConcurrentRelays, relays.count)

    let turns = relays.map { (relayURL: $0, gate: gate(for: $0)) }

    return await withTaskGroup(of: NostrOneShotResult.self) { group in
      var pending = turns[...]
      func startNext() {
        guard let (relayURL, gate) = pending.popFirst() else { return }
        group.addTask {
          // The timeout starts with the request, not while it waits its turn.
          // A cancelled lookup finishes at once, without opening a socket.
          await gate.acquire()
          let result = await NostrOneShotQuery.events(
            matchingFilterJSON: filterJSON,
            from: relayURL,
            timeout: timeout,
            finishWhen: finishWhen
          )
          await gate.release()
          return result
        }
      }

      for _ in 0..<concurrency { startNext() }

      var eventsByID: [String: Event] = [:]
      var sourceOutcomes: [SourceOutcome] = []
      while let result = await group.next() {
        sourceOutcomes.append(result.outcome)
        for event in result.events where accepting(event) { eventsByID[event.id] = event }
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

/// An article named by the id of one edition (`nevent`), as an article card
/// needs it.
struct ReferencedArticle: Hashable, Sendable {
  let reference: NostrEventReference
  let article: NostrArticle
  let tags: [NostrTag]
  let createdAt: Date

  var expiresAt: Date? { NIP40.expiration(in: tags) }

  /// The conversation and reactions belong to the article's address, not to
  /// one edition of it.
  var threadTarget: ThreadTarget {
    let address = NostrArticleDocument.address(tags: tags, publicKey: article.publicKey)
    return ThreadTarget(
      focused: address.map {
        .address(
          coordinate: $0.coordinate, eventID: reference.id,
          kind: NostrAddressReference.articleKind,
          publicKey: article.publicKey.lowercased(), relayHints: $0.relayHints)
      } ?? .event(
        id: reference.id, kind: NostrAddressReference.articleKind,
        publicKey: article.publicKey, relayHints: reference.relayHints))
  }

  init(reference: NostrEventReference, article: NostrArticle, tags: [NostrTag], createdAt: Date) {
    self.reference = reference
    self.article = article
    self.tags = tags
    self.createdAt = createdAt
  }

  func contentPresentation(hideGeneralWarnings: Bool) -> ContentPresentationDecision {
    let warning = ContentSafetyPolicy.contentWarning(from: tags)
    return ContentSafetyPolicy.presentationDecision(
      isSensitive: warning.isSensitive, reason: warning.reason, tags: tags,
      hideGeneralWarnings: hideGeneralWarnings
    )
  }

  init?(event: Event, relayHints: [String]) {
    guard let article = NostrArticle(event: event) else { return nil }
    self.article = article
    reference = NostrEventReference(
      id: event.id, relayHints: relayHints,
      kind: NostrAddressReference.articleKind, publicKey: event.publicKey
    )
    tags = event.tags.map(NostrTag.init(eventTag:))
    createdAt = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
  }
}

/// What a reference to an event resolves to: a quote, the note a reply
/// answers, or a repost's original.
enum EventReferenceResolution {
  case note(FeedItem)
  case lookupOnly(LookupOnlyEvent)
  case article(ReferencedArticle)
  case zap(ReferencedZap)
  /// The referenced event exists (or declares a kind) outside the app's supported event kinds.
  case unsupportedKind(Int)
  /// Not on this device's relays, and External Relay Reads protection asks
  /// before these relays are contacted.
  case needsExternalRelayApproval([URL])
  /// Every relay that was asked answered without it.
  case notFound
  case expired
  /// A relay did not answer, or none could be asked, so it may exist.
  case couldNotLoad
}

/// Resolves one event reference. Every card that shows the same reference at
/// the same time shares one run, and leaving the last of them cancels it.
///
/// A reference that names an original kind goes to its typed lookup. Reposts
/// and links without a kind resolve by exact ID before choosing a renderer.
/// A miss is final only after every queried source has answered.
struct EventReferenceLookupJob: Job {
  let reference: NostrEventReference
  let allowsExternalRelayReads: Bool
  let nostrData: NostrData
  var repostEventID: String? = nil
  var store: NostrEventStore = .shared
  var exactLookup: (NostrEventReference, [URL]) async -> LookupResult<Event> = EmbeddedEventLookup.lookupExactEvent

  var key: JobKey {
    let kind = reference.kind.map(String.init) ?? "any"
    let author = reference.publicKey?.lowercased() ?? "any"
    let relayAccess = allowsExternalRelayReads ? "external" : "configured"
    return JobKey("event-reference:\(reference.id):\(kind):\(author):\(relayAccess):\(repostEventID ?? ""):\(reference.relayHints)")
  }

  nonisolated static func isSupportedOriginalKind(_ kind: Int) -> Bool {
    kind == 1 || kind == 1111 || kind == NostrAddressReference.articleKind
      || LookupOnlyEventKind.contains(kind)
  }

  static func isSupportedReferenceKind(_ kind: Int) -> Bool {
    isSupportedOriginalKind(kind) || NIP18.repostKinds.contains(kind)
  }

  func run(_ context: JobContext) async -> EventReferenceResolution {
    let resolution = await execute(context)
    switch resolution {
    case .note, .lookupOnly, .article, .zap, .unsupportedKind, .notFound, .expired:
      context.report(.finished(.complete))
    case .needsExternalRelayApproval, .couldNotLoad:
      context.report(.finished(.incomplete))
    }
    return resolution
  }

  private func execute(_ context: JobContext) async -> EventReferenceResolution {
    // Articles resolve like a link without a kind: one exact edition, by id.
    if repostEventID != nil || reference.isRepost || reference.kind == nil
      || reference.kind == NostrAddressReference.articleKind
      || reference.kind == ZapReceiptParser.kind
    {
      return await resolveExactReference(context)
    }
    if let kind = reference.kind, !Self.isSupportedReferenceKind(kind) {
      return .unsupportedKind(kind)
    }
    if await store.isExpired(reference) { return .expired }

    // 1. Device caches & configured/connected relays (never touches external relays).
    var incompleteLookup = false
    let localAndTrusted = await resolveLocalAndTrusted(context)
    switch localAndTrusted {
    case .note, .lookupOnly, .article, .zap, .unsupportedKind, .expired:
      return localAndTrusted
    case .couldNotLoad:
      incompleteLookup = true
    case .notFound, .needsExternalRelayApproval:
      break
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    // 2. Local signed original embedded in a stored repost.
    if isRecoverableOriginalKind,
      let original = try? await store.recoverOriginal(matching: reference),
      let resolved = resolvedOriginal(original)
    {
      return resolved
    }
    guard nostrData.isNetworkEnabled, !Task.isCancelled else {
      return incompleteLookup ? .couldNotLoad : .notFound
    }

    let cacheRelays = EmbeddedEventLookup.externalCacheRelayURLs(for: reference, activeRelayURLs: activeRelayURLs)
    if EmbeddedEventLookup.canUsePublicCache(for: reference), allowsExternalRelayReads || cacheRelays.isEmpty {
      await RelayEventIngester.shared.flushNow()
      if await store.isExpired(reference) { return .expired }
      context.report(.stepStarted("Checking Primal cache"))
      switch await EmbeddedEventLookup.lookupOnPublicCache(
        reference, activeRelayURLs: activeRelayURLs, allowsExternalRelayReads: allowsExternalRelayReads
      ) {
      case .found(let event):
        if NIP40.hasExpired(NIP40.expiration(of: event)) { return .expired }
        if let resolved = resolvedOriginal(event) { return resolved }
      case .couldNotLoad:
        incompleteLookup = true
      case .notFound:
        break
      }
      guard !Task.isCancelled else { return .couldNotLoad }
    }

    // Signed-copy recovery on configured relays remains available before approval.
    if !allowsExternalRelayReads {
      if isRecoverableOriginalKind, !activeRelayURLs.isEmpty {
        context.report(.stepStarted("recover original"))
        switch await EmbeddedEventLookup.recoverSignedCopy(
          for: reference, relays: PublishedRelayListPolicy.uniqueURLs(activeRelayURLs)
        ) {
        case .found(let original):
          if let resolved = resolvedOriginal(original) { return resolved }
        case .couldNotLoad:
          incompleteLookup = true
        case .notFound:
          break
        }
      }
      guard !Task.isCancelled else { return .couldNotLoad }
      if await store.isExpired(reference) { return .expired }
      if let externalRelays = EmbeddedEventLookup.externalEventRelayApproval(
        for: reference,
        activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer
      ) {
        return .needsExternalRelayApproval(externalRelays)
      }
      return incompleteLookup ? .couldNotLoad : .notFound
    }

    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints, authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer
    )
    if let externalResolution = await resolveExternal(context, plan: plan) {
      switch externalResolution {
      case .note, .lookupOnly, .article, .zap, .unsupportedKind, .expired:
        return externalResolution
      case .couldNotLoad:
        incompleteLookup = true
      case .notFound, .needsExternalRelayApproval:
        break
      }
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    if isRecoverableOriginalKind {
      context.report(.stepStarted("recover original"))
      switch await EmbeddedEventLookup.recoverSignedCopy(for: reference, relays: plan.allRelayURLs) {
      case .found(let original):
        if let resolved = resolvedOriginal(original) { return resolved }
      case .couldNotLoad:
        if !plan.allRelayURLs.isEmpty { incompleteLookup = true }
      case .notFound:
        break
      }
    }

    return incompleteLookup ? .couldNotLoad : .notFound
  }

  private var isRecoverableOriginalKind: Bool {
    EmbeddedEventLookup.supportsSignedCopyRecovery(for: reference)
  }

  private func resolveExactReference(_ context: JobContext) async -> EventReferenceResolution {
    var hints = reference.relayHints
    if let repostEventID, let source = await store.sourceRelayURL(eventID: repostEventID) {
      hints.append(source.absoluteString)
    }
    // A repost's kind hint can be wrong. Its original ID and author still constrain the lookup.
    let target = NostrEventReference(
      id: reference.id, relayHints: hints,
      kind: repostEventID == nil ? reference.kind : nil, publicKey: reference.publicKey
    )
    let canRecover = !target.isRepost

    func resolution(for event: Event) async -> EventReferenceResolution {
      if NIP40.hasExpired(NIP40.expiration(of: event)) { return .expired }
      let actualKind = event.kind.integerValue
      if NIP18.repostKinds.contains(actualKind) {
        guard repostEventID == nil, let repost = FeedStoreReader.items(from: [event], store: store).first
        else { return .notFound }
        return .note(repost)
      }
      if actualKind == ZapReceiptParser.kind {
        return zapResolution(for: event)
      }
      if let resolved = resolvedOriginal(event) {
        return resolved
      }
      return Self.isSupportedOriginalKind(actualKind) ? .notFound : .unsupportedKind(actualKind)
    }

    if await store.isExpired(target) { return .expired }
    if let local = try? await store.event(id: target.id), EmbeddedEventLookup.matches(local, target) {
      return await resolution(for: local)
    }
    if let repostEventID,
      let wrapper = try? await store.event(id: repostEventID),
      let embedded = NIP18.verifiedEmbeddedEvent(from: wrapper),
      EmbeddedEventLookup.matches(embedded, target)
    {
      return await resolution(for: embedded)
    }
    if canRecover, let original = try? await store.recoverOriginal(matching: target) {
      return await resolution(for: original)
    }
    guard nostrData.isNetworkEnabled, !Task.isCancelled else { return .couldNotLoad }
    context.report(.stepStarted(repostEventID == nil ? "Looking up event" : "Looking up reposted note"))

    let active = activeRelayURLs
    var queried = false
    var incomplete = false
    func record(_ result: LookupResult<Event>) async -> EventReferenceResolution? {
      queried = true
      switch result {
      case .found(let event): return await resolution(for: event)
      case .notFound: return nil
      case .couldNotLoad:
        incomplete = true
        return nil
      }
    }

    if !active.isEmpty, let found = await record(await exactLookup(target, active)) { return found }
    guard !Task.isCancelled else { return .couldNotLoad }

    if !allowsExternalRelayReads {
      if canRecover, !active.isEmpty,
        let found = await record(await EmbeddedEventLookup.recoverSignedCopy(for: target, relays: active))
      {
        return found
      }
      guard !Task.isCancelled else { return .couldNotLoad }
      if let sources = EmbeddedEventLookup.externalEventRelayApproval(
        for: target, activeRelayURLs: active, modelContainer: nostrData.modelContainer
      ) {
        return .needsExternalRelayApproval(sources)
      }
      return !queried || incomplete ? .couldNotLoad : .notFound
    }

    let cacheRelays = EmbeddedEventLookup.externalCacheRelayURLs(for: target, activeRelayURLs: active)
    let hintedRelays = hints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    let knownExternal = RelayReadPlan.classify(
      trustedRelayURLs: active, candidateRelayURLs: hintedRelays + cacheRelays
    ).externalRelayURLs
    if !knownExternal.isEmpty, let found = await record(await exactLookup(target, knownExternal)) { return found }
    guard !Task.isCancelled else { return .couldNotLoad }

    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: [], authorPublicKey: target.publicKey, activeRelayURLs: active,
      modelContainer: nostrData.modelContainer
    )
    let tried = Set(knownExternal.map(PublishedRelayListPolicy.normalizedString))
    let remaining = plan.externalRelayURLs.filter { !tried.contains(PublishedRelayListPolicy.normalizedString($0)) }
    if !remaining.isEmpty, let found = await record(await exactLookup(target, remaining)) { return found }
    guard !Task.isCancelled else { return .couldNotLoad }

    let copyRelays = PublishedRelayListPolicy.uniqueURLs(active + knownExternal + remaining)
    if canRecover, !copyRelays.isEmpty,
      let found = await record(await EmbeddedEventLookup.recoverSignedCopy(for: target, relays: copyRelays))
    {
      return found
    }
    return !queried || incomplete ? .couldNotLoad : .notFound
  }

  /// A receipt is shown as soon as it is read; the card asks for its
  /// verification afterwards.
  private func zapResolution(for event: Event) -> EventReferenceResolution {
    if let known = EmbeddedEventLookup.cachedZap(for: NostrEventReference(id: event.id)) {
      return .zap(known)
    }
    let zap = ReferencedZap(receipt: event, expiresAt: NIP40.expiration(of: event))
    EmbeddedEventLookup.remember(zap)
    return .zap(zap)
  }

  private func resolvedOriginal(_ original: Event) -> EventReferenceResolution? {
    if let article = ReferencedArticle(event: original, relayHints: reference.relayHints) {
      return .article(article)
    }
    if original.kind == .textNote || original.kind == .custom(1111),
      let note = NostrRelay.lookedUpItems([original], eventID: original.id).first
    {
      nostrData.rememberTextNote(note)
      return .note(note)
    }
    guard let typed = LookupOnlyEvent(event: original) else { return nil }
    EmbeddedEventLookup.remember(typed)
    return .lookupOnly(typed)
  }

  private func resolveLocalAndTrusted(_ context: JobContext) async -> EventReferenceResolution {
    if let kind = reference.kind, LookupOnlyEventKind.contains(kind) {
      context.report(.stepStarted("lookup-only event"))
      switch await lookUpLookupOnlyEvent(allowsExternalRelayReads: false) {
      case .found(let event): return .lookupOnly(event)
      case .notFound: return .notFound
      case .couldNotLoad: return .couldNotLoad
      }
    }

    guard reference.kind == 1 || reference.kind == 1111 else { return .notFound }
    context.report(.stepStarted("note"))
    let note = await nostrData.lookUpTextNoteOnDeviceAndConnectedRelays(reference: reference)
    if case .found(let item) = note {
      guard reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
      else { return .notFound }
      return .note(item)
    }
    if !Task.isCancelled, case .notFound = note { return .notFound }
    return .couldNotLoad
  }

  private func resolveExternal(_ context: JobContext, plan: RelayReadPlan) async -> EventReferenceResolution? {
    if let kind = reference.kind, LookupOnlyEventKind.contains(kind) {
      guard !plan.externalRelayURLs.isEmpty else { return nil }
      context.report(.stepStarted("lookup-only event"))
      switch await lookUpLookupOnlyEvent(allowsExternalRelayReads: true) {
      case .found(let event): return .lookupOnly(event)
      case .notFound: return .notFound
      case .couldNotLoad: return .couldNotLoad
      }
    }

    guard reference.kind == 1 || reference.kind == 1111 else { return nil }
    guard reference.publicKey != nil || !reference.relayHints.isEmpty else { return .notFound }
    context.report(.stepStarted("note"))
    switch await nostrData.lookUpTextNoteOnExternalRelays(reference: reference) {
    case .found(let item):
      guard reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
      else { return .notFound }
      return .note(item)
    case .couldNotLoad: return .couldNotLoad
    case .notFound: return Task.isCancelled ? .couldNotLoad : .notFound
    }
  }

  private func lookUpLookupOnlyEvent(allowsExternalRelayReads: Bool) async -> LookupResult<LookupOnlyEvent> {
    await EmbeddedEventLookup.lookupOnlyEvent(
      for: reference,
      activeRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
  }

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }
}
