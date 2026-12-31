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

  var title: String {
    let detail = item.detail ?? ""
    if item.kind == .zap { return "Zapped \(detail)" }
    return detail.isEmpty ? "Liked" : "Reacted \(detail)"
  }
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

struct ProfileGivenRowView: View {
  let row: ProfileGivenRow

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Label {
        Text("\(row.title) · \(Text(row.item.createdAt, format: dateFormat))")
          .lineLimit(2)
      } icon: {
        Image(systemName: row.item.kind == .zap ? "bolt.fill" : "heart.fill")
          .foregroundStyle(row.item.kind == .zap ? .orange : .red)
          .accessibilityHidden(true)
      }
      .font(.footnote.weight(.semibold))
      .foregroundStyle(.secondary)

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
          showsEventActions: true
        )
      case .person(let publicKey):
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
      }
    }
  }

  private var dateFormat: Date.FormatStyle {
    Calendar.current.isDateInToday(row.item.createdAt)
      ? .dateTime.hour().minute()
      : .dateTime.day().month(.abbreviated).year()
  }
}
