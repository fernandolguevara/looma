// a

import SwiftData
import SwiftUI

struct MessagesView: View {
  var onMenuTap: (() -> Void)? = nil

  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var messagingInboxCoordinator: MessagingInboxCoordinator
  @EnvironmentObject private var outbox: DirectMessageOutbox
  @EnvironmentObject private var nostrData: NostrData

  @State private var searchText = ""
  @State private var showKeyGenerator = false
  @StateObject private var inboxController = MessagingInboxController()

  var body: some View {
    List {
      if activePublicKey == nil {
        noKeySection
      } else if inboxController.isLoadingInitial {
        searchingHistorySection
      } else if filteredConversationSummaries.isEmpty {
        if searchText.isEmpty, messagingInboxCoordinator.isBackfillingHistory(for: activePublicKey) {
          searchingHistorySection
        } else {
          emptyMessagesSection
        }
      } else {
        conversationsSection
        if messagingInboxCoordinator.isBackfillingHistory(for: activePublicKey) {
          searchingHistoryFooter
        }
      }
    }
    .listStyle(.insetGrouped)
    .searchable(text: $searchText, prompt: "Search messages")
    .navigationTitle("Messages")
    .toolbar {
      if let onMenuTap {
        ToolbarItem(placement: .topBarLeading) {
          AccountMenuToolbarButton(action: onMenuTap)
        }
        .sharedBackgroundVisibility(.hidden)
      }

      ToolbarItem(placement: .topBarTrailing) {
        NavigationLink(value: AppNavigation.Route.newChat) {
          Image(systemName: "square.and.pencil")
        }
        .disabled(activePublicKey == nil)
        .accessibilityLabel("New Message")
      }
    }
    .sheet(isPresented: $showKeyGenerator) {
      NavigationStack {
        KeyGen(initialMode: keyManager.keyCreationModeForSigning)
          .environmentObject(keyManager)
      }
    }
    .task(id: activePublicKey) {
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

  private var activePublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private var filteredConversationSummaries: [DirectConversationItem] {
    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !query.isEmpty else { return conversationSummaries }

    return conversationSummaries.filter { summary in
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

  private var noKeySection: some View {
    Section {
      VStack(spacing: 14) {
        Image(systemName: "key")
          .font(.system(size: 36, weight: .regular))
          .foregroundColor(.secondary)

        Text("Add a Key")
          .font(.title3.weight(.semibold))

        Text("Messages need a saved private key so they can be encrypted and opened on this device.")
          .font(.subheadline)
          .foregroundColor(.secondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 300)

        Button("Add Key") {
          showKeyGenerator = true
        }
        .buttonStyle(.inlineAction)
        .padding(.top, 4)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 34)
    }
    .listRowBackground(Color.clear)
  }

  private var emptyMessagesSection: some View {
    Section {
      VStack(spacing: 14) {
        Image(systemName: "lock.shield")
          .font(.system(size: 36, weight: .regular))
          .foregroundColor(.secondary)

        Text("No Messages")
          .font(.title3.weight(.semibold))

        Text("Start a private conversation from a profile. Earlier messages appear here as they are found on your relays.")
          .font(.subheadline)
          .foregroundColor(.secondary)
          .multilineTextAlignment(.center)
          .frame(maxWidth: 300)

        NavigationLink(value: AppNavigation.Route.newChat) {
          Text("New Message")
        }
        .buttonStyle(.inlineAction)
        .padding(.top, 4)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 34)
    }
    .listRowBackground(Color.clear)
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
