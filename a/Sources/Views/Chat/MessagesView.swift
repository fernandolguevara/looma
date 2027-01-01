// a

import SwiftData
import SwiftUI

/// The lists of the Messages screen. An archived chat shows only under
/// Archived, also after a new message.
enum ConversationFilter: String, CaseIterable, Identifiable {
  case all = "All"
  case following = "Following"
  case others = "Others"
  case archived = "Archived"

  var id: String { rawValue }

  /// Notes to yourself count as followed. Until the follow list is known,
  /// neither Following nor Others can claim a chat.
  func includes(
    _ peerPublicKey: String,
    ownerPublicKey: String,
    following: AccountFollowing?,
    archived: Set<String>
  ) -> Bool {
    let isArchived = archived.contains(peerPublicKey)
    switch self {
    case .all:
      return !isArchived
    case .archived:
      return isArchived
    case .following, .others:
      guard !isArchived, let following, following.isResolved,
        following.ownerPublicKey == ownerPublicKey
      else { return false }
      let isFollowed = peerPublicKey == ownerPublicKey || following.follows(peerPublicKey)
      return isFollowed == (self == .following)
    }
  }
}

/// The chats each account archived, saved on this device only.
struct ArchivedConversationStore {
  var defaults: UserDefaults = .standard

  func peers(for ownerPublicKey: String) -> Set<String> {
    Set(defaults.stringArray(forKey: key(ownerPublicKey)) ?? [])
  }

  /// Archives or restores `peers` and returns the account's archive.
  @discardableResult
  func setArchived(
    _ isArchived: Bool, peers changed: Set<String>, for ownerPublicKey: String
  ) -> Set<String> {
    let current = peers(for: ownerPublicKey)
    let updated = isArchived ? current.union(changed) : current.subtracting(changed)
    defaults.set(updated.sorted(), forKey: key(ownerPublicKey))
    return updated
  }

  private func key(_ ownerPublicKey: String) -> String {
    "messages.archived.\(ownerPublicKey)"
  }
}

struct MessagesView: View {
  var onMenuTap: (() -> Void)? = nil

  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var messagingInboxCoordinator: MessagingInboxCoordinator
  @EnvironmentObject private var outbox: DirectMessageOutbox
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var navigation: AppNavigation

  @State private var searchText = ""
  @State private var showKeyGenerator = false
  @StateObject private var inboxController = MessagingInboxController()
  @State private var filter = ConversationFilter.all
  @State private var archivedPeers = Set<String>()
  @State private var following: AccountFollowing?
  @State private var editMode = EditMode.inactive
  @State private var selectedPeers = Set<String>()

  var body: some View {
    List(selection: $selectedPeers) {
      if activePublicKey != nil {
        filterSection
      }

      if activePublicKey == nil {
        EmptyView()
      } else if inboxController.isLoadingInitial {
        searchingHistorySection
      } else if filteredConversationSummaries.isEmpty {
        if isAwaitingFirstChats {
          searchingHistorySection
        }
      } else {
        conversationsSection
        if messagingInboxCoordinator.isBackfillingHistory(for: activePublicKey) {
          searchingHistoryFooter
        }
      }
    }
    .listStyle(.insetGrouped)
    .environment(\.editMode, $editMode)
    .overlay { placeholder }
    .listSectionSpacing(.compact)
    .searchable(text: $searchText, prompt: "Search messages")
    .navigationTitle(isSelecting ? "\(selectedPeers.count) Selected" : "Messages")
    .toolbar { toolbarContent }
    // The selection bar takes the tab bar's place.
    .toolbar(isSelecting ? .hidden : .automatic, for: .tabBar)
    .observingFollowing(of: activePublicKey, into: $following)
    .onChange(of: filter) { _, _ in
      selectedPeers = []
    }
    .onChange(of: searchText) { _, _ in
      selectedPeers = []
    }
    .sheet(isPresented: $showKeyGenerator) {
      NavigationStack {
        KeyGen(initialMode: keyManager.keyCreationModeForSigning)
          .environmentObject(keyManager)
      }
    }
    .task(id: activePublicKey) {
      endSelection()
      archivedPeers = activePublicKey.map(ArchivedConversationStore().peers(for:)) ?? []
      configureInboxController()
      guard let activePublicKey else { return }
      messagingInboxCoordinator.refreshIfNeeded(for: activePublicKey)
    }
    .onChange(of: messagingInboxCoordinator.revision(for: activePublicKey)) { _, _ in
      inboxController.refreshFromCache()
    }
    .onChange(of: outbox.revision) { _, _ in
      inboxController.refreshFromCache()
    }
  }

  /// Why the list is empty, centered in the screen as the feed's placeholders
  /// are. Loading keeps its skeleton rows.
  @ViewBuilder
  private var placeholder: some View {
    if activePublicKey == nil {
      PlaceholderStatusView(
        message: Text(
          "Messages need a saved private key so they can be encrypted and opened on this device."),
        action: PlaceholderAction(title: "Add Key") { showKeyGenerator = true }
      )
    } else if inboxController.isLoadingInitial || !filteredConversationSummaries.isEmpty
      || isAwaitingFirstChats
    {
      EmptyView()
    } else if !conversationSummaries.isEmpty || filter != .all {
      PlaceholderStatusView(message: Text(filteredEmptyMessage))
    } else {
      PlaceholderStatusView(
        message: Text(
          "Start a private conversation from a profile. Earlier messages appear here as they are found on your relays."
        ),
        action: PlaceholderAction(title: "New Message") { navigation.push(.newChat) }
      )
    }
  }

  private var filteredEmptyMessage: String {
    if !searchText.isEmpty { return "No chats match your search." }
    switch filter {
    case .all: return "All your chats are archived."
    case .following, .others:
      if following?.isResolved != true { return "Loading who you follow…" }
      return filter == .following
        ? "No chats with people you follow." : "No chats with people you don’t follow."
    case .archived: return "No archived chats."
    }
  }

  private var isSelecting: Bool { editMode.isEditing }

  /// Nothing stored yet and the relays' history is still being read.
  private var isAwaitingFirstChats: Bool {
    searchText.isEmpty && conversationSummaries.isEmpty
      && messagingInboxCoordinator.isBackfillingHistory(for: activePublicKey)
  }

  /// The filters lead the list and scroll with it, so the large title above
  /// them stays the system's.
  private var filterSection: some View {
    Section {
      filterPills
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .selectionDisabled()
    }
  }

  private var filterPills: some View {
    ScrollView(.horizontal) {
      GlassEffectContainer(spacing: 8) {
        HStack(spacing: 8) {
          ForEach(ConversationFilter.allCases) { option in
            GlassFilterPill(title: option.rawValue, isSelected: option == filter) {
              filter = option
            }
          }
        }
      }
      .animation(.snappy(duration: 0.22), value: filter)
    }
    .scrollIndicators(.hidden)
    .scrollClipDisabled()
  }

  @ToolbarContentBuilder
  private var toolbarContent: some ToolbarContent {
    if isSelecting {
      ToolbarItem(placement: .topBarLeading) {
        Button("Done", systemImage: "checkmark", action: endSelection)
      }

      ToolbarItem(placement: .bottomBar) {
        Button(filter == .archived ? "Unarchive" : "Archive") {
          setArchived(filter != .archived, peers: selectedPeers)
          endSelection()
        }
        .disabled(selectedPeers.isEmpty)
      }
    } else {
      if let onMenuTap {
        ToolbarItem(placement: .topBarLeading) {
          AccountMenuToolbarButton(action: onMenuTap)
        }
        .sharedBackgroundVisibility(.hidden)
      }

      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("Select Chats", systemImage: "checkmark.circle") {
            withAnimation { editMode = .active }
          }
          .disabled(filteredConversationSummaries.isEmpty)
        } label: {
          Image(systemName: "ellipsis")
        }
        .accessibilityLabel("More")
      }

      ToolbarItem(placement: .topBarTrailing) {
        NavigationLink(value: AppNavigation.Route.newChat) {
          Image(systemName: "square.and.pencil")
        }
        .disabled(activePublicKey == nil)
        .accessibilityLabel("New Message")
      }
    }
  }

  private func endSelection() {
    withAnimation { editMode = .inactive }
    selectedPeers = []
  }

  private func setArchived(_ isArchived: Bool, peers: Set<String>) {
    guard let activePublicKey else { return }
    withAnimation {
      archivedPeers = ArchivedConversationStore().setArchived(
        isArchived, peers: peers, for: activePublicKey)
    }
  }

  private func archiveButton(for peerPublicKey: String) -> some View {
    let isArchived = archivedPeers.contains(peerPublicKey)
    return Button(
      isArchived ? "Unarchive" : "Archive",
      systemImage: isArchived ? "tray.and.arrow.up" : "archivebox"
    ) {
      setArchived(!isArchived, peers: [peerPublicKey])
    }
  }

  private var activePublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private var filteredConversationSummaries: [DirectConversationItem] {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let activePublicKey else { return [] }
    let listed = conversationSummaries.filter {
      filter.includes(
        $0.peerPublicKey, ownerPublicKey: activePublicKey, following: following,
        archived: archivedPeers)
    }
    guard !query.isEmpty else { return listed }

    return listed.filter { summary in
      let profile = inboxController.profile(for: summary.peerPublicKey)
      let displayName = MessagingProfileText.displayName(for: profile, publicKey: summary.peerPublicKey)
      let npub = bech32_pubkey(summary.peerPublicKey) ?? summary.peerPublicKey

      return displayName.lowercased().contains(query)
        || npub.lowercased().contains(query)
        || summary.lastMessage.lowercased().contains(query)
    }
  }

  private var conversationSummaries: [DirectConversationItem] {
    guard activePublicKey != nil else { return [] }
    return inboxController.visibleConversations.filter {
      !contentSafety.isBlocked($0.peerPublicKey)
    }
  }

  private var searchingHistorySection: some View {
    Section {
      ForEach(Array(Self.conversationSkeletonNameWidths.enumerated()), id: \.offset) { index, nameWidth in
        ConversationSkeletonRow(nameWidth: nameWidth)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel("Loading conversations")
          .accessibilityHidden(index != 0)
      }
    } footer: {
      Text("Messages are decrypted on this device as they arrive from your relays.")
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
    }
  }

  private var searchingHistoryFooter: some View {
    Section {
      EmptyView()
    } footer: {
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
        Text("Looking for earlier conversations")
      }
      .frame(maxWidth: .infinity)
      .accessibilityElement(children: .combine)
    }
  }

  private var conversationsSection: some View {
    Section {
      ForEach(filteredConversationSummaries) { summary in
        NavigationLink(value: AppNavigation.Route.chat(publicKey: summary.peerPublicKey)) {
          MessagingConversationRow(
            publicKey: summary.peerPublicKey,
            profile: inboxController.profile(for: summary.peerPublicKey),
            lastMessage: summary.lastMessage,
            lastDate: summary.lastDate
          )
        }
        .accessibilityHint("Opens the conversation")
        .swipeActions(edge: .trailing) {
          archiveButton(for: summary.peerPublicKey)
        }
        .contextMenu {
          archiveButton(for: summary.peerPublicKey)
        }
      }
    }
  }

  private static let conversationSkeletonNameWidths: [CGFloat] = [132, 96, 148, 110, 124, 88]

  private func configureInboxController() {
    guard let activePublicKey else {
      inboxController.reset()
      return
    }

    inboxController.configure(
      modelContainer: nostrData.modelContainer,
      nostrData: nostrData,
      activePublicKey: activePublicKey
    )
  }
}

private struct ConversationSkeletonRow: View {
  var nameWidth: CGFloat

  var body: some View {
    HStack(spacing: 12) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: 46, height: 46)

      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 8) {
          Capsule()
            .fill(SkeletonTone.strong)
            .frame(width: nameWidth, height: 14)

          Spacer(minLength: 8)

          Capsule()
            .fill(SkeletonTone.soft)
            .frame(width: 36, height: 10)
        }

        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 12, maxHeight: 12)
      }
    }
    .padding(.vertical, 4)
    .skeletonShimmer()
  }
}

struct MessagingConversationSummary: Identifiable, Hashable {
  var id: String { peerPublicKey }
  let peerPublicKey: String
  let lastMessage: String
  let lastDate: Date
}

struct MessagingProfileRow: View {
  let profile: RUserProfile

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(publicKey: profile.publicKey, url: profile.avatarUrl, size: 42)

      VStack(alignment: .leading, spacing: 3) {
        Text(displayName)
          .font(.body.weight(.semibold))
          .foregroundColor(.primary)
          .lineLimit(1)

        Text(shortPublicKey)
          .font(.caption)
          .foregroundColor(.secondary)
          .lineLimit(1)
      }
    }
    .padding(.vertical, 4)
  }

  private var displayName: String {
    MessagingProfileText.displayName(for: profile, publicKey: profile.publicKey)
  }

  private var shortPublicKey: String {
    (bech32_pubkey(profile.publicKey) ?? profile.publicKey).accordionString(index: 10)
  }
}

struct MessagingConversationRow: View {
  let publicKey: String
  let profile: UserProfileSnapshot?
  let lastMessage: String
  let lastDate: Date

  @Environment(\.modelContext) private var modelContext

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: 46)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 8) {
          Text(displayName)
            .font(.body.weight(.semibold))
            .foregroundColor(.primary)
            .lineLimit(1)

          Spacer(minLength: 8)

          Text(dateLabel)
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
        }

        Text(parsedLastMessage)
          .font(.subheadline)
          .foregroundColor(.secondary)
          .lineLimit(1)
      }
    }
    .padding(.vertical, 4)
  }

  private var displayName: String {
    MessagingProfileText.displayName(for: profile, publicKey: publicKey)
  }

  private var parsedLastMessage: String {
    let cacheID = "conversation:\(publicKey):\(lastDate.timeIntervalSince1970)"
    let mentionNames = EventReferenceExcerpt.cachedMentionNames(
      forContent: lastMessage,
      in: modelContext
    )
    return EventReferenceExcerpt.plainText(
      id: cacheID,
      content: lastMessage,
      mentionNames: mentionNames
    )
    .split(whereSeparator: \.isNewline)
    .joined(separator: " ")
  }

  private var dateLabel: String {
    if Calendar.current.isDateInToday(lastDate) {
      return Self.timeFormatter.string(from: lastDate)
    }

    return Self.dateFormatter.string(from: lastDate)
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
    formatter.dateStyle = .short
    formatter.timeStyle = .none
    return formatter
  }()
}

enum MessagingProfileText {
  static func displayName(for profile: RUserProfile?, publicKey: String) -> String {
    if let name = profile?.name, name.isValidName() {
      return name
    }

    return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
  }

  static func displayName(for profile: UserProfileSnapshot?, publicKey: String) -> String {
    if let name = profile?.name, name.isValidName() {
      return name
    }

    return (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
  }
}

struct MessagesView_Previews: PreviewProvider {
  static var previews: some View {
    let safety = ContentSafetyStore()
    NavigationStack {
      MessagesView()
        .environmentObject(KeyManager())
        .environmentObject(safety)
        .environmentObject(NostrData.shared)
        .environmentObject(AppNavigation())
        .environmentObject(
          MessagingInboxCoordinator(modelContainer: NostrData.shared.modelContainer)
        )
        .environmentObject(
          DirectMessageOutbox(modelContainer: NostrData.shared.modelContainer, contentSafety: safety)
        )
        .modelContainer(NostrData.shared.modelContainer)
    }
  }
}
