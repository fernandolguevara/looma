// a

import Kingfisher
import NostrKit
import SwiftData
import SDWebImageSwiftUI
import SwiftUI

struct ProfileDetailView: View {
  // QRVIEW PARAMETERS
  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject var navigation: AppNavigation
  @EnvironmentObject var keyManager: KeyManager
  @EnvironmentObject var contentSafety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var mediaPresenter: EventMediaPresenter
  @Environment(\.modelContext) private var modelContext
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  // SWIFT DATA OBJECTS
  let publicKey: String
  @Query var userProfiles: [RUserProfile]
  /// The viewed profile's own follow list only, never every stored list.
  @Query private var profileContactLists: [RContactList]
  /// The selected account's follow list (`observingFollowing`).
  @State private var viewerFollowing: AccountFollowing?

  @State private var principalOpacity: Double = 1.0
  @State private var yOffset: CGFloat = 0
  @State private var isPublishingFollow = false
  @State private var followStateOverride: Bool?
  @State private var showKeyGenerator = false
  @State private var showPublishedRelays = false
  @State private var showBlockConfirmation = false
  @State private var showProfileReportDialog = false
  @State private var isPublishingModeration = false
  @State private var profileMetadataRequest: ProfileSearchRequest?
  @State private var isProfileVisible = false
  @State private var selectedFeedFilter: ProfileFeedFilter = .all
  /// Whether this profile's own write relays, outside the selected account's
  /// configured set, are waiting for External Relay Reads approval.
  @State private var externalRelayAccess: ProfileExternalRelayAccess = .checking
  /// The account that approved them on this screen; approval never carries
  /// over to another account or another profile.
  @State private var externalRelayApprovalPublicKey: String?
  @State private var isAuthorizingExternalRelay = false
  @State private var followedBySummary: ProfileFollowedBySummary?
  @State private var followedByKeys: [String] = []
  @State private var showFollowedBySheet = false
  @State private var pendingFollowedByProfile: String?
  @State private var followedByRefreshToken = 0
  @State private var profileObserverID: UUID?
  @StateObject private var profileFeedController = HomeFeedController()
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var pullRefresh = FeedPullRefresh()

  init(publicKey: String) {
    self.publicKey = publicKey

    let profilePublicKey = publicKey
    var profileDescriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == profilePublicKey }
    )
    profileDescriptor.fetchLimit = 1
    _userProfiles = Query(profileDescriptor)

    var contactListDescriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == profilePublicKey }
    )
    contactListDescriptor.fetchLimit = 1
    _profileContactLists = Query(contactListDescriptor)
  }

  init(userProfile: RUserProfile) {
    self.init(publicKey: userProfile.publicKey)
  }

  var userProfile: RUserProfile {
    userProfiles.first ?? RUserProfile.createEmpty(withPublicKey: publicKey)
  }

  var contactList: RContactList? {
    profileContactLists.first
  }

  var currentUserPublicKey: String? {
    keyManager.publicKeyHex(for: keyManager.selectedKey)
  }

  var currentUserSigningPublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  /// The selected account's follows, never another account's: right after a
  /// key switch it is unknown until the new account's list is read.
  private var currentViewerFollowing: AccountFollowing? {
    guard let currentUserPublicKey, viewerFollowing?.ownerPublicKey == currentUserPublicKey else {
      return nil
    }
    return viewerFollowing
  }

  var isCurrentUserProfile: Bool {
    currentUserPublicKey == publicKey
  }

  var isFollowing: Bool {
    if let followStateOverride {
      return followStateOverride
    }

    return currentViewerFollowing?.follows(publicKey) ?? false
  }

  var isFollowedByViewedProfile: Bool {
    guard let currentUserPublicKey, currentUserPublicKey != publicKey else { return false }

    return contactList?.isFollowing(currentUserPublicKey) ?? false
  }

  // EVENTS OF USER
  var textNotes: [FeedItem] {
    profileFeedController.visibleItems.filter { item in
      selectedFeedFilter.matches(item)
        && !contentSafety.shouldHide(
          eventID: item.eventId,
          authorPublicKey: item.pubkey,
          actorPublicKey: item.repost?.publicKey
        )
    }
  }

  private var profileFeedItemIDs: [String] {
    profileFeedController.visibleItems.map(\.id)
  }

  private var isProfileBlocked: Bool {
    !isCurrentUserProfile && contentSafety.isBlocked(publicKey)
  }

  var profilePublicKeyBech32: String {
    bech32_pubkey(publicKey) ?? publicKey
  }

  var body: some View {
    let avatarUrl = userProfile.avatarUrl
    let username = profileDisplayTitle
    let pubkey = publicKey

    Group {
      if isProfileBlocked {
        blockedProfileContent
      } else {
        profileFeed
      }
    }
    .feedEventPresentations(eventPresenter)

    .observingFollowing(of: currentUserPublicKey, into: $viewerFollowing)

    // FETCH
    .task(id: "\(publicKey)|\(nostrData.localDataEpoch)") {
      profileFeedController.configure(
        nostrData: nostrData,
        allowsExternalRelayReads: externalRelayReadsAllowed
      )
      profileFeedController.setViewportActive(true)
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      profileFeedController.setScope(
        .profile(pubkey: publicKey),
        bootstrapImmediately: false
      )
      refreshDisplayedProfileMetadata()
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: [publicKey],
        nostrData: nostrData,
        allowsExternalRelayReads: externalRelayReadsAllowed || isCurrentUserProfile
      )
      nostrData.fetchContactList(forPublicKey: publicKey)
      if let currentUserPublicKey {
        nostrData.fetchContactList(forPublicKey: currentUserPublicKey)
      }
      await profileFeedController.bootstrapLatestPage()
      refreshFeedSupplements()
    }
    .task(id: "\(publicKey)|\(userProfile.nip05)") {
      await verifyDisplayedProfileNIP05IfNeeded()
    }
    .task(id: externalRelayPrivacyTaskID) {
      await prepareExternalRelayAccess()
    }
    .onChange(of: profileFeedItemIDs) { _, _ in
      refreshFeedSupplements()
    }
    .onChange(of: currentUserPublicKey) { _, publicKey in
      supplementStore.updateSelectionPublicKey(publicKey)
    }
    .onChange(of: selectedFeedFilter) { _, _ in
      if textNotes.isEmpty {
        loadOlderProfilePosts()
      }
    }
    .task(id: followedByTaskID) {
      await refreshFollowedBySummary()
    }
    .onReceive(NotificationCenter.default.publisher(for: .crewSourceChanged)) { _ in
      followedByRefreshToken += 1
    }
    .onAppear {
      isProfileVisible = true
      profileFeedController.setViewportActive(true)
      if profileObserverID == nil {
        profileObserverID = nostrData.observePersistedProfiles {
          Task { @MainActor in
            followedByRefreshToken += 1
          }
        }
      }
    }
    .onDisappear {
      isProfileVisible = false
      pullRefresh.reset()
      profileFeedController.setViewportActive(false)
      profileMetadataRequest?.cancel()
      profileMetadataRequest = nil
      if let profileObserverID {
        nostrData.removePersistedProfileObserver(profileObserverID)
        self.profileObserverID = nil
      }
    }
    .sheet(isPresented: $showFollowedBySheet, onDismiss: openPendingFollowedByProfile) {
      ProfileFollowedBySheet(
        keys: followedByKeys,
        onOpenProfile: { selectedKey in
          pendingFollowedByProfile = selectedKey
          showFollowedBySheet = false
        }
      )
      .environmentObject(nostrData)
    }
    .sheet(isPresented: $showKeyGenerator) {
      NavigationStack {
        KeyGen(initialMode: keyManager.keyCreationModeForSigning)
          .environmentObject(keyManager)
      }
    }
    .sheet(isPresented: $showPublishedRelays) {
      NavigationStack {
        ProfilePublishedRelaysView(publicKey: publicKey)
          .environmentObject(nostrData)
      }
    }
    .confirmationDialog(
      "Report Account",
      isPresented: $showProfileReportDialog,
      titleVisibility: .visible
    ) {
      if ModerationConfiguration.current.isConfigured {
        Button("Report to a") {
          navigation.push(.safetyReport(target: .profile(publicKey: publicKey)))
        }
      }
      Button("Spam", role: .destructive) {
        reportProfile(type: .spam)
      }
      Button("Nudity", role: .destructive) {
        reportProfile(type: .nudity)
      }
      Button("Impersonation", role: .destructive) {
        reportProfile(type: .impersonation)
      }
      Button("Abusive Content", role: .destructive) {
        reportProfile(type: .profanity)
      }
      Button("Illegal Content", role: .destructive) {
        reportProfile(type: .illegal)
      }
      Button("Other", role: .destructive) {
        reportProfile(type: .other)
      }
      if let reportURL = AppSafetyContact.reportURL(target: .profile(publicKey: publicKey)) {
        Link("Email Safety Support", destination: reportURL)
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text(ModerationConfiguration.current.isConfigured
        ? "The account is blocked immediately. Selecting a public report reason sends your signed report to your active relays and to a's safety team. Report to a submits privately without publishing to relays."
        : "The account is blocked immediately. Selecting a reason publishes a public Nostr report to your active relays when signing is available. Email Safety Support contacts Logic separately.")
    }
    .confirmationDialog(
      "Block Account?",
      isPresented: $showBlockConfirmation,
      titleVisibility: .visible
    ) {
      Button("Block Account", role: .destructive) {
        blockProfile()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Posts, activity, search results, and messages from this account will be hidden for the active key.")
    }
    .navigationTitle("")

    .toolbar {
      //UserProfileNavigationTitle(userProfile: userProfile)

      ToolbarItem(placement: .principal) {
        HStack {
          // AVATAR
          AvatarView(publicKey: pubkey, url: avatarUrl, size: 32)
          VStack(alignment: .leading) {
            // USERNAME
            HStack(spacing: 2) {
              Text(username)
                .font(.subheadline)
                .lineLimit(1)

                if userProfile.nip05VerificationStatus == .verified {
                  Image(systemName: "checkmark.seal.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Verified NIP-05")
                }
            }
            //PUBKEY
            HStack(alignment: .center, spacing: 2) {
              Text("\(Text(pubkey.prefix(8)))...")
              Image(systemName: "key.horizontal")
            }
            .font(.caption)
            .foregroundColor(.secondary)
          }
        }
        .opacity(principalOpacity)
      }

      //QR CODE
      ToolbarItem(placement: .navigationBarTrailing) {
        Button {
          navigation.push(.qr(publicKey: publicKey))
        } label: {
          Image(systemName: "qrcode")
        }
        .accessibilityLabel("QR Code")
      }

      //ACTION BUTTONS
      ToolbarItem(placement: .navigationBarTrailing) {
        Menu {
          Button {
            copyProfilePublicKey()
          } label: {
            Label("Copy npub", systemImage: "doc.on.doc")
          }

          Button {
            copyProfilePublicKeyHex()
          } label: {
            Label("Copy public key", systemImage: "key.horizontal")
          }

          Button {
            showPublishedRelays = true
          } label: {
            Label("See Relays", systemImage: "dot.radiowaves.left.and.right")
          }

          if !isCurrentUserProfile {
            Divider()

            if isProfileBlocked {
              Button {
                unblockProfile()
              } label: {
                Label("Unblock Account", systemImage: "person.crop.circle.badge.checkmark")
              }
            } else {
              Button {
                showProfileReportDialog = true
              } label: {
                Label("Report Account", systemImage: "exclamationmark.bubble")
              }

              Button(role: .destructive) {
                showBlockConfirmation = true
              } label: {
                Label("Block Account", systemImage: "hand.raised")
              }
            }
          }
        } label: {
          Image(systemName: "ellipsis")
        }
        .disabled(isPublishingModeration)
        .accessibilityLabel("More")
      }
    }
  }

  private var blockedProfileContent: some View {
    ContentUnavailableView {
      Label("Account Blocked", systemImage: "person.crop.circle.badge.xmark")
    } description: {
      Text("This account and its content are hidden for the active key.")
    } actions: {
      Button("Unblock") {
        unblockProfile()
      }
      .buttonStyle(.borderedProminent)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var profileFeed: some View {
    FeedRefreshContainer(pullRefresh: pullRefresh) {
      profileFeedList
    }
    .accessibilityAction(named: "Refresh Profile", refreshProfile)
  }

  private var profileFeedList: some View {
    FeedCollectionView(
      header: profileHeaderState,
      rows: textNotes.map { item in
        ProfileFeedRow(item: item, supplement: supplementStore.supplement(for: item))
      },
      footer: ProfileFeedFooterState(
        pageState: profileFeedController.olderPageState,
        filter: selectedFeedFilter,
        isEmpty: textNotes.isEmpty
      ),
      rowSpacing: 20,
      contentInsets: NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 16, trailing: 0),
      headerContent: { state in
        VStack(spacing: 0) {
          profileHeader(
            username: state.username,
            avatarUrl: state.avatarURL,
            bannerUrl: state.bannerURL,
            followedBy: state.followedBy,
            publicKey: publicKey
          )
          profileFeedPicker
          if let approval = state.externalRelayApproval {
            externalRelayApprovalCard(approval)
          }
          Divider()
        }
        .feedCellEnvironment(cellEnvironment)
      },
      rowContent: { row in
        VStack(spacing: 20) {
          FeedEventView(feedItem: row.item, supplement: row.supplement)
            .equatable()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
          Divider()
        }
        .feedCellEnvironment(cellEnvironment)
      },
      footerContent: { state in
        olderProfileFeedLoader(state)
          .feedCellEnvironment(cellEnvironment)
      },
      onNearEnd: loadOlderProfilePosts,
      onScrollOffsetChange: { offset in
        updatePrincipalOpacity(offset: -offset)
      },
      onPull: pullRefresh.updatePull,
      onDragEnded: {
        if pullRefresh.dragEnded() {
          refreshProfile()
        }
      },
      onPrefetchRows: { rows in
        EventRenderCache.shared.prerender(rows.map { EventViewModel(feedItem: $0.item) })
      }
    )
    .ignoresSafeArea(.container, edges: .vertical)
  }

  private func externalRelayApprovalCard(_ approval: ProfileExternalRelayApproval) -> some View {
    Button(action: authorizeExternalRelayRead) {
      ExternalRelayApprovalCard(
        relayURLs: approval.relayURLs,
        isAuthenticating: approval.isAuthenticating,
        subject: .profile
      )
      .embedCard()
    }
    .buttonStyle(.plain)
    .disabled(approval.isAuthenticating)
    .padding(.horizontal, 16)
    .padding(.bottom, 12)
  }

  // MARK: External Relay Reads

  /// A stored account's profile is read from its own relays. Anyone else's
  /// relays outside the configured set wait for External Relay Reads.
  private var externalRelayReadsAllowed: Bool {
    !keyManager.requiresAuthenticationForExternalRelayReads
      || keyManager.storedPublicKeyHexes.contains(publicKey.lowercased())
      || (externalRelayApprovalPublicKey != nil
        && externalRelayApprovalPublicKey == keyManager.selectedPublicKeyHex)
  }

  private var externalRelayPrivacyTaskID: String {
    "\(publicKey):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthenticationForExternalRelayReads)"
  }

  /// Offers approval only when the profile has write relays outside the
  /// configured set; its posts and details on configured relays load anyway.
  @MainActor
  private func prepareExternalRelayAccess() async {
    let allowed = externalRelayReadsAllowed
    profileFeedController.setAllowsExternalRelayReads(allowed)
    guard !allowed else {
      externalRelayAccess = .allowed
      return
    }

    externalRelayAccess = .checking
    let activeRelayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    let plan = await AuthorOutboxLookup.relayReadPlan(
      authorPublicKey: publicKey,
      hintRelayURLs: [],
      trustedRelayURLs: activeRelayURLs,
      discoveryRelayURLs: activeRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    guard !Task.isCancelled else { return }
    externalRelayAccess = plan.externalRelayURLs.isEmpty
      ? .allowed
      : .authorizationRequired(plan.externalRelayURLs)
  }

  /// One approval covers this profile screen for the selected account: its
  /// posts, older pages and details from the profile's own write relays.
  private func authorizeExternalRelayRead() {
    guard !isAuthorizingExternalRelay else { return }
    isAuthorizingExternalRelay = true
    Task { @MainActor in
      defer { isAuthorizingExternalRelay = false }
      guard await keyManager.authorizeExternalRelayRead() else { return }
      externalRelayApprovalPublicKey = keyManager.selectedPublicKeyHex
      externalRelayAccess = .allowed
      profileFeedController.setAllowsExternalRelayReads(true)
      await profileFeedController.refreshScopedLatest()
      refreshFeedSupplements()
      await ProfileMetadataHydrator.shared.hydrate(
        publicKeys: [publicKey],
        nostrData: nostrData,
        force: true,
        asksAuthorWriteRelays: true
      )
    }
  }

  /// Unlike opening the profile, a pull rescans every follower instead of
  /// waiting for the weekly scan.
  private func refreshProfile() {
    pullRefresh.refresh {
      refreshDisplayedProfileMetadata()
      await ProfileMetadataHydrator.shared.hydrate(
        publicKeys: [publicKey],
        nostrData: nostrData,
        force: true,
        asksAuthorWriteRelays: externalRelayReadsAllowed || isCurrentUserProfile
      )
      nostrData.fetchContactList(forPublicKey: publicKey, force: true, rescanFollowers: true)
      await profileFeedController.refreshScopedLatest()
      refreshFeedSupplements()
    }
  }

  private var profileHeaderState: ProfileHeaderState {
    ProfileHeaderState(
      username: profileDisplayTitle,
      avatarURL: userProfile.avatarUrl,
      bannerURL: userProfile.bannerUrl,
      about: userProfile.about,
      nip05: userProfile.nip05,
      nip05VerificationStatus: userProfile.nip05VerificationStatusRaw,
      nip05VerificationURL: userProfile.nip05VerificationURLString,
      followingCount: contactList?.visibleFollowingCount ?? 0,
      followedByCount: contactList?.visibleFollowedByCount ?? 0,
      isFollowingLoading: contactList?.hasResolvedFollowing != true,
      isFollowersLoading: contactList?.hasResolvedFollowers != true,
      isFollowersCountPartial: contactList?.isFollowersCountPartial ?? false,
      isCountingFollowers: nostrData.followerScanActivity.isScanning(publicKey),
      isFollowing: isFollowing,
      isFollowedByViewedProfile: isFollowedByViewedProfile,
      isPublishingFollow: isPublishingFollow,
      isCurrentUserProfile: isCurrentUserProfile,
      canSign: keyManager.selectedPrivateKeyHex != nil,
      followedBy: followedBySummary,
      selectedFeedFilter: selectedFeedFilter,
      externalRelayApproval: externalRelayApproval
    )
  }

  private var externalRelayApproval: ProfileExternalRelayApproval? {
    guard case .authorizationRequired(let relayURLs) = externalRelayAccess else { return nil }
    return ProfileExternalRelayApproval(
      relayURLs: relayURLs,
      isAuthenticating: isAuthorizingExternalRelay
    )
  }

  private var cellEnvironment: FeedCellEnvironment {
    FeedCellEnvironment(
      nostrData: nostrData,
      navigation: navigation,
      keyManager: keyManager,
      coordinator: coordinator,
      contentSafety: contentSafety,
      mediaPresenter: mediaPresenter,
      eventPresenter: eventPresenter,
      modelContext: modelContext
    )
  }

  @ViewBuilder
  private func olderProfileFeedLoader(_ state: ProfileFeedFooterState) -> some View {
    switch state.pageState {
    case .available where state.isEmpty:
      VStack(spacing: 10) {
        Text(state.filter.loadedEmptyMessage)
          .font(.footnote)
          .foregroundStyle(.secondary)

        Button("Search Earlier") {
          loadOlderProfilePosts()
        }
        .buttonStyle(.bordered)
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 18)
    case .available, .loading:
      ProfileEventSkeletonBatch(count: 1)
        .opacity(state.pageState == .loading ? 0.9 : 0.55)
        .accessibilityHidden(state.pageState != .loading)
    case .reachedEnd:
      Text(state.isEmpty ? state.filter.emptyMessage : state.filter.endMessage)
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    case .hidden:
      EmptyView()
    }
  }

  private func loadOlderProfilePosts() {
    guard isProfileVisible,
      profileFeedController.canLoadOlder,
      !profileFeedController.isLoadingOlder
    else {
      return
    }

    profileFeedController.loadOlder(trigger: "profile-near-end")
  }

  @ViewBuilder
  private var profileFeedPicker: some View {
    if dynamicTypeSize.isAccessibilitySize {
      LabeledContent("Profile activity") {
        Picker("Profile activity", selection: $selectedFeedFilter) {
          ForEach(ProfileFeedFilter.allCases) { filter in
            Text(filter.title).tag(filter)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 12)
    } else {
      Picker("Profile activity", selection: $selectedFeedFilter) {
        ForEach(ProfileFeedFilter.allCases) { filter in
          Text(filter.title).tag(filter)
        }
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, 16)
      .padding(.bottom, 12)
    }
  }

  private var profileDisplayTitle: String {
    if userProfile.name.isValidName() {
      return userProfile.name
    }

    return profilePublicKeyBech32.accordionString(index: 10)
  }

  private func refreshFeedSupplements() {
    supplementStore.update(
      items: profileFeedController.visibleItems,
      selectedPublicKeyHex: currentUserPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  /// The banner runs edge to edge above the padded details. Only a profile
  /// that published one gets it; the rest of the header is unchanged.
  @ViewBuilder
  private func profileHeader(
    username: String,
    avatarUrl: URL?,
    bannerUrl: URL?,
    followedBy: ProfileFollowedBySummary?,
    publicKey: String
  ) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if let bannerUrl {
        // A new address is a new picture: start from its own state.
        ProfileBannerView(url: bannerUrl)
          .id(bannerUrl)
      }

      profileHeaderDetails(
        username: username,
        avatarUrl: avatarUrl,
        hasBanner: bannerUrl != nil,
        followedBy: followedBy,
        publicKey: publicKey
      )
    }
  }

  @ViewBuilder
  private func profileHeaderDetails(
    username: String,
    avatarUrl: URL?,
    hasBanner: Bool,
    followedBy: ProfileFollowedBySummary?,
    publicKey: String
  ) -> some View {
    VStack(alignment: .leading, spacing: 18) {
      HStack(alignment: .top, spacing: 16) {
        VStack(alignment: .leading, spacing: 5) {
          Text(username)
            .font(.largeTitle.weight(.bold))
            .lineLimit(2)
            .minimumScaleFactor(0.78)
            .fixedSize(horizontal: false, vertical: true)

          profileVerificationLine
        }
        .frame(maxWidth: .infinity, alignment: .leading)

        AvatarView(publicKey: publicKey, url: avatarUrl, size: 88)
          .padding(.top, 2)
      }

      if let about = userProfile.aboutFormatted {
        Text(about)
          .font(.body)
          .lineSpacing(3)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
          .lineLimit(8)
      }

      profileStatsRow

      VStack(alignment: .leading, spacing: 12) {
        if let followedBy {
          ProfileFollowedByRow(summary: followedBy) {
            showFollowedBySheet = true
          }
        }
        profileActionSection
      }
    }
    .padding(.horizontal, 16)
    .padding(.top, hasBanner ? 18 : 12)
    .padding(.bottom, 16)
  }

  @ViewBuilder
  private var profileVerificationLine: some View {
    if let verifiedIdentifier = userProfile.verifiedNIP05 {
      HStack(alignment: .center, spacing: 5) {
        if let verificationURL = userProfile.nip05VerificationURL ?? verifiedIdentifier.url {
          Link(destination: verificationURL) {
            Text(verifiedIdentifier.displayDomain)
              .font(.headline.weight(.semibold))
              .lineLimit(1)
          }
          .accessibilityLabel("Verified by \(verifiedIdentifier.displayIdentifier)")
        } else {
          Text(verifiedIdentifier.displayDomain)
            .font(.headline.weight(.semibold))
            .lineLimit(1)
        }

        Image(systemName: "checkmark.seal.fill")
          .font(.subheadline.weight(.semibold))
          .accessibilityLabel("Verified NIP-05")
      }
      .foregroundStyle(.tint)
    }
  }

  @ViewBuilder
  private var profileStatsRow: some View {
    let followingCount = contactList?.visibleFollowingCount ?? 0
    let followedByCount = contactList?.visibleFollowedByCount ?? 0
    let isFollowingLoading = contactList?.hasResolvedFollowing != true
    let isFollowersLoading = contactList?.hasResolvedFollowers != true
    let isFollowersCountPartial = contactList?.isFollowersCountPartial ?? false
    // "N+" shimmers while the scan that is still finding followers runs; a
    // lower bound left without a scan (no network) stays still.
    let isCountingFollowers = isFollowersCountPartial
      && nostrData.followerScanActivity.isScanning(publicKey)

    HStack(spacing: 6) {
      Button {
        if !isFollowersLoading, followedByCount > 0 {
          navigation.push(.followers(publicKey: publicKey))
        }
      } label: {
        if isFollowersLoading {
          // The word shimmers while the count loads, in place of a spinner.
          Text("followers")
            .skeletonShimmer()
            .accessibilityLabel("Loading followers")
        } else {
          // A scan still in progress only proves a lower bound, so the count
          // reads "87+" until it completes instead of looking final.
          let marker = isFollowersCountPartial ? "+" : ""
          let label = Self.followersLabel(
            for: isFollowersCountPartial ? max(followedByCount, 2) : followedByCount
          )
          Text("\(followedByCount.compactFormatted)\(marker) \(label)")
            .skeletonShimmer(isActive: isCountingFollowers)
            .accessibilityValue(isCountingFollowers ? "Still counting" : "")
        }
      }
      .disabled(isFollowersLoading || followedByCount == 0)

      Text("•")

      Button {
        if !isFollowingLoading, followingCount > 0 {
          navigation.push(.following(publicKey: publicKey))
        }
      } label: {
        if isFollowingLoading {
          Text("following")
            .skeletonShimmer()
            .accessibilityLabel("Loading following")
        } else {
          Text("\(followingCount.compactFormatted) following")
        }
      }
      .disabled(isFollowingLoading || followingCount == 0)
    }
    .buttonStyle(.plain)
    .font(.subheadline.weight(.semibold))
    .foregroundStyle(.secondary)
  }

  private static func followersLabel(for count: Int) -> String {
    count == 1 ? "follower" : "followers"
  }

  private func openPendingFollowedByProfile() {
    guard let publicKey = pendingFollowedByProfile else { return }
    pendingFollowedByProfile = nil
    navigation.push(.profile(publicKey: publicKey))
  }

  private var followedByTaskID: String {
    let viewer = currentUserPublicKey ?? ""
    let followingCount = currentViewerFollowing?.publicKeySet.count ?? 0
    let followerCount = contactList?.effectiveFollowedByPublicKeys.count ?? 0
    return "\(publicKey)|\(viewer)|\(followingCount)|\(followerCount)|\(nostrData.localDataEpoch)|\(followedByRefreshToken)"
  }

  @MainActor
  private func refreshFollowedBySummary() async {
    guard !isCurrentUserProfile,
      let viewerPublicKey = currentUserPublicKey,
      let viewerFollowingKeys = currentViewerFollowing?.publicKeySet,
      !viewerFollowingKeys.isEmpty
    else {
      followedBySummary = nil
      followedByKeys = []
      return
    }

    let target = publicKey.lowercased()
    let followerKeys = contactList?.effectiveFollowedByPublicKeys ?? []
    let blockedKeys = contentSafety.blockedPublicKeys
    let container = nostrData.modelContainer

    let result = await ProfileFollowedByPolicy.load(
      targetPublicKey: target,
      viewerPublicKey: viewerPublicKey,
      viewerFollowingKeys: viewerFollowingKeys,
      profileFollowerKeys: followerKeys,
      blockedKeys: blockedKeys,
      modelContainer: container
    )
    guard !Task.isCancelled else { return }

    followedBySummary = result.summary
    followedByKeys = result.allKeys
    if !result.missingMetadataKeys.isEmpty {
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: Array(result.missingMetadataKeys.prefix(12)),
        nostrData: nostrData,
        allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
      )
    }
  }

  private func updatePrincipalOpacity(offset: CGFloat) {
    let maxOpacity: Double = 1.0
    let minOpacity: Double = 0.0

    let opacity: Double
    if offset >= 0 && offset <= 100 {
      opacity = minOpacity
    } else if offset < -100 {
      opacity = maxOpacity
    } else {
      let progress = Double((offset + 100) / 100)
      opacity = maxOpacity - progress * (maxOpacity - minOpacity)
    }
    guard principalOpacity != opacity else { return }
    principalOpacity = opacity
  }

  @MainActor
  private func verifyDisplayedProfileNIP05IfNeeded() async {
    let identifier = userProfile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !identifier.isEmpty, NIP05.parse(identifier) != nil else { return }

    await nostrData.verifyNIP05IfNeeded(forPublicKey: publicKey, identifier: identifier)
  }

  @MainActor
  private func refreshDisplayedProfileMetadata() {
    profileMetadataRequest?.cancel()

    let requestedPublicKey = publicKey.lowercased()
    let repository = NostrProfileSearchRepository(nostrData: nostrData)
    profileMetadataRequest = repository.search(
      mode: .publicKey(requestedPublicKey),
      limit: 1,
      freshness: .refreshFromRelays
    ) { profiles in
      let resolvedProfile = profiles.first { $0.publicKey == requestedPublicKey }
      Task { @MainActor in
        profileMetadataRequest = nil
        guard let resolvedProfile else { return }

        let identifier = resolvedProfile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NIP05.parse(identifier) != nil else { return }
        await nostrData.verifyNIP05IfNeeded(
          forPublicKey: requestedPublicKey,
          identifier: identifier
        )
      }
    }
  }

  @ViewBuilder
  private var messageButton: some View {
    if keyManager.selectedPrivateKeyHex == nil {
      Button {
        keyManager.requestSigningKey { showKeyGenerator = true }
      } label: {
        profileActionLabel("Message")
      }
      .buttonStyle(ProfileActionButtonStyle(kind: .secondary))
    } else {
      Button {
        navigation.push(.chat(publicKey: publicKey))
      } label: {
        profileActionLabel("Message")
      }
      .buttonStyle(ProfileActionButtonStyle(kind: .secondary))
    }
  }

  @ViewBuilder
  private var profileActionSection: some View {
    HStack(spacing: 12) {
      if isCurrentUserProfile {
        if keyManager.canSignWithSelectedIdentity {
          Button {
            navigation.push(.editProfile(publicKey: publicKey))
          } label: {
            profileActionLabel("Edit Profile")
          }
          .buttonStyle(ProfileActionButtonStyle(kind: .primary))
          .frame(maxWidth: .infinity)
        }

        ShareLink(item: profileShareText) {
          profileActionLabel("Share Profile")
        }
        .buttonStyle(ProfileActionButtonStyle(kind: .secondary))
        .frame(maxWidth: .infinity)
      } else {
        Button(action: toggleFollow) {
          Group {
            if isPublishingFollow {
              ProgressView()
                .tint(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
            } else {
              Text(followButtonTitle)
            }
          }
          .frame(maxWidth: .infinity, minHeight: ProfileActionButtonStyle.height)
        }
        .buttonStyle(ProfileActionButtonStyle(kind: isFollowing ? .secondary : .primary))
        .disabled(isPublishingFollow)
        .frame(maxWidth: .infinity)

        messageButton
          .frame(maxWidth: .infinity)
      }
    }
  }

  private func profileActionLabel(_ title: String) -> some View {
    Text(title)
      .font(.subheadline.weight(.semibold))
      .frame(maxWidth: .infinity, minHeight: ProfileActionButtonStyle.height)
  }

  private var followButtonTitle: String {
    if isFollowing { return "Following" }
    return isFollowedByViewedProfile ? "Follow Back" : "Follow"
  }

  private var profileShareText: String {
    let title = userProfile.name.isValidName() ? userProfile.name : "Nostr profile"
    return "\(title)\nnostr:\(profilePublicKeyBech32)"
  }

  private func copyProfilePublicKey() {
    UIPasteboard.general.string = profilePublicKeyBech32
    EfimerousManager.shared.showMessage("Copied")
  }

  private func copyProfilePublicKeyHex() {
    UIPasteboard.general.string = publicKey
    EfimerousManager.shared.showMessage("Copied")
  }

  private func blockProfile() {
    guard !isCurrentUserProfile else { return }
    guard keyManager.selectedPrivateKeyHex != nil else {
      performBlockProfile(privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performBlockProfile(privateKeyHex: privateKeyHex)
    }
  }

  private func performBlockProfile(privateKeyHex: String?) {
    guard contentSafety.block(publicKey) else { return }

    publishCurrentMuteList(mutation: .block(publicKey), privateKeyHex: privateKeyHex) { result in
      switch result {
      case .completed(let acceptedRelayCount, _):
        EfimerousManager.shared.showMessage(
          acceptedRelayCount > 0 ? "Account blocked" : "Blocked on this device"
        )
      case .notAttempted, .couldNotCreateEvent, .remoteMuteListUnavailable:
        EfimerousManager.shared.showMessage("Blocked on this device")
      }
    }
  }

  private func unblockProfile() {
    guard keyManager.selectedPrivateKeyHex != nil else {
      performUnblockProfile(privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performUnblockProfile(privateKeyHex: privateKeyHex)
    }
  }

  private func performUnblockProfile(privateKeyHex: String?) {
    guard contentSafety.unblock(publicKey) else { return }

    publishCurrentMuteList(mutation: .unblock(publicKey), privateKeyHex: privateKeyHex) { result in
      switch result {
      case .completed(let acceptedRelayCount, _):
        EfimerousManager.shared.showMessage(
          acceptedRelayCount > 0 ? "Account unblocked" : "Unblocked on this device"
        )
      case .notAttempted, .couldNotCreateEvent, .remoteMuteListUnavailable:
        EfimerousManager.shared.showMessage("Unblocked on this device")
      }
    }
  }

  private func reportProfile(type: NIP56.ReportType) {
    guard !isCurrentUserProfile, !isPublishingModeration else { return }

    isPublishingModeration = true
    guard keyManager.selectedPrivateKeyHex != nil else {
      performProfileReport(type: type, privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .publicReport) else {
        isPublishingModeration = false
        return
      }
      performProfileReport(type: type, privateKeyHex: privateKeyHex)
    }
  }

  private func performProfileReport(type: NIP56.ReportType, privateKeyHex: String?) {
    contentSafety.block(publicKey)

    publishCurrentMuteList(
      mutation: .block(publicKey),
      privateKeyHex: privateKeyHex
    ) { _ in }
    NostrModerationService().publishReport(
      target: .profile(publicKey: publicKey),
      type: type,
      privateKeyHex: privateKeyHex,
      relayURLs: activeRelayURLs
    ) { result in
      isPublishingModeration = false
      EfimerousManager.shared.showMessage(result.message(localAction: "Account blocked"))
    }
  }

  private func publishCurrentMuteList(
    mutation: MuteListMutation,
    privateKeyHex: String?,
    completion: @escaping (ModerationPublicationResult) -> Void
  ) {
    NostrModerationService().reconcileAndPublishMuteList(
      mutation: mutation,
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: activeRelayURLs,
      completion: completion
    )
  }

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }

  private func toggleFollow() {
    guard !isPublishingFollow else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    let shouldFollow = !isFollowing
    isPublishingFollow = true
    Task { @MainActor in
      defer { isPublishingFollow = false }
      if let isFollowing = await FollowListChange.publish(
        targetPublicKey: publicKey,
        shouldFollow: shouldFollow,
        acceptsIncompleteRead: false,
        keyManager: keyManager,
        nostrData: nostrData,
        contentSafety: contentSafety,
        presenter: eventPresenter
      ) {
        followStateOverride = isFollowing
      }
    }
  }

}

/// Everything the profile header shows. The header lives in a collection view
/// cell, which is reconfigured only when this value changes.
private struct ProfileHeaderState: Equatable {
  let username: String
  let avatarURL: URL?
  let bannerURL: URL?
  let about: String
  let nip05: String
  let nip05VerificationStatus: String
  let nip05VerificationURL: String
  let followingCount: Int
  let followedByCount: Int
  let isFollowingLoading: Bool
  let isFollowersLoading: Bool
  let isFollowersCountPartial: Bool
  /// A followers scan of this profile is running.
  let isCountingFollowers: Bool
  let isFollowing: Bool
  let isFollowedByViewedProfile: Bool
  let isPublishingFollow: Bool
  let isCurrentUserProfile: Bool
  let canSign: Bool
  let followedBy: ProfileFollowedBySummary?
  let selectedFeedFilter: ProfileFeedFilter
  let externalRelayApproval: ProfileExternalRelayApproval?
}

struct ProfileFollowedByPerson: Equatable, Identifiable, Sendable {
  let publicKey: String
  let displayName: String
  let avatarURL: URL?
  let hasDisplayMetadata: Bool

  var id: String { publicKey }
}

struct ProfileFollowedByTextParts: Equatable, Sendable {
  let firstName: String
  let secondName: String?
  let othersCount: Int
}

struct ProfileFollowedBySummary: Equatable, Sendable {
  static let maxPreviewAvatars = 3

  let people: [ProfileFollowedByPerson]
  let totalCount: Int

  var textParts: ProfileFollowedByTextParts {
    guard let first = people.first else {
      return ProfileFollowedByTextParts(firstName: "", secondName: nil, othersCount: 0)
    }
    let second = people.count >= 2 ? people[1].displayName : nil
    let othersCount = second == nil ? 0 : max(0, totalCount - 2)
    return ProfileFollowedByTextParts(
      firstName: first.displayName,
      secondName: second,
      othersCount: othersCount
    )
  }

  var accessibilityText: String {
    let parts = textParts
    guard !parts.firstName.isEmpty else { return "" }
    guard let secondName = parts.secondName else {
      return "Followed by \(parts.firstName)"
    }
    if parts.othersCount > 0 {
      let othersLabel = parts.othersCount == 1
        ? "1 other"
        : "\(parts.othersCount.compactFormatted) others"
      return "Followed by \(parts.firstName), \(secondName) and \(othersLabel)"
    }
    return "Followed by \(parts.firstName) and \(secondName)"
  }
}

enum ProfileFollowedByPolicy {
  struct Snapshot: Equatable, Sendable {
    let name: String
    let avatarURL: URL?
    let hasDisplayMetadata: Bool
  }

  struct Result: Equatable, Sendable {
    let summary: ProfileFollowedBySummary?
    let allKeys: [String]
    let missingMetadataKeys: [String]
  }

  static func makeSummary(
    targetPublicKey: String,
    viewerPublicKey: String?,
    viewerFollowingKeys: Set<String>,
    profileFollowerKeys: [String],
    storedFollowingMutualKeys: [String],
    blockedKeys: Set<String>,
    profilesByPublicKey: [String: Snapshot]
  ) -> Result {
    let target = targetPublicKey.lowercased()
    guard let viewer = viewerPublicKey?.lowercased(),
      viewer != target,
      !viewerFollowingKeys.isEmpty
    else {
      return Result(summary: nil, allKeys: [], missingMetadataKeys: [])
    }

    let normalizedFollowing = Set(viewerFollowingKeys.map { $0.lowercased() })
    let normalizedBlocked = Set(blockedKeys.map { $0.lowercased() })
    var mutualKeys = Set(profileFollowerKeys.map { $0.lowercased() })
      .union(storedFollowingMutualKeys.map { $0.lowercased() })
      .intersection(normalizedFollowing)
    mutualKeys.remove(target)
    mutualKeys.remove(viewer)
    mutualKeys.subtract(normalizedBlocked)

    guard !mutualKeys.isEmpty else {
      return Result(summary: nil, allKeys: [], missingMetadataKeys: [])
    }

    let people: [ProfileFollowedByPerson] = mutualKeys.map { key in
      let snapshot = profilesByPublicKey[key]
      let rawName = snapshot?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      let hasValidName = rawName.isValidName()
      let displayName = hasValidName
        ? rawName
        : (bech32_pubkey(key)?.accordionString(index: 8) ?? key.accordionString(index: 8))
      return ProfileFollowedByPerson(
        publicKey: key,
        displayName: displayName,
        avatarURL: snapshot?.avatarURL,
        hasDisplayMetadata: snapshot?.hasDisplayMetadata ?? false
      )
    }

    let sorted = people.sorted { lhs, rhs in
      let lhsRank = rank(for: lhs)
      let rhsRank = rank(for: rhs)
      if lhsRank != rhsRank { return lhsRank > rhsRank }
      let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
      if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
      return lhs.publicKey < rhs.publicKey
    }

    let previewPeople = Array(sorted.prefix(ProfileFollowedBySummary.maxPreviewAvatars))
    let missing = sorted.filter { !$0.hasDisplayMetadata }.map(\.publicKey)
    return Result(
      summary: ProfileFollowedBySummary(people: previewPeople, totalCount: sorted.count),
      allKeys: sorted.map(\.publicKey),
      missingMetadataKeys: missing
    )
  }

  private static func rank(for person: ProfileFollowedByPerson) -> Int {
    if person.hasDisplayMetadata && person.avatarURL != nil { return 2 }
    if person.hasDisplayMetadata { return 1 }
    return 0
  }

  static func load(
    targetPublicKey: String,
    viewerPublicKey: String,
    viewerFollowingKeys: Set<String>,
    profileFollowerKeys: [String],
    blockedKeys: Set<String>,
    modelContainer: ModelContainer
  ) async -> Result {
    await Task.detached(priority: .userInitiated) {
      let target = targetPublicKey.lowercased()
      let normalizedFollowing = Array(Set(viewerFollowingKeys.map { $0.lowercased() }))
      let context = ModelContext(modelContainer)

      var storedMutuals: [String] = []
      if !normalizedFollowing.isEmpty {
        let contactDescriptor = FetchDescriptor<RContactList>(
          predicate: #Predicate { normalizedFollowing.contains($0.publicKey) }
        )
        let contactLists = (try? context.fetch(contactDescriptor)) ?? []
        storedMutuals = contactLists.compactMap { list in
          list.isFollowing(target) ? list.publicKey : nil
        }
      }

      let candidateKeys = Set(profileFollowerKeys.map { $0.lowercased() })
        .union(storedMutuals.map { $0.lowercased() })
        .intersection(normalizedFollowing)
      var snapshots: [String: Snapshot] = [:]
      if !candidateKeys.isEmpty {
        let profileDescriptor = FetchDescriptor<RUserProfile>(
          predicate: #Predicate { candidateKeys.contains($0.publicKey) }
        )
        let profiles = (try? context.fetch(profileDescriptor)) ?? []
        for profile in profiles {
          snapshots[profile.publicKey.lowercased()] = Snapshot(
            name: profile.name,
            avatarURL: profile.avatarUrl,
            hasDisplayMetadata: profile.hasFeedDisplayMetadata
          )
        }
      }

      return makeSummary(
        targetPublicKey: target,
        viewerPublicKey: viewerPublicKey,
        viewerFollowingKeys: Set(normalizedFollowing),
        profileFollowerKeys: profileFollowerKeys,
        storedFollowingMutualKeys: storedMutuals,
        blockedKeys: blockedKeys,
        profilesByPublicKey: snapshots
      )
    }.value
  }
}

private struct ProfileFollowedByRow: View {
  private static let avatarSize: CGFloat = 26

  let summary: ProfileFollowedBySummary
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 10) {
        HStack(spacing: -8) {
          ForEach(Array(summary.people.enumerated()), id: \.element.id) { index, person in
            AvatarView(
              publicKey: person.publicKey,
              url: person.avatarURL,
              size: Self.avatarSize,
              animatesFallbackEyes: false
            )
            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
            .zIndex(Double(summary.people.count - index))
          }
        }

        followedByText
          .font(.footnote)
          .lineLimit(2)
          .multilineTextAlignment(.leading)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(summary.accessibilityText)
    .accessibilityHint("Shows followers you follow")
  }

  private var followedByText: Text {
    let parts = summary.textParts
    let first = highlightedLabel(parts.firstName)
    guard let secondName = parts.secondName else {
      return Text("Followed by \(first)").foregroundStyle(.secondary)
    }
    let second = highlightedLabel(secondName)
    if parts.othersCount > 0 {
      let othersLabel = parts.othersCount == 1
        ? "1 other"
        : "\(parts.othersCount.compactFormatted) others"
      let others = highlightedLabel(othersLabel)
      return Text("Followed by \(first), \(second) and \(others)").foregroundStyle(.secondary)
    }
    return Text("Followed by \(first) and \(second)").foregroundStyle(.secondary)
  }

  private func highlightedLabel(_ value: String) -> Text {
    Text(value)
      .fontWeight(.semibold)
      .foregroundStyle(.primary)
  }
}

private struct ProfileFollowedBySheet: View {
  let keys: [String]
  let onOpenProfile: (String) -> Void

  @EnvironmentObject private var nostrData: NostrData
  @Environment(\.dismiss) private var dismiss
  @Query private var profiles: [RUserProfile]

  init(keys: [String], onOpenProfile: @escaping (String) -> Void) {
    self.keys = keys
    self.onOpenProfile = onOpenProfile
    let keySet = Set(keys)
    _profiles = Query(filter: #Predicate<RUserProfile> { keySet.contains($0.publicKey) })
  }

  var body: some View {
    let profilesByKey = Dictionary(
      profiles.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    NavigationStack {
      List(keys, id: \.self) { key in
        Button {
          onOpenProfile(key)
        } label: {
          HStack(spacing: 12) {
            UserProfileListViewRow(
              userProfile: profilesByKey[key] ?? .createEmpty(withPublicKey: key)
            )
            Image(systemName: "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.tertiary)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
      .listStyle(.plain)
      .navigationTitle("Followed By")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Done") {
            dismiss()
          }
        }
      }
      .task(id: keys) {
        await ProfileMetadataHydrator.shared.hydrateAll(publicKeys: keys, nostrData: nostrData)
      }
    }
  }
}

private enum ProfileExternalRelayAccess: Equatable {
  case checking
  case allowed
  case authorizationRequired([URL])
}

private struct ProfileExternalRelayApproval: Equatable {
  let relayURLs: [URL]
  let isAuthenticating: Bool
}

enum ProfileFeedFilter: String, CaseIterable, Identifiable {
  case all
  case posts
  case replies
  case reposts
  case mentions

  var id: String { rawValue }

  var title: String {
    switch self {
    case .all: return "All"
    case .posts: return "Notes"
    case .replies: return "Replies"
    case .reposts: return "Reposts"
    case .mentions: return "Mentions"
    }
  }

  var emptyMessage: String {
    switch self {
    case .all: return "No activity"
    case .posts: return "No notes"
    case .replies: return "No replies"
    case .reposts: return "No reposts"
    case .mentions: return "No mentions"
    }
  }

  var loadedEmptyMessage: String {
    switch self {
    case .all: return "No activity in loaded history"
    case .posts: return "No notes in loaded history"
    case .replies: return "No replies in loaded history"
    case .reposts: return "No reposts in loaded history"
    case .mentions: return "No mentions in loaded history"
    }
  }

  var endMessage: String {
    switch self {
    case .all: return "No earlier activity"
    case .posts: return "No earlier notes"
    case .replies: return "No earlier replies"
    case .reposts: return "No earlier reposts"
    case .mentions: return "No earlier mentions"
    }
  }

  func matches(_ item: FeedItem) -> Bool {
    switch self {
    case .all:
      return true
    case .posts:
      return item.repost == nil && !item.isReply && !isMention(item)
    case .replies:
      return item.repost == nil && item.isReply
    case .reposts:
      return item.repost != nil
    case .mentions:
      return item.repost == nil && !item.isReply && isMention(item)
    }
  }

  private func isMention(_ item: FeedItem) -> Bool {
    item.tags.contains {
      $0.id.lowercased() == "p" && $0.values.first?.isEmpty == false
    } || !NIP27.profileMentionPublicKeys(in: item.content).isEmpty
  }
}

private struct ProfileFeedFooterState: Equatable {
  let pageState: FeedOlderPageState
  let filter: ProfileFeedFilter
  let isEmpty: Bool
}

private struct ProfileFeedRow: Identifiable, Equatable {
  let item: FeedItem
  let supplement: FeedEventSupplement?

  var id: String { item.id }
}

private enum ProfileActionButtonKind {
  case primary
  case secondary
}

private struct ProfilePublishedRelaysView: View {
  @EnvironmentObject private var nostrData: NostrData
  @Environment(\.dismiss) private var dismiss

  let publicKey: String

  @State private var currentOutboxAd: PublishedRelayListEvent?
  @State private var currentInboxAd: PublishedRelayListEvent?
  @State private var isRefreshing = false
  @State private var didFinishDiscovery = false

  private var relayItems: [PublishedRelayDisplayItem] {
    PublishedRelayDisplayPolicy.items(
      outboxEvent: currentOutboxAd,
      inboxEvent: currentInboxAd
    )
  }

  var body: some View {
    Group {
      if relayItems.isEmpty {
        emptyContent
      } else {
        relayList
      }
    }
    .navigationTitle("Published Relays")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Done") {
          dismiss()
        }
      }

      ToolbarItem(placement: .primaryAction) {
        Button {
          Task { await refreshRelayList() }
        } label: {
          if isRefreshing {
            ProgressView()
          } else {
            Label("Refresh", systemImage: "arrow.clockwise")
          }
        }
        .disabled(isRefreshing)
      }
    }
    .task(id: publicKey) {
      loadStoredRelayList()
      await refreshRelayList()
    }
  }

  private var relayList: some View {
    Form {
      Section {
        ForEach(relayItems) { item in
          HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
              Text(item.url.absoluteString)
                .lineLimit(1)
              Text(roleSummary(for: item))
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
              copy(item.url.absoluteString)
            } label: {
              Image(systemName: "doc.on.doc")
                .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Copy \(item.url.absoluteString)")
          }
          .accessibilityElement(children: .contain)
        }
      } header: {
        Text("Relays")
      } footer: {
        Text("Read and Write come from the latest kind 10002 (NIP-65). DM Inbox comes from the latest kind 10050.")
      }

      Section {
        Button {
          copyAllRelays()
        } label: {
          Label("Copy All Relays", systemImage: "doc.on.doc")
        }
      }
    }
    .refreshable {
      await refreshRelayList()
    }
  }

  @ViewBuilder
  private var emptyContent: some View {
    if isRefreshing && !didFinishDiscovery {
      ProgressView("Looking for relays…")
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if didFinishDiscovery {
      ContentUnavailableView {
        Label("No Relay List Found", systemImage: "dot.radiowaves.left.and.right")
      } description: {
        Text("a could not find a NIP-65 relay list for this profile.")
      } actions: {
        Button("Try Again") {
          Task { await refreshRelayList() }
        }
        .buttonStyle(.borderedProminent)
      }
    } else {
      ContentUnavailableView {
        Label("Couldn’t Load Relays", systemImage: "wifi.exclamationmark")
      } description: {
        Text("Check your connection and try again.")
      } actions: {
        Button("Try Again") {
          Task { await refreshRelayList() }
        }
        .buttonStyle(.borderedProminent)
      }
    }
  }

  private func roleSummary(for item: PublishedRelayDisplayItem) -> String {
    [
      item.isRead ? "Read" : nil,
      item.isWrite ? "Write" : nil,
      item.isDMInbox ? "DM Inbox" : nil,
    ]
    .compactMap { $0 }
    .joined(separator: " · ")
  }

  @MainActor
  private func loadStoredRelayList() {
    let events = PublishedRelayListStore.events(
      ownerPublicKey: publicKey,
      in: ModelContext(nostrData.modelContainer)
    )
    currentOutboxAd = PublishedRelayListPolicy.currentAd(
      in: events,
      kind: PublishedRelayListPolicy.outboxKind
    )
    currentInboxAd = PublishedRelayListPolicy.currentAd(
      in: events,
      kind: PublishedRelayListPolicy.inboxKind
    )
  }

  @MainActor
  private func refreshRelayList() async {
    guard !isRefreshing else { return }
    isRefreshing = true
    defer { isRefreshing = false }

    let discoveryRelayURLs = nostrData.nostrRelays.compactMap {
      PublishedRelayListPolicy.normalizedRelayURL($0.urlString)
    }
    let result = await PublishedRelayListCoordinator.shared.harvest(
      publicKey: publicKey,
      discoveryRelayURLs: discoveryRelayURLs,
      modelContainer: nostrData.modelContainer
    )
    loadStoredRelayList()
    didFinishDiscovery = result.didComplete
  }

  private func copyAllRelays() {
    copy(PublishedRelayDisplayPolicy.copyAllText(for: relayItems))
  }

  private func copy(_ value: String) {
    UIPasteboard.general.string = value
    EfimerousManager.shared.showMessage("Copied")
  }
}

private struct ProfileActionButtonStyle: ButtonStyle {
  static let height: CGFloat = 40

  let kind: ProfileActionButtonKind
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(foregroundColor)
      .background(backgroundShape(for: configuration))
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
      .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
      .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
  }

  @ViewBuilder
  private func backgroundShape(for configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    switch kind {
    case .primary:
      shape
        .fill(Color.primary)
    case .secondary:
      shape
        .fill(Color.clear)
        .overlay {
          shape.stroke(Color.secondary.opacity(colorScheme == .dark ? 0.38 : 0.3), lineWidth: 1)
        }
    }
  }

  private var foregroundColor: Color {
    switch kind {
    case .primary:
      return Color(uiColor: .systemBackground)
    case .secondary:
      return .primary
    }
  }
}

private struct ProfileEventSkeletonView: View {
  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Circle()
        .fill(SkeletonTone.strong)
        .frame(width: 44, height: 44)

      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Capsule()
            .fill(SkeletonTone.strong)
            .frame(width: 132, height: 14)

          Capsule()
            .fill(SkeletonTone.soft)
            .frame(width: 36, height: 12)

          Spacer()
        }

        Capsule()
          .fill(SkeletonTone.medium)
          .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13)

        Capsule()
          .fill(SkeletonTone.soft)
          .frame(maxWidth: 260, minHeight: 13, maxHeight: 13)
      }
    }
    .skeletonShimmer()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Loading")
    .padding(.vertical, 2)
  }
}

private struct ProfileEventSkeletonBatch: View {
  let count: Int

  var body: some View {
    ForEach(0..<count, id: \.self) { _ in
      ProfileEventSkeletonView()
        .padding(.horizontal)
      Divider()
        .frame(maxWidth: .infinity)
    }
  }
}

/// Sizing and decoding shared by every profile banner.
enum ProfileBannerImage {
  /// A banner is a wide strip. Its frame is always 3:1, as on the large
  /// networks, so the header has its final height before the file arrives and
  /// the picture is cropped to fit instead of leaving bars.
  static let aspectRatio: CGFloat = 3

  /// The banner spans the whole screen, so it is decoded for a full-width,
  /// 3x display (about 1,200 pixels) instead of the narrower inset it had.
  static let processor = DownsamplingImageProcessor(size: CGSize(width: 1_200, height: 400))

  /// The decoded banner when Kingfisher already holds it in memory.
  static func memoryCachedImage(for url: URL) -> UIImage? {
    ImageCache.default.retrieveImageInMemoryCache(
      forKey: url.cacheKey,
      options: [.processor(processor)]
    )
  }
}

/// The banner a profile publishes (kind 0 `banner`, NIP-24), shown above the
/// header and clear of the avatar. Decorative, so VoiceOver skips it. The
/// caller gives it an identity per address (`.id`), because its state belongs to
/// one picture.
private struct ProfileBannerView: View {
  let url: URL

  // Chosen once per view identity, so leaving a profile and coming back draws a
  // banner that is already in memory on the first frame instead of an empty one.
  @State private var memoryImage: UIImage?
  @State private var didLoad = false
  @State private var didFail = false

  init(url: URL) {
    self.url = url
    _memoryImage = State(initialValue: ProfileBannerImage.memoryCachedImage(for: url))
  }

  var body: some View {
    Rectangle()
      .fill(SkeletonTone.soft)
      .skeletonShimmer(isActive: memoryImage == nil && !didLoad && !didFail)
      .aspectRatio(ProfileBannerImage.aspectRatio, contentMode: .fit)
      .overlay { banner }
      .clipped()
      .accessibilityHidden(true)
  }

  @ViewBuilder
  private var banner: some View {
    if let memoryImage {
      Image(uiImage: memoryImage)
        .resizable()
        .coveringMediaFrame()
    } else {
      KFImage(url)
        .setProcessor(ProfileBannerImage.processor)
        .onSuccess { _ in didLoad = true }
        .onFailure { _ in didFail = true }
        .resizable()
        .cancelOnDisappear(true)
        .transition(.fade(duration: 0.16))
        .coveringMediaFrame()
    }
  }
}
