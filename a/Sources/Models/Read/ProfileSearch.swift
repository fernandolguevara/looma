import Foundation
import NostrKit
import SwiftData

struct ProfileSearchProfile: Identifiable, Hashable, Sendable {
  let publicKey: String
  let name: String
  let about: String
  let picture: String
  let banner: String
  let nip05: String
  let createdAt: Date

  var id: String { publicKey }

  var avatarURL: URL? {
    let value = picture.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty, let url = URL(string: value) else { return nil }
    guard url.scheme != nil || value.hasPrefix("data:") else { return nil }
    return url
  }

  var hasMetadata: Bool {
    name.isValidName()
      || !about.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !picture.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  init?(cachedProfile: RUserProfile) {
    self.init(
      publicKey: cachedProfile.publicKey,
      name: cachedProfile.name,
      about: cachedProfile.about,
      picture: cachedProfile.picture,
      banner: cachedProfile.banner,
      nip05: cachedProfile.nip05,
      createdAt: cachedProfile.createdAt
    )
  }

  init?(
    publicKey: String,
    name: String,
    about: String,
    picture: String,
    banner: String = "",
    nip05: String,
    createdAt: Date
  ) {
    guard Self.isValidPublicKey(publicKey) else { return nil }

    self.publicKey = publicKey.lowercased()
    self.name = Self.bounded(name, limit: 256)
    self.about = Self.bounded(about, limit: 4_096)
    self.picture = Self.bounded(picture, limit: 2_048)
    self.banner = Self.bounded(banner, limit: 2_048)
    self.nip05 = Self.bounded(nip05.lowercased(), limit: 320)
    self.createdAt = createdAt
  }

  init?(event: Event) {
    guard event.kind.integerValue == 0,
      event.content.utf8.count <= 128 * 1_024,
      let data = event.content.data(using: .utf8),
      let metadata = try? JSONDecoder().decode(NostrProfileMetadata.self, from: data)
    else {
      return nil
    }

    self.init(
      publicKey: event.publicKey,
      name: metadata.preferredName,
      about: metadata.about ?? "",
      picture: metadata.picture ?? "",
      banner: metadata.normalizedBanner,
      nip05: metadata.normalizedNIP05,
      createdAt: Date(timeIntervalSince1970: TimeInterval(event.createdAt.timestamp))
    )
  }

  private static func bounded(_ value: String, limit: Int) -> String {
    String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
  }

  static func isValidPublicKey(_ value: String) -> Bool {
    guard value.count == 64 else { return false }
    return value.unicodeScalars.allSatisfy { scalar in
      switch scalar.value {
      case 48...57, 65...70, 97...102: return true
      default: return false
      }
    }
  }

  func matches(text rawQuery: String) -> Bool {
    let terms = ProfileSearchText.normalizedTerms(rawQuery)
    guard !terms.isEmpty else { return false }

    let searchableText = [
      name,
      about,
      nip05,
      publicKey,
      bech32_pubkey(publicKey) ?? "",
    ]
    .joined(separator: " ")
    .lowercased()

    return terms.allSatisfy(searchableText.contains)
  }
}

enum ProfileSearchText {
  static func normalizedQuery(_ rawQuery: String) -> String {
    var query = rawQuery
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    if query.hasPrefix("@") {
      query.removeFirst()
    }

    return query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func normalizedTerms(_ rawQuery: String) -> [String] {
    normalizedQuery(rawQuery)
      .split(whereSeparator: { $0.isWhitespace })
      .map(String.init)
  }

  static func resolvedNIP05Profile(for rawQuery: String) async -> ProfileSearchProfile? {
    let normalized = normalizedQuery(rawQuery)
    guard let identifier = NIP05.parse(normalized),
      let response = await NIP05Verifier.fetch(identifier: identifier),
      let publicKey = response.names[identifier.name]?.lowercased(),
      ProfileSearchProfile.isValidPublicKey(publicKey)
    else {
      return nil
    }

    let fallbackName = identifier.name == "_" ? identifier.domain : identifier.name
    return ProfileSearchProfile(
      publicKey: publicKey,
      name: fallbackName,
      about: "",
      picture: "",
      nip05: identifier.displayIdentifier,
      createdAt: .distantPast
    )
  }
}

enum ProfileSearchMode: Hashable, Sendable {
  case text(String)
  case publicKey(String)

  var normalizedValue: String {
    switch self {
    case .text(let query):
      return ProfileSearchText.normalizedQuery(query)
    case .publicKey(let query):
      return query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
  }

  var isExactPublicKey: Bool {
    if case .publicKey = self { return true }
    return false
  }

  var isValid: Bool {
    switch self {
    case .text:
      return (2...256).contains(normalizedValue.count)
    case .publicKey:
      return ProfileSearchProfile.isValidPublicKey(normalizedValue)
    }
  }
}

struct ProfileSearchRelayQuery: Hashable, Sendable {
  let mode: ProfileSearchMode
  let limit: Int
  /// Replaceable kinds to read.
  var kinds = [0]

  struct Filter: Encodable, Equatable {
    let kinds: [Int]
    let authors: [String]?
    let search: String?
    let limit: Int
  }

  /// One filter per kind, so one kind never uses up another's limit.
  var filters: [Filter] {
    kinds.map { Filter(kinds: [$0], authors: authors, search: search, limit: relayLimit) }
  }

  var authors: [String]? {
    guard case .publicKey = mode else { return nil }
    return [mode.normalizedValue]
  }

  var search: String? {
    guard case .text = mode else { return nil }
    return mode.normalizedValue
  }

  var relayLimit: Int {
    mode.isExactPublicKey ? 1 : limit
  }
}

final class ProfileSearchRequest {
  private let lock = NSLock()
  private var cancellation: (() -> Void)?

  init(cancellation: @escaping () -> Void = {}) {
    self.cancellation = cancellation
  }

  func cancel() {
    lock.lock()
    let action = cancellation
    cancellation = nil
    lock.unlock()
    action?()
  }
}

protocol ProfileSearchRepositoryProtocol: AnyObject {
  @discardableResult
  func search(
    mode: ProfileSearchMode,
    limit: Int,
    completion: @escaping ([ProfileSearchProfile]) -> Void
  ) -> ProfileSearchRequest
}

/// How a lookup of one key's profile treats a profile already on the device.
enum ProfileLookupFreshness {
  /// The event store's profile answers without asking the relays (cards,
  /// mentions, lists).
  case storeFirst
  /// The event store's profile is shown at once, and the relays are still
  /// asked for a newer one (opening a profile, searching for a key).
  case refreshFromRelays
}

final class NostrProfileSearchRepository: ProfileSearchRepositoryProtocol {
  private let nostrData: NostrData

  init(nostrData: NostrData) {
    self.nostrData = nostrData
  }

  @discardableResult
  func search(
    mode: ProfileSearchMode,
    limit: Int = 20,
    completion: @escaping ([ProfileSearchProfile]) -> Void
  ) -> ProfileSearchRequest {
    search(mode: mode, limit: limit, freshness: .storeFirst, completion: completion)
  }

  /// A key's profile is read from the event store first (see
  /// `ProfileLookupFreshness`); a text search always asks the relays.
  @discardableResult
  func search(
    mode: ProfileSearchMode,
    limit: Int = 20,
    freshness: ProfileLookupFreshness,
    completion: @escaping ([ProfileSearchProfile]) -> Void
  ) -> ProfileSearchRequest {
    guard mode.isValid else {
      completion([])
      return ProfileSearchRequest()
    }
    guard case .publicKey(let publicKey) = mode else {
      return searchRelays(mode: mode, limit: limit, completion: completion)
    }

    let chain = ProfileSearchChain()
    let lookup = Task { @MainActor [weak self, nostrData] in
      let stored = await nostrData.loadStoredProfiles(publicKeys: [publicKey])
        .compactMap(ProfileSearchProfile.init(event:))
      guard !Task.isCancelled, let self else { return }
      if !stored.isEmpty, freshness == .storeFirst {
        completion(stored)
        return
      }
      chain.continue(with: self.searchRelays(mode: mode, limit: limit) { profiles in
        completion(profiles.isEmpty ? stored : profiles)
      })
    }
    return ProfileSearchRequest {
      lookup.cancel()
      chain.cancel()
    }
  }

  private func searchRelays(
    mode: ProfileSearchMode,
    limit: Int,
    completion: @escaping ([ProfileSearchProfile]) -> Void
  ) -> ProfileSearchRequest {
    guard nostrData.isNetworkEnabled else {
      completion([])
      return ProfileSearchRequest()
    }

    let activeRelayURLs = Set(nostrData.storedRelays.activeRelayAddresses)
    for relayURL in activeRelayURLs
      where !nostrData.nostrRelays.contains(where: { $0.urlString == relayURL })
    {
      nostrData.bootstrapRelays(relay: relayURL)
    }

    let relays = nostrData.nostrRelays.filter { activeRelayURLs.contains($0.urlString) }
    guard !relays.isEmpty else {
      completion([])
      return ProfileSearchRequest()
    }

    let query = ProfileSearchRelayQuery(mode: mode, limit: max(1, min(limit, 40)))
    let state = ProfileSearchAggregationState(expectedCount: relays.count)

    for relay in relays {
      if !relay.connected && !relay.isConnecting {
        relay.connect()
      }

      let subscriptionID = relay.subscribeProfileSearch(query: query) { events, _ in
        state.lock.lock()
        guard !state.cancelled else {
          state.lock.unlock()
          return
        }

        state.events.append(contentsOf: events)
        state.completedCount += 1
        let isComplete = state.completedCount == state.expectedCount
        let mergedEvents = state.events
        state.lock.unlock()

        guard isComplete else { return }
        let profiles = Self.process(events: mergedEvents, mode: mode, limit: query.limit)
        self.persist(mergedEvents, for: profiles)
        completion(profiles)
      }
      state.requests.append((relay, subscriptionID))
    }

    return ProfileSearchRequest {
      state.lock.lock()
      guard !state.cancelled else {
        state.lock.unlock()
        return
      }
      state.cancelled = true
      let requests = state.requests
      state.lock.unlock()

      requests.forEach { request in
        request.0.cancelProfileSearch(subscriptionID: request.1)
      }
    }
  }

  static func process(
    events: [Event],
    mode: ProfileSearchMode,
    limit: Int
  ) -> [ProfileSearchProfile] {
    var seenEventIDs = Set<String>()
    var newestByPublicKey: [String: ProfileSearchProfile] = [:]

    for event in events where seenEventIDs.insert(event.id).inserted {
      guard let profile = ProfileSearchProfile(event: event) else { continue }

      switch mode {
      case .text(let query):
        guard Self.matches(profile: profile, query: query) else { continue }
      case .publicKey(let publicKey):
        guard profile.publicKey == publicKey.lowercased() else { continue }
      }

      if let existing = newestByPublicKey[profile.publicKey],
        existing.createdAt > profile.createdAt
      {
        continue
      }
      newestByPublicKey[profile.publicKey] = profile
    }

    return Array(
      newestByPublicKey.values
        .sorted {
          if $0.createdAt == $1.createdAt { return $0.publicKey < $1.publicKey }
          return $0.createdAt > $1.createdAt
        }
        .prefix(max(1, limit))
    )
  }

  private static func matches(profile: ProfileSearchProfile, query: String) -> Bool {
    profile.matches(text: query)
  }

  /// Writes the profiles found into the profile cache from their kind 0
  /// events, by the one rule every profile write follows (`RUserProfile.apply`).
  private func persist(_ events: [Event], for profiles: [ProfileSearchProfile]) {
    let keys = Set(profiles.map { $0.publicKey.lowercased() })
    let metadata = events.filter {
      $0.kind.integerValue == 0 && keys.contains($0.publicKey.lowercased())
    }
    guard !metadata.isEmpty else { return }

    let context = ModelContext(nostrData.modelContainer)
    guard RUserProfile.apply(metadata, in: context) > 0 else { return }
    do {
      try context.save()
    } catch {
      print("ProfileSearch cache save failed: \(error)")
    }
  }
}

/// The relay request a store lookup hands over to, cancelled with it even
/// when the cancellation comes first.
private final class ProfileSearchChain: @unchecked Sendable {
  private let lock = NSLock()
  private var isCancelled = false
  private var request: ProfileSearchRequest?

  func `continue`(with request: ProfileSearchRequest) {
    let cancelNow: Bool = lock.withLock {
      guard !isCancelled else { return true }
      self.request = request
      return false
    }
    if cancelNow { request.cancel() }
  }

  func cancel() {
    let request: ProfileSearchRequest? = lock.withLock {
      isCancelled = true
      defer { self.request = nil }
      return self.request
    }
    request?.cancel()
  }
}

private final class ProfileSearchAggregationState {
  let lock = NSLock()
  let expectedCount: Int
  var completedCount = 0
  var events: [Event] = []
  var requests: [(NostrRelay, String)] = []
  var cancelled = false

  init(expectedCount: Int) {
    self.expectedCount = expectedCount
  }
}

enum ProfileMetadataBatchFetcher {
  static let maximumPublicKeys = 160
  private static let publicKeysPerRequest = 40
  static let maximumRelayCount = 6
  private static let requestTimeout: TimeInterval = 8

  static func fetch(
    publicKeys: [String],
    relayURLs: [URL],
    onBatch: (@MainActor ([String: Event]) -> Void)? = nil
  ) async -> [String: Event] {
    let normalizedPublicKeys = Array(
      Set(
        publicKeys
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
          .filter(ProfileSearchProfile.isValidPublicKey)
      )
      .sorted()
      .prefix(maximumPublicKeys)
    )
    let relays = Array(
      PublishedRelayListPolicy.uniqueURLs(relayURLs)
        .prefix(maximumRelayCount)
    )
    guard !normalizedPublicKeys.isEmpty, !relays.isEmpty else { return [:] }

    let chunks = stride(from: 0, to: normalizedPublicKeys.count, by: publicKeysPerRequest)
      .map {
        Array(
          normalizedPublicKeys[$0..<min($0 + publicKeysPerRequest, normalizedPublicKeys.count)]
        )
      }
    let targetPublicKeys = Set(normalizedPublicKeys)

    return await withTaskGroup(of: [Event].self) { group in
      for relayURL in relays {
        for publicKeyChunk in chunks {
          group.addTask {
            await NostrOneShotQuery.events(
              matching: EventFilter(
                authors: publicKeyChunk,
                eventKinds: [.setMetadata],
                limit: publicKeyChunk.count
              ),
              from: relayURL,
              timeout: requestTimeout
            )
            .events
          }
        }
      }

      var newestByPublicKey: [String: Event] = [:]
      for await page in group {
        let changed = merging(page, into: &newestByPublicKey, publicKeys: targetPublicKeys)
        if !changed.isEmpty, let onBatch {
          await onBatch(changed)
        }
      }
      return newestByPublicKey
    }
  }

  static func newestEvents(
    in events: [Event],
    publicKeys: Set<String>
  ) -> [String: Event] {
    var newestByPublicKey: [String: Event] = [:]
    _ = merging(events, into: &newestByPublicKey, publicKeys: publicKeys)
    return newestByPublicKey
  }

  static func merging(
    _ events: [Event],
    into newestByPublicKey: inout [String: Event],
    publicKeys: Set<String>
  ) -> [String: Event] {
    var changedByPublicKey: [String: Event] = [:]

    for event in events {
      let publicKey = event.publicKey.lowercased()
      guard publicKeys.contains(publicKey),
        event.kind == .setMetadata,
        ProfileSearchProfile(event: event) != nil
      else {
        continue
      }

      if let current = newestByPublicKey[publicKey] {
        let currentTimestamp = current.createdAt.timestamp
        let candidateTimestamp = event.createdAt.timestamp
        guard candidateTimestamp > currentTimestamp
          || (candidateTimestamp == currentTimestamp && event.id > current.id)
        else {
          continue
        }
      }
      newestByPublicKey[publicKey] = event
      changedByPublicKey[publicKey] = event
    }

    return changedByPublicKey
  }
}

enum ProfileMetadataHydrationPlan {
  static let batchSize = 40

  /// Preserves first-seen order and covers every valid key. Batching limits
  /// request size and concurrency; it never truncates the caller's list.
  static func batches(for publicKeys: [String]) -> [[String]] {
    var seen = Set<String>()
    let normalized = publicKeys.compactMap { value -> String? in
      let key = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard ProfileSearchProfile.isValidPublicKey(key), seen.insert(key).inserted else {
        return nil
      }
      return key
    }

    return stride(from: 0, to: normalized.count, by: batchSize).map { start in
      Array(normalized[start..<min(start + batchSize, normalized.count)])
    }
  }

  /// The relays to ask for one author's profile: where the author publishes
  /// first, then the relays this device already uses. The fetcher keeps only
  /// the first few relays, so the author's own never fall behind shared ones.
  static func relayURLs(authorWriteRelays: [URL], shared: [URL]) -> [URL] {
    PublishedRelayListPolicy.uniqueURLs(authorWriteRelays + shared)
  }

  /// The relays every metadata batch asks. Indexers keep kind `0` for most
  /// people, so they always take their place first and the active relays fill
  /// the rest; a device with many active relays must not push them out of the
  /// fetcher's bounded list.
  static func sharedRelayURLs(active: [URL], indexers: [URL], limit: Int) -> [URL] {
    Array(PublishedRelayListPolicy.uniqueURLs(indexers + active).prefix(max(limit, 0)))
  }
}

/// One screen's request for missing profiles. As a task identity it runs the
/// request again when the keys or their External Relay Reads permission change.
struct ProfileHydrationRequest: Hashable {
  let publicKeys: [String]
  let allowsExternalRelayReads: Bool
}

@MainActor
final class ProfileMetadataHydrator {
  static let shared = ProfileMetadataHydrator()

  private static let refreshInterval: TimeInterval = 60 * 10
  /// Keys a displayed batch asks again on their own write relays when the
  /// shared relays had nothing for them. Bounded because each one first
  /// looks up the author's relay list.
  static let maximumAuthorWriteRelayFallbacks = 8
  /// When each key was last asked, and whether that request could reach its
  /// own write relays. A key asked only on the shared relays is due again as
  /// soon as a request may reach them (External Relay Reads was allowed).
  private struct Attempt {
    let date: Date
    let couldAskAuthorWriteRelays: Bool
  }
  private var lastAttempts: [String: Attempt] = [:]
  private var inFlightPublicKeys = Set<String>()
  private var attemptEpoch = 0

  /// Clears cooldown history after Wipe Local Data so wiped profiles are
  /// requested again immediately once relays reconnect.
  func resetAttempts() {
    attemptEpoch += 1
    lastAttempts.removeAll()
  }

  /// Hydrates an arbitrary number of profiles without applying a total cap.
  /// Batches run serially so opening a large contact list does not create an
  /// unbounded fan-out of relay requests.
  func hydrateAll(
    publicKeys: [String],
    nostrData: NostrData,
    force: Bool = false
  ) async {
    for batch in ProfileMetadataHydrationPlan.batches(for: publicKeys) {
      guard !Task.isCancelled else { return }
      await hydrate(publicKeys: batch, nostrData: nostrData, force: force)
    }
  }

  /// Keeps the profiles of the keys stored on this device current. Their rows
  /// only read the cache, and nothing else asks for a key that is not the
  /// active one, so each is asked where it publishes (its NIP-65 write relays)
  /// before the relays this device already uses.
  func hydrateStoredKeys(
    publicKeys: [String],
    nostrData: NostrData,
    force: Bool = false
  ) async {
    for batch in ProfileMetadataHydrationPlan.batches(for: publicKeys) {
      guard !Task.isCancelled else { return }
      await hydrate(
        publicKeys: batch,
        nostrData: nostrData,
        force: force,
        asksAuthorWriteRelays: true
      )
    }
  }

  /// Profiles a screen is showing right now without a name, picture, about or
  /// NIP-05. Keys already described in the cache are skipped. The request runs
  /// on its own task, not the view's, so a list that changes while it is out
  /// never cancels it and leaves keys marked as asked but never answered. A key
  /// the shared relays do not know is then asked on its own write relays, but
  /// only when `allowsExternalRelayReads`: those relays are outside the
  /// selected account's configured set (External Relay Reads).
  func requestMissingProfiles(
    publicKeys: [String],
    nostrData: NostrData,
    allowsExternalRelayReads: Bool,
    onUpdate: (@MainActor () -> Void)? = nil
  ) {
    let missing = Self.publicKeysMissingDisplayMetadata(
      publicKeys,
      modelContainer: nostrData.modelContainer
    )
    guard !missing.isEmpty else { return }

    Task { [weak nostrData] in
      for batch in ProfileMetadataHydrationPlan.batches(for: missing) {
        guard let nostrData else { return }
        await self.hydrate(
          publicKeys: batch,
          nostrData: nostrData,
          fallsBackToAuthorWriteRelays: allowsExternalRelayReads,
          onUpdate: onUpdate
        )
      }
    }
  }

  /// Valid keys, in the order given, that have no cached profile or one with
  /// nothing to display yet.
  static func publicKeysMissingDisplayMetadata(
    _ publicKeys: [String],
    modelContainer: ModelContainer
  ) -> [String] {
    let requested = ProfileMetadataHydrationPlan.batches(for: publicKeys).flatMap { $0 }
    guard !requested.isEmpty else { return [] }

    let requestedSet = Set(requested)
    let context = ModelContext(modelContainer)
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { requestedSet.contains($0.publicKey) }
    )
    let described = Set(
      ((try? context.fetch(descriptor)) ?? [])
        .filter(\.hasFeedDisplayMetadata)
        .map(\.publicKey)
    )
    return requested.filter { !described.contains($0) }
  }

  func hydrate(
    publicKeys: [String],
    nostrData: NostrData,
    force: Bool = false,
    asksAuthorWriteRelays: Bool = false,
    fallsBackToAuthorWriteRelays: Bool = false,
    onUpdate: (@MainActor () -> Void)? = nil
  ) async {
    let now = Date()
    var requested = Array(
      Set(
        publicKeys
          .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
          .filter(ProfileSearchProfile.isValidPublicKey)
      )
      .prefix(ProfileMetadataBatchFetcher.maximumPublicKeys)
    )

    // Profiles already in the event store are shown from there, without the
    // network. Only an explicit refresh (`force`, or the keys stored on this
    // device, asked where they publish) still asks the relays for them.
    let stored = await nostrData.loadStoredProfiles(
      publicKeys: requested.filter { !inFlightPublicKeys.contains($0) }
    )
    if !stored.isEmpty {
      onUpdate?()
    }
    let servedFromStore = !force && !asksAuthorWriteRelays
      ? Set(
        stored.compactMap { event -> String? in
          guard RUserProfile.create(with: event)?.hasFeedDisplayMetadata == true else {
            return nil
          }
          return event.publicKey.lowercased()
        }
      )
      : []
    requested.removeAll { servedFromStore.contains($0) }
    guard nostrData.isNetworkEnabled else { return }
    verifyNIP05Identifiers(of: servedFromStore, nostrData: nostrData)
    let canAskAuthorWriteRelays = asksAuthorWriteRelays || fallsBackToAuthorWriteRelays
    let due = requested.filter { publicKey in
      guard !inFlightPublicKeys.contains(publicKey) else { return false }
      guard !force, let lastAttempt = lastAttempts[publicKey] else { return true }
      if canAskAuthorWriteRelays, !lastAttempt.couldAskAuthorWriteRelays { return true }
      return now.timeIntervalSince(lastAttempt.date) >= Self.refreshInterval
    }
    guard !due.isEmpty else { return }

    let epoch = attemptEpoch
    inFlightPublicKeys.formUnion(due)
    due.forEach {
      lastAttempts[$0] = Attempt(date: now, couldAskAuthorWriteRelays: canAskAuthorWriteRelays)
    }
    defer {
      inFlightPublicKeys.subtract(due)
      if attemptEpoch != epoch {
        due.forEach { lastAttempts.removeValue(forKey: $0) }
      }
    }

    let relayURLs = ProfileMetadataHydrationPlan.sharedRelayURLs(
      active: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      indexers: PublishedRelayListPolicy.indexerRelayURLs,
      limit: ProfileMetadataBatchFetcher.maximumRelayCount
    )

    if asksAuthorWriteRelays {
      await fetchFromAuthorWriteRelays(
        due,
        sharedRelayURLs: relayURLs,
        nostrData: nostrData,
        onUpdate: onUpdate
      )
    } else {
      let eventsByPublicKey = await ProfileMetadataBatchFetcher.fetch(
        publicKeys: due,
        relayURLs: relayURLs
      ) { [weak nostrData] batchEvents in
        guard let nostrData, self.attemptEpoch == epoch else { return }
        self.persistAndNotify(batchEvents, nostrData: nostrData, onUpdate: onUpdate)
      }
      guard attemptEpoch == epoch else { return }

      let unanswered = due.filter { eventsByPublicKey[$0] == nil }
      if Task.isCancelled {
        // A cancelled batch may have been cut short; what it did not get stays due.
        unanswered.forEach { lastAttempts[$0] = nil }
      } else if fallsBackToAuthorWriteRelays, !unanswered.isEmpty {
        await fetchFromAuthorWriteRelays(
          Array(unanswered.prefix(Self.maximumAuthorWriteRelayFallbacks)),
          sharedRelayURLs: relayURLs,
          nostrData: nostrData,
          onUpdate: onUpdate
        )
      }
    }

    guard attemptEpoch == epoch else { return }
    verifyNIP05Identifiers(of: Set(due), nostrData: nostrData)
  }

  private func persistAndNotify(
    _ eventsByPublicKey: [String: Event],
    nostrData: NostrData,
    onUpdate: (@MainActor () -> Void)?
  ) {
    var updatedKeys = Set<String>()
    for (publicKey, event) in eventsByPublicKey {
      if nostrData.persistPublishedProfileMetadata(event) {
        updatedKeys.insert(publicKey)
      }
    }
    if !updatedKeys.isEmpty {
      verifyNIP05Identifiers(of: updatedKeys, nostrData: nostrData)
      onUpdate?()
    }
  }

  /// Cache rows may already contain an identifier. Verification is
  /// deliberately separate from metadata discovery and uses its own bounded
  /// gate, so profile images and names never wait on a well-known endpoint.
  private func verifyNIP05Identifiers(of publicKeys: Set<String>, nostrData: NostrData) {
    guard !publicKeys.isEmpty else { return }
    let context = ModelContext(nostrData.modelContainer)
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { publicKeys.contains($0.publicKey) }
    )
    let verificationTargets = ((try? context.fetch(descriptor)) ?? []).compactMap {
      profile -> (String, String)? in
      let identifier = profile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
      guard NIP05.parse(identifier) != nil else { return nil }
      return (profile.publicKey, identifier)
    }

    for (publicKey, identifier) in verificationTargets {
      Task { @MainActor [weak nostrData] in
        await nostrData?.verifyNIP05IfNeeded(
          forPublicKey: publicKey,
          identifier: identifier
        )
      }
    }
  }

  /// One key at a time, each on its own relays first, and stored as it
  /// arrives so a slow relay of one key never holds another key's name back.
  private func fetchFromAuthorWriteRelays(
    _ publicKeys: [String],
    sharedRelayURLs: [URL],
    nostrData: NostrData,
    onUpdate: (@MainActor () -> Void)? = nil
  ) async {
    for (index, publicKey) in publicKeys.enumerated() {
      guard !Task.isCancelled else {
        // Keys not asked yet stay due instead of waiting out the interval.
        publicKeys[index...].forEach { lastAttempts[$0] = nil }
        return
      }
      let writeRelayURLs = await AuthorOutboxLookup.writeRelayURLs(
        for: publicKey,
        discoveryRelayURLs: sharedRelayURLs,
        modelContainer: nostrData.modelContainer
      )
      let eventsByPublicKey = await ProfileMetadataBatchFetcher.fetch(
        publicKeys: [publicKey],
        relayURLs: ProfileMetadataHydrationPlan.relayURLs(
          authorWriteRelays: writeRelayURLs,
          shared: sharedRelayURLs
        )
      )
      persistAndNotify(eventsByPublicKey, nostrData: nostrData, onUpdate: onUpdate)
    }
  }
}
