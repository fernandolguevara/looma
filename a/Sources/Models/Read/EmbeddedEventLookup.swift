// a

import Foundation
import NostrKit
import SwiftData

/// Resolves addressable events, typed posts by ID and poll responses.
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
    reference.kind.map { TextNoteFeedPolicy.originalPostKinds.contains($0) || $0 == 1111 } ?? true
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
    accepting: @Sendable (Event) -> Bool = { _ in true }
  ) async -> QueryResult {
    guard !relays.isEmpty else { return QueryResult(events: [], sourceOutcomes: []) }

    // Read before the group: child tasks run off the main actor.
    let timeout = timeout ?? requestTimeout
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
  case expired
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
  var repostEventID: String? = nil
  var store: NostrEventStore = .shared

  var key: JobKey {
    let kind = reference.kind.map(String.init) ?? "any"
    let author = reference.publicKey?.lowercased() ?? "any"
    let relayAccess = allowsExternalRelayReads ? "external" : "configured"
    return JobKey("event-reference:\(reference.id):\(kind):\(author):\(relayAccess):\(repostEventID ?? "")")
  }

  func run(_ context: JobContext) async -> EventReferenceResolution {
    let resolution = await execute(context)
    switch resolution {
    case .note, .lookupOnly, .notFound, .expired:
      context.report(.finished(.complete))
    case .needsExternalRelayApproval, .couldNotLoad:
      context.report(.finished(.incomplete))
    }
    return resolution
  }

  private func execute(_ context: JobContext) async -> EventReferenceResolution {
    if await store.isExpired(reference) { return .expired }
    if reference.isRepost { return await resolveRepost(context) }

    // 1. Device caches & configured/connected relays (never touches external relays).
    var incompleteLookup = false
    let localAndTrusted = await resolveLocalAndTrusted(context)
    switch localAndTrusted {
    case .note, .lookupOnly, .expired:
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
    let wrapperSource = isRecoverableOriginalKind ? await wrapperSourceURL() : nil
    let hints = reference.relayHints + (wrapperSource.map { [$0.absoluteString] } ?? [])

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
        for: NostrEventReference(id: reference.id, relayHints: hints, kind: reference.kind, publicKey: reference.publicKey),
        activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer
      ) {
        return .needsExternalRelayApproval(externalRelays)
      }
      return incompleteLookup ? .couldNotLoad : .notFound
    }

    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: hints, authorPublicKey: reference.publicKey,
      activeRelayURLs: activeRelayURLs, modelContainer: nostrData.modelContainer
    )
    if let externalResolution = await resolveExternal(context, plan: plan) {
      switch externalResolution {
      case .note, .lookupOnly, .expired:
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
      if let wrapperSource,
        let normalizedSource = PublishedRelayListPolicy.normalizedRelayURL(wrapperSource.absoluteString),
        plan.externalRelayURLs.contains(normalizedSource),
        !reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL).contains(normalizedSource),
        let filter = EmbeddedEventLookup.filterJSON([
          "ids": [reference.id],
          "kinds": reference.kind.map { [$0] } ?? (TextNoteFeedPolicy.originalPostKinds + [1111]),
          "limit": 1,
        ])
      {
        let result = await EmbeddedEventLookup.query(
          filterJSON: filter, relays: [wrapperSource], stopsAtFirstEvent: true,
          accepting: { EmbeddedEventLookup.matches($0, reference) }
        )
        if result.sourceOutcomes.contains(where: { $0 != .answered }) {
          incompleteLookup = true
        }
        if let original = result.events.first {
          await RelayEventIngester.shared.flushNow()
          if let stored = try? await store.event(id: original.id), let resolved = resolvedOriginal(stored) {
            return resolved
          }
        }
      }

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

  private func resolveRepost(_ context: JobContext) async -> EventReferenceResolution {
    func resolution(for event: Event) -> EventReferenceResolution {
      if NIP40.hasExpired(NIP40.expiration(of: event)) { return .expired }
      guard let repost = FeedStoreReader.items(from: [event], store: store).first else { return .notFound }
      return .note(repost)
    }

    if let wrapper = try? await store.event(id: reference.id), EmbeddedEventLookup.matches(wrapper, reference) {
      return resolution(for: wrapper)
    }
    guard nostrData.isNetworkEnabled, !Task.isCancelled else { return .couldNotLoad }
    context.report(.stepStarted("Looking up repost"))

    let active = activeRelayURLs
    let configured = await EmbeddedEventLookup.lookupExactEvent(reference, relays: active)
    if case .found(let wrapper) = configured { return resolution(for: wrapper) }
    guard !Task.isCancelled else { return .couldNotLoad }

    if !allowsExternalRelayReads {
      if let sources = EmbeddedEventLookup.externalEventRelayApproval(
        for: reference, activeRelayURLs: active, modelContainer: nostrData.modelContainer
      ) {
        return .needsExternalRelayApproval(sources)
      }
      if case .notFound = configured { return .notFound }
      return .couldNotLoad
    }

    let cacheRelays = EmbeddedEventLookup.externalCacheRelayURLs(for: reference, activeRelayURLs: active)
    let hints = reference.relayHints.compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    let knownExternal = RelayReadPlan.classify(trustedRelayURLs: active, candidateRelayURLs: hints + cacheRelays)
      .externalRelayURLs
    let external = await EmbeddedEventLookup.lookupExactEvent(reference, relays: knownExternal)
    if case .found(let wrapper) = external { return resolution(for: wrapper) }
    guard !Task.isCancelled else { return .couldNotLoad }

    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: [], authorPublicKey: reference.publicKey, activeRelayURLs: active,
      modelContainer: nostrData.modelContainer
    )
    let tried = Set(knownExternal.map(PublishedRelayListPolicy.normalizedString))
    let remaining = plan.externalRelayURLs.filter { !tried.contains(PublishedRelayListPolicy.normalizedString($0)) }
    let outbox = await EmbeddedEventLookup.lookupExactEvent(reference, relays: remaining)
    if case .found(let wrapper) = outbox { return resolution(for: wrapper) }

    if !active.isEmpty, case .couldNotLoad = configured { return .couldNotLoad }
    if !knownExternal.isEmpty, case .couldNotLoad = external { return .couldNotLoad }
    if !remaining.isEmpty, case .couldNotLoad = outbox { return .couldNotLoad }
    return active.isEmpty && knownExternal.isEmpty && remaining.isEmpty ? .couldNotLoad : .notFound
  }

  private func wrapperSourceURL() async -> URL? {
    guard let repostEventID else { return nil }
    return await NostrEventStore.shared.sourceRelayURL(eventID: repostEventID)
  }

  private func resolvedOriginal(_ original: Event) -> EventReferenceResolution? {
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

    guard reference.kind == nil || reference.kind == 1 || reference.kind == 1111 else { return .notFound }
    context.report(.stepStarted("note"))
    let note = await nostrData.lookUpTextNoteOnDeviceAndConnectedRelays(reference: reference)
    if case .found(let item) = note {
      guard reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
      else { return .notFound }
      return .note(item)
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    guard reference.kind == nil else {
      if case .notFound = note { return .notFound }
      return .couldNotLoad
    }

    context.report(.stepStarted("lookup-only event"))
    switch await lookUpLookupOnlyEvent(allowsExternalRelayReads: false) {
    case .found(let event):
      return .lookupOnly(event)
    case .notFound:
      if case .notFound = note { return .notFound }
      return .couldNotLoad
    case .couldNotLoad:
      return .couldNotLoad
    }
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

    guard reference.kind == nil || reference.kind == 1 || reference.kind == 1111 else { return nil }
    var incomplete = false
    if reference.publicKey != nil || !reference.relayHints.isEmpty {
      context.report(.stepStarted("note"))
      let note = await nostrData.lookUpTextNoteOnExternalRelays(reference: reference)
      switch note {
      case .found(let item):
        guard reference.publicKey == nil || item.pubkey.lowercased() == reference.publicKey?.lowercased()
        else { return .notFound }
        return .note(item)
      case .couldNotLoad:
        incomplete = true
      case .notFound:
        break
      }
    }
    guard !Task.isCancelled else { return .couldNotLoad }

    if reference.kind == nil, !plan.externalRelayURLs.isEmpty {
      context.report(.stepStarted("lookup-only event"))
      switch await lookUpLookupOnlyEvent(allowsExternalRelayReads: true) {
      case .found(let event):
        return .lookupOnly(event)
      case .couldNotLoad:
        incomplete = true
      case .notFound:
        break
      }
    }
    return incomplete ? .couldNotLoad : .notFound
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
