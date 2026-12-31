import Foundation
import NostrKit
import SwiftData
import Combine

struct ProfileArticleRow: Identifiable, Equatable {
  let address: NostrAddressReference
  let article: ReferencedArticle

  var id: String { address.coordinate }

  init?(event: Event) {
    let tags = event.tags.map(NostrTag.init(eventTag:))
    guard let address = NostrArticleDocument.address(tags: tags, publicKey: event.publicKey),
      let article = ReferencedArticle(event: event, relayHints: []) else { return nil }
    self.address = address
    self.article = article
  }
}

/// What a section with its own history (Articles, Likes, Zaps) reads for.
struct ProfileSectionScope: Hashable {
  let author: String
  let activeRelays: [URL]
  let allowsExternalRelayReads: Bool
  let canUseNetwork: Bool
  let dataEpoch: Int
  let viewer: String?
}

struct ProfileArticleRelayCursor: Equatable, Sendable {
  var until: Int64?
  var boundaryIDs: Set<String> = []
  var finished = false

  func filter(author: String, pageSize: Int) -> String? {
    var filter: [String: Any] = [
      "authors": [author], "kinds": [NostrAddressReference.articleKind],
      "limit": pageSize + boundaryIDs.count,
    ]
    if let until { filter["until"] = until }
    return EmbeddedEventLookup.filterJSON(filter)
  }

  /// The next query includes the last second, so a page of articles that
  /// share a timestamp cannot hide other editions from that second.
  mutating func record(_ result: NostrOneShotResult, pageSize: Int) {
    guard result.didComplete || result.deniesReads else { return }
    let requested = pageSize + boundaryIDs.count
    if result.deniesReads || result.events.count < requested {
      finished = true
      return
    }

    guard let oldest = result.events.map({ Int64($0.createdAt.timestamp) }).min(),
      until.map({ oldest <= $0 }) ?? true else { return }

    let oldestIDs = Set(result.events.lazy.filter { Int64($0.createdAt.timestamp) == oldest }.map(\.id))
    boundaryIDs = oldest == until ? boundaryIDs.union(oldestIDs) : oldestIDs
    until = oldest
  }
}

@MainActor
final class ProfileArticlesController: ObservableObject {
  typealias Query = @Sendable (_ filter: String, _ relay: URL) async -> NostrOneShotResult

  @Published private(set) var rows: [ProfileArticleRow] = []
  @Published private(set) var isLoading = false
  @Published private(set) var hasReadHistory = false
  @Published private(set) var canLoadOlder = false
  @Published private(set) var shouldRetry = false

  private let store: NostrEventStore
  private let query: Query
  private var author: String?
  private var dataEpoch: Int?
  private var scope: ProfileSectionScope?
  private var sources: [URL: ProfileArticleRelayCursor] = [:]
  private var retryRelays: Set<URL> = []
  private var visibleLimit = 24
  private var hasMoreStored = false
  private var settledInitialQuery = false
  private var request = 0
  private static let pageSize = 24

  init(
    store: NostrEventStore = .shared,
    query: @escaping Query = { filter, relay in
      await NostrOneShotQuery.events(
        matchingFilterJSON: filter, from: relay, timeout: 6, ingestReceivedEvents: false
      )
    }
  ) {
    self.store = store
    self.query = query
  }

  func load(_ scope: ProfileSectionScope, modelContainer: ModelContainer, refresh: Bool = false) async {
    let author = scope.author.lowercased()
    if self.author != author || dataEpoch != scope.dataEpoch {
      rows = []
      visibleLimit = Self.pageSize
      hasMoreStored = false
    }
    self.author = author
    dataEpoch = scope.dataEpoch
    let needsInitialQuery = self.scope != scope || !settledInitialQuery || refresh
    self.scope = scope

    request += 1
    let ticket = request
    if needsInitialQuery {
      sources = [:]
      retryRelays = []
      settledInitialQuery = false
      hasReadHistory = false
      shouldRetry = false
    }

    isLoading = true
    defer { finish(ticket) }
    await readStored(author: author, ticket: ticket)
    guard isCurrent(ticket), needsInitialQuery, scope.canUseNetwork else { return }

    let plan = await AuthorOutboxLookup.relayReadPlan(
      authorPublicKey: scope.allowsExternalRelayReads ? author : nil,
      hintRelayURLs: [], trustedRelayURLs: scope.activeRelays,
      discoveryRelayURLs: scope.activeRelays, modelContainer: modelContainer
    )
    guard isCurrent(ticket) else { return }
    let relays = scope.allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    sources = Dictionary(uniqueKeysWithValues: relays.map { ($0, ProfileArticleRelayCursor()) })
    await fetchPage(author: author, ticket: ticket)
    if isCurrent(ticket) { settledInitialQuery = true }
  }

  func loadOlder() async {
    guard !isLoading, let scope, canLoadOlder else { return }
    let ticket = request
    isLoading = true
    defer { finish(ticket) }
    if !shouldRetry { visibleLimit += Self.pageSize }

    if hasMoreStored && !shouldRetry {
      await readStored(author: scope.author.lowercased(), ticket: ticket)
    } else if scope.canUseNetwork {
      await fetchPage(author: scope.author.lowercased(), ticket: ticket, onlyRetry: shouldRetry)
    }
  }

  private func fetchPage(author: String, ticket: Int, onlyRetry: Bool = false) async {
    let active = sources.filter { !$0.value.finished && retryRelays.contains($0.key) == onlyRetry }
      .sorted { $0.key.absoluteString < $1.key.absoluteString }
    let pageSize = Self.pageSize
    let width = EmbeddedEventLookup.maximumConcurrentRelays
    let query = self.query
    var deliveries: [NostrEventStore.Delivery] = []
    var updatedSources = sources
    var updatedRetries = retryRelays
    var answered = hasReadHistory
    var completedPage = false
    for start in stride(from: 0, to: active.count, by: width) {
      guard isCurrent(ticket) else { return }
      let batch = await withTaskGroup(of: (URL, NostrOneShotResult).self) { group in
        for (relay, cursor) in active[start..<min(start + width, active.count)] {
          guard let filter = cursor.filter(author: author, pageSize: pageSize) else { continue }
          group.addTask {
            let result = await query(filter, relay)
            let events = result.events.filter { event in
              event.publicKey == author && event.kind.integerValue == NostrAddressReference.articleKind
                && (cursor.until.map { Int64(event.createdAt.timestamp) <= $0 } ?? true)
            }
            return (relay, NostrOneShotResult(outcome: result.outcome, events: events, deniesReads: result.deniesReads))
          }
        }
        var pages: [(URL, NostrOneShotResult)] = []
        for await response in group { pages.append(response) }
        return pages
      }
      guard isCurrent(ticket) else { return }
      for (relay, result) in batch {
        let previous = updatedSources[relay]
        updatedSources[relay]?.record(result, pageSize: pageSize)
        answered = answered || result.didComplete
        let madeProgress = updatedSources[relay] != previous
        completedPage = completedPage || (result.didComplete && madeProgress)
        if (!result.didComplete && !result.deniesReads) || !madeProgress {
          updatedRetries.insert(relay)
        } else {
          updatedRetries.remove(relay)
        }
        deliveries += result.events.map { NostrEventStore.Delivery(event: $0, relayURL: relay) }
      }
    }

    // Commit all editions together, using the store's replacement and
    // deletion rules before making a network result visible.
    do {
      if !deliveries.isEmpty { try await store.insertDeliveries(deliveries) }
    } catch {
      guard isCurrent(ticket) else { return }
      retryRelays.formUnion(active.map(\.key))
      shouldRetry = true
      return
    }
    guard isCurrent(ticket) else { return }
    sources = updatedSources
    retryRelays = updatedRetries
    // One completed read is enough to show the history it covered. Failed
    // sources keep their position and get another chance on profile refresh.
    hasReadHistory = answered
    shouldRetry = !completedPage && !retryRelays.isEmpty
    await readStored(author: author, ticket: ticket)
  }

  private func readStored(author: String, ticket: Int) async {
    guard let stored = try? await store.events(matching: StoreFilter(
      authors: [author], kinds: [NostrAddressReference.articleKind], limit: visibleLimit + 1
    )), isCurrent(ticket) else { return }
    hasMoreStored = stored.count > visibleLimit
    rows = stored.prefix(visibleLimit).compactMap(ProfileArticleRow.init(event:))
  }

  private func isCurrent(_ ticket: Int) -> Bool { request == ticket && !Task.isCancelled }

  private func finish(_ ticket: Int) {
    guard request == ticket else { return }
    isLoading = false
    canLoadOlder = hasMoreStored || sources.contains {
      !$0.value.finished && retryRelays.contains($0.key) == shouldRetry
    }
  }
}
