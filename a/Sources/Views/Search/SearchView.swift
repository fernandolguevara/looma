// a

import SwiftData
import SwiftUI

/// What typed text looks for.
enum SearchScope: String, CaseIterable, Identifiable {
  case people = "People"
  case posts = "Posts"

  var id: Self { self }
}

struct SearchView: View {
  var onMenuTap: (() -> Void)? = nil
  var onNewPostTap: (() -> Void)? = nil

  @Environment(\.modelContext) private var modelContext
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator
  /// The selected account's follow list (`observingFollowing`).
  @State private var viewerFollowing: AccountFollowing?
  @Query private var verseWatchers: [VerseWatcher]

  @State private var searchText = ""
  @State private var searchScope = SearchScope.people
  /// The system search field is active: people search replaces the grid.
  @State private var isSearchPresented = false
  @State private var selectedSourceID = VideoFeedStore.shared.selectedSourceID
  @State private var isVerseEditorPresented = false
  @State private var peopleSearch = ProfileSearchController()
  @State private var suggestions: [ProfileSearchResult] = []
  @State private var recommendedProfiles: [String: ProfileSearchProfile] = [:]

  var body: some View {
    Group {
      if showsPostSearch {
        PostSearchResultsView(query: trimmedSearchText)
      } else if showsPeopleSearch {
        peopleSearchList
      } else {
        VideoGridView(
          sources: videoSources,
          selectedSourceID: $selectedSourceID,
          controller: VideoFeedStore.shared.controller(for: selectedSource)
        )
        .id(selectedSource.id)
        .environment(\.editVerse, editVerseAction)
      }
    }
    .navigationTitle("Search")
    .navigationBarTitleDisplayMode(.inline)
    .primaryRootChromeToolbar(onMenuTap: onMenuTap, onNewPostTap: onNewPostTap)
    .searchable(
      text: $searchText,
      isPresented: $isSearchPresented,
      prompt: searchScope == .posts ? "Words in saved posts" : "Name, npub, note, nevent"
    )
    .searchScopes($searchScope, activation: .onSearchPresentation) {
      ForEach(SearchScope.allCases) { scope in
        Text(scope.rawValue).tag(scope)
      }
    }
    .textInputAutocapitalization(.never)
    .autocorrectionDisabled()
    .onChange(of: selectedSourceID) { _, newValue in
      VideoFeedStore.shared.selectedSourceID = newValue
    }
    .observingFollowing(of: activePublicKey, into: $viewerFollowing)
    .sheet(isPresented: $isVerseEditorPresented) {
      if let activePublicKey {
        VerseWatchersEditor(ownerPublicKey: activePublicKey, onChange: {})
      }
    }
    .onAppear {
      peopleSearch.invalidateCaches()
    }
    .task(id: suggestionRequest) {
      guard let suggestionRequest else { return }
      if let publicKey = suggestionRequest.publicKey {
        nostrData.fetchContactList(forPublicKey: publicKey)
      }
      refreshRecommendedAccounts()
      await refreshSuggestions(for: suggestionRequest)
    }
    .onChange(of: searchText) { _, _ in
      scheduleProfileSearch()
    }
    .onChange(of: searchScope) { _, _ in
      scheduleProfileSearch()
    }
    .onChange(of: activePublicKey) { _, _ in
      suggestions = []
      peopleSearch.invalidateCaches()
      scheduleProfileSearch()
    }
    .onDisappear {
      peopleSearch.cancel()
    }
  }

  /// People search shows while the search field is active or has text; at
  /// rest the screen is the video grid.
  private var showsPeopleSearch: Bool {
    isSearchPresented || !trimmedSearchText.isEmpty
  }

  /// A pasted npub, note or event opens from either scope.
  private var showsPostSearch: Bool {
    showsPeopleSearch && searchScope == .posts && pastedIdentifier == nil
  }

  private struct SuggestionRequest: Equatable {
    let publicKey: String?
  }

  private var suggestionRequest: SuggestionRequest? {
    guard scenePhase == .active, isSearchPresented, !showsPostSearch, trimmedSearchText.isEmpty else { return nil }
    return SuggestionRequest(publicKey: activePublicKey)
  }

  private var peopleSearchList: some View {
    List {
      directProfileSection
      directEventSection

      if trimmedSearchText.isEmpty {
        suggestionsSection
      } else {
        profileResultsSection
      }
    }
    .listStyle(.insetGrouped)
  }

  /// "For you" and one source per enabled My Verse watcher of the active
  /// identity.
  private var videoSources: [VideoFeedSource] {
    let owner = activePublicKey ?? PublicKeyIdentity.publicKeyHex(from: keyManager.pendingPublicKey)
    let watchers = verseWatchers
      .filter { $0.ownerPublicKey == owner }
      .sorted { $0.createdAt < $1.createdAt }
    return VideoFeedSource.sources(for: watchers)
  }

  /// Opens the My Verse watchers, for an identity that has them.
  private var editVerseAction: (() -> Void)? {
    guard activePublicKey != nil else { return nil }
    return { isVerseEditorPresented = true }
  }

  /// The chosen source, or "For you" when its watcher was turned off.
  private var selectedSource: VideoFeedSource {
    videoSources.first { $0.id == selectedSourceID } ?? .forYou
  }

  private var activePublicKey: String? {
    keyManager.selectedPublicKeyHex
  }

  private var trimmedSearchText: String {
    searchText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var normalizedSearchText: String {
    ProfileSearchText.normalizedQuery(trimmedSearchText)
  }

  private var pastedPublicKey: String? {
    ProfileSearchController.pastedPublicKey(in: trimmedSearchText)
  }

  private var pastedIdentifier: NostrPastedIdentifier? {
    NostrPastedIdentifier(trimmedSearchText)
  }

  /// A pasted note, event or addressable event, as it shows quoted in a post,
  /// in place of the list row (as the share sheet shows a note). Tapping the
  /// card opens it.
  @ViewBuilder
  private var directEventSection: some View {
    switch pastedIdentifier {
    case .event(let reference)?:
      Section {
        EventReferencePreview(
          reference: reference,
          sourceEventID: "",
          missingTitle: reference.isRepost ? "Repost not found." : "Note not found on your relays.",
          unloadableTitle: reference.isRepost ? "Couldn’t load the repost." : "Couldn’t load the note.",
          unavailableTitle: reference.isRepost ? "Repost unavailable." : "Note unavailable.",
          loadingTitle: reference.isRepost ? "Loading repost" : "Loading note",
          accessibilityNoun: reference.isRepost ? "repost" : "note"
        )
        // The card is its own surface: no list row around it.
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
      }
    case .address(let reference)?:
      Section {
        Group {
          if reference.isArticle {
            ArticleReferencePreview(reference: reference)
          } else {
            AddressableReferencePreview(reference: reference)
          }
        }
        // The card is its own surface: no list row around it.
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
      }
    case .profile?, nil:
      EmptyView()
    }
  }

  @ViewBuilder
  private var directProfileSection: some View {
    if let pastedPublicKey, !contentSafety.isBlocked(pastedPublicKey) {
      Section {
        NavigationLink(value: AppNavigation.Route.profile(publicKey: pastedPublicKey)) {
          SearchProfileRow(
            publicKey: pastedPublicKey,
            profile: profile(for: pastedPublicKey),
            reason: "Public Key"
          )
        }

        if peopleSearch.isSearchingRelays {
          searchProgressRow
        }
      }
    }
  }

  @ViewBuilder
  private var suggestionsSection: some View {
    let recommendedAccounts = visibleRecommendedAccounts

    if recommendedAccounts.isEmpty && suggestions.isEmpty {
      Section {
        SearchEmptyState(
          systemImage: "safari",
          title: "Explore",
          message: "Search by name or NIP-05, or paste an npub, note, nevent or naddr."
        )
      }
      .listRowBackground(Color.clear)
    } else {
      Section("Suggested Accounts") {
        if !recommendedAccounts.isEmpty {
          ForEach(recommendedAccounts) { account in
            NavigationLink(value: AppNavigation.Route.profile(publicKey: account.publicKey)) {
              SearchProfileRow(
                publicKey: account.publicKey,
                profile: recommendedProfile(for: account),
                reason: "Suggested"
              )
            }
          }
        }

        if !suggestions.isEmpty {
          ForEach(suggestions) { result in
            NavigationLink(value: AppNavigation.Route.profile(publicKey: result.publicKey)) {
              SearchProfileRow(
                publicKey: result.publicKey,
                profile: result.profile,
                reason: result.reason
              )
            }
          }
        }
      }
    }
  }

  @ViewBuilder
  private var profileResultsSection: some View {
    let filteredResults = peopleSearch.results.filter {
      $0.publicKey != pastedPublicKey && !contentSafety.isBlocked($0.publicKey)
    }

    if pastedIdentifier != nil {
      EmptyView()
    } else if !filteredResults.isEmpty || peopleSearch.isSearchingRelays {
      Section("Profiles") {
        ForEach(filteredResults) { result in
          NavigationLink(value: AppNavigation.Route.profile(publicKey: result.publicKey)) {
            SearchProfileRow(
              publicKey: result.publicKey,
              profile: result.profile,
              reason: result.reason
            )
          }
        }

        if peopleSearch.isSearchingRelays {
          searchProgressRow
        }
      }
    } else {
      Section {
        if normalizedSearchText.count < 2 {
          SearchEmptyState(
            systemImage: "text.cursor",
            title: "Keep Typing",
            message: "Enter at least two characters, or paste an npub, note, nevent or naddr."
          )
        } else if !nostrData.isNetworkEnabled {
          SearchEmptyState(
            systemImage: "wifi.slash",
            title: "Offline",
            message: "Turn network access on to search for profiles."
          )
        } else if nostrData.storedRelays.activeRelayAddresses.isEmpty {
          SearchEmptyState(
            systemImage: "network.slash",
            title: "No Active Relays",
            message: "Turn on a relay to search for profiles."
          )
        } else {
          SearchEmptyState(
            systemImage: "person.crop.circle.badge.questionmark",
            title: "No Results",
            message: "No profiles were found on your active relays."
          )
        }
      }
      .listRowBackground(Color.clear)
    }
  }

  private var searchProgressRow: some View {
    HStack(spacing: 12) {
      ProgressView()
        .controlSize(.small)

      Text("Searching relays...")
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }

  private func scheduleProfileSearch() {
    guard !showsPostSearch else {
      peopleSearch.cancel()
      return
    }
    peopleSearch.search(searchText, context: peopleSearchContext)
  }

  private var peopleSearchContext: ProfileSearchController.Context {
    let contentSafety = contentSafety
    return ProfileSearchController.Context(
      modelContext: modelContext,
      nostrData: nostrData,
      activePublicKey: activePublicKey,
      isBlocked: { contentSafety.isBlocked($0) }
    )
  }

  private func refreshSuggestions(for request: SuggestionRequest) async {
    let ranked = await ProfileSearchController.suggestedProfiles(
      in: modelContext.container, activePublicKey: request.publicKey
    )
    guard !Task.isCancelled, suggestionRequest == request else { return }
    suggestions = Array(
      ranked.lazy.filter {
        !Self.recommendedPublicKeys.contains($0.publicKey) && !contentSafety.isBlocked($0.publicKey)
      }
        .prefix(18)
    )
  }

  private var visibleRecommendedAccounts: [RecommendedAccount] {
    let following = viewerFollowing?.ownerPublicKey == activePublicKey ? viewerFollowing : nil
    return Self.recommendedAccounts.filter { account in
      account.publicKey != activePublicKey
        && following?.follows(account.publicKey) != true
        && !contentSafety.isBlocked(account.publicKey)
    }
  }

  private func recommendedProfile(for account: RecommendedAccount) -> ProfileSearchProfile? {
    if let profile = recommendedProfiles[account.publicKey] {
      return profile
    }

    if let profile = profile(for: account.publicKey) {
      return profile
    }

    return ProfileSearchProfile(
      publicKey: account.publicKey,
      name: account.fallbackName,
      about: "",
      picture: "",
      nip05: "",
      createdAt: .distantPast
    )
  }

  private func refreshRecommendedAccounts() {
    let accounts = visibleRecommendedAccounts
    for account in accounts {
      if let cachedProfile = profile(for: account.publicKey) {
        recommendedProfiles[account.publicKey] = cachedProfile
      }
    }

    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: accounts.map(\.publicKey),
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    ) {
      for account in visibleRecommendedAccounts {
        if let cachedProfile = profile(for: account.publicKey) {
          recommendedProfiles[account.publicKey] = cachedProfile
        }
      }
    }
  }

  private func profile(for publicKey: String) -> ProfileSearchProfile? {
    peopleSearch.profile(for: publicKey, in: modelContext)
  }

  private static let recommendedAccounts = [
    RecommendedAccount(
      publicKey: "4c27eda72e9371c065c3d69568152c87607e4f0862f749eefd58776b06163730",
      fallbackName: "Fer"
    ),
    RecommendedAccount(
      publicKey: "ac44a2bad2e5308a18f38170fa5e0d9a4604a5ad1e37184c0284e4e6ce8f0df5",
      fallbackName: "a social media"
    ),
  ]

  private static let recommendedPublicKeys = Set(recommendedAccounts.map(\.publicKey))
}

private struct RecommendedAccount: Identifiable {
  var id: String { publicKey }
  let publicKey: String
  let fallbackName: String
}

private struct SearchProfileRow: View {
  let publicKey: String
  let profile: ProfileSearchProfile?
  let reason: String

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(publicKey: publicKey, url: profile?.avatarURL, size: 42)

      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(displayName)
            .font(.body.weight(.semibold))
            .foregroundColor(.primary)
            .lineLimit(1)

          Spacer(minLength: 8)

          Text(reason)
            .font(.caption.weight(.medium))
            .foregroundColor(.secondary)
            .lineLimit(1)
        }

        Text(shortPublicKey)
          .font(.caption)
          .foregroundColor(.secondary)
          .lineLimit(1)

        if let nip05Identifier {
          Text(nip05Identifier)
            .font(.caption)
            .foregroundColor(.secondary)
            .lineLimit(1)
        }

        if let about = profile?.about, !about.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          Text(about)
            .font(.subheadline)
            .foregroundColor(.secondary)
            .lineLimit(2)
        }
      }
    }
    .padding(.vertical, 4)
  }

  private var displayName: String {
    if let name = profile?.name, name.isValidName() {
      return name
    }

    return shortPublicKey
  }

  private var shortPublicKey: String {
    (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
  }

  private var nip05Identifier: String? {
    guard let nip05 = profile?.nip05.trimmingCharacters(in: .whitespacesAndNewlines),
      !nip05.isEmpty
    else {
      return nil
    }

    return nip05
  }
}

struct SearchEmptyState: View {
  let systemImage: String
  let title: String
  let message: String

  var body: some View {
    VStack(spacing: 12) {
      Image(systemName: systemImage)
        .font(.system(size: 34, weight: .regular))
        .foregroundColor(.secondary)

      Text(title)
        .font(.headline)

      Text(message)
        .font(.subheadline)
        .foregroundColor(.secondary)
        .multilineTextAlignment(.center)
        .frame(maxWidth: 300)
    }
    .frame(maxWidth: .infinity)
    .padding(.vertical, 28)
  }
}

struct SearchView_Previews: PreviewProvider {
  static var previews: some View {
    NavigationStack {
      SearchView()
        .environmentObject(Coordinator())
        .environmentObject(KeyManager())
        .environmentObject(ContentSafetyStore())
        .environmentObject(NostrData.shared.initPreview())
        .modelContainer(NostrData.shared.modelContainer)
    }
  }
}
