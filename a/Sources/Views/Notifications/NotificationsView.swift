// a

import SwiftData
import SwiftUI

// MARK: - Notifications View

struct NotificationsView: View {
  var onMenuTap: (() -> Void)? = nil
  var onNewPostTap: (() -> Void)? = nil

  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  @State private var filter: ActivityNotificationFilter = .all
  @StateObject private var activityController = ActivityController()

  var body: some View {
    Group {
      if activePublicKey == nil {
        noKeyView
      } else {
        activityList
      }
    }
    .navigationTitle("Activity")
    .navigationBarTitleDisplayMode(.large)
    .primaryRootChromeToolbar(onMenuTap: onMenuTap, onNewPostTap: onNewPostTap)
    .task(id: activityTaskID) {
      guard let activePublicKey else { return }
      activityController.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      activityController.setScope(
        ActivityScope(
          publicKey: activePublicKey, kinds: filter.activityKinds, direction: filter.direction
        )
      )
      activityController.bootstrap()
      activityController.fetchLatest(force: false)
    }
  }

  private var activePublicKey: String? {
    // Activity is a public read scope. A stored npub is sufficient and must
    // never be forced through a private-key path.
    keyManager.selectedPublicKeyHex
  }

  private var activityTaskID: String {
    "\(activePublicKey ?? "none"):\(filter.rawValue)"
  }

  private var visibleActivityItems: [ActivityItem] {
    activityController.visibleItems.filter {
      !contentSafety.isBlocked($0.personPublicKey)
    }
  }

  private var activityList: some View {
    List {
      Section {
        Picker("Filter", selection: $filter) {
          ForEach(ActivityNotificationFilter.allCases) { filter in
            Text(filter.title).tag(filter)
          }
        }
        .pickerStyle(.segmented)
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
      }

      if visibleActivityItems.isEmpty {
        Section {
          if activityController.isLoadingOlder {
            ActivityNotificationSkeletonBatch(count: 4)
          } else {
            ActivityEmptyState(filter: filter)
          }
        }
        .listRowBackground(Color.clear)
      } else {
        ForEach(ActivityTimeSection.sections(for: visibleActivityItems)) { section in
          Section(section.title) {
            ForEach(section.items) { item in
              NavigationLink(value: navigationRoute(for: item)) {
                ActivityNotificationRow(
                  item: item,
                  personProfile: activityController.profile(for: item.personPublicKey)
                )
              }
            }
          }
        }
      }

      if !visibleActivityItems.isEmpty {
        if activityController.isLoadingOlder {
          Section {
            ActivityNotificationSkeletonBatch(count: 2)
          }
          .listRowBackground(Color.clear)
        } else if activityController.canLoadOlder {
          Color.clear
            .frame(height: 20)
            .onAppear {
              activityController.loadOlder()
            }
        } else {
          Section {
            Text("No earlier activity")
              .font(.footnote)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity)
              .padding(.vertical, 12)
          }
          .listRowBackground(Color.clear)
        }
      }
    }
    .listStyle(.insetGrouped)
    .refreshable {
      await activityController.refresh()
    }
  }

  private var noKeyView: some View {
    ContentUnavailableView(
      "Select a Key",
      systemImage: "bell.badge",
      description: Text("Activity is shown for the active key.")
    )
  }

  private func navigationRoute(for item: ActivityItem) -> AppNavigation.Route {
    switch item.route {
    case .profile(let publicKey):
      return .profile(publicKey: publicKey)
    case .event(let reference):
      return .event(reference: reference)
    }
  }

}

@MainActor
private final class ActivityController: ObservableObject {
  @Published private(set) var visibleItems: [ActivityItem] = []
  @Published private(set) var profilesByPublicKey: [String: UserProfileSnapshot] = [:]
  @Published private(set) var isLoadingOlder = false
  @Published private(set) var hasReachedOlderEnd = false

  private weak var nostrData: NostrData?
  private var modelContainer: ModelContainer?
  private var observerID: UUID?
  private var profileObserverID: UUID?
  private var scope: ActivityScope?
  private var visibleIDs = Set<String>()
  private var olderCursor: ActivityCursor?
  private var generation = 0
  private var emptyRelayPageAttempts = 0
  private var lastGivenFetch: Date?
  private var latestGivenTask: Task<Void, Never>?

  private let pageSize = 25
  private let relayFetchPageSize = 80
  private let maxEmptyRelayPageAttempts = 2
  private let givenFetchCooldown: TimeInterval = 15

  var canLoadOlder: Bool {
    scope != nil && !hasReachedOlderEnd
  }

  func configure(modelContainer: ModelContainer, nostrData: NostrData) {
    guard self.modelContainer == nil else { return }

    self.modelContainer = modelContainer
    self.nostrData = nostrData
    observerID = nostrData.observePersistedActivityItems { [weak self] items in
      Task { @MainActor in
        self?.receivePersistedActivityItems(items)
      }
    }
    profileObserverID = nostrData.observePersistedProfiles { [weak self] in
      Task { @MainActor in
        self?.refreshProfiles()
      }
    }
  }

  func setScope(_ scope: ActivityScope) {
    guard self.scope != scope else { return }

    self.scope = scope
    reset()
  }

  func bootstrap() {
    guard visibleItems.isEmpty, !isLoadingOlder else { return }

    let cachedItems = fetchCachedItems(through: nil, limit: pageSize)
    append(cachedItems)
    hasReachedOlderEnd = false

    if cachedItems.isEmpty {
      loadOlder()
    }
  }

  func fetchLatest(force: Bool) {
    guard let scope else { return }
    if scope.direction == .given {
      refreshGiven(force: force)
      return
    }

    nostrData?.fetchActivity(forPublicKey: scope.publicKey, force: force)
  }

  func profile(for publicKey: String) -> UserProfileSnapshot? {
    profilesByPublicKey[publicKey]
  }

  func refresh() async {
    reset()
    fetchLatest(force: true)
    await latestGivenTask?.value
  }

  /// Brings the loaded part of the given list up to date: new likes and zaps
  /// appear and withdrawn likes go. Older ones come through `loadOlder`.
  private func refreshGiven(force: Bool) {
    guard let nostrData, let scope, let oldest = visibleItems.last?.createdAtTimestamp else { return }
    let reader = nostrData.givenActivityReader(publicKey: scope.publicKey)

    let withdrawn = reader.withdrawnItemIDs(among: visibleItems)
    if !withdrawn.isEmpty {
      visibleItems.removeAll { withdrawn.contains($0.id) }
      visibleIDs.subtract(withdrawn)
    }
    prepend(
      reader.cachedItems(through: nil, limit: pageSize).filter { $0.createdAtTimestamp >= oldest }
    )

    if !force, let lastGivenFetch, Date().timeIntervalSince(lastGivenFetch) < givenFetchCooldown {
      return
    }
    lastGivenFetch = Date()
    let requestedGeneration = generation
    latestGivenTask?.cancel()
    latestGivenTask = Task {
      let page = await reader.page(
        through: nil, limit: pageSize,
        relays: nostrData.givenActivityRelays(publicKey: scope.publicKey)
      )
      guard !Task.isCancelled, requestedGeneration == generation else { return }
      prepend(page.items.filter { $0.createdAtTimestamp >= oldest })
    }
  }

  /// Given items are not all on the device, so every page asks the relays too.
  private func loadOlderGiven(scope: ActivityScope) {
    guard let nostrData else {
      hasReachedOlderEnd = true
      return
    }
    isLoadingOlder = true
    let reader = nostrData.givenActivityReader(publicKey: scope.publicKey)
    let requestedGeneration = generation
    var cursor = olderCursor
    Task {
      while true {
        let page = await reader.page(
          through: cursor?.until, limit: pageSize,
          relays: nostrData.givenActivityRelays(publicKey: scope.publicKey)
        )
        guard requestedGeneration == generation else { return }
        let appendedCount = append(page.items)
        cursor = page.cursor
        // Not the last row's time: later events may have failed validation.
        olderCursor = page.cursor
        guard appendedCount > 0 || page.exhausted else { continue }
        hasReachedOlderEnd = page.exhausted
        isLoadingOlder = false
        return
      }
    }
  }

  func loadOlder() {
    guard !isLoadingOlder, canLoadOlder, let scope else { return }
    if scope.direction == .given {
      loadOlderGiven(scope: scope)
      return
    }

    isLoadingOlder = true

    let localItems = fetchCachedItems(through: olderCursor?.date ?? oldestVisible, limit: pageSize)
    if !localItems.isEmpty {
      append(localItems)
      isLoadingOlder = false
      return
    }

    guard let nostrData else {
      hasReachedOlderEnd = true
      isLoadingOlder = false
      return
    }

    let requestedScope = scope
    let requestedCursor = olderCursor ?? oldestVisible.map(ActivityCursor.init(date:))
    let requestedGeneration = generation

    Task {
      let page = await nostrData.fetchOlderActivityPage(
        scope: requestedScope,
        cursor: requestedCursor,
        limit: relayFetchPageSize
      )

      await MainActor.run {
        finishOlderLoad(page: page, generation: requestedGeneration)
      }
    }
  }

  private var oldestVisible: Date? {
    visibleItems.last?.createdAt
  }

  private var newestVisible: Date? {
    visibleItems.first?.createdAt
  }

  private func reset() {
    generation += 1
    latestGivenTask?.cancel()
    latestGivenTask = nil
    lastGivenFetch = nil
    visibleItems.removeAll()
    profilesByPublicKey.removeAll()
    visibleIDs.removeAll()
    olderCursor = nil
    isLoadingOlder = false
    hasReachedOlderEnd = false
    emptyRelayPageAttempts = 0
    bootstrap()
  }

  private func receivePersistedActivityItems(_ items: [ActivityItem]) {
    guard let scope else { return }

    let ownEventIDs = fetchOwnEventIDs()
    let matchingItems = items
      .filter { scope.matches($0, ownEventIDs: ownEventIDs) }
      .filter { $0.actorPublicKey != scope.publicKey }

    guard !matchingItems.isEmpty else { return }

    if visibleItems.isEmpty {
      append(Array(matchingItems.prefix(pageSize)))
      return
    }

    let newerItems = matchingItems.filter { item in
      guard let newestVisible else { return true }
      return item.createdAt > newestVisible
    }

    prepend(newerItems)
  }

  private func finishOlderLoad(
    page: ActivityPage<ActivityItem>,
    generation: Int
  ) {
    guard generation == self.generation else { return }

    if let cursor = page.cursor {
      olderCursor = cursor
    }

    let appendedCount = append(Array(page.items.prefix(pageSize)))
    if appendedCount > 0 {
      emptyRelayPageAttempts = 0
      isLoadingOlder = false
      return
    }

    if page.exhausted {
      hasReachedOlderEnd = true
      isLoadingOlder = false
      return
    }

    emptyRelayPageAttempts += 1
    if emptyRelayPageAttempts >= maxEmptyRelayPageAttempts {
      hasReachedOlderEnd = true
      isLoadingOlder = false
      return
    }

    isLoadingOlder = false
    loadOlder()
  }

  @discardableResult
  private func append(_ items: [ActivityItem]) -> Int {
    var appendedCount = 0

    for item in items where visibleIDs.insert(item.id).inserted {
      visibleItems.append(item)
      appendedCount += 1
    }

    visibleItems.sort(by: Self.sortNewestFirst)
    updateOlderCursor()
    refreshProfiles()
    return appendedCount
  }

  private func prepend(_ items: [ActivityItem]) {
    guard !items.isEmpty else { return }

    for item in items where visibleIDs.insert(item.id).inserted {
      visibleItems.append(item)
    }

    visibleItems.sort(by: Self.sortNewestFirst)
    updateOlderCursor()
    refreshProfiles()
  }

  private func refreshProfiles() {
    guard let modelContainer else {
      profilesByPublicKey.removeAll()
      return
    }

    profilesByPublicKey = UserProfileSnapshotRepository.fetch(
      publicKeys: Set(visibleItems.map(\.personPublicKey)),
      modelContainer: modelContainer
    )
  }

  private func updateOlderCursor() {
    olderCursor = visibleItems.last.map {
      ActivityCursor(until: max(0, $0.createdAtTimestamp - 1))
    }
  }

  private func fetchCachedItems(
    through date: Date?,
    limit: Int
  ) -> [ActivityItem] {
    guard let modelContainer, let scope else { return [] }
    if scope.direction == .given {
      return nostrData?.givenActivityReader(publicKey: scope.publicKey)
        .cachedItems(through: date.map { Int64($0.timeIntervalSince1970) }, limit: limit) ?? []
    }

    let context = ModelContext(modelContainer)
    let cutoff = date ?? Date()
    let fetchLimit = max(limit * 8, 120)
    let ownEventIDs = Self.ownEventIDs(scope: scope)
    let profileEventIDs = scope.includesReactions || scope.includesZaps
      ? NostrEventStore.shared.profileEventIDsNow(publicKeys: [scope.publicKey])
      : []
    var items: [ActivityItem] = []

    if scope.includesReactions {
      // Reactions to the key or to its notes, from the event store.
      let store = NostrEventStore.shared
      let until = Int(cutoff.timeIntervalSince1970)
      var reactionEvents = store.eventsNow(matching: StoreFilter(
        kinds: [7], tags: ["p": [scope.publicKey]], until: until, limit: fetchLimit
      ))
      if !ownEventIDs.isEmpty {
        reactionEvents += store.eventsNow(matching: StoreFilter(
          kinds: [7], tags: ["e": Array(ownEventIDs)], until: until, limit: fetchLimit
        ))
      }
      var seenIDs = Set<String>()
      items.append(
        contentsOf: reactionEvents
          .filter { seenIDs.insert($0.id).inserted }
          .compactMap(NostrReaction.init(event:))
          .map { ActivityItem(reaction: $0, profileEventIDs: profileEventIDs) }
      )
    }

    if scope.includesZaps {
      let receipts = RZapReceipt.activityCandidates(
        for: scope.publicKey, through: cutoff, limit: fetchLimit, in: context
      )
      items.append(
        contentsOf: receipts.map { ActivityItem(zapReceipt: $0, profileEventIDs: profileEventIDs) }
      )
    }

    if scope.includesThreadActivity {
      // Replies and mentions are kept by the event store, which receives the
      // activity subscription's notes and comments tagged with the key.
      let threadItems = NostrEventStore.shared.eventsNow(matching: StoreFilter(
        kinds: [1, 1111],
        tags: ["p": [scope.publicKey]],
        until: Int(cutoff.timeIntervalSince1970),
        limit: fetchLimit
      ))
      .compactMap(ThreadItem.init(event:))

      items.append(
        contentsOf: threadItems.compactMap {
          ActivityItem(
            threadItem: $0,
            targetPublicKey: scope.publicKey
          )
        }
      )
    }

    return items
      .filter { !visibleIDs.contains($0.id) }
      .filter { $0.actorPublicKey != scope.publicKey }
      .filter { scope.matches($0, ownEventIDs: ownEventIDs) }
      .sorted(by: Self.sortNewestFirst)
      .prefix(limit)
      .map { $0 }
  }

  private func fetchOwnEventIDs() -> Set<String> {
    guard modelContainer != nil, let scope else { return [] }
    return Self.ownEventIDs(scope: scope)
  }

  /// The ids of the key's notes the event store holds, whose reactions and
  /// zaps are activity.
  private static func ownEventIDs(scope: ActivityScope) -> Set<String> {
    guard scope.includesReactions || scope.includesZaps else { return [] }

    // The key's notes in the event store.
    let stored = NostrEventStore.shared.recentEventSummariesNow(
      kinds: [1],
      authors: [scope.publicKey],
      limit: 1_000
    )
    return Set(stored.map(\.id))
  }

  private static func sortNewestFirst(_ lhs: ActivityItem, _ rhs: ActivityItem) -> Bool {
    if lhs.createdAtTimestamp == rhs.createdAtTimestamp {
      return lhs.id < rhs.id
    }

    return lhs.createdAtTimestamp > rhs.createdAtTimestamp
  }

  deinit {
    let nostrData = nostrData
    let activityObserverID = observerID
    let persistedProfileObserverID = profileObserverID
    Task { @MainActor in
      if let activityObserverID {
        nostrData?.removePersistedActivityObserver(activityObserverID)
      }
      if let persistedProfileObserverID {
        nostrData?.removePersistedProfileObserver(persistedProfileObserverID)
      }
    }
  }
}

enum ActivityNotificationFilter: String, CaseIterable, Identifiable {
  case all
  case reactions
  case zaps
  case conversations
  case given

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: return "All"
    case .reactions: return "Likes"
    case .zaps: return "Zaps"
    case .conversations: return "Replies"
    case .given: return "Given"
    }
  }

  var direction: ActivityDirection {
    self == .given ? .given : .received
  }

  var activityKinds: Set<ActivityKind> {
    switch self {
    case .all: return ActivityKind.notificationKinds
    case .reactions: return [.reaction]
    case .zaps: return [.zap]
    case .conversations: return [.reply, .mention]
    case .given: return GivenActivityReader.kinds
    }
  }
}

private struct ActivityTimeSection: Identifiable {
  let id: String
  let title: String
  let items: [ActivityItem]

  static func sections(for items: [ActivityItem]) -> [ActivityTimeSection] {
    let now = Date()
    let calendar = Calendar.current
    let last7Days = calendar.date(byAdding: .day, value: -7, to: now) ?? now
    let last30Days = calendar.date(byAdding: .day, value: -30, to: now) ?? now

    let recent = items.filter { $0.createdAt >= last7Days }
    let monthly = items.filter { $0.createdAt < last7Days && $0.createdAt >= last30Days }
    let earlier = items.filter { $0.createdAt < last30Days }

    return [
      ActivityTimeSection(id: "7", title: "Last 7 Days", items: recent),
      ActivityTimeSection(id: "30", title: "Last 30 Days", items: monthly),
      ActivityTimeSection(id: "earlier", title: "Earlier", items: earlier),
    ]
    .filter { !$0.items.isEmpty }
  }
}

private struct ActivityEmptyState: View {
  let filter: ActivityNotificationFilter

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(.system(size: 34, weight: .regular))
        .foregroundStyle(.secondary)

      Text(title)
        .font(.headline)

      Text(message)
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 300)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 28)
  }

  private var systemImage: String {
    switch filter {
    case .all: return "bell"
    case .reactions: return "heart"
    case .zaps: return "bolt"
    case .conversations: return "bubble.left.and.bubble.right"
    case .given: return "heart"
    }
  }

  private var title: String {
    switch filter {
    case .all: return "No Activity"
    case .reactions: return "No Likes"
    case .zaps: return "No Zaps"
    case .conversations: return "No Replies to You"
    case .given: return "Nothing Given Yet"
    }
  }

  private var message: String {
    switch filter {
    case .all:
      return "Likes, zaps, replies, and mentions for the active key will appear here."
    case .reactions:
      return "Likes on your posts and profile will appear here."
    case .zaps:
      return "Zaps on your posts and profile will appear here."
    case .conversations:
      return "Replies to you and mentions of the active key will appear here. Your own replies live on your profile."
    case .given:
      return "Posts and profiles you like or zap will appear here."
    }
  }
}

private struct ActivityNotificationSkeletonBatch: View {
  let count: Int

  var body: some View {
    VStack(spacing: 0) {
      ForEach(0..<count, id: \.self) { index in
        ActivityNotificationSkeletonRow()

        if index < count - 1 {
          Divider()
            .padding(.leading, 60)
        }
      }
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading activity")
  }
}

private struct ActivityNotificationSkeletonRow: View {
  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: 48, height: 48)

      VStack(alignment: .leading, spacing: 7) {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
          .fill(SkeletonTone.strong)
          .frame(width: 138, height: 15)

        RoundedRectangle(cornerRadius: 4, style: .continuous)
          .fill(SkeletonTone.medium)
          .frame(width: 220, height: 12)

        RoundedRectangle(cornerRadius: 4, style: .continuous)
          .fill(SkeletonTone.soft)
          .frame(width: 174, height: 12)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 10)
  }
}

private struct ActivityNotificationRow: View {
  let item: ActivityItem
  let personProfile: UserProfileSnapshot?

  @Environment(\.modelContext) private var modelContext

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      ZStack(alignment: .bottomTrailing) {
        AvatarView(publicKey: item.personPublicKey, url: avatarURL, size: 48)

        Image(systemName: badgeImage)
          .font(.system(size: 10, weight: .bold))
          .foregroundStyle(.white)
          .frame(width: 18, height: 18)
          .background(badgeColor, in: Circle())
          .overlay {
            Circle()
              .stroke(Color(.systemGroupedBackground), lineWidth: 2)
          }
      }

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 6) {
          Text(displayName)
            .font(.body.weight(.semibold))
            .lineLimit(1)

          if item.showsTime {
            Text(dateLabel)
              .font(.subheadline)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }

        Text(item.context)
          .font(.subheadline)
          .foregroundStyle(.secondary)

        if let detail = formattedDetail, !detail.isEmpty {
          Text(detail)
            .font(.body)
            .lineLimit(2)
        }
      }
    }
    .padding(.vertical, 4)
  }

  private var formattedDetail: String? {
    guard let detail = item.detail, !detail.isEmpty else { return nil }
    switch item.kind {
    case .reply, .mention:
      let mentionNames = EventReferenceExcerpt.cachedMentionNames(
        forContent: detail,
        in: modelContext
      )
      return EventReferenceExcerpt.plainText(
        id: "activity:\(item.id)",
        content: detail,
        mentionNames: mentionNames
      )
      .split(whereSeparator: \.isNewline)
      .joined(separator: " ")
    case .reaction, .zap, .follow:
      return detail
    }
  }

  private var displayName: String {
    if let name = personProfile?.name, name.isValidName() {
      return name
    }

    if item.actorName.isValidName() {
      return item.actorName
    }

    return (bech32_pubkey(item.personPublicKey) ?? item.personPublicKey).accordionString(index: 10)
  }

  private var avatarURL: URL? {
    if let avatarURL = personProfile?.avatarURL {
      return avatarURL
    }

    let trimmedPicture = item.actorPicture.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPicture.isEmpty, let url = URL(string: trimmedPicture), url.scheme != nil else {
      return nil
    }

    return url
  }

  private var badgeImage: String {
    switch item.kind {
    case .reaction: return "heart.fill"
    case .zap: return "bolt.fill"
    case .follow: return "person.fill"
    case .reply: return "bubble.left.fill"
    case .mention: return "at"
    }
  }

  private var badgeColor: Color {
    switch item.kind {
    case .reaction: return .red
    case .zap: return .orange
    case .follow: return .accentColor
    case .reply, .mention: return .accentColor
    }
  }

  private var dateLabel: String {
    if Calendar.current.isDateInToday(item.createdAt) {
      return Self.timeFormatter.string(from: item.createdAt)
    }

    if Calendar.current.isDateInYesterday(item.createdAt) {
      return "Yesterday"
    }

    return Self.dateFormatter.string(from: item.createdAt)
  }

  private static let timeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.timeStyle = .short
    formatter.dateStyle = .none
    return formatter
  }()

  private static let dateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = .current
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter
  }()
}

struct NotificationsView_Previews: PreviewProvider {
  static var previews: some View {
    NavigationStack {
      NotificationsView()
    }
    .environmentObject(NostrData.shared)
    .environmentObject(KeyManager())
    .environmentObject(ContentSafetyStore())
    .modelContainer(NostrData.shared.modelContainer)
  }
}
