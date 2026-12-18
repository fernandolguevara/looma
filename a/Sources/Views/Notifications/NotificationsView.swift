// a

import SwiftData
import SwiftUI

// MARK: - Notifications View

struct NotificationsView: View {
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
    .task(id: activityTaskID) {
      guard let activePublicKey else { return }
      activityController.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      activityController.setScope(
        ActivityScope(publicKey: activePublicKey, kinds: filter.activityKinds)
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
      !contentSafety.isBlocked($0.actorPublicKey)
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
                  actorProfile: activityController.profile(for: item.actorPublicKey)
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
          Text("No earlier activity")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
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

  private let pageSize = 25
  private let relayFetchPageSize = 80
  private let maxEmptyRelayPageAttempts = 2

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

    nostrData?.fetchActivity(forPublicKey: scope.publicKey, force: force)
  }

  func profile(for publicKey: String) -> UserProfileSnapshot? {
    profilesByPublicKey[publicKey]
  }

  func refresh() async {
    reset()
    fetchLatest(force: true)
  }

  func loadOlder() {
    guard !isLoadingOlder, canLoadOlder, let scope else { return }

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
    let matchingItems = ActivityItem.coalescingFollowRelationships(items)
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
      publicKeys: Set(visibleItems.map(\.actorPublicKey)),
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

    let context = ModelContext(modelContainer)
    let cutoff = date ?? Date()
    let fetchLimit = max(limit * 8, 120)
    let ownEventIDs = Self.ownEventIDs(scope: scope)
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
          .map { ActivityItem(reaction: $0) }
      )
    }

    if scope.includesZaps {
      var descriptor = FetchDescriptor<RZapReceipt>(
        predicate: #Predicate { $0.createdAt <= cutoff },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      descriptor.fetchLimit = fetchLimit
      let receipts = (try? context.fetch(descriptor)) ?? []
      items.append(contentsOf: receipts.map { ActivityItem(zapReceipt: $0) })
    }

    if scope.includesFollows {
      let publicKey = scope.publicKey
      var descriptor = FetchDescriptor<RFollowNotification>(
        predicate: #Predicate {
          $0.createdAt <= cutoff && $0.targetPublicKey == publicKey
        },
        sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
      )
      descriptor.fetchLimit = fetchLimit
      let notifications = (try? context.fetch(descriptor)) ?? []
      let followerState = currentFollowerState(in: context, publicKey: publicKey)
      let currentNotifications = notifications.filter { notification in
        guard let followerState else { return true }
        return followerState.publicKeys.contains(notification.followerPublicKey)
          || notification.createdAt > followerState.scannedAt
      }

      items.append(
        contentsOf: currentNotifications.map {
          ActivityItem(followNotification: $0)
        }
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

    return ActivityItem.coalescingFollowRelationships(items)
      .filter { !visibleIDs.contains($0.id) }
      .filter { $0.actorPublicKey != scope.publicKey }
      .filter { scope.matches($0, ownEventIDs: ownEventIDs) }
      .sorted(by: Self.sortNewestFirst)
      .prefix(limit)
      .map { $0 }
  }

  private func currentFollowerState(
    in context: ModelContext,
    publicKey: String
  ) -> (publicKeys: Set<String>, scannedAt: Date)? {
    let ownerPublicKey = publicKey
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == ownerPublicKey }
    )
    descriptor.fetchLimit = 1
    guard let contactList = try? context.fetch(descriptor).first,
      let scannedAt = contactList.followedByFullScanAt
    else {
      return nil
    }
    return (Set(contactList.effectiveFollowedByPublicKeys), scannedAt)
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

private enum ActivityNotificationFilter: String, CaseIterable, Identifiable {
  case all
  case reactions
  case zaps
  case conversations
  case follows

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: return "All"
    case .reactions: return "Likes"
    case .zaps: return "Zaps"
    case .conversations: return "Replies"
    case .follows: return "Follows"
    }
  }

  var activityKinds: Set<ActivityKind> {
    switch self {
    case .all: return [.reaction, .zap, .follow, .reply, .mention]
    case .reactions: return [.reaction]
    case .zaps: return [.zap]
    case .conversations: return [.reply, .mention]
    case .follows: return [.follow]
    }
  }
}

private struct ActivityTimeSection: Identifiable {
  let id: String
  let title: String
  let items: [ActivityItem]

  static func sections(for items: [ActivityItem]) -> [ActivityTimeSection] {
    let coalesced = ActivityItem.coalescingFollowRelationships(items)
    let follows = coalesced
      .filter { $0.kind == .follow }
      .sorted {
        let lhsLabel = $0.actorName.isEmpty ? $0.actorPublicKey : $0.actorName
        let rhsLabel = $1.actorName.isEmpty ? $1.actorPublicKey : $1.actorName
        let comparison = lhsLabel.localizedCaseInsensitiveCompare(rhsLabel)
        if comparison == .orderedSame {
          return $0.id < $1.id
        }
        return comparison == .orderedAscending
      }
    let timedItems = coalesced.filter { $0.kind != .follow }
    let now = Date()
    let calendar = Calendar.current
    let last7Days = calendar.date(byAdding: .day, value: -7, to: now) ?? now
    let last30Days = calendar.date(byAdding: .day, value: -30, to: now) ?? now

    let recent = timedItems.filter { $0.createdAt >= last7Days }
    let monthly = timedItems.filter { $0.createdAt < last7Days && $0.createdAt >= last30Days }
    let earlier = timedItems.filter { $0.createdAt < last30Days }

    return [
      ActivityTimeSection(id: "follows", title: "Follows You", items: follows),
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
    case .follows: return "person.2"
    }
  }

  private var title: String {
    switch filter {
    case .all: return "No Activity"
    case .reactions: return "No Likes"
    case .zaps: return "No Zaps"
    case .conversations: return "No Replies to You"
    case .follows: return "No Follows"
    }
  }

  private var message: String {
    switch filter {
    case .all:
      return "Likes, zaps, replies, mentions, and follows for the active key will appear here."
    case .reactions:
      return "Likes on your posts will appear here."
    case .zaps:
      return "Zaps received by the active key will appear here."
    case .conversations:
      return "Replies to you and mentions of the active key will appear here. Your own replies live on your profile."
    case .follows:
      return "Accounts that currently follow the active key will appear here."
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
  let actorProfile: UserProfileSnapshot?

  @Environment(\.modelContext) private var modelContext

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      ZStack(alignment: .bottomTrailing) {
        AvatarView(publicKey: item.actorPublicKey, url: avatarURL, size: 48)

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
    if let name = actorProfile?.name, name.isValidName() {
      return name
    }

    if item.actorName.isValidName() {
      return item.actorName
    }

    return (bech32_pubkey(item.actorPublicKey) ?? item.actorPublicKey).accordionString(index: 10)
  }

  private var avatarURL: URL? {
    if let avatarURL = actorProfile?.avatarURL {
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
