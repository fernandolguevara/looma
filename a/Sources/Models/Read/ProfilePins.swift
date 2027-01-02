import Combine
import Foundation
import NostrKit

/// Public NIP-51 pins. The signed list is metadata, never a timeline row.
struct ProfilePins {
  static let kind = 10001
  enum Reference: Hashable {
    case event(String)
    case address(NostrAddressReference)

    var id: String {
      switch self {
      case .event(let id): id
      case .address(let address): address.coordinate
      }
    }
  }

  let references: [Reference]
  /// Where each pin's tag says it can be found, by reference ID.
  var relayHints: [String: URL] = [:]
  struct ResolvedEvents {
    var items: [FeedItem] = []
    var previews: [NostrEventReference] = []
    var storedIDs = Set<String>()
    /// The address of each article pinned by the ID of one edition.
    var editions: [String: NostrAddressReference] = [:]
  }

  var events = ResolvedEvents()
  var items: [FeedItem] { events.items }
  var articles: [ProfileArticleRow] = []
  /// The stored article for each pinned edition that its author has replaced,
  /// by the pinned event ID.
  var currentEditions: [String: ProfileArticleRow] = [:]

  var otherAddresses: [NostrAddressReference] {
    references.compactMap {
      guard case .address(let address) = $0, address.isUnsupported else { return nil }
      return address
    }
  }

  var ids: [String] {
    references.compactMap { if case .event(let id) = $0 { id } else { nil } }
  }

  // Keep each author paired with its own identifiers, including case and colons.
  var articleBatches: [(author: String, identifiers: [String], relayHints: [URL])] {
    let addresses = references.compactMap { ref -> NostrAddressReference? in
      if case .address(let address) = ref, address.isArticle { return address }
      return nil
    }
    return Dictionary(grouping: addresses, by: \.publicKey).flatMap { author, group in
      stride(from: 0, to: group.count, by: 100).map { start in
        let batch = group[start...].prefix(100)
        return (author, batch.map(\.identifier), batch.compactMap { relayHints[$0.coordinate] })
      }
    }
  }

  func readArticles(store: NostrEventStore) async throws -> [ProfileArticleRow] {
    var rows: [String: ProfileArticleRow] = [:]
    for batch in articleBatches {
      try Task.checkCancellation()
      let events = try await store.events(matching: StoreFilter(
        authors: [batch.author], kinds: [NostrAddressReference.articleKind], tags: ["d": batch.identifiers]
      ))
      for event in events {
        if let row = ProfileArticleRow(event: event) { rows[row.id] = row }
      }
    }
    return references.compactMap { rows[$0.id] }
  }

  static func read(author: String, store: NostrEventStore) async throws -> Self {
    let list = try await store.events(matching: StoreFilter(
      authors: [author], kinds: [kind], limit: 1
    )).first
    var seen = Set<String>()
    var relayHints: [String: URL] = [:]
    let references = (list?.tags ?? []).compactMap { tag -> Reference? in
      guard let value = tag.otherInformation.first else { return nil }
      let reference: Reference
      switch tag.id {
      case "e":
        guard value.utf8.count == 64, value.allSatisfy(\.isHexDigit) else { return nil }
        reference = .event(value.lowercased())
      case "a":
        guard let address = NostrAddressReference(
          coordinate: value, relayHint: tag.otherInformation.dropFirst().first
        ) else { return nil }
        reference = .address(address)
      default: return nil
      }
      if relayHints[reference.id] == nil, let hint = tag.otherInformation.dropFirst().first, !hint.isEmpty {
        relayHints[reference.id] = PublishedRelayListPolicy.normalizedRelayURL(hint)
      }
      return seen.insert(reference.id).inserted ? reference : nil
    }
    var pins = Self(references: references, relayHints: relayHints)
    pins.events = try await resolve(ids: pins.ids, store: store)
    pins.articles = try await pins.readArticles(store: store)
    return pins
  }

  /// An e tag gives no kind. Match the signed event by ID before choosing a
  /// post renderer, an exact-edition preview, or the standard Copy ID card.
  static func resolve(ids: [String], store: NostrEventStore) async throws -> ResolvedEvents {
    var resolved = ResolvedEvents()
    for start in stride(from: 0, to: ids.count, by: 100) {
      try Task.checkCancellation()
      let batch = Array(ids[start...].prefix(100))
      let events = try await store.events(matching: StoreFilter(ids: batch))
      let indexed = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
      let posts = FeedStoreReader.items(from: events, store: store)
      let byID = Dictionary(uniqueKeysWithValues: posts.map { ($0.id, $0) })
      for id in batch {
        guard let event = indexed[id] else { continue }
        resolved.storedIDs.insert(id)
        resolved.editions[id] = ProfileArticleRow(event: event)?.address
        if let item = byID[id] ?? FeedItem(commentEvent: event) {
          if !item.isBlankNote { resolved.items.append(item) }
        } else if !TextNoteFeedPolicy.rawEventKinds.contains(event.kind.integerValue) {
          resolved.previews.append(NostrEventReference(
            id: id, kind: event.kind.integerValue, publicKey: event.publicKey))
        }
      }
    }
    return resolved
  }

  /// The store keeps only an article's newest edition. A pin that names an
  /// older one shows the current article, unless its author deleted that edition.
  static func currentEditions(
    of editions: [String: NostrAddressReference], store: NostrEventStore
  ) async throws -> [String: ProfileArticleRow] {
    guard !editions.isEmpty else { return [:] }
    let deletions = store.deletedAuthorsNow(for: Set(editions.keys))
    var rows: [String: ProfileArticleRow] = [:]
    for (id, address) in editions where deletions[id]?.contains(address.publicKey) != true {
      try Task.checkCancellation()
      rows[id] = try await store.events(matching: StoreFilter(
        authors: [address.publicKey], kinds: [address.kind], tags: ["d": [address.identifier]], limit: 1
      )).first.flatMap(ProfileArticleRow.init(event:))
    }
    return rows
  }

  static func promoting(_ pins: [FeedItem], in history: [FeedItem]) -> [FeedItem] {
    guard !pins.isEmpty else { return history }
    let ids = Set(pins.map(\.id))
    return pins + history.filter { !ids.contains($0.id) }
  }
}

@MainActor
final class ProfilePinsController: ObservableObject {
  @Published private(set) var snapshot = ProfilePins(references: [])
  var items: [FeedItem] { snapshot.items }

  /// The profile read whose list these pins finished loading. Showing the
  /// profile again asks for the pinned events only after a new read.
  private struct Source: Equatable {
    let runID: Int
    let readsRelayHints: Bool
  }

  /// A relay answered for this author's list, so an empty one means no pins.
  var wasAnswered: Bool { settledSource != nil }

  private var author: String?
  private var dataEpoch: Int?
  private var settledSource: Source?
  /// Addresses of the pinned article editions seen so far, by event ID.
  private var editions: [String: NostrAddressReference] = [:]
  private var request = 0

  typealias Query = @MainActor @Sendable (String, [URL]) async -> EmbeddedEventLookup.QueryResult
  private let store: NostrEventStore
  private let query: Query

  init(store: NostrEventStore = .shared, query: @escaping Query = { filter, relays in
    await EmbeddedEventLookup.query(filterJSON: filter, relays: relays, stopsAtFirstEvent: false)
  }) {
    self.store = store
    self.query = query
  }

  /// Publishes what the store holds for the pinned IDs.
  private func publishEvents(ids: [String], ticket: Int) async throws {
    let updated = try await ProfilePins.resolve(ids: ids, store: store)
    guard request == ticket, !Task.isCancelled else { return }
    snapshot.events = updated
    editions.merge(updated.editions) { _, new in new }
  }

  // The list is settled. Each referenced ID is immutable, so publish verified
  // matches as the store receives them, including from the concurrent feed.
  private func resolveBatch(_ batch: [String], ids: [String], relays: [URL], ticket: Int) async {
    guard let filter = EmbeddedEventLookup.filterJSON(["ids": batch]) else { return }
    await withTaskGroup(of: Bool.self) { group in
      group.addTask { @MainActor [self] in
        rememberEditions(in: await query(filter, relays).events, ids: batch, ticket: ticket)
        return true
      }
      group.addTask { @MainActor [self] in
        let watch = StoreFilter(ids: batch)
        do {
          var previous = Set<String>()
          for try await events in store.observe(watch) {
            guard request == ticket, !Task.isCancelled else { return true }
            let found = Set(events.map(\.id))
            guard found != previous else { continue }
            previous = found
            try await publishEvents(ids: ids, ticket: ticket)
            guard request == ticket, !Task.isCancelled else { return true }
            if found.count == batch.count { return true }
          }
        } catch {
          // Losing observation must not cancel an incomplete relay request.
          return false
        }
        return false
      }
      for await finished in group where finished {
        group.cancelAll()
        break
      }
    }
  }

  /// The store refuses an edition older than the one it has, so the signed
  /// answer is the only place that names the article.
  private func rememberEditions(in events: [Event], ids: [String], ticket: Int) {
    guard request == ticket else { return }
    for event in events where ids.contains(event.id) {
      if let address = ProfileArticleRow(event: event)?.address { editions[event.id] = address }
    }
  }

  private func missingIDs(in list: ProfilePins) -> [String] {
    list.ids.filter { !snapshot.events.storedIDs.contains($0) && editions[$0] == nil }
  }

  // Asks each hinted relay only for the posts its own hints name, and only
  // for those the profile's relays did not have.
  private func resolveHints(_ list: ProfilePins, asked: [URL], ticket: Int) async {
    let missing = missingIDs(in: list)
    let askedKeys = Set(asked.map(PublishedRelayListPolicy.normalizedString))
    let idsByRelay = Dictionary(grouping: missing.filter { id in
      list.relayHints[id].map { !askedKeys.contains(PublishedRelayListPolicy.normalizedString($0)) } == true
    }) { list.relayHints[$0]! }
    guard !idsByRelay.isEmpty else { return }
    let gate = RequestGate(limit: EmbeddedEventLookup.maximumConcurrentRelays)
    await withTaskGroup(of: Void.self) { group in
      for (relay, ids) in idsByRelay {
        for start in stride(from: 0, to: ids.count, by: 100) {
          let batch = Array(ids[start...].prefix(100))
          guard let filter = EmbeddedEventLookup.filterJSON(["ids": batch]) else { continue }
          group.addTask { @MainActor [self] in
            await gate.acquire()
            if !Task.isCancelled {
              rememberEditions(in: await query(filter, [relay]).events, ids: batch, ticket: ticket)
            }
            await gate.release()
          }
        }
      }
    }
  }

  // Articles are addressable. Refresh even cached editions and wait for all
  // sources before publishing the store's newest edition per coordinate.
  private func refreshArticles(_ list: ProfilePins, relays: [URL], readsRelayHints: Bool, ticket: Int) async {
    let batches = list.articleBatches
    guard !batches.isEmpty else { return }
    for batch in batches {
      guard request == ticket, !Task.isCancelled, let filter = EmbeddedEventLookup.filterJSON([
        "authors": [batch.author], "kinds": [NostrAddressReference.articleKind], "#d": batch.identifiers
      ]) else { return }
      _ = await query(
        filter, PublishedRelayListPolicy.uniqueURLs(relays + (readsRelayHints ? batch.relayHints : [])))
    }
    await RelayEventIngester.shared.flushNow()
    guard let rows = try? await list.readArticles(store: store), request == ticket, !Task.isCancelled
    else { return }
    snapshot.articles = rows
  }

  /// One slow relay must not hold back the pins another already sent. The
  /// store keeps only the newest list, so each one shown is newer than the
  /// last. The complete read still decides which list stays.
  private func showArrivingLists(
    author: String, askedRelays: @escaping @MainActor () -> [URL], ticket: Int
  ) async {
    var lookup: Task<Void, Never>?
    defer { lookup?.cancel() }
    do {
      let lists = store.observe(StoreFilter(authors: [author], kinds: [ProfilePins.kind], limit: 1))
      for try await _ in lists {
        guard request == ticket, !Task.isCancelled else { return }
        let list = try await readStored(author: author)
        guard request == ticket, !Task.isCancelled else { return }
        guard list.references != snapshot.references else { continue }
        lookup?.cancel()
        snapshot = list
        editions.merge(list.events.editions) { _, new in new }
        let missing = missingIDs(in: list)
        let relays = askedRelays()
        guard !missing.isEmpty, !relays.isEmpty else { continue }
        lookup = Task {
          for start in stride(from: 0, to: missing.count, by: 100) where !Task.isCancelled {
            await resolveBatch(
              Array(missing[start...].prefix(100)), ids: list.ids, relays: relays, ticket: ticket)
          }
          // The answer can end before the store reports its last events.
          await RelayEventIngester.shared.flushNow()
          guard !Task.isCancelled else { return }
          try? await publishEvents(ids: list.ids, ticket: ticket)
        }
      }
    } catch {
      // The complete read that follows shows the list.
    }
  }

  /// The list, its posts and its articles as the store has them now.
  private func readStored(author: String) async throws -> ProfilePins {
    var pins = try await ProfilePins.read(author: author, store: store)
    let known = editions.merging(pins.events.editions) { _, new in new }
    pins.currentEditions = try await ProfilePins.currentEditions(
      of: replaced(known, in: pins), store: store)
    return pins
  }

  private func replaced(
    _ editions: [String: NostrAddressReference], in pins: ProfilePins
  ) -> [String: NostrAddressReference] {
    let ids = Set(pins.ids)
    return editions.filter { ids.contains($0.key) && !pins.events.storedIDs.contains($0.key) }
  }

  /// `readsRelayHints` lets the relays named by the pins' own tags be asked.
  /// An approval for this profile's relays does not cover them. `readList`
  /// returns once the newest list any permitted relay has is stored
  /// (`ProfileHeadLoader`). Until then a list that replaces the stored one is
  /// shown as it arrives, and `askedRelays` are asked for its posts.
  func load(
    _ scope: ProfileSectionScope, readsRelayHints: Bool = false,
    askedRelays: @escaping @MainActor () -> [URL] = { [] },
    readList: (ProfileSectionScope) async -> ProfileHeadLoader.Coverage
  ) async {
    request += 1
    let ticket = request
    let author = scope.author.lowercased()
    if self.author != author || dataEpoch != scope.dataEpoch {
      snapshot = ProfilePins(references: [])
      editions = [:]
      settledSource = nil
    }
    self.author = author
    dataEpoch = scope.dataEpoch
    func current() -> Bool { request == ticket && !Task.isCancelled }
    do {
      let cached = try await readStored(author: author)
      guard current() else { return }
      snapshot = cached
      editions.merge(cached.events.editions) { _, new in new }
      guard scope.canUseNetwork else { return }
      let arriving = Task { await showArrivingLists(author: author, askedRelays: askedRelays, ticket: ticket) }
      let coverage = await withTaskCancellationHandler {
        await readList(scope)
      } onCancel: {
        arriving.cancel()
      }
      arriving.cancel()
      await arriving.value
      let source = Source(runID: coverage.runID, readsRelayHints: readsRelayHints)
      let relays = coverage.relays
      guard current(), !relays.isEmpty, settledSource != source else { return }
      await RelayEventIngester.shared.flushNow()
      let list = try await readStored(author: author)
      guard current() else { return }
      snapshot = list
      editions.merge(list.events.editions) { _, new in new }
      async let articles: Void = refreshArticles(
        list, relays: relays, readsRelayHints: readsRelayHints, ticket: ticket)
      let missing = missingIDs(in: list)
      for start in stride(from: 0, to: missing.count, by: 100) {
        guard current() else { return }
        await resolveBatch(Array(missing[start...].prefix(100)), ids: list.ids, relays: relays, ticket: ticket)
      }
      if current(), !missing.isEmpty {
        await RelayEventIngester.shared.flushNow()
        try await publishEvents(ids: list.ids, ticket: ticket)
        if readsRelayHints, current() {
          await resolveHints(list, asked: relays, ticket: ticket)
          await RelayEventIngester.shared.flushNow()
          try await publishEvents(ids: list.ids, ticket: ticket)
        }
      }
      await articles
      guard current() else { return }
      let currentEditions = try await ProfilePins.currentEditions(
        of: replaced(editions, in: snapshot), store: store)
      guard current() else { return }
      snapshot.currentEditions = currentEditions
      // With no answer at all, the next visit tries again.
      if coverage.answered { settledSource = source }
    } catch {
      // Keep the last successful read. Pins never block history or its pagination.
    }
  }
}
