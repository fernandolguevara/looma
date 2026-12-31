import Combine
import SwiftData
import SwiftUI

/// A like or zap the profile's owner gave, or a zap they received: who did what,
/// over what they did it to.
struct ProfileGivenRow: Identifiable, Equatable {
  /// Whether the target is a post, the person themselves, or the profile the
  /// row is on.
  enum Target: Equatable {
    case post(NostrEventReference)
    case person(publicKey: String)
    case thisProfile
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
    case .profile where item.direction == .received:
      target = .thisProfile
    case .profile(let publicKey):
      guard !publicKey.isEmpty else { return nil }
      target = .person(publicKey: publicKey)
    }
    self.item = item
  }

  /// The legend above the row, in a repost's layout.
  func attribution(by actor: ProfileGivenActor) -> PostAttribution {
    var attribution = PostAttribution(
      publicKey: actor.publicKey, avatarURL: actor.avatarURL, displayName: actor.displayName,
      isVerified: actor.isVerified, action: "liked", date: item.createdAt,
      opensProfile: item.direction == .received && !isAnonymous, comment: comment
    )
    let detail = item.detail ?? ""
    if item.kind == .zap {
      attribution.mark = .symbol("bolt.fill")
      attribution.action = "zapped \(detail.components(separatedBy: Self.separator)[0])"
    } else if detail.isEmpty {
      attribution.reaction = .symbol(PostAttribution.likeSymbol)
    } else {
      attribution.action = "reacted"
      attribution.reaction = detail == "-"
        ? .symbol(PostAttribution.dislikeSymbol)
        // Custom emoji arrive as text of any length.
        : .emoji(String(detail.prefix(24)))
    }
    return attribution
  }

  /// The reader gives received zaps no profile, so only an anonymous one has
  /// this name.
  var isAnonymous: Bool {
    item.kind == .zap && item.direction == .received && item.actorName == "Anonymous"
  }

  /// The words sent with a zap.
  var comment: String? {
    guard item.kind == .zap, let range = item.detail?.range(of: Self.separator) else { return nil }
    return item.detail.map { String($0[range.upperBound...]) }
  }

  private static let separator = " · "
}

/// The person the legend of a row names.
struct ProfileGivenActor: Equatable {
  let publicKey: String
  let displayName: String
  let avatarURL: URL?
  let isVerified: Bool
}

/// One of the like and zap lists of a profile. Likes and zaps page on their own,
/// so many likes never push the zaps out of reach.
@MainActor
final class ProfileGivenController: ObservableObject {
  typealias MakeReader = (_ publicKey: String) -> GivenActivityReader
  typealias RelayPlan = (_ scope: ProfileSectionScope) async -> [URL]

  @Published private(set) var rows: [ProfileGivenRow] = []
  @Published private(set) var isLoading = false
  @Published private(set) var canLoadOlder = false
  @Published private(set) var shouldRetry = false
  /// The zaps found cannot be checked, so there is nothing to page through.
  @Published private(set) var couldNotVerify = false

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
    couldNotVerify = false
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

  /// Shows what the device holds before the list comes on screen, so the page
  /// does not shrink and jump while the first read starts.
  func prepare(_ scope: ProfileSectionScope, makeReader: MakeReader) {
    if let current = self.scope,
      current.author != scope.author || current.dataEpoch != scope.dataEpoch
    {
      return
    }
    merge(makeReader(scope.author).cachedItems(through: nil, limit: Self.pageSize))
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
      couldNotVerify = page.couldNotVerify
      canLoadOlder = !page.exhausted && !page.couldNotVerify
      // A page no relay answered keeps its position for the retry.
      guard !page.exhausted else { return }
      cursor = page.cursor
      if merge(page.items) > 0 || page.couldNotVerify { return }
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
  let owner: ProfileGivenActor

  var body: some View {
    if row.item.direction == .given {
      ProfileGivenRowContent(row: row, actor: owner)
    } else if row.isAnonymous {
      ProfileGivenRowContent(
        row: row,
        actor: ProfileGivenActor(
          publicKey: "", displayName: "Anonymous", avatarURL: nil, isVerified: false))
    } else {
      StoredProfileReader(publicKey: row.item.actorPublicKey) { profile in
        ProfileGivenRowContent(row: row, actor: profile)
      }
    }
  }
}

/// Reads a person's stored profile, and asks for it when it is missing.
private struct StoredProfileReader<Content: View>: View {
  private let publicKey: String
  private let content: (ProfileGivenActor) -> Content

  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var keyManager: KeyManager
  @Query private var profiles: [RUserProfile]

  init(publicKey: String, @ViewBuilder content: @escaping (ProfileGivenActor) -> Content) {
    self.publicKey = publicKey
    self.content = content
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == publicKey })
    descriptor.fetchLimit = 1
    _profiles = Query(descriptor)
  }

  var body: some View {
    let name = profiles.first?.name ?? ""
    content(ProfileGivenActor(
      publicKey: publicKey,
      displayName: name.isValidName()
        ? name : (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8),
      avatarURL: profiles.first?.avatarUrl,
      isVerified: profiles.first?.verifiedNIP05 != nil
    ))
    .task(id: publicKey) {
      guard profiles.first?.hasFeedDisplayMetadata != true else { return }
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: [publicKey], nostrData: nostrData,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads)
    }
  }
}

private struct ProfileGivenRowContent: View {
  let row: ProfileGivenRow
  let actor: ProfileGivenActor

  @EnvironmentObject private var navigation: AppNavigation
  @EnvironmentObject private var keyManager: KeyManager

  var body: some View {
    let attribution = row.attribution(by: actor)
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
    case .thisProfile:
      VStack(alignment: .leading, spacing: 6) {
        PostAttributionHeader(attribution: attribution) { EmptyView() }
      }
      .padding(.vertical, EventCardLayoutMetrics.cardVerticalPadding)
    }
  }
}

/// What the verified zaps of a profile add up to, one way.
struct ProfileZapTotal: Equatable, Sendable {
  static let peopleLimit = 3

  var amountSatoshis = 0
  var zapCount = 0
  /// The other side of the biggest zaps. Nobody anonymous is listed.
  var people: [String] = []
  /// Older zaps may be missing, so the amount is a lower bound.
  var isPartial = true
  var isCounting = false
  var couldNotVerify = false

  /// Adds up the receipts on the device, away from the main thread.
  /// Nil when there are still only `knownCount` of them.
  nonisolated static func stored(
    publicKey: String, direction: ActivityDirection, modelContainer: ModelContainer,
    knownCount: Int
  ) async -> ProfileZapTotal? {
    await Task.detached(priority: .utility) { () -> ProfileZapTotal? in
      let descriptor = FetchDescriptor<RZapReceipt>(
        predicate: direction == .given
          ? #Predicate { $0.senderPublicKey == publicKey }
          : #Predicate { $0.targetPublicKey == publicKey })
      let context = ModelContext(modelContainer)
      guard (try? context.fetchCount(descriptor)) != knownCount else { return nil }
      let receipts = (try? context.fetch(descriptor)) ?? []
      let amount = receipts.reduce(Int64(0)) { sum, receipt in
        let next = sum.addingReportingOverflow(max(0, receipt.amountMillisatoshis))
        return next.overflow ? .max : next.partialValue
      }
      let people = ZapSenderAggregation.grouped(
        senderPublicKeys: receipts.map {
          direction == .given ? $0.targetPublicKey : $0.senderPublicKey
        },
        amountsMillisatoshis: receipts.map(\.amountMillisatoshis),
        anonymousFlags: receipts.map { direction == .received && $0.isAnonymous },
        limit: peopleLimit + 1
      )
      return ProfileZapTotal(
        amountSatoshis: Int(amount / 1_000), zapCount: receipts.count,
        people: Array(people.filter { !$0.isAnonymous }.map(\.publicKey).prefix(peopleLimit)))
    }.value
  }
}

/// Reads a profile's zap history in the background so both totals can be shown
/// before the person scrolls through it. Leaving the section pauses it, and it
/// resumes where it was.
@MainActor
final class ProfileZapTotalsController: ObservableObject {
  typealias MakeReader = (_ publicKey: String, _ direction: ActivityDirection) -> GivenActivityReader

  // Loading from the first frame, never a zero that is not known yet.
  @Published private(set) var received = ProfileZapTotal(isCounting: true)
  @Published private(set) var sent = ProfileZapTotal(isCounting: true)

  private struct Progress {
    let startedAt = Int64(Date().timeIntervalSince1970)
    var cursor: ActivityCursor?
    var pages = 0
    var reachedEnd = false
    var couldNotVerify = false
    var isFinished: Bool { reachedEnd || couldNotVerify }

    /// Everything older than an earlier read's start was read by it, so once
    /// this one gets there it goes on from where that one stopped.
    mutating func adopt(_ earlier: Progress) -> Bool {
      guard let cursor, cursor.until < earlier.startedAt else { return false }
      self.cursor = earlier.cursor
      pages = earlier.pages
      reachedEnd = earlier.reachedEnd
      return true
    }
  }

  private struct History: Hashable {
    let scope: ProfileSectionScope
    let direction: ActivityDirection
  }

  /// How far each history was read since the app started. Its receipts are on
  /// the device, so opening the profile again only reads what is new.
  private static var histories: [History: Progress] = [:]
  private static let maximumHistories = 100

  private var scope: ProfileSectionScope?
  /// How many times the person refreshed; each one starts over.
  private var refreshes = 0
  private var progress: [ActivityDirection: Progress] = [:]
  private var request = 0
  /// As many as each relay is asked for, so nothing is fetched twice.
  private static let pageSize = GivenActivityReader.relayPageSize

  /// Received zaps share one provider to check with. Each person zapped has
  /// their own, so sent ones stop sooner. Past this the total stays partial.
  nonisolated static func maximumPages(_ direction: ActivityDirection) -> Int {
    direction == .received ? 25 : 5
  }

  func total(_ direction: ActivityDirection) -> ProfileZapTotal {
    direction == .received ? received : sent
  }

  func load(
    _ scope: ProfileSectionScope,
    refreshes: Int = 0,
    makeReader: MakeReader,
    relayPlan: ProfileGivenController.RelayPlan
  ) async {
    if self.scope?.author != scope.author || self.scope?.dataEpoch != scope.dataEpoch {
      received = ProfileZapTotal(isCounting: true)
      sent = ProfileZapTotal(isCounting: true)
    }
    if self.scope != scope || self.refreshes != refreshes { progress = [:] }
    if self.refreshes != refreshes {
      received.couldNotVerify = false
      for direction in [ActivityDirection.received, .given] {
        Self.histories[History(scope: scope, direction: direction)] = nil
      }
    }
    self.scope = scope
    self.refreshes = refreshes
    request += 1
    let ticket = request
    if scope.canUseNetwork {
      if received.zapCount == 0, received.isPartial, !received.couldNotVerify { received.isCounting = true }
      if sent.zapCount == 0, sent.isPartial { sent.isCounting = true }
    }

    let relays = scope.canUseNetwork ? await relayPlan(scope) : []
    async let receivedCount: Void = count(
      .received, in: scope, reader: makeReader(scope.author, .received), relays: relays, ticket: ticket)
    async let sentCount: Void = count(
      .given, in: scope, reader: makeReader(scope.author, .given), relays: relays, ticket: ticket)
    _ = await (receivedCount, sentCount)
  }

  private func count(
    _ direction: ActivityDirection, in scope: ProfileSectionScope, reader: GivenActivityReader,
    relays: [URL], ticket: Int
  ) async {
    var progress = progress[direction] ?? Progress()
    let history = History(scope: scope, direction: direction)
    var earlier = Self.histories[history]
    let maximum = Self.maximumPages(direction)
    await publish(
      direction, reader: reader, progress: progress,
      isCounting: !relays.isEmpty && !progress.isFinished && progress.pages < maximum, ticket: ticket)

    while !relays.isEmpty, !progress.isFinished, progress.pages < maximum, isCurrent(ticket) {
      let page = await reader.page(
        through: progress.cursor?.until, limit: Self.pageSize, relays: relays)
      guard isCurrent(ticket) else { break }
      // No relay answered: the position stays for the next visit.
      if page.exhausted && page.couldNotRead { break }
      if page.couldNotVerify {
        progress.couldNotVerify = true
        self.progress[direction] = progress
        await publish(
          direction, reader: reader, progress: progress, isCounting: false, ticket: ticket)
        break
      }
      progress.reachedEnd = page.exhausted
      progress.cursor = page.cursor ?? progress.cursor
      progress.pages += 1
      if let known = earlier, progress.adopt(known) { earlier = nil }
      self.progress[direction] = progress
      if earlier == nil || progress.reachedEnd {
        if Self.histories.count >= Self.maximumHistories { Self.histories = [:] }
        Self.histories[history] = progress
      }
      await publish(direction, reader: reader, progress: progress, isCounting: true, ticket: ticket)
    }

    guard request == ticket else { return }
    if direction == .received { received.isCounting = false } else { sent.isCounting = false }
  }

  private func publish(
    _ direction: ActivityDirection, reader: GivenActivityReader, progress: Progress,
    isCounting: Bool, ticket: Int
  ) async {
    let known = total(direction)
    let updated = await ProfileZapTotal.stored(
      publicKey: reader.publicKey, direction: direction, modelContainer: reader.modelContainer,
      knownCount: known.zapCount)
    guard isCurrent(ticket) else { return }
    var total = updated ?? known
    total.isPartial = !progress.reachedEnd
    total.isCounting = isCounting && !progress.isFinished
    total.couldNotVerify = progress.couldNotVerify
    // Publishing redraws the profile, so only a change does.
    guard total != known else { return }
    if direction == .received { received = total } else { sent = total }
  }

  private func isCurrent(_ ticket: Int) -> Bool { request == ticket && !Task.isCancelled }
}

/// The two totals of the Zaps section. They also choose which zaps it lists.
struct ProfileZapTotalsView: View {
  let received: ProfileZapTotal
  let sent: ProfileZapTotal
  let selection: ActivityDirection
  let onSelect: (ActivityDirection) -> Void

  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  var body: some View {
    let layout = dynamicTypeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
    layout {
      card("Received", received, .received)
      card("Sent", sent, .given)
    }
  }

  private func card(
    _ title: String, _ total: ProfileZapTotal, _ direction: ActivityDirection
  ) -> some View {
    let isSelected = selection == direction
    // Nothing found yet says nothing about the amount.
    let isLoading = total.zapCount == 0 && total.isCounting
    let isUnknown = total.zapCount == 0 && total.couldNotVerify
    let marker = total.isPartial && total.zapCount > 0 ? "+" : ""
    let amount = isUnknown ? "–" : "\(total.amountSatoshis.formatted(.number.locale(Locale(identifier: "en_US"))))\(marker)"
    let count = isUnknown ? "Can’t be verified" : "\(total.zapCount.compactFormatted)\(marker) \(total.zapCount == 1 && marker.isEmpty ? "zap" : "zaps")"

    return Button {
      onSelect(direction)
    } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 4) {
          Image(systemName: "bolt.fill").foregroundStyle(.orange)
          Text(title).foregroundStyle(.secondary)
        }
        .font(.footnote.weight(.semibold))

        HStack(alignment: .firstTextBaseline, spacing: 4) {
          Text(amount)
            .font(.title2.weight(.bold))
            .monospacedDigit()
            .contentTransition(.numericText())
            .skeletonShimmer(isActive: total.isCounting && !isLoading)
          if !isUnknown {
            Text("sats")
              .font(.footnote)
              .foregroundStyle(.secondary)
          }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .modifier(ZapTotalSkeleton(isActive: isLoading, height: 20, tone: SkeletonTone.strong))

        HStack(spacing: 6) {
          Text(count)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .skeletonShimmer(isActive: total.isCounting && !isLoading)
          Spacer(minLength: 0)
          people(total.people)
        }
        .frame(minHeight: 22)
        .modifier(ZapTotalSkeleton(isActive: isLoading, height: 12, tone: SkeletonTone.medium))
      }
      .embedCard()
      .overlay {
        if isSelected {
          RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous)
            .strokeBorder(.primary, lineWidth: 1.5)
        }
      }
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      isLoading ? "\(title) zaps"
        : isUnknown ? "\(title) zaps can’t be verified" : "\(title), \(amount) sats, \(count)")
    .accessibilityValue(total.isCounting ? "Still counting" : "")
    .accessibilityHint("Lists these zaps")
    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
  }

  private func people(_ publicKeys: [String]) -> some View {
    HStack(spacing: -6) {
      ForEach(publicKeys, id: \.self) { publicKey in
        StoredProfileReader(publicKey: publicKey) { person in
          AvatarView(
            publicKey: publicKey, url: person.avatarURL, size: 20, animatesFallbackEyes: false)
            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 1.5))
        }
      }
    }
  }
}

/// A bar across the card in place of a line still loading. The line keeps its
/// space, so nothing moves when the value arrives.
private struct ZapTotalSkeleton<Tone: ShapeStyle>: ViewModifier {
  let isActive: Bool
  let height: CGFloat
  let tone: Tone

  func body(content: Content) -> some View {
    content
      .opacity(isActive ? 0 : 1)
      .frame(maxWidth: .infinity, alignment: .leading)
      .overlay {
        if isActive {
          Capsule()
            .fill(tone)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .skeletonShimmer()
        }
      }
  }
}
