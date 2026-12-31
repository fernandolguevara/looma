import Combine
import SwiftUI

/// A like or zap the profile's owner gave: what they did, over what they did
/// it to.
struct ProfileGivenRow: Identifiable, Equatable {
  /// Whether the target is a post, or the person themselves.
  enum Target: Equatable {
    case post(NostrEventReference)
    case person(publicKey: String)
  }

  let item: ActivityItem
  let target: Target

  var id: String { item.id }

  init?(item: ActivityItem) {
    switch item.route {
    case .event(let reference):
      // The author says where to look when the configured relays lack the post.
      target = .post(NostrEventReference(
        id: reference.id, relayHints: reference.relayHints, kind: reference.kind,
        publicKey: item.targetPublicKey.isEmpty ? nil : item.targetPublicKey
      ))
    case .profile(let publicKey):
      guard !publicKey.isEmpty else { return nil }
      target = .person(publicKey: publicKey)
    }
    self.item = item
  }

  /// The legend above the row, in a repost's layout.
  func attribution(by owner: ProfileGivenOwner) -> PostAttribution {
    let detail = item.detail ?? ""
    let mark: PostAttribution.Mark
    let action: String
    if item.kind == .zap {
      mark = .symbol("bolt.fill")
      action = "zapped \(detail.components(separatedBy: Self.separator)[0])"
    } else if detail == "-" || detail == "👎" {
      mark = .symbol("hand.thumbsdown.fill")
      action = "disliked this"
    } else {
      // The emoji someone chose takes the heart's place.
      mark = Self.isEmoji(detail) ? .emoji(detail) : .symbol("heart.fill")
      action = "liked this"
    }
    return PostAttribution(
      mark: mark, publicKey: owner.publicKey, avatarURL: owner.avatarURL,
      displayName: owner.displayName, isVerified: owner.isVerified, action: action,
      date: item.createdAt, comment: comment
    )
  }

  private static func isEmoji(_ text: String) -> Bool {
    guard text.count == 1, let first = text.unicodeScalars.first else { return false }
    return first.properties.isEmojiPresentation
      || (first.properties.isEmoji && text.unicodeScalars.count > 1)
  }

  /// The words sent with a zap.
  var comment: String? {
    guard item.kind == .zap, let range = item.detail?.range(of: Self.separator) else { return nil }
    return item.detail.map { String($0[range.upperBound...]) }
  }

  private static let separator = " · "
}

/// The profile's owner, as the legend of each row names them.
struct ProfileGivenOwner: Equatable {
  let publicKey: String
  let displayName: String
  let avatarURL: URL?
  let isVerified: Bool
}

/// One of the two given lists of a profile. Likes and zaps page on their own,
/// so many likes never push the zaps out of reach.
@MainActor
final class ProfileGivenController: ObservableObject {
  typealias MakeReader = (_ publicKey: String) -> GivenActivityReader
  typealias RelayPlan = (_ scope: ProfileSectionScope) async -> [URL]

  @Published private(set) var rows: [ProfileGivenRow] = []
  @Published private(set) var isLoading = false
  @Published private(set) var canLoadOlder = false
  @Published private(set) var shouldRetry = false

  private var scope: ProfileSectionScope?
  private var relays: [URL] = []
  private var cursor: ActivityCursor?
  private var settledInitialPage = false
  private var request = 0
  private static let pageSize = 20
  /// Receipts that fail validation can empty a page. After this many the
  /// person decides whether to keep searching.
  private static let maximumEmptyPages = 3

  func load(
    _ scope: ProfileSectionScope,
    refresh: Bool = false,
    makeReader: MakeReader,
    relayPlan: RelayPlan
  ) async {
    let reader = makeReader(scope.author)
    if self.scope?.author != scope.author || self.scope?.dataEpoch != scope.dataEpoch {
      rows = []
    }
    let needsInitialPage = self.scope != scope || !settledInitialPage || refresh
    self.scope = scope

    let withdrawn = reader.withdrawnItemIDs(among: rows.map(\.item))
    rows.removeAll { withdrawn.contains($0.id) }
    merge(reader.cachedItems(through: nil, limit: Self.pageSize))
    guard needsInitialPage else { return }

    request += 1
    let ticket = request
    settledInitialPage = false
    shouldRetry = false
    isLoading = true
    defer { finish(ticket) }
    let relays = scope.canUseNetwork ? await relayPlan(scope) : []
    guard isCurrent(ticket) else { return }
    self.relays = relays
    // A refresh starts over: rows already read merge with what comes back.
    cursor = nil
    await readPages(reader, ticket: ticket)
    if isCurrent(ticket) { settledInitialPage = true }
  }

  func loadOlder(makeReader: MakeReader) async {
    guard !isLoading, canLoadOlder || shouldRetry, let scope else { return }
    let ticket = request
    isLoading = true
    defer { finish(ticket) }
    await readPages(makeReader(scope.author), ticket: ticket)
  }

  private func readPages(_ reader: GivenActivityReader, ticket: Int) async {
    for _ in 0..<Self.maximumEmptyPages {
      let page = await reader.page(through: cursor?.until, limit: Self.pageSize, relays: relays)
      guard isCurrent(ticket) else { return }
      shouldRetry = page.exhausted && page.couldNotRead
      canLoadOlder = !page.exhausted
      // A page no relay answered keeps its position for the retry.
      guard !page.exhausted else { return }
      cursor = page.cursor
      if merge(page.items) > 0 { return }
    }
  }

  @discardableResult
  private func merge(_ items: [ActivityItem]) -> Int {
    let known = Set(rows.map(\.id))
    let added = items.compactMap(ProfileGivenRow.init(item:)).filter { !known.contains($0.id) }
    guard !added.isEmpty else { return 0 }
    rows = (rows + added).sorted {
      $0.item.createdAt == $1.item.createdAt
        ? $0.id < $1.id : $0.item.createdAt > $1.item.createdAt
    }
    return added.count
  }

  private func isCurrent(_ ticket: Int) -> Bool { request == ticket && !Task.isCancelled }

  private func finish(_ ticket: Int) {
    guard request == ticket else { return }
    isLoading = false
  }
}

/// Laid out as a repost: the legend over the regular post.
struct ProfileGivenRowView: View {
  let row: ProfileGivenRow
  let owner: ProfileGivenOwner

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager

  var body: some View {
    let attribution = row.attribution(by: owner)
    switch row.target {
    case .post(let reference):
      EventReferencePreview(
        reference: reference,
        sourceEventID: "",
        missingTitle: "Post not found.",
        unloadableTitle: "Couldn’t load the post.",
        unavailableTitle: "Post unavailable.",
        loadingTitle: "Loading post",
        accessibilityNoun: "post",
        role: .attributedPost,
        attribution: attribution
      )
    case .person(let publicKey):
      VStack(alignment: .leading, spacing: 6) {
        PostAttributionHeader(attribution: attribution) { EmptyView() }
        Button {
          navigation.push(.profile(publicKey: publicKey))
        } label: {
          EmbeddedAuthorLabel(
            publicKey: publicKey,
            allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads,
            isProminent: true
          )
          .frame(maxWidth: .infinity, alignment: .leading)
          .embedCard()
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, EventCardLayoutMetrics.contentLeadingInset)
      }
      .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
    }
  }
}
