import SwiftData
import SwiftUI

struct ProfileFeedRow: Identifiable, Equatable {
  let item: FeedItem
  let supplement: FeedEventSupplement?

  var id: String { item.id }
}

/// One pin as it is shown, on the profile and in the list of pinned posts.
enum ProfilePinPage: Identifiable, Equatable {
  case event(NostrEventReference)
  case address(NostrAddressReference)
  case note(ProfileFeedRow)
  case article(ProfileArticleRow)

  var id: String {
    switch self {
    case .event(let reference): reference.id
    case .address(let address): address.id
    case .note(let note): note.id
    case .article(let article): article.id
    }
  }

  /// The visible pins in the order of the list. `posts` are the pinned posts
  /// that may be shown; `postsOnly` leaves out articles and other kinds.
  @MainActor
  static func pages(
    of pins: ProfilePins, posts: [ProfileFeedRow], postsOnly: Bool = false,
    contentSafety: ContentSafetyStore
  ) -> [ProfilePinPage] {
    var pages: [String: ProfilePinPage] = [:]
    for post in posts { pages[post.id] = .note(post) }
    if !postsOnly {
      func isVisible(_ row: ProfileArticleRow) -> Bool {
        !NIP40.hasExpired(row.article.expiresAt)
          && !contentSafety.shouldHide(
            eventID: row.article.reference.id, authorPublicKey: row.address.publicKey)
      }
      for reference in pins.events.previews {
        guard let author = reference.publicKey,
          !contentSafety.shouldHide(eventID: reference.id, authorPublicKey: author) else { continue }
        pages[reference.id] = .event(reference)
      }
      for address in pins.otherAddresses where !contentSafety.isBlocked(address.publicKey) {
        pages[address.id] = .address(address)
      }
      for row in pins.articles where isVisible(row) { pages[row.id] = .article(row) }
      for (id, row) in pins.currentEditions where isVisible(row) { pages[id] = .article(row) }
    }
    // A replaced edition and its address can both name the same article.
    var shown = Set<String>()
    return pins.references.compactMap { pages[$0.id] }.filter { shown.insert($0.id).inserted }
  }
}

struct ProfilePinPageView: View {
  let page: ProfilePinPage

  var body: some View {
    switch page {
    case .note(let note):
      FeedEventView(feedItem: note.item, supplement: note.supplement).equatable()
    case .article(let article):
      ProfileArticleCard(row: article)
    case .address(let address):
      AddressableReferencePreview(reference: address)
    case .event(let reference):
      EventReferencePreview(
        reference: reference, sourceEventID: "", missingTitle: "Pinned event not found.",
        unloadableTitle: "Couldn’t load pinned event.", unavailableTitle: "Pinned event unavailable.",
        loadingTitle: "Loading pinned event", accessibilityNoun: "pinned event")
    }
  }
}

struct ProfileArticleCard: View {
  let row: ProfileArticleRow

  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var navigation: AppNavigation

  var body: some View {
    if row.article.contentPresentation(hideGeneralWarnings: coordinator.hideGeneralContentWarnings)
      == .sensitiveUnavailable {
      let reason = ContentSafetyPolicy.contentWarning(from: row.article.tags).reason
      let canOpen = row.article.contentPresentation(hideGeneralWarnings: false) == .display
      SensitiveContentUnavailableView(reason: reason.isEmpty ? "Sensitive content" : reason,
        onViewAnyway: canOpen ? { navigation.push(.article(.address(row.address))) } : nil)
    } else {
      ThreadArticleCard(address: row.address, article: row.article.article)
    }
  }
}

/// Every post an account has pinned, one under the other. Opened from a link to
/// its pin list (kind 10001). The list is replaceable, so this is always the
/// newest one, whichever edition the link named.
struct PinnedPostsView: View {
  private static let contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 16, trailing: 0)

  let publicKey: String

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @Environment(\.modelContext) private var modelContext

  @StateObject private var head = ProfileHeadLoader()
  @StateObject private var pins = ProfilePinsController()
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var pullRefresh = FeedPullRefresh()
  @ObservedObject private var network = NetworkPathMonitor.shared
  @State private var finishedScope: ProfileSectionScope?

  init(publicKey: String) {
    self.publicKey = publicKey.lowercased()
  }

  /// What the space under the last pin says.
  enum Status: Equatable {
    case loading, none, unavailable, failed, blocked, hidden

    static func current(
      isBlocked: Bool, hasPages: Bool, hasPins: Bool, isLoading: Bool, wasAnswered: Bool
    ) -> Self {
      if isBlocked { return .blocked }
      if hasPages { return .hidden }
      if isLoading { return .loading }
      if hasPins { return .unavailable }
      return wasAnswered ? .none : .failed
    }
  }

  private var readsExternalRelays: Bool { !keyManager.requiresAuthenticationForExternalRelayReads }

  private var isBlocked: Bool {
    publicKey != keyManager.selectedPublicKeyHex && contentSafety.isBlocked(publicKey)
  }

  private var scope: ProfileSectionScope? {
    isBlocked ? nil : ProfileSectionScope(
      author: publicKey,
      activeRelays: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      allowsExternalRelayReads: readsExternalRelays || keyManager.storedPublicKeyHexes.contains(publicKey),
      canUseNetwork: nostrData.isNetworkEnabled && network.isConnected,
      dataEpoch: nostrData.localDataEpoch, viewer: keyManager.selectedPublicKeyHex)
  }

  private struct Load: Hashable {
    let scope: ProfileSectionScope?
    let readsRelayHints: Bool
  }

  private var visiblePosts: [FeedItem] {
    isBlocked ? [] : pins.items.filter { !contentSafety.shouldHide(feedItem: $0) }
  }

  private var pages: [ProfilePinPage] {
    guard !isBlocked else { return [] }
    return ProfilePinPage.pages(
      of: pins.snapshot,
      posts: visiblePosts.map { ProfileFeedRow(item: $0, supplement: supplementStore.supplement(for: $0)) },
      contentSafety: contentSafety)
  }

  var body: some View {
    let pages = pages
    FeedRefreshContainer(pullRefresh: pullRefresh) {
      FeedCollectionView(
        header: publicKey,
        rows: pages,
        footer: Status.current(
          isBlocked: isBlocked, hasPages: !pages.isEmpty, hasPins: !pins.snapshot.references.isEmpty,
          isLoading: finishedScope != scope, wasAnswered: pins.wasAnswered),
        contentIdentity: publicKey,
        rowSpacing: 16,
        contentInsets: Self.contentInsets,
        headerContent: { author in
          Button {
            navigation.push(.profile(publicKey: author))
          } label: {
            HStack {
              EmbeddedAuthorLabel(
                publicKey: author, allowsExternalRelayReads: readsExternalRelays, isProminent: true)
              Spacer()
              Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityHint("Opens the profile")
          .padding(.horizontal)
          .padding(.vertical, 8)
          .frame(maxWidth: ReadingColumn.width)
          .frame(maxWidth: .infinity)
          .feedCellEnvironment(cellEnvironment)
        },
        rowContent: { page in
          VStack(spacing: EventCardLayoutMetrics.dividerSpacing) {
            ProfilePinPageView(page: page)
              .frame(maxWidth: .infinity, alignment: .leading)
              .padding(.horizontal)
            Divider()
          }
          .frame(maxWidth: ReadingColumn.width)
          .frame(maxWidth: .infinity)
          .feedCellEnvironment(cellEnvironment)
        },
        footerContent: { status in
          footer(status)
            .frame(maxWidth: ReadingColumn.width)
            .frame(maxWidth: .infinity)
            .feedCellEnvironment(cellEnvironment)
        },
        onNearEnd: {},
        onPull: pullRefresh.updatePull,
        onDragEnded: {
          if pullRefresh.dragEnded() == .refresh { refresh() }
        }
      )
      .ignoresSafeArea(.container, edges: .vertical)
    }
    .feedEventPresentations(eventPresenter)
    .navigationTitle("Pinned Posts")
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityAction(named: "Refresh", refresh)
    .task(id: Load(scope: scope, readsRelayHints: readsExternalRelays)) {
      await load()
    }
    .task(id: visiblePosts.map(\.id)) {
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      supplementStore.update(
        items: visiblePosts, selectedPublicKeyHex: keyManager.selectedPublicKeyHex,
        allowsExternalRelayReads: readsExternalRelays)
    }
    .onChange(of: keyManager.selectedPublicKeyHex) { _, selected in
      supplementStore.updateSelectionPublicKey(selected)
    }
    .onDisappear {
      pullRefresh.reset()
      head.cancelUnfinished()
    }
  }

  @ViewBuilder
  private func footer(_ status: Status) -> some View {
    switch status {
    case .loading:
      EventCardSkeleton(accessibilityLabel: "Loading pinned posts", fadesBottom: true)
        .padding(.horizontal)
        .opacity(0.9)
    case .none:
      PlaceholderStatusView(
        message: Text(readsExternalRelays ? "No pinned posts." : "No pinned posts on your relays."),
        minHeight: 140)
    case .unavailable:
      PlaceholderStatusView(message: Text("The pinned posts aren’t available."), minHeight: 140)
    case .failed:
      PlaceholderStatusView(
        message: Text("Couldn’t load pinned posts."), minHeight: 140,
        action: PlaceholderAction(title: "Try Again", handler: refresh))
    case .blocked:
      PlaceholderStatusView(message: Text("You blocked this account."), minHeight: 140)
    case .hidden:
      EmptyView()
    }
  }

  private var cellEnvironment: FeedCellEnvironment {
    FeedCellEnvironment(
      nostrData: nostrData, navigation: navigation, keyManager: keyManager, coordinator: coordinator,
      contentSafety: contentSafety, mediaPresenter: mediaPresenter, eventPresenter: eventPresenter,
      modelContext: modelContext)
  }

  private func load() async {
    guard let scope else { return }
    await pins.load(
      scope, readsRelayHints: readsExternalRelays, askedRelays: { head.askedRelays }
    ) { scope in
      await head.load(
        scope, source: nostrData.profileHeadSource(publicKey: publicKey),
        relayPlan: nostrData.profileRelays)
    }
    if !Task.isCancelled { finishedScope = scope }
  }

  private func refresh() {
    guard let scope else { return }
    pullRefresh.refresh {
      head.start(
        scope, refresh: true, source: nostrData.profileHeadSource(publicKey: publicKey),
        relayPlan: nostrData.profileRelays)
      await load()
    }
  }
}
