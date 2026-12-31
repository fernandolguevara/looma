// a

import SwiftData
import SwiftUI

/// Full-text search over the posts stored on this device. It asks no relay,
/// so it also answers offline.
@MainActor
@Observable
final class PostSearchController {
  enum Phase: Equatable {
    /// Too little text to search for.
    case idle
    case searching
    case loaded
    case failed
  }

  private(set) var phase = Phase.idle
  /// The query `items` answer. They stay on screen while the next one runs.
  private(set) var resultQuery = ""
  private(set) var items: [FeedItem] = []
  private(set) var coversAllPosts = true
  var canLoadMore: Bool { next != nil }

  @ObservationIgnored private let store: NostrEventStore
  private var next: NostrEventStore.PostSearchCursor?
  @ObservationIgnored private var pageTask: Task<Void, Never>?

  init(store: NostrEventStore = .shared) {
    self.store = store
  }

  /// Runs in the caller's task: a newer query cancels this one.
  func search(_ query: String, pause: Duration = .milliseconds(200)) async {
    pageTask?.cancel()
    pageTask = nil
    guard PostSearchText.matchExpression(for: query) != nil else {
      phase = .idle
      resultQuery = ""
      items = []
      next = nil
      return
    }
    phase = .searching
    do {
      try await Task.sleep(for: pause)
      let page = try await store.searchPosts(query)
      try Task.checkCancellation()
      resultQuery = query
      items = page.items
      next = page.next
      coversAllPosts = page.coversAllPosts
      phase = .loaded
    } catch {
      guard !Task.isCancelled else { return }
      items = []
      next = nil
      phase = .failed
    }
  }

  func loadMore() {
    guard phase == .loaded, pageTask == nil, let next else { return }
    let query = resultQuery
    pageTask = Task { [weak self, store] in
      let page = try? await store.searchPosts(query, after: next)
      guard !Task.isCancelled, let self else { return }
      self.pageTask = nil
      guard let page else { return }
      let known = Set(self.items.map(\.id))
      self.items += page.items.filter { !known.contains($0.id) }
      self.next = page.next
    }
  }
}

struct PostSearchResultsView: View {
  let query: String

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @Environment(\.modelContext) private var modelContext

  @State private var search = PostSearchController()
  @State private var loadedRequest: SearchRequest?
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()

  private struct SearchRequest: Equatable {
    let query: String
    let epoch: Int
  }

  private struct SupplementRequest: Equatable {
    let itemIDs: [String]
    let account: String?
    let allowsExternalRelayReads: Bool
  }

  private struct ResultRow: Identifiable, Equatable {
    let item: FeedItem
    let supplement: FeedEventSupplement?

    var id: String { item.id }
  }

  private struct FooterState: Equatable {
    let canLoadMore: Bool
    let coversAllPosts: Bool
  }

  private var visibleItems: [FeedItem] {
    search.items.filter { !contentSafety.shouldHide(feedItem: $0) }
  }

  var body: some View {
    let items = visibleItems
    Group {
      if items.isEmpty {
        emptyState
      } else {
        results(items)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .feedEventPresentations(eventPresenter)
    .task(id: SearchRequest(query: query, epoch: nostrData.localDataEpoch)) {
      let request = SearchRequest(query: query, epoch: nostrData.localDataEpoch)
      // Coming back from a post keeps the pages already read.
      guard loadedRequest != request else { return }
      await search.search(query)
      loadedRequest = search.phase == .loaded && !Task.isCancelled ? request : nil
    }
    .task(id: SupplementRequest(
      itemIDs: items.map(\.id), account: keyManager.selectedPublicKeyHex,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )) {
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      supplementStore.update(
        items: items, selectedPublicKeyHex: keyManager.selectedPublicKeyHex,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
      )
    }
  }

  @ViewBuilder
  private var emptyState: some View {
    switch search.phase {
    case .idle:
      ContentUnavailableView(
        "Search Posts", systemImage: "text.magnifyingglass",
        description: Text("Find words in the posts saved on this device.")
      )
    case .searching:
      ProgressView()
    case .loaded where search.canLoadMore:
      // Everything found so far is hidden for this account.
      ProgressView().task(id: search.items.count) { search.loadMore() }
    case .loaded:
      ContentUnavailableView {
        Label("No Results", systemImage: "magnifyingglass")
      } description: {
        Text(search.coversAllPosts
          ? "No post saved on this device has these words."
          : "Older posts are still being prepared for search. Try again in a moment.")
      }
    case .failed:
      ContentUnavailableView {
        Label("Couldn’t Search Posts", systemImage: "exclamationmark.triangle")
      } actions: {
        Button("Try Again") { Task { await search.search(query) } }
          .buttonStyle(.inlineAction)
      }
    }
  }

  private func results(_ items: [FeedItem]) -> some View {
    let environment = FeedCellEnvironment(
      nostrData: nostrData, navigation: navigation, keyManager: keyManager,
      coordinator: coordinator, contentSafety: contentSafety, mediaPresenter: mediaPresenter,
      eventPresenter: eventPresenter, modelContext: modelContext
    )
    return FeedCollectionView(
      header: Optional<Bool>.none,
      rows: items.map { ResultRow(item: $0, supplement: supplementStore.supplement(for: $0)) },
      footer: FooterState(canLoadMore: search.canLoadMore, coversAllPosts: search.coversAllPosts),
      contentIdentity: search.resultQuery,
      rowSpacing: 16,
      contentInsets: NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 16, trailing: 0),
      headerContent: { _ in EmptyView() },
      rowContent: { row in
        VStack(spacing: EventCardLayoutMetrics.dividerSpacing) {
          FeedEventView(feedItem: row.item, supplement: row.supplement)
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
          Divider()
        }
        .frame(maxWidth: ReadingColumn.width)
        .frame(maxWidth: .infinity)
        .feedCellEnvironment(environment)
      },
      footerContent: { state in
        Group {
          if state.canLoadMore {
            ProgressView()
          } else {
            Text(state.coversAllPosts
              ? "Posts saved on this device"
              : "Older posts are still being prepared for search.")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
      },
      onNearEnd: { search.loadMore() },
      onPrefetchRows: { rows in
        EventRenderCache.shared.prerender(rows.map { EventViewModel(feedItem: $0.item) })
      }
    )
    .scrollDismissesKeyboard(.immediately)
    .ignoresSafeArea(.container, edges: .vertical)
  }
}
