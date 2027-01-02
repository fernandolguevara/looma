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

  // SWIFT DATA OBJECTS
  let publicKey: String
  var isTabRoot: Bool = false
  var onMenuTap: (() -> Void)? = nil
  var onNewPostTap: (() -> Void)? = nil
  @Query var userProfiles: [RUserProfile]
  /// The viewed profile's own follow list only, never every stored list.
  @Query private var profileContactLists: [RContactList]
  /// The selected account's follow list (`observingFollowing`).
  @State private var viewerFollowing: AccountFollowing?

  @State private var principalOpacity: Double = 1.0
  @State private var yOffset: CGFloat = 0
  @State private var followStateOverride: Bool?
  @State private var showKeyGenerator = false
  @State private var showPublishedRelays = false
  @State private var showBlockConfirmation = false
  @State private var showProfileReportDialog = false
  @State private var isPublishingModeration = false
  @State private var isProfileVisible = false
  @State private var activitySelection = ProfileActivitySelection()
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
  @State private var loadedBanner: (url: URL, image: UIImage)?
  @State private var avatarRetry = 0
  @State private var bannerRetry = 0
  @StateObject private var profileFeedController = HomeFeedController(ownsHomeLiveCollection: false)
  @StateObject private var articles = ProfileArticlesController()
  @StateObject private var givenLikes = ProfileGivenController()
  @StateObject private var sentZaps = ProfileGivenController()
  @StateObject private var receivedZaps = ProfileGivenController()
  @StateObject private var zapTotals = ProfileZapTotalsController()
  @State private var zapDirection = ActivityDirection.received
  @State private var zapTotalsRefreshes = 0
  @ObservedObject private var network = NetworkPathMonitor.shared
  @State private var articlePageTask: Task<Void, Never>?
  @State private var givenPageTask: Task<Void, Never>?
  @StateObject private var profileHead = ProfileHeadLoader()
  @StateObject private var pins = ProfilePinsController()
  @State private var pinSelection = ProfilePinSelection()
  @StateObject private var supplementStore = FeedEventSupplementStore()
  @StateObject private var eventPresenter = FeedEventPresenter()
  @StateObject private var pullRefresh = FeedPullRefresh()

  init(
    publicKey: String,
    isTabRoot: Bool = false,
    onMenuTap: (() -> Void)? = nil,
    onNewPostTap: (() -> Void)? = nil
  ) {
    self.publicKey = publicKey
    self.isTabRoot = isTabRoot
    self.onMenuTap = onMenuTap
    self.onNewPostTap = onNewPostTap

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

  private var showsPrincipalAvatar: Bool {
    Self.showsPrincipalAvatar(
      isTabRoot: isTabRoot,
      hasMenuAction: onMenuTap != nil,
      isCurrentUser: isCurrentUserProfile
    )
  }

  /// Avoids duplicating the leading account avatar when the Profile tab
  /// already shows it in `.topBarLeading`.
  static func showsPrincipalAvatar(
    isTabRoot: Bool,
    hasMenuAction: Bool,
    isCurrentUser: Bool
  ) -> Bool {
    !(isTabRoot && hasMenuAction && isCurrentUser)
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
  private var selectedFeedFilter: ProfileFeedFilter { activitySelection.filter }

  var textNotes: [FeedItem] {
    profileFeedController.visibleItems.filter { item in
      selectedFeedFilter.matches(item) && !contentSafety.shouldHide(feedItem: item)
    }
  }

  private var sectionScope: ProfileSectionScope {
    ProfileSectionScope(author: publicKey,
      activeRelays: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:)),
      allowsExternalRelayReads: externalRelayReadsAllowed,
      canUseNetwork: nostrData.isNetworkEnabled && network.isConnected,
      dataEpoch: nostrData.localDataEpoch, viewer: currentUserPublicKey)
  }

  private var pinScope: ProfileSectionScope? {
    !isProfileBlocked && (selectedFeedFilter == .all || selectedFeedFilter == .posts)
      ? sectionScope : nil
  }

  /// Relays named by the pins' own tags need the account's general permission.
  /// Approving this profile covers only the relays listed on its card.
  private struct PinTask: Hashable {
    let scope: ProfileSectionScope
    let readsRelayHints: Bool
  }

  private var pinTask: PinTask? {
    pinScope.map {
      PinTask(scope: $0, readsRelayHints: !keyManager.requiresAuthenticationForExternalRelayReads)
    }
  }

  private var visiblePins: [FeedItem] {
    guard pinScope != nil else { return [] }
    return pins.items.filter { selectedFeedFilter.matches($0) && !contentSafety.shouldHide(feedItem: $0) }
  }

  private var articleTaskScope: ProfileSectionScope? {
    selectedFeedFilter == .articles && !isProfileBlocked ? sectionScope : nil
  }

  private struct GivenTask: Hashable {
    let filter: ProfileFeedFilter
    let zapDirection: ActivityDirection
    let scope: ProfileSectionScope
  }

  private var givenTask: GivenTask? {
    selectedGiven != nil && !isProfileBlocked
      ? GivenTask(filter: selectedFeedFilter, zapDirection: zapDirection, scope: sectionScope) : nil
  }

  private struct ZapTotalsTask: Hashable {
    let scope: ProfileSectionScope
    let refreshes: Int
  }

  private var zapTotalsTask: ZapTotalsTask? {
    selectedFeedFilter == .zaps && !isProfileBlocked
      ? ZapTotalsTask(scope: sectionScope, refreshes: zapTotalsRefreshes) : nil
  }

  private var selectedGiven: ProfileGivenController? {
    switch selectedFeedFilter {
    case .likes: givenLikes
    case .zaps: zapDirection == .received ? receivedZaps : sentZaps
    default: nil
    }
  }

  private var articleRows: [ProfileArticleRow] {
    articles.rows.filter {
      $0.article.article.publicKey == publicKey.lowercased()
        && !NIP40.hasExpired($0.article.expiresAt)
        && !contentSafety.shouldHide(eventID: $0.article.reference.id, authorPublicKey: publicKey)
    }
  }

  private var profileFeedItemIDs: [String] {
    visiblePins.map(\.id) + profileFeedController.visibleItems.map(\.id)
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
    let bannerURL = isProfileBlocked ? nil : userProfile.bannerUrl

    Group {
      if isProfileBlocked {
        blockedProfileContent
      } else {
        profileFeed
      }
    }
    .feedEventPresentations(eventPresenter)
    .task(id: ProfileBannerRequest(url: bannerURL, retry: bannerRetry)) {
      guard let bannerURL, let image = await ProfileBannerImage.load(for: bannerURL),
        !Task.isCancelled
      else { return }
      loadedBanner = (bannerURL, image)
    }

    .observingFollowing(of: currentUserPublicKey, into: $viewerFollowing)

    // FETCH
    .task(id: "\(publicKey)|\(nostrData.localDataEpoch)") {
      profileFeedController.configure(
        nostrData: nostrData,
        allowsExternalRelayReads: externalRelayReadsAllowed
      )
      profileFeedController.setViewportActive(selectedFeedFilter.usesActivityFeed)
      supplementStore.configure(modelContainer: nostrData.modelContainer, nostrData: nostrData)
      let activityFilter = selectedFeedFilter.usesActivityFeed ? selectedFeedFilter : .all
      profileFeedController.setDisplayedItemFilter { [contentSafety] item in
        activityFilter.matches(item) && !contentSafety.shouldHide(feedItem: item)
      }
      profileFeedController.setScope(
        activityFilter.scope(publicKey: publicKey),
        bootstrapImmediately: false
      )
      refreshProfileHead()
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: [publicKey],
        nostrData: nostrData,
        allowsExternalRelayReads: externalRelayReadsAllowed || isCurrentUserProfile
      )
      nostrData.fetchContactList(forPublicKey: publicKey)
      if let currentUserPublicKey {
        nostrData.fetchContactList(forPublicKey: currentUserPublicKey)
      }
      if selectedFeedFilter.usesActivityFeed {
        await profileFeedController.bootstrapLatestPage()
        refreshFeedSupplements()
      }
    }
    .task(id: pinTask) {
      guard let pinTask else { return }
      await loadPins(pinTask)
    }
    .task(id: articleTaskScope) {
      guard let scope = articleTaskScope else { return }
      await articles.load(scope, modelContainer: nostrData.modelContainer)
    }
    .onChange(of: articleTaskScope) {
      articlePageTask?.cancel()
      articlePageTask = nil
    }
    .task(id: givenTask) {
      guard let givenTask else { return }
      await loadGiven(givenTask.scope)
    }
    .task(id: zapTotalsTask) {
      guard let zapTotalsTask else { return }
      await loadZapTotals(zapTotalsTask)
    }
    .onChange(of: givenTask) {
      givenPageTask?.cancel()
      givenPageTask = nil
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
    .onChange(of: selectedFeedFilter) { previous, newFilter in
      if !newFilter.usesActivityFeed {
        profileFeedController.setViewportActive(false)
        return
      }
      profileFeedController.setDisplayedItemFilter { [contentSafety] item in
        newFilter.matches(item) && !contentSafety.shouldHide(feedItem: item)
      }
      // Reposts have their own scope and paging position; the other filters
      // share the profile's posts.
      let changedScope = profileFeedController.setScope(
        newFilter.scope(publicKey: publicKey), bootstrapImmediately: false
      )
      profileFeedController.setViewportActive(isProfileVisible)
      if changedScope || !previous.usesActivityFeed {
        Task { await loadProfileFeed(for: newFilter) }
      } else if textNotes.isEmpty, newFilter.isExistingActivityFilter {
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
      profileFeedController.setViewportActive(selectedFeedFilter.usesActivityFeed)
      if profileObserverID == nil {
        profileObserverID = nostrData.observePersistedProfiles {
          Task { @MainActor in
            let needsPreviewMetadata =
              (followedBySummary?.people.count ?? 0)
              < min(followedByKeys.count, ProfileFollowedBySummary.maxPreviewAvatars)
              || followedBySummary?.people.contains(where: {
                !$0.hasDisplayMetadata || $0.avatarURL == nil
              }) == true
            guard needsPreviewMetadata else { return }
            followedByRefreshToken += 1
          }
        }
      }
    }
    .onDisappear {
      isProfileVisible = false
      pullRefresh.reset()
      articlePageTask?.cancel()
      articlePageTask = nil
      givenPageTask?.cancel()
      givenPageTask = nil
      profileFeedController.setViewportActive(false)
      profileHead.cancelUnfinished()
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

      if isTabRoot, let onMenuTap {
        ToolbarItem(placement: .topBarLeading) {
          AccountMenuToolbarButton(action: onMenuTap)
        }
        .sharedBackgroundVisibility(.hidden)
      }

      ToolbarItem(placement: .principal) {
        HStack {
          if showsPrincipalAvatar {
            // AVATAR
            AvatarView(publicKey: pubkey, url: avatarUrl, size: 32)
          }
          VStack(alignment: showsPrincipalAvatar ? .leading : .center) {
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

      if isTabRoot, let onNewPostTap {
        ToolbarItem(placement: .topBarTrailing) {
          NewPostToolbarButton(action: onNewPostTap)
        }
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
      .buttonStyle(.inlineAction)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var profileFeed: some View {
    FeedRefreshContainer(pullRefresh: pullRefresh) {
      profileFeedList
    }
    .overlay(alignment: .top) {
      ProfileFloatingActivityPicker(selection: activitySelection)
        .frame(maxWidth: ReadingColumn.width)
    }
    .sensoryFeedback(.selection, trigger: selectedFeedFilter)
    .accessibilityAction(named: "Refresh Profile", refreshProfile)
  }

  private var activityRows: [ProfileActivityRow] {
    if selectedFeedFilter == .articles { return articleRows.map(ProfileActivityRow.article) }
    if let selectedGiven {
      let owner = ProfileGivenActor(
        publicKey: publicKey, displayName: profileDisplayTitle, avatarURL: userProfile.avatarUrl,
        isVerified: userProfile.nip05VerificationStatus == .verified
      )
      let totals: [ProfileActivityRow] = selectedFeedFilter == .zaps
        ? [.zapTotals(received: zapTotals.received, sent: zapTotals.sent, selection: zapDirection)]
        : []
      return totals + selectedGiven.rows
        .filter { !contentSafety.isBlocked($0.item.personPublicKey) }
        .map { .given($0, owner: owner) }
    }
    let pinned = visiblePins
    var pages: [String: ProfilePinPage] = [:]
    for item in pinned {
      pages[item.id] = .note(ProfileFeedRow(item: item, supplement: supplementStore.supplement(for: item)))
    }
    if selectedFeedFilter == .all, pinScope != nil {
      for ref in pins.snapshot.events.previews {
        guard let author = ref.publicKey,
          !contentSafety.shouldHide(eventID: ref.id, authorPublicKey: author) else { continue }
        pages[ref.id] = .event(ref)
      }
      for address in pins.snapshot.otherAddresses where !contentSafety.isBlocked(address.publicKey) {
        pages[address.id] = .address(address)
      }
      for row in pins.snapshot.articles where !NIP40.hasExpired(row.article.expiresAt)
        && !contentSafety.shouldHide(eventID: row.article.reference.id, authorPublicKey: row.address.publicKey) {
        pages[row.id] = .article(row)
      }
      for (id, row) in pins.snapshot.currentEditions where !NIP40.hasExpired(row.article.expiresAt)
        && !contentSafety.shouldHide(eventID: row.article.reference.id, authorPublicKey: row.address.publicKey) {
        pages[id] = .article(row)
      }
    }
    // A replaced edition and its address can both name the same article.
    var pageIDs = Set<String>()
    let ordered = pins.snapshot.references.compactMap { pages[$0.id] }
      .filter { pageIDs.insert($0.id).inserted }
    var rows: [ProfileActivityRow] = ordered.isEmpty ? [] : [.pins(ordered)]
    for item in textNotes where pages[item.id] == nil {
      rows.append(.note(ProfileFeedRow(item: item, supplement: supplementStore.supplement(for: item))))
    }
    return rows
  }

  private var profileFeedList: some View {
    let rows = activityRows
    return FeedCollectionView(
      header: profileHeaderState,
      rows: rows,
      footer: activityFooterState(isEmpty: !rows.contains(where: \.isActivity)),
      headerScrollRequest: activitySelection.scrollRequest,
      rowSpacing: 16,
      contentInsets: NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 16, trailing: 0),
      headerContent: { state in
        VStack(spacing: 0) {
          if let bannerImage = state.bannerImage {
            ProfileBannerView(image: bannerImage)
          }
          VStack(spacing: 0) {
            profileHeaderDetails(
              username: state.username,
              avatarUrl: state.avatarURL,
              avatarRetry: state.avatarRetry,
              hasBanner: state.bannerImage != nil,
              followedBy: state.followedBy,
              publicKey: publicKey
            )
            ProfileActivityPicker(selection: activitySelection)
              .onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .named(ProfileHeaderSpace.header)).minY
              } action: {
                activitySelection.updateTabsOffset($0)
              }
            if let approval = state.externalRelayApproval {
              externalRelayApprovalCard(approval)
            }
          }
          .frame(maxWidth: ReadingColumn.width)
          .frame(maxWidth: .infinity)
          Divider()
        }
        .coordinateSpace(.named(ProfileHeaderSpace.header))
        .feedCellEnvironment(cellEnvironment)
      },
      rowContent: { row in
        VStack(spacing: EventCardLayoutMetrics.dividerSpacing) {
          Group {
            switch row {
            case .pins(let pages):
              ProfilePinCarousel(pages: pages, selection: pinSelection) { page in
                switch page {
                case .note(let note):
                  FeedEventView(feedItem: note.item, supplement: note.supplement).equatable()
                case .article(let article):
                  profileArticleCard(article)
                case .address(let address):
                  AddressableReferencePreview(reference: address)
                case .event(let reference):
                  EventReferencePreview(
                    reference: reference, sourceEventID: "", missingTitle: "Pinned event not found.",
                    unloadableTitle: "Couldn’t load pinned event.", unavailableTitle: "Pinned event unavailable.",
                    loadingTitle: "Loading pinned event", accessibilityNoun: "pinned event")
                }
              }
            case .note(let note):
              FeedEventView(feedItem: note.item, supplement: note.supplement).equatable()
            case .article(let article):
              profileArticleCard(article)
            case .given(let given, let owner):
              ProfileGivenRowView(row: given, owner: owner)
            case .zapTotals(let received, let sent, let selection):
              ProfileZapTotalsView(received: received, sent: sent, selection: selection) {
                selectZaps($0)
              }
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.horizontal)
          Divider()
        }
        .frame(maxWidth: ReadingColumn.width)
        .frame(maxWidth: .infinity)
        .feedCellEnvironment(cellEnvironment)
      },
      footerContent: { state in
        profileActivityFooter(state)
          .frame(maxWidth: ReadingColumn.width)
          .frame(maxWidth: .infinity)
          .feedCellEnvironment(cellEnvironment)
      },
      onNearEnd: {
        if let selectedGiven {
          // A page that failed waits for the person's retry.
          if selectedGiven.canLoadOlder { loadOlderGiven() }
        } else {
          loadOlderProfilePosts(automatically: true)
        }
      },
      onScrollOffsetChange: { offset in
        updatePrincipalOpacity(offset: -offset)
        activitySelection.updateScrollOffset(offset)
      },
      onScrollDirectionChange: activitySelection.updateScrollDirection,
      onPull: pullRefresh.updatePull,
      onDragEnded: {
        if pullRefresh.dragEnded() == .refresh {
          refreshProfile()
        }
      },
      onPrefetchRows: { rows in
        EventRenderCache.shared.prerender(rows.compactMap {
          guard case .note(let row) = $0 else { return nil }
          return EventViewModel(feedItem: row.item)
        })
      }
    )
    .ignoresSafeArea(.container, edges: .vertical)
  }

  @ViewBuilder
  private func profileArticleCard(_ row: ProfileArticleRow) -> some View {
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

  private func loadOlderArticles() {
    guard articlePageTask == nil, articleTaskScope != nil else { return }
    articlePageTask = Task {
      defer { if !Task.isCancelled { articlePageTask = nil } }
      await articles.loadOlder()
    }
  }

  private func loadGiven(_ scope: ProfileSectionScope, refresh: Bool = false) async {
    await selectedGiven?.load(
      scope, refresh: refresh, makeReader: givenReader, relayPlan: sectionRelays)
  }

  private func loadOlderGiven() {
    guard givenPageTask == nil, let selectedGiven, givenTask != nil else { return }
    givenPageTask = Task {
      defer { if !Task.isCancelled { givenPageTask = nil } }
      await selectedGiven.loadOlder(makeReader: givenReader)
    }
  }

  private func givenReader(publicKey: String) -> GivenActivityReader {
    nostrData.givenActivityReader(
      publicKey: publicKey.lowercased(), kinds: selectedFeedFilter == .zaps ? [.zap] : [.reaction],
      zapDirection: zapDirection)
  }

  private func selectZaps(_ direction: ActivityDirection) {
    guard direction != zapDirection else { return }
    (direction == .received ? receivedZaps : sentZaps).prepare(sectionScope) { publicKey in
      nostrData.givenActivityReader(
        publicKey: publicKey.lowercased(), kinds: [.zap], zapDirection: direction)
    }
    zapDirection = direction
  }

  private func loadZapTotals(_ task: ZapTotalsTask) async {
    await zapTotals.load(
      task.scope, refreshes: task.refreshes,
      makeReader: { [nostrData] publicKey, direction in
        nostrData.givenActivityReader(
          publicKey: publicKey.lowercased(), kinds: [.zap], zapDirection: direction)
      },
      relayPlan: sectionRelays)
  }

  private func sectionRelays(for scope: ProfileSectionScope) async -> [URL] {
    let plan = await AuthorOutboxLookup.relayReadPlan(
      authorPublicKey: scope.allowsExternalRelayReads ? scope.author : nil,
      hintRelayURLs: [], trustedRelayURLs: scope.activeRelays,
      discoveryRelayURLs: scope.activeRelays, modelContainer: nostrData.modelContainer
    )
    return scope.allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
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
      if selectedFeedFilter.usesActivityFeed {
        await profileFeedController.refreshProfilePosts()
        refreshFeedSupplements()
      }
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
      if userProfile.avatarUrl != nil { avatarRetry += 1 }
      if let bannerURL = userProfile.bannerUrl {
        ProfileBannerImage.clearFailure(for: bannerURL)
        bannerRetry += 1
      }
      refreshProfileHead(force: true)
      async let refreshedPosts: Void = refreshSelectedProfileActivity()
      nostrData.fetchContactList(forPublicKey: publicKey, force: true, rescanFollowers: true)
      await ProfileMetadataHydrator.shared.hydrate(
        publicKeys: [publicKey],
        nostrData: nostrData,
        force: true,
        asksAuthorWriteRelays: externalRelayReadsAllowed || isCurrentUserProfile
      )
      _ = await refreshedPosts
      if selectedFeedFilter.usesActivityFeed { refreshFeedSupplements() }
    }
  }

  private func refreshSelectedProfileActivity() async {
    if selectedFeedFilter == .articles {
      await articles.load(sectionScope, modelContainer: nostrData.modelContainer, refresh: true)
    } else if selectedGiven != nil {
      // The count goes on by itself, so the pull ends with the list.
      if selectedFeedFilter == .zaps { zapTotalsRefreshes += 1 }
      await loadGiven(sectionScope, refresh: true)
    } else if let pinTask {
      async let history = profileFeedController.refreshProfilePosts()
      // Joins the read the pull just started.
      await loadPins(pinTask)
      _ = await history
    } else {
      await profileFeedController.refreshProfilePosts()
    }
  }

  private var displayedBanner: UIImage? {
    guard let url = userProfile.bannerUrl else { return nil }
    if let loadedBanner, loadedBanner.url == url { return loadedBanner.image }
    return ProfileBannerImage.memoryCachedImage(for: url)
  }

  private var profileHeaderState: ProfileHeaderState {
    ProfileHeaderState(
      username: profileDisplayTitle,
      avatarURL: userProfile.avatarUrl,
      avatarRetry: avatarRetry,
      bannerImage: displayedBanner,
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

  private func activityFooterState(isEmpty: Bool) -> ProfileActivityFooter {
    let filter = selectedFeedFilter
    let heading = isEmpty ? filter.loadedEmptyMessage : nil
    if filter == .articles {
      if articles.isLoading { return .loading(filter.initialLoadingAccessibilityLabel) }
      if articles.shouldRetry { return .action(.retryArticles, heading: heading) }
      if articles.canLoadOlder { return .action(.searchArticles, heading: heading) }
      if !articles.hasReadHistory {
        return isEmpty ? .message("No articles saved", detail: "Pull to refresh when your relays are available.") : .hidden
      }
      return historyEnd(for: filter, isEmpty: isEmpty)
    }

    if let selectedGiven {
      if selectedGiven.isLoading { return .loading(filter.initialLoadingAccessibilityLabel) }
      if selectedGiven.shouldRetry { return .action(.retryGiven, heading: heading) }
      if selectedGiven.couldNotVerify {
        return .message(
          "Received zaps can’t be verified",
          detail: "This profile’s Lightning address is missing or didn’t answer.")
      }
      if selectedGiven.canLoadOlder { return .action(.searchGiven, heading: heading) }
      return historyEnd(for: filter, isEmpty: isEmpty)
    }

    // Pins are not history: with only pins on screen, posts are still loading.
    let hasNoHistory = textNotes.isEmpty
    switch profileFeedController.footerPageState(isEmpty: hasNoHistory) {
    case .loading:
      return .loading(hasNoHistory ? filter.initialLoadingAccessibilityLabel : "Loading older posts")
    case .available, .continueManually:
      return .action(.searchPosts, heading: heading)
    case .retry:
      return .action(.retryPosts, heading: heading)
    case .reachedEnd:
      return historyEnd(for: filter, isEmpty: isEmpty)
    case .hidden:
      return .hidden
    }
  }

  private func historyEnd(for filter: ProfileFeedFilter, isEmpty: Bool) -> ProfileActivityFooter {
    if isEmpty {
      return .message(filter.emptyMessage, detail: "No matches in the loaded history.")
    }
    return .message(filter.endMessage, detail: nil)
  }

  @ViewBuilder
  private func profileActivityFooter(_ state: ProfileActivityFooter) -> some View {
    switch state {
    case .loading(let label):
      EventCardSkeleton(accessibilityLabel: label, fadesBottom: true)
        .padding(.horizontal)
        .opacity(0.9)
    case .action(let action, let heading):
      profileFooterStatus(heading: heading, verticalPadding: heading == nil ? 4 : 12) {
        Button(action.title) {
          switch action {
          case .searchPosts, .retryPosts: loadOlderProfilePosts()
          case .searchArticles, .retryArticles: loadOlderArticles()
          case .searchGiven, .retryGiven: loadOlderGiven()
          }
        }
        .buttonStyle(.inlineAction)
      }
    case .message(let heading, let detail):
      profileFooterStatus(heading: detail == nil ? nil : heading) {
        Text(detail ?? heading)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    case .hidden:
      EmptyView()
    }
  }

  private func profileFooterStatus<Content: View>(
    heading: String?, verticalPadding: CGFloat = 12, @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(spacing: 4) {
      if let heading { Text(heading).font(.subheadline.weight(.semibold)) }
      content()
    }
    .multilineTextAlignment(.center)
    .frame(maxWidth: .infinity)
    .padding(.horizontal, 16)
    .padding(.vertical, verticalPadding)
  }

  private func loadProfileFeed(for filter: ProfileFeedFilter) async {
    await profileFeedController.bootstrapLatestPage()
    guard selectedFeedFilter == filter else { return }
    refreshFeedSupplements()
    if textNotes.isEmpty, filter.isExistingActivityFilter {
      loadOlderProfilePosts()
    }
  }

  private func loadOlderProfilePosts(automatically: Bool = false) {
    guard isProfileVisible, selectedFeedFilter.usesActivityFeed,
      profileFeedController.canLoadOlder,
      !profileFeedController.isLoadingOlder
    else {
      return
    }

    profileFeedController.loadOlder(
      trigger: automatically ? "profile-near-end" : "profile-footer",
      automatically: automatically
    )
  }

  private var profileDisplayTitle: String {
    if userProfile.name.isValidName() {
      return userProfile.name
    }

    return profilePublicKeyBech32.accordionString(index: 10)
  }

  private func refreshFeedSupplements() {
    supplementStore.update(
      items: ProfilePins.promoting(visiblePins, in: profileFeedController.visibleItems),
      selectedPublicKeyHex: currentUserPublicKey,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  @ViewBuilder
  private func profileHeaderDetails(
    username: String,
    avatarUrl: URL?,
    avatarRetry: Int,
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
          .id(avatarRetry)
          .padding(.top, 2)
      }

      if !userProfile.about.isEmpty {
        ProfileBioText(about: userProfile.about)
          .font(.body)
          .lineSpacing(3)
          .multilineTextAlignment(.leading)
          .frame(maxWidth: .infinity, alignment: .leading)
          .lineLimit(8)
          // Otherwise the header can squeeze it to one line and leave a gap.
          .fixedSize(horizontal: false, vertical: true)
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
    let isScanningFollowers = nostrData.followerScanActivity.isScanning(publicKey)
    let isCountingFollowers = isFollowersCountPartial && isScanningFollowers

    HStack(spacing: 6) {
      Button {
        if !isFollowersLoading, followedByCount > 0 {
          navigation.push(.followers(publicKey: publicKey))
        }
      } label: {
        if isFollowersLoading {
          Text("followers")
            .skeletonShimmer(isActive: isScanningFollowers)
            .accessibilityLabel(isScanningFollowers ? "Loading followers" : "Followers count unavailable")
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
    let isScanning = nostrData.followerScanActivity.isScanning(publicKey)
    let followerSignature = isScanning ? -1 : (contactList?.effectiveFollowedByPublicKeys.count ?? 0)
    return "\(publicKey)|\(viewer)|\(followingCount)|\(followerSignature)|\(nostrData.localDataEpoch)|\(followedByRefreshToken)"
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

  /// The profile's details and pin list, read together. Opening the profile,
  /// its pins and a pull share one run.
  private func refreshProfileHead(force: Bool = false) {
    let run = profileHead.start(
      sectionScope, refresh: force, source: nostrData.profileHeadSource(publicKey: publicKey),
      relayPlan: sectionRelays)
    Task {
      _ = await run.value
      await verifyDisplayedProfileNIP05IfNeeded()
    }
  }

  private func loadPins(_ task: PinTask) async {
    await pins.load(
      task.scope, readsRelayHints: task.readsRelayHints, askedRelays: { profileHead.askedRelays }
    ) { scope in
      await profileHead.load(
        scope, source: nostrData.profileHeadSource(publicKey: publicKey), relayPlan: sectionRelays)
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
          Text(followButtonTitle)
            .skeletonShimmer(isActive: isPublishingFollow)
            .frame(maxWidth: .infinity, minHeight: ProfileActionButtonStyle.height)
        }
        .buttonStyle(ProfileActionButtonStyle(kind: isFollowing ? .secondary : .primary))
        .accessibilityValue(isPublishingFollow ? "Updating" : "")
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

  private var isPublishingFollow: Bool {
    eventPresenter.publishingFollowTargets.contains(publicKey)
  }

  private func toggleFollow() {
    guard !isPublishingFollow else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      keyManager.requestSigningKey { showKeyGenerator = true }
      return
    }

    let shouldFollow = !isFollowing
    Task { @MainActor in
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

private enum ProfileHeaderSpace: Hashable {
  case header
}

/// Everything the profile header shows. The header lives in a collection view
/// cell, which is reconfigured only when this value changes.
private struct ProfileHeaderState: Equatable {
  let username: String
  let avatarURL: URL?
  let avatarRetry: Int
  let bannerImage: UIImage?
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
  case articles
  case polls
  case media
  case voice
  case likes
  case zaps

  /// Whether the section selects from the profile's shared activity history.
  /// The others read and page their own.
  var usesActivityFeed: Bool {
    switch self {
    case .articles, .likes, .zaps: false
    default: true
    }
  }

  var isExistingActivityFilter: Bool {
    switch self {
    case .all, .posts, .replies, .reposts, .mentions: true
    case .articles, .polls, .media, .voice, .likes, .zaps: false
    }
  }

  var id: String { rawValue }

  func scope(publicKey: String) -> FeedScope {
    .profile(pubkey: publicKey, repostsOnly: self == .reposts)
  }

  var title: String {
    switch self {
    case .all: return "All"
    case .posts: return "Notes"
    case .replies: return "Replies"
    case .reposts: return "Reposts"
    case .mentions: return "Mentions"
    case .articles: return "Articles"
    case .polls: return "Polls"
    case .media: return "Media"
    case .voice: return "Voice"
    case .likes: return "Likes"
    case .zaps: return "Zaps"
    }
  }

  var initialLoadingAccessibilityLabel: String {
    switch self {
    case .all: return "Loading activity"
    case .posts: return "Loading notes"
    case .replies: return "Loading replies"
    case .reposts: return "Loading reposts"
    case .mentions: return "Loading mentions"
    case .articles: return "Loading articles"
    case .polls: return "Loading polls"
    case .media: return "Loading media"
    case .voice: return "Loading voice posts"
    case .likes: return "Loading likes"
    case .zaps: return "Loading zaps"
    }
  }

  var emptyMessage: String {
    switch self {
    case .all: return "No activity"
    case .posts: return "No notes"
    case .replies: return "No replies"
    case .reposts: return "No reposts"
    case .mentions: return "No mentions"
    case .articles: return "No articles"
    case .polls: return "No polls"
    case .media: return "No media"
    case .voice: return "No voice posts"
    case .likes: return "No likes"
    case .zaps: return "No zaps"
    }
  }

  var loadedEmptyMessage: String {
    switch self {
    case .all: return "No activity in loaded history"
    case .posts: return "No notes in loaded history"
    case .replies: return "No replies in loaded history"
    case .reposts: return "No reposts in loaded history"
    case .mentions: return "No mentions in loaded history"
    case .articles: return "No articles in loaded history"
    case .polls: return "No polls in loaded history"
    case .media: return "No media in loaded history"
    case .voice: return "No voice posts in loaded history"
    case .likes: return "No likes in loaded history"
    case .zaps: return "No zaps in loaded history"
    }
  }

  var endMessage: String {
    switch self {
    case .all: return "No earlier activity"
    case .posts: return "No earlier notes"
    case .replies: return "No earlier replies"
    case .reposts: return "No earlier reposts"
    case .mentions: return "No earlier mentions"
    case .articles: return "No earlier articles"
    case .polls: return "No earlier polls"
    case .media: return "No earlier media"
    case .voice: return "No earlier voice posts"
    case .likes: return "No earlier likes"
    case .zaps: return "No earlier zaps"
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
    case .articles, .likes, .zaps:
      return false
    case .polls:
      return item.repost == nil && item.poll != nil
    case .media:
      return item.repost == nil && hasMedia(item)
    case .voice:
      guard item.repost == nil, case .voiceMessage = item.typedContent else { return false }
      return true
    }
  }

  private func isMention(_ item: FeedItem) -> Bool {
    item.tags.contains {
      $0.id.lowercased() == "p" && $0.values.first?.isEmpty == false
    } || !NIP27.profileMentionPublicKeys(in: item.content).isEmpty
  }

  private func hasMedia(_ item: FeedItem) -> Bool {
    switch item.typedContent {
    case .picture, .video:
      return true
    case .fileMetadata(let file):
      return file.mediaKind == .image || file.mediaKind == .video
    case .none:
      guard item.content.localizedCaseInsensitiveContains("http")
        || item.tags.contains(where: { $0.id == "imeta" }) else { return false }
      let content = EventRenderCache.shared.rendered(id: item.eventId, content: item.content, tags: item.tags)
      return !content.mediaItems.isEmpty || content.youTube != nil
    default:
      return false
    }
  }
}

private struct ProfileFeedRow: Identifiable, Equatable {
  let item: FeedItem
  let supplement: FeedEventSupplement?

  var id: String { item.id }
}

private enum ProfilePinPage: Identifiable, Equatable {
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
}

/// The profile owns the selection so recycling the collection cell keeps the page.
@Observable
final class ProfilePinSelection {
  var id: String?

  func index(in ids: [String]) -> Int {
    id.flatMap { ids.firstIndex(of: $0) } ?? 0
  }

  func move(by offset: Int, in ids: [String]) {
    let next = index(in: ids) + offset
    if ids.indices.contains(next) { id = ids[next] }
  }
}

/// What the pin pager measures. Only its height modifier reads the progress,
/// so a swipe does not rebuild the cards.
@Observable
final class ProfilePinHeights {
  var measured: [String: CGFloat] = [:]
  /// The pager's position in pages: 0.5 is halfway from the first to the second.
  var progress: CGFloat = 0

  /// The height between the two pages on screen, in step with the finger.
  func height(ids: [String], index: Int) -> CGFloat? {
    guard let current = measured[ids[index]] else { return nil }
    let position = min(max(progress, 0), CGFloat(ids.count - 1))
    let leading = Int(position.rounded(.down))
    let trailing = min(leading + 1, ids.count - 1)
    let from = measured[ids[leading]] ?? current
    let to = measured[ids[trailing]] ?? current
    return from + (to - from) * (position - CGFloat(leading))
  }
}

private struct ProfilePinPagerHeight: ViewModifier {
  let heights: ProfilePinHeights
  let ids: [String]
  let index: Int

  func body(content: Content) -> some View {
    content.frame(height: heights.height(ids: ids, index: index), alignment: .top)
  }
}

struct ProfilePinCarousel<Page: Identifiable, Content: View>: View where Page.ID == String {
  let pages: [Page]
  @Bindable var selection: ProfilePinSelection
  @ViewBuilder let content: (Page) -> Content
  @State private var heights = ProfilePinHeights()
  @State private var endResize: (@MainActor () -> Void)?
  @Environment(\.feedLinkPreviewResize) private var feedResize
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let ids = pages.map(\.id)
    let index = selection.index(in: ids)
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label("Pinned", systemImage: "pin.fill")
          .layoutPriority(1)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.secondary)
        if pages.count > 1 {
          Spacer()
          indicator(ids: ids, index: index)
        }
      }
      if pages.count > 1 {
        ScrollView(.horizontal) {
          LazyHStack(alignment: .top, spacing: 0) {
            ForEach(pages) { page in
              content(page)
                .containerRelativeFrame(.horizontal)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                  heights.measured[page.id] = height
                }
                .accessibilityHidden(page.id != ids[index])
            }
          }
          .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $selection.id, anchor: .center)
        .onScrollGeometryChange(for: CGFloat.self) {
          $0.containerSize.width > 0 ? $0.contentOffset.x / $0.containerSize.width : 0
        } action: { _, progress in
          heights.progress = progress
        }
        // The height already follows the swipe. The list must not animate each
        // step again, or the posts below trail behind the pager.
        .onScrollPhaseChange { _, phase in
          if phase == .idle {
            finishResize()
          } else if endResize == nil {
            endResize = feedResize?.begin()
          }
        }
        .onDisappear(perform: finishResize)
        // A horizontal lazy stack sizes itself from its first child. Use the
        // visible cards' intrinsic heights as media loads or text expands.
        .modifier(ProfilePinPagerHeight(heights: heights, ids: ids, index: index))
      } else if let only = pages.first {
        content(only)
      }
    }
    // Pins can arrive one by one. Naming the page on screen keeps it there
    // when another is added before it.
    .onChange(of: ids, initial: true) { _, updated in
      if selection.id.map(updated.contains) != true { selection.id = updated.first }
    }
  }

  private func finishResize() {
    endResize?()
    endResize = nil
  }

  /// Tapping either side moves one page, as the system page control does, so
  /// the targets stay 44 points however close the dots are.
  private func indicator(ids: [String], index: Int) -> some View {
    Group {
      if ids.count <= 7 {
        HStack(spacing: 9) {
          ForEach(ids.indices, id: \.self) { position in
            Circle()
              .fill(position == index ? Color.primary : Color.secondary.opacity(0.35))
              .frame(width: 7, height: 7)
          }
        }
      } else {
        Text("\(index + 1) / \(ids.count)")
          .monospacedDigit()
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
    .frame(minWidth: 88, minHeight: 44, alignment: .trailing)
    .overlay {
      HStack(spacing: 0) {
        stepButton(by: -1, ids: ids)
        stepButton(by: 1, ids: ids)
      }
    }
    // Keeps the header row compact around the taller tap area.
    .padding(.vertical, -6)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("Pinned posts")
    .accessibilityValue("Page \(index + 1) of \(ids.count)")
    .accessibilityAdjustableAction { direction in
      switch direction {
      case .increment: selection.move(by: 1, in: ids)
      case .decrement: selection.move(by: -1, in: ids)
      @unknown default: break
      }
    }
  }

  private func stepButton(by offset: Int, ids: [String]) -> some View {
    Button {
      withAnimation(reduceMotion ? nil : .snappy) { selection.move(by: offset, in: ids) }
    } label: {
      Color.clear.contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }
}

private enum ProfileActivityRow: Identifiable, Equatable {
  case note(ProfileFeedRow)
  case article(ProfileArticleRow)
  case pins([ProfilePinPage])
  case given(ProfileGivenRow, owner: ProfileGivenActor)
  case zapTotals(received: ProfileZapTotal, sent: ProfileZapTotal, selection: ActivityDirection)

  /// Whether the row is part of the history, not what stands above it.
  var isActivity: Bool {
    if case .zapTotals = self { return false }
    return true
  }

  var id: String {
    switch self {
    case .note(let row): row.id
    case .article(let row): row.id
    case .pins: "profile-pins"
    case .given(let row, _): row.id
    case .zapTotals: "zap-totals"
    }
  }
}

private enum ProfileActivityFooter: Equatable {
  case loading(String)
  case action(ProfileHistoryAction, heading: String?)
  case message(String, detail: String?)
  case hidden
}

private enum ProfileHistoryAction {
  case searchPosts, retryPosts, searchArticles, retryArticles, searchGiven, retryGiven

  var title: LocalizedStringKey {
    switch self {
    case .searchPosts, .searchArticles, .searchGiven: "Search Earlier"
    case .retryPosts: "Retry Loading Earlier Posts"
    case .retryArticles: "Retry Loading Articles"
    case .retryGiven: "Try Again"
    }
  }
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
        .buttonStyle(.inlineAction)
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
        .buttonStyle(.inlineAction)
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

private struct ProfileBannerRequest: Equatable {
  let url: URL?
  let retry: Int
}

/// Loading and sizing shared by profile banners.
enum ProfileBannerImage {
  /// The decoded picture is cropped to a 3:1 strip.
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

  @MainActor
  private final class Download {
    var task: DownloadTask?
  }

  @MainActor
  static func load(for url: URL, using manager: KingfisherManager = .shared) async -> UIImage? {
    guard !hasFailedLoading(for: url) else { return nil }
    let download = Download()
    let result: Result<UIImage, KingfisherError>? = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard !Task.isCancelled else {
          continuation.resume(returning: nil)
          return
        }
        download.task = manager.retrieveImage(with: url, options: [.processor(processor)]) { result in
          continuation.resume(returning: result.map(\.image))
        }
      }
    } onCancel: {
      Task { @MainActor in download.task?.cancel() }
    }
    guard !Task.isCancelled, let result else { return nil }
    switch result {
    case .success(let image):
      clearFailure(for: url)
      return image
    case .failure(let error):
      if !error.isTaskCancelled { markFailed(url) }
      return nil
    }
  }

  private static let failedURLsLock = NSLock()
  private static var failedURLs = Set<URL>()

  static func hasFailedLoading(for url: URL) -> Bool {
    failedURLsLock.lock()
    defer { failedURLsLock.unlock() }
    return failedURLs.contains(url)
  }

  static func markFailed(_ url: URL) {
    failedURLsLock.lock()
    defer { failedURLsLock.unlock() }
    if failedURLs.count >= 500 {
      failedURLs.removeAll()
    }
    failedURLs.insert(url)
  }

  static func clearFailure(for url: URL) {
    failedURLsLock.lock()
    defer { failedURLsLock.unlock() }
    failedURLs.remove(url)
  }
}

/// The decoded kind 0 banner is decorative, so VoiceOver skips it.
private struct ProfileBannerView: View {
  let image: UIImage

  var body: some View {
    Color.clear
      .aspectRatio(ProfileBannerImage.aspectRatio, contentMode: .fit)
      .overlay {
        Image(uiImage: image)
          .resizable()
          .scaledToFill()
      }
      .clipped()
      .accessibilityHidden(true)
  }
}
