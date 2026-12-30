// a

import Foundation
import NostrKit
import SwiftData

enum OwnedIdentityEventPolicy {
  static let endpoint = URL(string: "https://a.logicomnipresence.com/api/identity-events")!
  static let allowedKinds = [
    0,
    PublishedRelayListPolicy.outboxKind,
    PublishedRelayListPolicy.inboxKind,
    OfficialRecommendedRelayPolicy.kind,
  ]

  static func accepts(_ event: Event) -> Bool {
    allowedKinds.contains(event.kind.integerValue)
      && (try? NostrEventFactory.validateEventSignature(event)) != nil
  }
}

enum OwnedIdentityEventStoreError: LocalizedError {
  case invalidEvent
  case uploadFailed

  var errorDescription: String? {
    switch self {
    case .invalidEvent:
      return "The signed identity event is invalid."
    case .uploadFailed:
      return "The event could not be published to a right now. It was saved for retry."
    }
  }
}

/// Durable best-effort delivery to Logic's HTTP recovery store. The queue holds
/// only already-signed public events; private key material never enters it.
/// Requests go through `IdentityEventHTTPTransport`.
actor OwnedIdentityEventStore {
  static let shared = OwnedIdentityEventStore()

  private static let pendingDefaultsKey = "identityEvents.pending.v1"
  private let transport: IdentityEventHTTPTransport
  private var isDraining = false

  init(transport: IdentityEventHTTPTransport = IdentityEventHTTPTransport()) {
    self.transport = transport
  }

  func enqueue(_ event: Event) {
    guard OwnedIdentityEventPolicy.accepts(event),
      (try? NostrCanonicalJSON.encode(event)) != nil
    else { return }

    savePending(event)
    guard !isDraining else { return }
    Task { await drain() }
  }

  /// Explicit backoffice publication. A failed upload remains in the durable
  /// queue, but the caller still receives the failure instead of showing a
  /// successful publication prematurely.
  func publish(_ event: Event) async throws {
    guard OwnedIdentityEventPolicy.accepts(event),
      (try? NostrCanonicalJSON.encode(event)) != nil
    else {
      throw OwnedIdentityEventStoreError.invalidEvent
    }

    savePending(event)
    guard await transport.upload(event) else {
      throw OwnedIdentityEventStoreError.uploadFailed
    }
    removePending(eventID: event.id)
  }

  func fetch(publicKey: String) async -> [Event]? {
    // A previous best-effort upload may have been interrupted while the app
    // was backgrounded. Retry the durable queue before reading recovery state.
    await drain()

    return await transport.events(publicKey: publicKey)?.filter {
      $0.publicKey.lowercased() == publicKey.lowercased() && OwnedIdentityEventPolicy.accepts($0)
    }
  }

  private func drain() async {
    guard !isDraining else { return }
    isDraining = true
    defer { isDraining = false }

    for event in pendingEvents() {
      guard OwnedIdentityEventPolicy.accepts(event) else {
        removePending(eventID: event.id)
        continue
      }
      guard await transport.upload(event) else { continue }
      removePending(eventID: event.id)
    }
  }

  private func savePending(_ event: Event) {
    var pending = pendingEvents()
    let replacementKey = pendingReplacementKey(for: event)
    pending.removeAll {
      $0.id == event.id || pendingReplacementKey(for: $0) == replacementKey
    }
    pending.append(event)
    persistPending(pending)
  }

  private func pendingReplacementKey(for event: Event) -> String {
    let identifier = event.kind.integerValue >= 30_000 && event.kind.integerValue < 40_000
      ? event.tags.first(where: { $0.id == "d" })?.otherInformation.first ?? ""
      : ""
    return "\(event.publicKey.lowercased())|\(event.kind.integerValue)|\(identifier)"
  }

  private func removePending(eventID: String) {
    var remaining = pendingEvents()
    remaining.removeAll { $0.id == eventID }
    persistPending(remaining)
  }

  private func pendingEvents() -> [Event] {
    (UserDefaults.standard.stringArray(forKey: Self.pendingDefaultsKey) ?? []).compactMap {
      try? JSONDecoder().decode(Event.self, from: Data($0.utf8))
    }
  }

  private func persistPending(_ events: [Event]) {
    let json = events.compactMap { event -> String? in
      guard let data = try? NostrCanonicalJSON.encode(event) else { return nil }
      return String(data: data, encoding: .utf8)
    }
    UserDefaults.standard.set(json, forKey: Self.pendingDefaultsKey)
  }
}

enum OfficialRecommendedRelayError: LocalizedError {
  case wrongIdentity
  case tooManyRelays
  case missingPurpose
  case encodingFailed

  var errorDescription: String? {
    switch self {
    case .wrongIdentity:
      return "Select the a social media owner key to publish this list."
    case .tooManyRelays:
      return "Keep the official list to eight relays or fewer."
    case .missingPurpose:
      return "Choose Posts, Direct Messages, or both for every relay."
    case .encodingFailed:
      return "The official relay recommendations could not be encoded."
    }
  }
}

struct OfficialRecommendedRelay: Codable, Hashable, Identifiable, Sendable {
  var address: String
  var posts: Bool
  var directMessages: Bool

  var id: String { address.lowercased() }

  var purposeSummary: String {
    switch (posts, directMessages) {
    case (true, true): "Posts · Direct Messages"
    case (true, false): "Posts"
    case (false, true): "Direct Messages"
    case (false, false): "No purpose selected"
    }
  }
}

enum OfficialRecommendedRelayPolicy {
  private struct Document: Codable {
    let version: Int
    let relays: [OfficialRecommendedRelay]
  }

  static let kind = 30078
  static let identifier = "a:official-recommended-relays"
  static let maxRelayCount = 8

  static func signedEvent(
    recommendations: [OfficialRecommendedRelay],
    privateKeyHex: String,
    ownerPublicKey: String
  ) throws -> Event {
    guard privkey_to_pubkey(privkey: privateKeyHex) == ownerPublicKey else {
      throw OfficialRecommendedRelayError.wrongIdentity
    }

    guard recommendations.count <= maxRelayCount else {
      throw OfficialRecommendedRelayError.tooManyRelays
    }
    guard recommendations.allSatisfy({ $0.posts || $0.directMessages }) else {
      throw OfficialRecommendedRelayError.missingPurpose
    }
    guard let normalized = normalizedRecommendations(recommendations),
      let contentData = try? JSONEncoder().encode(Document(version: 1, relays: normalized)),
      let content = String(data: contentData, encoding: .utf8)
    else {
      throw OfficialRecommendedRelayError.encodingFailed
    }

    return try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(kind),
      tags: [EventTag(id: "d", otherInformation: identifier)],
      content: content,
      createdAt: Timestamp(date: Date())
    )
  }

  static func recommendations(from event: Event) -> [OfficialRecommendedRelay]? {
    guard event.kind.integerValue == kind,
      event.tags.count == 1,
      event.tags[0].id == "d",
      event.tags[0].otherInformation == [identifier],
      let contentData = event.content.data(using: .utf8),
      let document = try? JSONDecoder().decode(Document.self, from: contentData),
      document.version == 1,
      document.relays.count <= maxRelayCount
    else {
      return nil
    }

    return normalizedRecommendations(document.relays)
  }

  static func currentRecommendations(
    from events: [Event],
    ownerPublicKey: String
  ) -> [OfficialRecommendedRelay] {
    events
      .filter {
        $0.publicKey == ownerPublicKey
          && $0.kind.integerValue == kind
          && recommendations(from: $0) != nil
      }
      .max { $0.createdAt.timestamp < $1.createdAt.timestamp }
      .flatMap(recommendations(from:)) ?? []
  }

  static func fetchCurrentRecommendations() async -> [OfficialRecommendedRelay] {
    let ownerPublicKey = ModerationConfiguration.current.ownerPublicKey
    guard ModerationConfiguration.isIdentifier(ownerPublicKey),
      let events = await OwnedIdentityEventStore.shared.fetch(publicKey: ownerPublicKey)
    else {
      return []
    }

    return currentRecommendations(
      from: events,
      ownerPublicKey: ownerPublicKey
    )
  }

  private static func normalizedRecommendations(
    _ recommendations: [OfficialRecommendedRelay]
  ) -> [OfficialRecommendedRelay]? {
    var seen = Set<String>()
    var normalized: [OfficialRecommendedRelay] = []
    for recommendation in recommendations {
      guard recommendation.posts || recommendation.directMessages,
        let url = PublishedRelayListPolicy.normalizedRelayURL(recommendation.address)
      else {
        return nil
      }
      let address = url.absoluteString
      guard seen.insert(address.lowercased()).inserted else { return nil }
      normalized.append(OfficialRecommendedRelay(
        address: address,
        posts: recommendation.posts,
        directMessages: recommendation.directMessages
      ))
    }
    return normalized
  }
}

enum PublishedRelayRole: String, Sendable {
  case read
  case write
  case inbox
}

struct PublishedRelayTag: Hashable, Sendable {
  let url: URL
  let role: PublishedRelayRole
}

struct PublishedRelayListEvent: Hashable, Sendable {
  let eventID: String
  let publicKey: String
  let kind: Int
  let createdAt: Date
  let tags: [PublishedRelayTag]

  var urls: [URL] {
    tags.map(\.url)
  }

  func urls(for role: PublishedRelayRole) -> [URL] {
    tags.filter { $0.role == role }.map(\.url)
  }
}

struct PublishedRelayDisplayItem: Identifiable, Equatable, Sendable {
  let url: URL
  let isRead: Bool
  let isWrite: Bool
  let isDMInbox: Bool

  var id: String {
    url.absoluteString.lowercased()
  }
}

enum PublishedRelayDisplayPolicy {
  static func items(
    outboxEvent: PublishedRelayListEvent?,
    inboxEvent: PublishedRelayListEvent?
  ) -> [PublishedRelayDisplayItem] {
    var urlsByKey: [String: URL] = [:]
    var rolesByKey: [String: Set<PublishedRelayRole>] = [:]
    for tag in (outboxEvent?.tags ?? []) + (inboxEvent?.tags ?? []) {
      let key = tag.url.absoluteString.lowercased()
      urlsByKey[key] = tag.url
      rolesByKey[key, default: []].insert(tag.role)
    }

    return urlsByKey.keys.sorted().compactMap { key in
      guard let url = urlsByKey[key] else { return nil }
      let roles = rolesByKey[key] ?? []
      return PublishedRelayDisplayItem(
        url: url,
        isRead: roles.contains(.read),
        isWrite: roles.contains(.write),
        isDMInbox: roles.contains(.inbox)
      )
    }
  }

  static func copyAllText(for items: [PublishedRelayDisplayItem]) -> String {
    items.map(\.url.absoluteString).joined(separator: "\n")
  }
}

struct LocalRelayRoles: Equatable, Sendable {
  var active: [URL]
  var read: [URL]
  var write: [URL]
  var inbox: [URL]
}

struct PublishedRelayHarvestResult: Sendable {
  let didComplete: Bool
  let events: [PublishedRelayListEvent]
}

@Model
final class RPublishedRelayObservation {
  @Attribute(.unique) var id: String
  var ownerPublicKey: String
  var kind: Int
  var eventId: String
  var createdAt: Date
  var relayURL: String
  var role: String

  init(
    ownerPublicKey: String,
    kind: Int,
    eventId: String,
    createdAt: Date,
    relayURL: String,
    role: PublishedRelayRole
  ) {
    self.id = Self.observationID(
      ownerPublicKey: ownerPublicKey,
      kind: kind,
      eventId: eventId,
      relayURL: relayURL,
      role: role
    )
    self.ownerPublicKey = ownerPublicKey
    self.kind = kind
    self.eventId = eventId
    self.createdAt = createdAt
    self.relayURL = relayURL
    self.role = role.rawValue
  }

  static func observationID(
    ownerPublicKey: String,
    kind: Int,
    eventId: String,
    relayURL: String,
    role: PublishedRelayRole
  ) -> String {
    [
      ownerPublicKey.lowercased(),
      String(kind),
      eventId.lowercased(),
      relayURL.lowercased(),
      role.rawValue,
    ].joined(separator: "|")
  }
}

enum PublishedRelayListPolicy {
  static let outboxKind = 10002
  static let inboxKind = 10050
  static let maxInboxRelays = 3
  /// Relay-list indexers for kind 10002/10050, so clients can discover where
  /// an author writes and receives DMs without first sharing a relay with them.
  static let indexerRelayURLs: [URL] = [
    URL(string: "wss://purplepag.es")!,
    URL(string: "wss://user.kindpag.es")!,
  ]

  static func parsedEvent(from event: Event) -> PublishedRelayListEvent? {
    switch event.kind {
    case .custom(Self.outboxKind):
      let tags = event.tags.flatMap { tag -> [PublishedRelayTag] in
        guard tag.id == "r",
          let relayString = tag.otherInformation.first,
          let url = normalizedRelayURL(relayString)
        else {
          return []
        }

        let marker = tag.otherInformation.dropFirst().first?.lowercased()
        switch marker {
        case "read":
          return [PublishedRelayTag(url: url, role: .read)]
        case "write":
          return [PublishedRelayTag(url: url, role: .write)]
        default:
          return [
            PublishedRelayTag(url: url, role: .read),
            PublishedRelayTag(url: url, role: .write),
          ]
        }
      }
      guard !tags.isEmpty else { return nil }
      return PublishedRelayListEvent(
        eventID: event.id,
        publicKey: event.publicKey,
        kind: Self.outboxKind,
        createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
        tags: uniqueTags(tags)
      )
    case .custom(Self.inboxKind):
      let tags = event.tags.compactMap { tag -> PublishedRelayTag? in
        guard tag.id == "relay",
          let relayString = tag.otherInformation.first,
          let url = normalizedRelayURL(relayString)
        else {
          return nil
        }
        return PublishedRelayTag(url: url, role: .inbox)
      }
      guard !tags.isEmpty else { return nil }
      return PublishedRelayListEvent(
        eventID: event.id,
        publicKey: event.publicKey,
        kind: Self.inboxKind,
        createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
        tags: uniqueTags(tags)
      )
    default:
      return nil
    }
  }

  static func currentAd(
    in events: [PublishedRelayListEvent],
    kind: Int
  ) -> PublishedRelayListEvent? {
    events
      .filter { $0.kind == kind }
      .max {
        if $0.createdAt == $1.createdAt {
          return $0.eventID < $1.eventID
        }
        return $0.createdAt < $1.createdAt
      }
  }

  static func recoveryURLs(
    in events: [PublishedRelayListEvent],
    kind: Int,
    role: PublishedRelayRole? = nil
  ) -> [URL] {
    uniqueURLs(
      events
        .filter { $0.kind == kind }
        .flatMap { event in
          role.map { event.urls(for: $0) } ?? event.urls
        }
    )
  }

  static func shouldPublish(
    proposed: [PublishedRelayTag],
    currentAd: PublishedRelayListEvent?
  ) -> Bool {
    let proposedKeys = Set(proposed.map(tagKey))
    let currentKeys = Set((currentAd?.tags ?? []).map(tagKey))
    return proposedKeys != currentKeys
  }

  /// A new outbox advertisement must not silently strand notes that may still
  /// live only on a relay from the current advertisement. Relay removal needs
  /// an explicit history migration workflow; until then, publishing stops and
  /// lets the user keep that relay enabled as a write destination.
  static func removedCurrentWriteURLs(
    proposed: [PublishedRelayTag],
    currentAd: PublishedRelayListEvent?
  ) -> [URL] {
    let proposedWriteKeys = Set(
      proposed
        .filter { $0.role == .write }
        .map { normalizedString($0.url) }
    )
    return uniqueURLs(currentAd?.urls(for: .write) ?? [])
      .filter { !proposedWriteKeys.contains(normalizedString($0)) }
  }

  static func preferredInboxRelays(
    localInbox: [URL],
    localWrite: [URL],
    currentAd: [URL],
    recovery: [URL],
    limit: Int = maxInboxRelays
  ) -> [URL] {
    let local = localInbox.isEmpty ? localWrite : localInbox
    var ordered: [URL] = []
    appendUnique(currentAd.filter { contains($0, in: local + recovery) }, into: &ordered)
    appendUnique(local, into: &ordered)
    appendUnique(recovery, into: &ordered)
    return Array(ordered.prefix(limit))
  }

  static func outboxTags(readURLs: [URL], writeURLs: [URL]) -> [PublishedRelayTag] {
    let reads = Set(readURLs.map { normalizedString($0) })
    let writes = Set(writeURLs.map { normalizedString($0) })
    let all = uniqueURLs(readURLs + writeURLs)
    return all.flatMap { url -> [PublishedRelayTag] in
      let key = normalizedString(url)
      let isRead = reads.contains(key)
      let isWrite = writes.contains(key)
      if isRead && isWrite {
        return [
          PublishedRelayTag(url: url, role: .read),
          PublishedRelayTag(url: url, role: .write),
        ]
      }
      if isRead {
        return [PublishedRelayTag(url: url, role: .read)]
      }
      if isWrite {
        return [PublishedRelayTag(url: url, role: .write)]
      }
      return []
    }
  }

  static func normalizedRelayURL(_ address: String) -> URL? {
    var trimmed = address
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: " ", with: "")

    let inputScheme = trimmed.lowercased()
    if inputScheme.hasPrefix("https://") {
      trimmed = "wss://" + trimmed.dropFirst("https://".count)
    } else if inputScheme.hasPrefix("http://") || inputScheme.hasPrefix("ws://") {
      return nil
    } else if !inputScheme.hasPrefix("wss://") {
      trimmed = "wss://" + trimmed
    }

    guard var components = URLComponents(string: trimmed),
      components.scheme?.lowercased() == "wss",
      let host = components.host, !host.isEmpty
    else {
      return nil
    }
    components.scheme = "wss"
    components.host = host.lowercased()

    if components.percentEncodedPath == "/", components.query == nil, components.fragment == nil {
      components.percentEncodedPath = ""
    }
    return components.url
  }

  static func normalizedRelayURLs(from input: String) -> [URL] {
    uniqueURLs(
      input
        .split(separator: ",")
        .compactMap { normalizedRelayURL(String($0)) }
    )
  }

  static func uniqueURLs(_ urls: [URL]) -> [URL] {
    var seen = Set<String>()
    var result: [URL] = []
    for url in urls {
      let key = normalizedString(url)
      guard seen.insert(key).inserted else { continue }
      result.append(url)
    }
    return result
  }

  private static func uniqueTags(_ tags: [PublishedRelayTag]) -> [PublishedRelayTag] {
    var seen = Set<String>()
    var result: [PublishedRelayTag] = []
    for tag in tags {
      let key = tagKey(tag)
      guard seen.insert(key).inserted else { continue }
      result.append(tag)
    }
    return result
  }

  private static func tagKey(_ tag: PublishedRelayTag) -> String {
    "\(normalizedString(tag.url))|\(tag.role.rawValue)"
  }

  static func normalizedString(_ url: URL) -> String {
    normalizedRelayURL(url.absoluteString)?.absoluteString ?? url.absoluteString
  }

  private static func contains(_ url: URL, in urls: [URL]) -> Bool {
    let key = normalizedString(url)
    return urls.contains { normalizedString($0) == key }
  }

  private static func appendUnique(_ urls: [URL], into result: inout [URL]) {
    for url in urls where !contains(url, in: result) {
      result.append(url)
    }
  }
}

enum PublishedRelayListStore {
  static func persist(
    _ events: [PublishedRelayListEvent],
    in context: ModelContext
  ) throws {
    for event in events {
      for tag in event.tags {
        let observation = RPublishedRelayObservation(
          ownerPublicKey: event.publicKey,
          kind: event.kind,
          eventId: event.eventID,
          createdAt: event.createdAt,
          relayURL: tag.url.absoluteString,
          role: tag.role
        )
        let observationID = observation.id
        var descriptor = FetchDescriptor<RPublishedRelayObservation>(
          predicate: #Predicate { $0.id == observationID }
        )
        descriptor.fetchLimit = 1
        if (try context.fetch(descriptor).first) == nil {
          context.insert(observation)
        }
      }
    }
    try context.save()
  }

  static func events(
    ownerPublicKey: String,
    kind: Int? = nil,
    in context: ModelContext
  ) -> [PublishedRelayListEvent] {
    let publicKey = ownerPublicKey
    let descriptor = FetchDescriptor<RPublishedRelayObservation>(
      predicate: #Predicate { $0.ownerPublicKey == publicKey }
    )
    let rows = ((try? context.fetch(descriptor)) ?? []).filter { row in
      kind.map { $0 == row.kind } ?? true
    }

    var tagsByEvent: [String: [PublishedRelayTag]] = [:]
    var metaByEvent: [String: (kind: Int, createdAt: Date)] = [:]
    for row in rows {
      guard let url = PublishedRelayListPolicy.normalizedRelayURL(row.relayURL),
        let role = PublishedRelayRole(rawValue: row.role)
      else {
        continue
      }
      tagsByEvent[row.eventId, default: []].append(PublishedRelayTag(url: url, role: role))
      metaByEvent[row.eventId] = (row.kind, row.createdAt)
    }

    return tagsByEvent.compactMap { eventID, tags in
      guard let meta = metaByEvent[eventID] else { return nil }
      return PublishedRelayListEvent(
        eventID: eventID,
        publicKey: publicKey,
        kind: meta.kind,
        createdAt: meta.createdAt,
        tags: tags
      )
    }
  }

  static func inboxRecoveryURLs(
    ownerPublicKey: String,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer
  ) -> [URL] {
    let context = ModelContext(modelContainer)
    let events = events(
      ownerPublicKey: ownerPublicKey,
      kind: PublishedRelayListPolicy.inboxKind,
      in: context
    )
    let receiptURLs = giftWrapReceiptURLs(ownerPublicKey: ownerPublicKey, in: context)
    return PublishedRelayListPolicy.uniqueURLs(
      activeRelayURLs
        + PublishedRelayListPolicy.recoveryURLs(in: events, kind: PublishedRelayListPolicy.inboxKind)
        + receiptURLs
    )
  }

  static func inboxLiveURLs(
    ownerPublicKey: String,
    activeRelayURLs: [URL],
    modelContainer: ModelContainer
  ) -> [URL] {
    let context = ModelContext(modelContainer)
    let events = events(
      ownerPublicKey: ownerPublicKey,
      kind: PublishedRelayListPolicy.inboxKind,
      in: context
    )
    let currentAd = PublishedRelayListPolicy.currentAd(
      in: events,
      kind: PublishedRelayListPolicy.inboxKind
    )
    return PublishedRelayListPolicy.uniqueURLs(activeRelayURLs + (currentAd?.urls ?? []))
  }

  static func writeURLs(
    ownerPublicKey: String,
    modelContainer: ModelContainer
  ) -> [URL] {
    let context = ModelContext(modelContainer)
    let events = events(
      ownerPublicKey: ownerPublicKey,
      kind: PublishedRelayListPolicy.outboxKind,
      in: context
    )
    return PublishedRelayListPolicy.recoveryURLs(
      in: events,
      kind: PublishedRelayListPolicy.outboxKind,
      role: .write
    )
  }

  static func currentWriteURLs(
    ownerPublicKey: String,
    modelContainer: ModelContainer
  ) -> [URL] {
    let context = ModelContext(modelContainer)
    let events = events(
      ownerPublicKey: ownerPublicKey,
      kind: PublishedRelayListPolicy.outboxKind,
      in: context
    )
    return PublishedRelayListPolicy.currentAd(in: events, kind: PublishedRelayListPolicy.outboxKind)?
      .urls(for: .write) ?? []
  }

  private static func giftWrapReceiptURLs(
    ownerPublicKey: String,
    in context: ModelContext
  ) -> [URL] {
    let publicKey = ownerPublicKey
    let descriptor = FetchDescriptor<RMessagingGiftWrapReceipt>(
      predicate: #Predicate { $0.recipientPublicKey == publicKey }
    )
    let receipts = (try? context.fetch(descriptor)) ?? []
    return PublishedRelayListPolicy.uniqueURLs(
      receipts.flatMap(\.relayURLs).compactMap(PublishedRelayListPolicy.normalizedRelayURL)
    )
  }
}

@MainActor
final class PublishedRelayListCoordinator {
  static let shared = PublishedRelayListCoordinator()

  static let automaticHarvestInterval: TimeInterval = 60 * 10

  private let indexerRelayURLs: [URL]
  private let ownedIdentityEventFetcher: @Sendable (String) async -> [Event]?
  private var harvestedPublicKeys = Set<String>()
  private var lastHarvestDates: [String: Date] = [:]
  private var inFlight: [String: Task<PublishedRelayHarvestResult, Never>] = [:]

  init(
    indexerRelayURLs: [URL] = PublishedRelayListPolicy.indexerRelayURLs,
    ownedIdentityEventFetcher: @escaping @Sendable (String) async -> [Event]? = { publicKey in
      await OwnedIdentityEventStore.shared.fetch(publicKey: publicKey)
    }
  ) {
    self.indexerRelayURLs = indexerRelayURLs
    self.ownedIdentityEventFetcher = ownedIdentityEventFetcher
  }

  func hasHarvested(publicKey: String) -> Bool {
    harvestedPublicKeys.contains(publicKey.lowercased())
  }

  /// Foreground activations call this; it returns nil when a recent harvest
  /// already ran, so returning to the app does not reopen every relay.
  func harvestIfStale(
    publicKey: String,
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> PublishedRelayHarvestResult? {
    let key = publicKey.lowercased()
    if inFlight[key] == nil,
      let last = lastHarvestDates[key],
      Date().timeIntervalSince(last) < Self.automaticHarvestInterval
    {
      return nil
    }
    return await harvest(
      publicKey: publicKey,
      discoveryRelayURLs: discoveryRelayURLs,
      modelContainer: modelContainer
    )
  }

  func harvest(
    publicKey: String,
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> PublishedRelayHarvestResult {
    let key = publicKey.lowercased()
    if let existing = inFlight[key] {
      return await existing.value
    }

    let ownedEvents = await ownedIdentityEventFetcher(publicKey)
    let ownedRelayLists = (ownedEvents ?? []).compactMap(PublishedRelayListPolicy.parsedEvent(from:))
    if !ownedRelayLists.isEmpty {
      try? PublishedRelayListStore.persist(
        ownedRelayLists,
        in: ModelContext(modelContainer)
      )
    }

    let knownURLs = PublishedRelayListPolicy.uniqueURLs(
      PublishedRelayListStore.inboxRecoveryURLs(
        ownerPublicKey: publicKey,
        activeRelayURLs: discoveryRelayURLs,
        modelContainer: modelContainer
      )
        + PublishedRelayListStore.writeURLs(ownerPublicKey: publicKey, modelContainer: modelContainer)
        + indexerRelayURLs
    )
    let task = Task.detached(priority: .userInitiated) {
      await PublishedRelayListHarvester.harvest(
        publicKey: publicKey,
        relayURLs: knownURLs,
        modelContainer: modelContainer
      )
    }
    inFlight[key] = task
    let relayResult = await task.value
    var eventsByID = Dictionary(
      ownedRelayLists.map { ($0.eventID, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    for event in relayResult.events {
      eventsByID[event.eventID] = event
    }
    let result = PublishedRelayHarvestResult(
      // An empty HTTP response does not prove that every previously published
      // relay-list version was observed. Only a recovered signed list can
      // substitute for a responsive relay during the read-before-write gate.
      didComplete: relayResult.didComplete || !ownedRelayLists.isEmpty,
      events: Array(eventsByID.values)
    )
    inFlight[key] = nil
    if result.didComplete {
      harvestedPublicKeys.insert(key)
      lastHarvestDates[key] = Date()
    }
    return result
  }

  func publishAdvertisedLists(
    privateKeyHex: String,
    publicKey: String,
    roles: LocalRelayRoles,
    modelContainer: ModelContainer,
    messagingService: MessagingService,
    includeOutbox: Bool,
    includeInbox: Bool
  ) async throws {
    let localInboxURLs = roles.inbox
    let localReadURLs = roles.read
    let localWriteURLs = roles.write
    let publishRelayURLs = roles.active
    guard !publishRelayURLs.isEmpty else {
      throw MessagingError.missingRelay
    }

    let harvest = await harvest(
      publicKey: publicKey,
      discoveryRelayURLs: publishRelayURLs,
      modelContainer: modelContainer
    )
    guard harvest.didComplete || hasHarvested(publicKey: publicKey) else {
      throw MessagingError.relayListHarvestIncomplete
    }

    let context = ModelContext(modelContainer)
    let storedEvents = PublishedRelayListStore.events(ownerPublicKey: publicKey, in: context)
    var eventsByID = Dictionary(storedEvents.map { ($0.eventID, $0) }, uniquingKeysWith: { lhs, _ in lhs })
    for event in harvest.events {
      eventsByID[event.eventID] = event
    }
    let events = Array(eventsByID.values)

    if includeInbox {
      try await publishInbox(
        privateKeyHex: privateKeyHex,
        events: events,
        localInboxURLs: localInboxURLs,
        localWriteURLs: localWriteURLs,
        publishRelayURLs: publishRelayURLs,
        messagingService: messagingService
      )
    }

    if includeOutbox {
      try await publishOutbox(
        privateKeyHex: privateKeyHex,
        events: events,
        localReadURLs: localReadURLs,
        localWriteURLs: localWriteURLs,
        publishRelayURLs: publishRelayURLs,
        messagingService: messagingService
      )
    }
  }

  private func publishInbox(
    privateKeyHex: String,
    events: [PublishedRelayListEvent],
    localInboxURLs: [URL],
    localWriteURLs: [URL],
    publishRelayURLs: [URL],
    messagingService: MessagingService
  ) async throws {
    let currentAd = PublishedRelayListPolicy.currentAd(
      in: events,
      kind: PublishedRelayListPolicy.inboxKind
    )
    let proposed = PublishedRelayListPolicy.preferredInboxRelays(
      localInbox: localInboxURLs,
      localWrite: localWriteURLs,
      currentAd: currentAd?.urls ?? [],
      recovery: PublishedRelayListPolicy.recoveryURLs(
        in: events,
        kind: PublishedRelayListPolicy.inboxKind
      )
    )
    // This is an explicit publish action. Re-sign the inbox list even when its
    // contents are unchanged so existing users also spread it to newly added
    // discovery indexers.
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      messagingService.publishInboxRelayList(
        privateKeyHex: privateKeyHex,
        relayURLs: proposed,
        publishRelayURLs: publishRelayURLs
      ) { continuation.resume(with: $0) }
    }
  }

  private func publishOutbox(
    privateKeyHex: String,
    events: [PublishedRelayListEvent],
    localReadURLs: [URL],
    localWriteURLs: [URL],
    publishRelayURLs: [URL],
    messagingService: MessagingService
  ) async throws {
    let currentAd = PublishedRelayListPolicy.currentAd(
      in: events,
      kind: PublishedRelayListPolicy.outboxKind
    )
    let proposed = PublishedRelayListPolicy.outboxTags(
      readURLs: localReadURLs,
      writeURLs: localWriteURLs
    )
    let removedWriteURLs = PublishedRelayListPolicy.removedCurrentWriteURLs(
      proposed: proposed,
      currentAd: currentAd
    )
    guard removedWriteURLs.isEmpty else {
      throw MessagingError.relayListWouldDropWriteRelays(
        removedWriteURLs.map(\.absoluteString)
      )
    }
    // This is an explicit publish action. Re-sign the outbox list even when
    // its contents are unchanged so existing users refresh both the owned HTTP
    // recovery store and public discovery indexers.
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      messagingService.publishOutboxRelayList(
        privateKeyHex: privateKeyHex,
        tags: proposed,
        publishRelayURLs: publishRelayURLs
      ) { continuation.resume(with: $0) }
    }
  }
}

enum PublishedRelayListHarvester {
  private static let requestTimeout: TimeInterval = 8

  static func harvest(
    publicKey: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    kinds: [Int] = [PublishedRelayListPolicy.outboxKind, PublishedRelayListPolicy.inboxKind]
  ) async -> PublishedRelayHarvestResult {
    let urls = PublishedRelayListPolicy.uniqueURLs(relayURLs)
    guard !urls.isEmpty else {
      return PublishedRelayHarvestResult(didComplete: false, events: [])
    }

    let results = await withTaskGroup(of: (didComplete: Bool, events: [PublishedRelayListEvent]).self) {
      group in
      for relayURL in urls {
        group.addTask {
          await fetchRelayLists(from: relayURL, publicKey: publicKey, kinds: kinds)
        }
      }

      var eventsByID: [String: PublishedRelayListEvent] = [:]
      var completedCount = 0
      for await result in group {
        if result.didComplete {
          completedCount += 1
        }
        for event in result.events {
          eventsByID[event.eventID] = event
        }
      }
      return (completedCount > 0, Array(eventsByID.values))
    }

    if !results.1.isEmpty {
      let context = ModelContext(modelContainer)
      try? PublishedRelayListStore.persist(results.1, in: context)
    }

    return PublishedRelayHarvestResult(didComplete: results.0, events: results.1)
  }

  private static func fetchRelayLists(
    from relayURL: URL,
    publicKey: String,
    kinds: [Int]
  ) async -> (didComplete: Bool, events: [PublishedRelayListEvent]) {
    let result = await NostrOneShotQuery.events(
      matching: EventFilter(
        authors: [publicKey],
        eventKinds: kinds.map { .custom($0) }
      ),
      from: relayURL,
      timeout: requestTimeout
    )
    let events = result.events
      .filter { $0.publicKey == publicKey && kinds.contains($0.kind.integerValue) }
      .compactMap(PublishedRelayListPolicy.parsedEvent(from:))
    return (result.didComplete || !events.isEmpty, events)
  }
}

/// What one relay returned for a one-shot query, and how it ended.
struct NostrOneShotResult {
  let outcome: SourceOutcome
  let events: [Event]
  /// The relay permanently denies read subscriptions (`restricted:` or explicit
  /// `"does not accept REQs"`), so asking again gives the same answer. A
  /// write-only relay refuses every read this way.
  var deniesReads = false
  /// What the relay said when it closed the request.
  var closedReason: String? = nil

  static func deniesReads(closedMessage values: [String]) -> Bool {
    guard values.count > 2 else { return false }
    let reason = values[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return reason.hasPrefix("restricted:") || reason.contains("does not accept reqs")
  }

  /// The relay finished its answer (EOSE).
  var didComplete: Bool { outcome == .answered }
}

/// One REQ against one relay, closed at EOSE, CLOSED, timeout or cancellation.
/// Only events whose id and signature verify are returned. A cancelled task
/// stops waiting at once, so a caller that already has its answer does not
/// wait for the slowest relay.
enum NostrOneShotQuery {
  static func events(
    matching filter: EventFilter,
    from relayURL: URL,
    timeout: TimeInterval,
    ingestReceivedEvents: Bool = true,
    authPrivateKeyHex: String? = nil
  ) async -> NostrOneShotResult {
    let subscription = Subscription(filters: [filter])
    guard let requestMessage = try? ClientMessage.subscribe(subscription).string(),
      let closeMessage = try? ClientMessage.unsubscribe(subscription.id).string()
    else {
      return NostrOneShotResult(outcome: .failed, events: [])
    }
    return await run(
      NostrOneShotRequest(
        requestMessage: requestMessage,
        closeMessage: closeMessage,
        subscriptionID: subscription.id,
        relayURL: relayURL,
        timeout: timeout,
        ingestReceivedEvents: ingestReceivedEvents,
        authPrivateKeyHex: authPrivateKeyHex
      )
    )
  }

  /// For filters `EventFilter` cannot express, such as `#d` for addressable
  /// events. `filterJSON` is one filter object.
  static func events(
    matchingFilterJSON filterJSON: String,
    from relayURL: URL,
    timeout: TimeInterval,
    ingestReceivedEvents: Bool = true,
    authPrivateKeyHex: String? = nil,
    finishWhen: (@Sendable (Event) -> Bool)? = nil
  ) async -> NostrOneShotResult {
    let subscriptionID = UUID().uuidString
    return await run(
      NostrOneShotRequest(
        requestMessage: "[\"REQ\",\"\(subscriptionID)\",\(filterJSON)]",
        closeMessage: "[\"CLOSE\",\"\(subscriptionID)\"]",
        subscriptionID: subscriptionID,
        relayURL: relayURL,
        timeout: timeout,
        ingestReceivedEvents: ingestReceivedEvents,
        authPrivateKeyHex: authPrivateKeyHex,
        finishWhen: finishWhen
      )
    )
  }

  private static func run(_ request: NostrOneShotRequest) async -> NostrOneShotResult {
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        request.start(continuation)
      }
    } onCancel: {
      request.cancel()
    }
  }
}

/// The state of one one-shot query. Everything happens on its own queue.
private final class NostrOneShotRequest: @unchecked Sendable {
  private let requestMessage: String
  private let closeMessage: String
  private let subscriptionID: String
  private let relayURL: URL
  private let timeout: TimeInterval
  private let ingestReceivedEvents: Bool
  private let authPrivateKeyHex: String?
  private let finishWhen: (@Sendable (Event) -> Bool)?
  private let queue = DispatchQueue(label: "nostr.one-shot.\(UUID().uuidString)")

  private var continuation: CheckedContinuation<NostrOneShotResult, Never>?
  private var socket: RelaySocket?
  private var eventsByID: [String: Event] = [:]
  private var finishedOutcome: SourceOutcome?
  private var deniesReads = false
  private var closedReason: String?
  private var authEventID: String?
  private var didAuthenticate = false

  init(
    requestMessage: String,
    closeMessage: String,
    subscriptionID: String,
    relayURL: URL,
    timeout: TimeInterval,
    ingestReceivedEvents: Bool = true,
    authPrivateKeyHex: String? = nil,
    finishWhen: (@Sendable (Event) -> Bool)? = nil
  ) {
    self.requestMessage = requestMessage
    self.closeMessage = closeMessage
    self.subscriptionID = subscriptionID
    self.relayURL = relayURL
    self.timeout = timeout
    self.ingestReceivedEvents = ingestReceivedEvents
    self.authPrivateKeyHex = authPrivateKeyHex
    self.finishWhen = finishWhen
  }

  func start(_ continuation: CheckedContinuation<NostrOneShotResult, Never>) {
    queue.async { [self] in
      // Cancelled before it started: answer without opening a socket.
      if let finishedOutcome {
        continuation.resume(returning: NostrOneShotResult(outcome: finishedOutcome, events: []))
        return
      }
      self.continuation = continuation

      // The deadline covers connecting too: a relay that never completes the
      // handshake would otherwise hold the query until URLSession gives up.
      queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
        self?.finish(.timedOut)
      }
      let socket = RelayTransport.shared.open(relayURL, on: queue) { [weak self] _, socketEvent in
        self?.handle(socketEvent)
      }
      self.socket = socket
      send(requestMessage)
    }
  }

  func cancel() {
    queue.async { [self] in
      finish(.cancelled)
    }
  }

  private func handle(_ socketEvent: RelaySocketEvent) {
    guard finishedOutcome == nil else { return }
    switch socketEvent {
    case .receiveFailed, .closed, .failed:
      finish(.failed)
    case .frame(.text(let text)):
      if handleAuthentication(text) { return }
      guard let relayMessage = try? RelayMessage(text: text) else { return }
      switch relayMessage {
      case .event(let eventSubscriptionID, let event):
        if eventSubscriptionID == subscriptionID, NostrEventVerifier.shared.isValid(event) {
          eventsByID[event.id] = event
          // What one-shot queries find (outbox pages, lookups, profiles) also
          // reaches the event store. Follow lists stay out: the Crew graph
          // reads thousands of them and keeps what it needs itself.
          if ingestReceivedEvents && event.kind.integerValue != 3 {
            RelayEventIngester.shared.submit(event, from: relayURL)
          }
          // An exact positive match is enough for the caller. The relay did not send EOSE.
          if finishWhen?(event) == true { finish(.cancelled) }
        }
      case .other(let values):
        if values.count >= 2, values[1] == subscriptionID, values[0] == "EOSE" {
          if authEventID == nil || didAuthenticate { finish(.answered) }
        } else if values.count >= 2, values[1] == subscriptionID, values[0] == "CLOSED" {
          if authPrivateKeyHex != nil, !didAuthenticate,
            values.count >= 3, values[2].hasPrefix("auth-required:") { return }
          deniesReads = NostrOneShotResult.deniesReads(closedMessage: values)
          if values.count >= 3 { closedReason = values[2] }
          finish(.refused)
        }
      case .notice:
        break
      }
    case .opened, .frame(.binary):
      break
    }
  }

  private func send(_ message: String) {
    socket?.send(message) { [weak self] error in
      guard error != nil, let self else { return }
      self.queue.async { self.finish(.failed) }
    }
  }

  private func handleAuthentication(_ text: String) -> Bool {
    guard let authPrivateKeyHex else { return false }
    if let challenge = MessagingRelayAuthChallenge(text: text), authEventID == nil {
      do {
        let auth = try NostrRelayAuth(
          challenge: challenge.challenge, relayURL: relayURL, privateKeyHex: authPrivateKeyHex
        )
        authEventID = auth.event.id
        send(try auth.messageString())
      } catch {
        finish(.failed)
      }
      return true
    }
    guard let reply = MessagingRelayOK(text: text), reply.eventId == authEventID else { return false }
    if reply.accepted {
      if !didAuthenticate {
        didAuthenticate = true
        send(requestMessage)
      }
    } else {
      finish(.refused)
    }
    return true
  }

  private func finish(_ outcome: SourceOutcome) {
    guard finishedOutcome == nil else { return }
    finishedOutcome = outcome
    socket?.send(closeMessage)
    socket?.close()
    socket = nil
    continuation?.resume(
      returning: NostrOneShotResult(
        outcome: outcome, events: Array(eventsByID.values), deniesReads: deniesReads,
        closedReason: closedReason
      )
    )
    continuation = nil
  }
}

/// Outbox model (NIP-65) for reads this device's relays cannot answer: find the
/// author's write relays from their kind 10002 and ask those directly, without
/// adding them to the shared relay pool and its feed subscriptions.
struct RelayReadPlan: Equatable, Sendable {
  let trustedRelayURLs: [URL]
  let externalRelayURLs: [URL]

  var allRelayURLs: [URL] {
    PublishedRelayListPolicy.uniqueURLs(trustedRelayURLs + externalRelayURLs)
  }

  static func classify(trustedRelayURLs: [URL], candidateRelayURLs: [URL]) -> RelayReadPlan {
    let trusted = PublishedRelayListPolicy.uniqueURLs(trustedRelayURLs)
    let trustedKeys = Set(trusted.map(PublishedRelayListPolicy.normalizedString))
    let external = PublishedRelayListPolicy.uniqueURLs(candidateRelayURLs)
      .filter { !trustedKeys.contains(PublishedRelayListPolicy.normalizedString($0)) }
    return RelayReadPlan(trustedRelayURLs: trusted, externalRelayURLs: external)
  }
}

enum AuthorOutboxLookup {
  private static let requestTimeout: TimeInterval = 8

  @MainActor
  static func writeRelayURLs(
    for authorPublicKey: String,
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> [URL] {
    let stored = PublishedRelayListStore.currentWriteURLs(
      ownerPublicKey: authorPublicKey,
      modelContainer: modelContainer
    )
    if !stored.isEmpty {
      return stored
    }
    _ = await PublishedRelayListCoordinator.shared.harvestIfStale(
      publicKey: authorPublicKey,
      discoveryRelayURLs: discoveryRelayURLs,
      modelContainer: modelContainer
    )
    return PublishedRelayListStore.currentWriteURLs(
      ownerPublicKey: authorPublicKey,
      modelContainer: modelContainer
    )
  }

  @MainActor
  static func relayReadPlan(
    authorPublicKey: String?,
    hintRelayURLs: [URL],
    trustedRelayURLs: [URL],
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> RelayReadPlan {
    var candidates = hintRelayURLs
    if let authorPublicKey {
      candidates += await writeRelayURLs(
        for: authorPublicKey,
        discoveryRelayURLs: discoveryRelayURLs,
        modelContainer: modelContainer
      )
    }
    return RelayReadPlan.classify(
      trustedRelayURLs: trustedRelayURLs,
      candidateRelayURLs: candidates
    )
  }

  @MainActor
  static func fetchEvent(
    id eventID: String,
    authorPublicKey: String?,
    hintRelayURLs: [URL] = [],
    discoveryRelayURLs: [URL],
    excludingRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> Event? {
    await lookUpEvent(
      id: eventID,
      authorPublicKey: authorPublicKey,
      hintRelayURLs: hintRelayURLs,
      discoveryRelayURLs: discoveryRelayURLs,
      excludingRelayURLs: excludingRelayURLs,
      modelContainer: modelContainer
    ).event
  }

  /// The event with `eventID` from the author's write relays and the relay
  /// hints, and how each asked relay ended. The first valid answer wins: an id
  /// names one event, so the other relays are cancelled.
  static func lookUpEvent(
    id eventID: String,
    authorPublicKey: String?,
    hintRelayURLs: [URL] = [],
    discoveryRelayURLs: [URL],
    excludingRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> (event: Event?, sourceOutcomes: [SourceOutcome]) {
    let excluded = Set(excludingRelayURLs.map(PublishedRelayListPolicy.normalizedString))
    let plan = await relayReadPlan(
      authorPublicKey: authorPublicKey,
      hintRelayURLs: hintRelayURLs,
      trustedRelayURLs: excludingRelayURLs,
      discoveryRelayURLs: discoveryRelayURLs,
      modelContainer: modelContainer
    )
    let relays = plan.externalRelayURLs
      .filter { !excluded.contains(PublishedRelayListPolicy.normalizedString($0)) }
    guard let filter = EmbeddedEventLookup.filterJSON(["ids": [eventID], "limit": 1])
    else { return (nil, []) }
    let result = await EmbeddedEventLookup.query(
      filterJSON: filter,
      relays: relays,
      stopsAtFirstEvent: true,
      timeout: requestTimeout,
      accepting: { $0.id == eventID && (authorPublicKey == nil || $0.publicKey == authorPublicKey) }
    )
    return (result.events.first, result.sourceOutcomes)
  }
}

struct AuthorOutboxRelayGroup: Equatable, Sendable {
  let relayURL: URL
  let authors: [String]
}

/// Recent failures are reusable across Crew's one-shot batches. The full URL and
/// query type both matter: a relay may refuse contact-list reads and still serve posts.
final class CrewRelayCooldown: @unchecked Sendable {
  enum Query: Hashable {
    case posts
    case followLists
  }

  static let shared = CrewRelayCooldown()
  private struct Key: Hashable {
    let relayURL: URL
    let query: Query
  }
  private let lock = NSLock()
  private var retryDates: [Key: Date] = [:]

  func canQuery(_ relayURL: URL, for query: Query, now: Date = .now) -> Bool {
    lock.withLock {
      let key = Key(relayURL: relayURL, query: query)
      if let retry = retryDates[key], retry > now { return false }
      retryDates.removeValue(forKey: key)
      return true
    }
  }

  func record(_ outcome: SourceOutcome, from relayURL: URL, for query: Query, now: Date = .now) {
    lock.withLock {
      let key = Key(relayURL: relayURL, query: query)
      switch outcome {
      case .answered:
        retryDates.removeValue(forKey: key)
      case .failed, .timedOut, .refused:
        if retryDates.count >= 512, let oldest = retryDates.min(by: { $0.value < $1.value }) {
          retryDates.removeValue(forKey: oldest.key)
        }
        retryDates[key] = now.addingTimeInterval(60)
      case .deferred, .cancelled:
        break
      }
    }
  }

  func reset() {
    lock.withLock { retryDates.removeAll() }
  }

  func events(
    matching filter: EventFilter, from relayURL: URL, for query: Query, timeout: TimeInterval
  ) async -> NostrOneShotResult {
    guard canQuery(relayURL, for: query) else {
      return NostrOneShotResult(outcome: .deferred, events: [])
    }
    let result = await NostrOneShotQuery.events(matching: filter, from: relayURL, timeout: timeout)
    record(result.outcome, from: relayURL, for: query)
    return result
  }
}

/// Bounded NIP-65 routing for author-scoped feeds. Global and My Verse keep
/// using only the relays selected for this device; Crew and profiles may add
/// short-lived one-shot reads from the advertised write relays of their
/// authors. These relays never enter NostrData's shared live connection pool.
/// Crew always routes this way (its documented exception); a profile does only
/// when External Relay Reads allows it.
enum AuthorOutboxFeed {
  /// One REQ against one write relay. Tests answer it without a network.
  typealias RelayQuery = @Sendable (EventFilter, URL) async -> NostrOneShotResult

  static let maximumRelayConnections = 8
  static let maximumWriteRelaysPerAuthor = 4
  static let maximumAuthorsPerQuery = 160
  static let maximumDiscoveryRelays = 4
  static let discoveryAuthorChunkSize = 80
  static let discoveryRefreshInterval: TimeInterval = 60 * 10
  private static let requestTimeout: TimeInterval = 8
  @MainActor private static var lastDiscoveryDates: [String: Date] = [:]
  static let discoveryRetryInterval: TimeInterval = 60
  @MainActor private static var lastDiscoveryAttempts: [String: Date] = [:]
  @MainActor private static var discoveryTasks: [String: Task<Set<String>, Never>] = [:]

  static func authors(for scope: FeedScope, allowsExternalRelayReads: Bool) -> [String] {
    let authors: Set<String>
    switch scope {
    case .crew(let pubkeys):
      authors = pubkeys
    case .profile(let pubkey, _):
      guard allowsExternalRelayReads else { return [] }
      authors = [pubkey]
    case .global, .verse:
      return []
    }

    return authors.map { $0.lowercased() }.sorted()
  }

  static func relayGroups(
    authors: [String],
    writeRelayURLsByAuthor: [String: [URL]],
    excluding relayURLs: [URL]
  ) -> [AuthorOutboxRelayGroup] {
    let excluded = Set(relayURLs.map { $0.absoluteString.lowercased() })
    var authorsByRelay: [String: Set<String>] = [:]
    var urlByKey: [String: URL] = [:]

    for author in authors {
      let key = author.lowercased()
      for relayURL in (writeRelayURLsByAuthor[key] ?? []).prefix(maximumWriteRelaysPerAuthor) {
        let relayKey = relayURL.absoluteString.lowercased()
        guard !excluded.contains(relayKey) else { continue }
        authorsByRelay[relayKey, default: []].insert(key)
        urlByKey[relayKey] = relayURL
      }
    }

    return authorsByRelay
      .sorted {
        if $0.value.count == $1.value.count { return $0.key < $1.key }
        return $0.value.count > $1.value.count
      }
      .compactMap { relayKey, authors in
        guard let relayURL = urlByKey[relayKey] else { return nil }
        return AuthorOutboxRelayGroup(relayURL: relayURL, authors: authors.sorted())
      }
  }

  static func authorChunks(_ authors: [String]) -> [[String]] {
    stride(from: 0, to: authors.count, by: maximumAuthorsPerQuery).map { start in
      Array(authors[start..<min(start + maximumAuthorsPerQuery, authors.count)])
    }
  }

  @MainActor
  static func fetchPage(
    scope: FeedScope,
    until: Date?,
    limit: Int,
    allowsExternalRelayReads: Bool,
    discoveryRelayURLs: [URL],
    excludingRelayURLs: [URL],
    modelContainer: ModelContainer,
    onItems: (@MainActor @Sendable ([FeedItem]) -> Void)? = nil,
    query: RelayQuery? = nil
  ) async -> FeedPage<FeedItem> {
    let authors = authors(for: scope, allowsExternalRelayReads: allowsExternalRelayReads)
    guard !authors.isEmpty else {
      return FeedPage(items: [], cursor: nil, exhausted: true, answeredCoverage: FeedAnsweredCoverage.none)
    }

    var groups = storedRelayGroups(
      authors: authors,
      excludingRelayURLs: excludingRelayURLs,
      modelContainer: modelContainer
    )
    if groups.isEmpty {
      // A cold page waits for one discovery chunk only. The configured relays
      // still serve every author; the rest gain outbox routes in the background.
      await prepareRelayListsIfNeeded(
        authors: Array(authors.prefix(discoveryAuthorChunkSize)),
        discoveryRelayURLs: discoveryRelayURLs,
        modelContainer: modelContainer
      )
      if authors.count > discoveryAuthorChunkSize {
        refreshRelayListsInBackgroundIfNeeded(
          authors: Array(authors.dropFirst(discoveryAuthorChunkSize)),
          discoveryRelayURLs: discoveryRelayURLs,
          modelContainer: modelContainer
        )
      }
      groups = storedRelayGroups(
        authors: authors,
        excludingRelayURLs: excludingRelayURLs,
        modelContainer: modelContainer
      )
    } else {
      refreshRelayListsInBackgroundIfNeeded(
        authors: authors,
        discoveryRelayURLs: discoveryRelayURLs,
        modelContainer: modelContainer
      )
    }
    guard !Task.isCancelled else {
      return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
    }
    guard !groups.isEmpty else {
      return FeedPage(items: [], cursor: nil, exhausted: true, answeredCoverage: FeedAnsweredCoverage.none)
    }

    let timestamp = until.map(Timestamp.init(date:))
    let useCooldown: Bool
    if case .crew = scope { useCooldown = until == nil } else { useCooldown = false }
    let query = query ?? { filter, relayURL in
      if useCooldown {
        await CrewRelayCooldown.shared.events(
          matching: filter, from: relayURL, for: .posts, timeout: requestTimeout
        )
      } else {
        await NostrOneShotQuery.events(matching: filter, from: relayURL, timeout: requestTimeout)
      }
    }
    let result = await withTaskGroup(of: RelayPageResult.self) { group in
      var pendingGroups = groups.makeIterator()
      for _ in 0..<min(maximumRelayConnections, groups.count) {
        guard let relayGroup = pendingGroups.next() else { break }
        group.addTask {
          await fetchItems(
            for: relayGroup, until: timestamp, limit: limit,
            includeReplies: scope.includesReplies, eventKinds: scope.requestedEventKinds, query: query
          )
        }
      }

      var itemsByID: [String: FeedItem] = [:]
      var coverage = PageCoverage()
      while let page = await group.next() {
        coverage.merge(page.coverage)
        for item in page.items { itemsByID[item.id] = item }
        if let onItems {
          let matching = page.items.filter { scope.textNoteFeedScope.matches($0) }
          if !matching.isEmpty {
            onItems(matching)
          }
        }
        if !Task.isCancelled, let relayGroup = pendingGroups.next() {
          group.addTask {
            await fetchItems(
              for: relayGroup, until: timestamp, limit: limit,
              includeReplies: scope.includesReplies, eventKinds: scope.requestedEventKinds, query: query
            )
          }
        }
      }
      if Task.isCancelled { coverage.add(.cancelled) }
      return RelayPageResult(items: Array(itemsByID.values), coverage: coverage)
    }

    let items = result.items
      .filter { scope.textNoteFeedScope.matches($0) }
      .sorted {
        if $0.createdAtTimestamp == $1.createdAtTimestamp { return $0.id < $1.id }
        return $0.createdAtTimestamp > $1.createdAtTimestamp
      }
    let pageItems = Array(items.prefix(limit))
    let coverage = result.coverage
    // Never move past what an answering relay covered, nor past rows the
    // limit left out.
    let oldestCovered = coverage.oldestAnswered.flatMap { oldest in
      pageItems.last.map { items.count > limit ? max(oldest, $0.createdAtTimestamp) : oldest }
    }
    let cursor = coverage.isPending ? nil : oldestCovered.map { FeedCursor(until: max(0, $0 - 1)) }
    return FeedPage(
      items: pageItems, cursor: cursor, exhausted: !coverage.hasUnanswered && items.isEmpty,
      hasUnansweredSources: coverage.hasUnanswered, answeredCoverage: coverage.answeredCoverage
    )
  }

  private struct RelayPageResult: Sendable {
    let items: [FeedItem]
    let coverage: PageCoverage
  }

  /// How much of a page its relays covered. A relay that refused the request
  /// or whose connection failed supplies no cursor of its own, but does not
  /// take away the cursor of the relays that answered: a write-only relay in
  /// an author's NIP-65 list refuses every read. One that timed out may still
  /// hold posts of this page, so the page is asked again. A relay that denies
  /// reads is left out once another relay answered: it never will, so it must
  /// not keep the end of the history open.
  private struct PageCoverage: Sendable {
    private var hasAnswer = false
    private var hasDeniedReads = false
    private var hasFailure = false
    var hasUnanswered: Bool { hasFailure || (hasDeniedReads && !hasAnswer) }
    private(set) var isPending = false
    /// The oldest item from a relay that finished its answer.
    private(set) var oldestAnswered: Int64?
    private(set) var answeredCoverage = FeedAnsweredCoverage.none

    mutating func add(
      _ outcome: SourceOutcome, items: [FeedItem] = [], deniesReads: Bool = false, rawEmpty: Bool = true
    ) {
      switch outcome {
      case .answered:
        hasAnswer = true
        answeredCoverage.merge(rawEmpty ? .exhausted : .page)
        let oldest = items.map(\.createdAtTimestamp).min()
        oldestAnswered = [oldestAnswered, oldest].compactMap { $0 }.min()
      case .refused where deniesReads:
        hasDeniedReads = true
      case .refused, .failed:
        hasFailure = true
      case .timedOut, .deferred, .cancelled:
        hasFailure = true
        isPending = true
      }
    }

    mutating func merge(_ other: PageCoverage) {
      hasAnswer = hasAnswer || other.hasAnswer
      hasDeniedReads = hasDeniedReads || other.hasDeniedReads
      hasFailure = hasFailure || other.hasFailure
      isPending = isPending || other.isPending
      answeredCoverage.merge(other.answeredCoverage)
      oldestAnswered = [oldestAnswered, other.oldestAnswered].compactMap { $0 }.min()
    }
  }

  private static func fetchItems(
    for relayGroup: AuthorOutboxRelayGroup,
    until timestamp: Timestamp?,
    limit: Int,
    includeReplies: Bool,
    eventKinds: [EventKind]?,
    query: RelayQuery
  ) async -> RelayPageResult {
    var itemsByID: [String: FeedItem] = [:]
    var coverage = PageCoverage()
    for authors in authorChunks(relayGroup.authors) {
      if Task.isCancelled {
        coverage.add(.cancelled)
        break
      }
      let filter = EventFilter(
        authors: authors,
        eventKinds: eventKinds
          ?? (includeReplies ? TextNoteFeedPolicy.eventKinds : TextNoteFeedPolicy.homeEventKinds),
        until: timestamp,
        limit: limit
      )
      let result = await query(filter, relayGroup.relayURL)
      let expectedAuthors = Set(authors)
      let items = result.events
        .filter { expectedAuthors.contains($0.publicKey.lowercased()) }
        .compactMap { FeedItem(networkEvent: $0, includeReplies: includeReplies) }
      coverage.add(result.outcome, items: items, deniesReads: result.deniesReads, rawEmpty: result.events.isEmpty)
      for item in items { itemsByID[item.id] = item }
    }
    return RelayPageResult(items: Array(itemsByID.values), coverage: coverage)
  }

  @MainActor
  private static func storedRelayGroups(
    authors: [String],
    excludingRelayURLs: [URL],
    modelContainer: ModelContainer
  ) -> [AuthorOutboxRelayGroup] {
    let writeRelayURLsByAuthor = Dictionary(
      uniqueKeysWithValues: authors.map { author in
        (
          author,
          Array(
            PublishedRelayListStore.currentWriteURLs(
              ownerPublicKey: author,
              modelContainer: modelContainer
            )
            .prefix(maximumWriteRelaysPerAuthor)
          )
        )
      }
    )
    return relayGroups(
      authors: authors,
      writeRelayURLsByAuthor: writeRelayURLsByAuthor,
      excluding: excludingRelayURLs
    )
  }

  @MainActor
  private static func refreshRelayListsInBackgroundIfNeeded(
    authors: [String],
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) {
    Task { @MainActor in
      await prepareRelayListsIfNeeded(
        authors: authors, discoveryRelayURLs: discoveryRelayURLs, modelContainer: modelContainer
      )
    }
  }

  /// Share discovery with the feed. A graph batch must wait for its authors’
  /// routes before planning kind-3 queries. Never launch every chunk at once.
  /// Returns the authors whose relay list is known, or known to be absent.
  @MainActor
  @discardableResult
  static func prepareRelayListsIfNeeded(
    authors: [String],
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> Set<String> {
    var completed = Set<String>()
    for start in stride(from: 0, to: authors.count, by: discoveryAuthorChunkSize) {
      guard !Task.isCancelled else { break }
      let end = min(start + discoveryAuthorChunkSize, authors.count)
      var pending: [String: Task<Set<String>, Never>] = [:]
      var stale: [String] = []
      let now = Date()
      for author in authors[start..<end] {
        if let task = discoveryTasks[author] {
          pending[author] = task
        } else if let date = lastDiscoveryDates[author],
          now.timeIntervalSince(date) < discoveryRefreshInterval {
          completed.insert(author)
        } else if let attempt = lastDiscoveryAttempts[author],
          now.timeIntervalSince(attempt) < discoveryRetryInterval {
          continue // Every relay failed moments ago; the caller retries later.
        } else {
          stale.append(author)
        }
      }
      if !stale.isEmpty {
        let task = Task { @MainActor [stale] in
          let found = await discover(
            authors: stale, discoveryRelayURLs: discoveryRelayURLs, modelContainer: modelContainer
          )
          let date = Date()
          for author in stale {
            discoveryTasks[author] = nil
            if found.contains(author) {
              lastDiscoveryDates[author] = date
              lastDiscoveryAttempts[author] = nil
            } else {
              lastDiscoveryAttempts[author] = date
            }
          }
          return found
        }
        for author in stale {
          discoveryTasks[author] = task
          pending[author] = task
        }
      }
      for (author, task) in pending {
        if await task.value.contains(author) { completed.insert(author) }
      }
    }
    return completed
  }

  /// An author is discovered when any relay returned their relay list, or when
  /// at least one relay completed its query: a completed query without a list
  /// means the author has none. Without either, the author stays unresolved.
  static func discoveredAuthors(
    results: [(didComplete: Bool, events: [PublishedRelayListEvent])],
    expected: Set<String>
  ) -> Set<String> {
    if results.contains(where: \.didComplete) { return expected }
    return Set(results.flatMap(\.events).map { $0.publicKey.lowercased() })
      .intersection(expected)
  }

  private static func discover(
    authors: [String],
    discoveryRelayURLs: [URL],
    modelContainer: ModelContainer
  ) async -> Set<String> {
    let relays = PublishedRelayListPolicy.uniqueURLs(
      PublishedRelayListPolicy.indexerRelayURLs + discoveryRelayURLs
    ).prefix(maximumDiscoveryRelays)
    guard !relays.isEmpty else { return [] }
    let expected = Set(authors)
    let results = await withTaskGroup(
      of: (didComplete: Bool, events: [PublishedRelayListEvent]).self
    ) { group in
      for url in relays {
        group.addTask {
          let result = await NostrOneShotQuery.events(
            matching: EventFilter(
              authors: authors, eventKinds: [.custom(PublishedRelayListPolicy.outboxKind)],
              limit: authors.count
            ),
            from: url, timeout: requestTimeout
          )
          return (result.didComplete, result.events
            .filter { expected.contains($0.publicKey.lowercased()) }
            .compactMap(PublishedRelayListPolicy.parsedEvent(from:)))
        }
      }
      var collected: [(didComplete: Bool, events: [PublishedRelayListEvent])] = []
      for await result in group { collected.append(result) }
      return collected
    }
    var events: [String: PublishedRelayListEvent] = [:]
    for event in results.flatMap(\.events) { events[event.eventID] = event }
    do {
      if !events.isEmpty {
        try PublishedRelayListStore.persist(Array(events.values), in: ModelContext(modelContainer))
      }
      return discoveredAuthors(results: results, expected: expected)
    } catch {
      return []
    }
  }
}
