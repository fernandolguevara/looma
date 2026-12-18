// a

import SwiftData
import SwiftUI

struct WelcomeView: View {
  let mode: WelcomeFlowMode
  let relayInterestSuggestions: [String]
  let onConfirmRelays: (LocalRelayRoles) async -> Bool
  let onInterestsChange: (Set<String>) -> Void
  let onStart: (String, Set<String>) -> Bool
  let onFinish: () -> Void

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @Query private var userProfiles: [RUserProfile]
  @State private var path: [WelcomeRoute] = []
  @State private var customRelay = ""
  @State private var selectedInterests = Set<String>()
  @State private var relayErrorMessage: String?
  @State private var identityMode: KeyCreationMode = .generate
  @State private var importKey = ""
  @State private var showsImportedKey = false
  @State private var identityErrorMessage: String?
  @State private var didCompleteRelaySelection: Bool
  @State private var didCompleteIdentitySelection: Bool
  @State private var confirmedIdentityKey: String?
  @State private var relayCandidates: [WelcomeRelayCandidate] = []
  @State private var officialRecommendedRelays: [OfficialRecommendedRelay] = []
  @State private var selectedRelayAddresses = Set<String>()
  @State private var isDiscoveringIdentity = false
  @State private var isLoadingOfficialRecommendations = true
  @State private var isConfirmingRelays = false
  @State private var foundPublishedRelayList = false
  @State private var discoveredRelayInterests: [String]
  @FocusState private var customRelayFieldIsFocused: Bool
  @FocusState private var importFieldIsFocused: Bool

  init(
    mode: WelcomeFlowMode,
    relayInterestSuggestions: [String],
    onConfirmRelays: @escaping (LocalRelayRoles) async -> Bool,
    onInterestsChange: @escaping (Set<String>) -> Void,
    onStart: @escaping (String, Set<String>) -> Bool,
    onFinish: @escaping () -> Void
  ) {
    self.mode = mode
    self.relayInterestSuggestions = relayInterestSuggestions
    self.onConfirmRelays = onConfirmRelays
    self.onInterestsChange = onInterestsChange
    self.onStart = onStart
    self.onFinish = onFinish
    _didCompleteRelaySelection = State(initialValue: !mode.needsRelaySelection)
    _didCompleteIdentitySelection = State(initialValue: !mode.needsIdentitySelection)
    _discoveredRelayInterests = State(initialValue: relayInterestSuggestions)
  }

  private var needsRelaySelection: Bool {
    mode.needsRelaySelection && !didCompleteRelaySelection
  }

  private var needsIdentitySelection: Bool {
    mode.needsIdentitySelection && !didCompleteIdentitySelection
  }

  private var generatedPrivateKey: String? {
    keyManager.pendingKeypair.privkey_bech32
  }

  private var generatedPublicKey: String {
    keyManager.pendingPublicKey
  }

  private var normalizedImportKey: String? {
    keyManager.normalizedKey(importKey)
  }

  private var selectedIdentityKey: String? {
    if let confirmedIdentityKey { return confirmedIdentityKey }
    if !mode.needsIdentitySelection {
      return keyManager.normalizedKey(keyManager.selectedKey)
    }
    switch identityMode {
    case .generate:
      return generatedPrivateKey
    case .importExisting:
      return normalizedImportKey
    }
  }

  private var selectedIdentityPublicKeyHex: String? {
    guard let selectedIdentityKey else { return nil }
    return keyManager.publicKeyHex(for: selectedIdentityKey)
  }

  private var selectedIdentityProfile: RUserProfile? {
    guard let publicKey = selectedIdentityPublicKeyHex?.lowercased() else { return nil }
    return userProfiles.first { $0.publicKey.lowercased() == publicKey }
  }

  var body: some View {
    NavigationStack(path: $path) {
      Group {
        if needsIdentitySelection {
          pendingIdentityView
        } else if isDiscoveringIdentity {
          discoveringIdentityView
        } else if needsRelaySelection {
          relaySelectionView
        } else if mode.showsInterestStep, path.isEmpty {
          interestsView
        } else {
          relayConnectedView
        }
      }
      .navigationDestination(for: WelcomeRoute.self) { route in
        switch route {
        case .interests:
          interestsView
        case .pendingIdentity:
          pendingIdentityView
        }
      }
    }
    .onChange(of: relayInterestSuggestions) { _, suggestions in
      mergeRelayInterestSuggestions(suggestions)
    }
    .task {
      await loadOfficialRecommendedRelays()
      if mode == .relayOnly {
        confirmedIdentityKey = keyManager.normalizedKey(keyManager.selectedKey)
        discoverImportedIdentity()
      }
    }
  }

  private var relaySelectionView: some View {
    List {
      Section {
        if isLoadingOfficialRecommendations && !foundPublishedRelayList {
          Label {
            Text("Loading Suggested Relays…")
          } icon: {
            ProgressView()
              .controlSize(.small)
          }
          .foregroundStyle(.secondary)
        } else if displayedRelayCandidates.isEmpty {
          Label("No suggested relays available", systemImage: "antenna.radiowaves.left.and.right")
            .foregroundStyle(.secondary)
        } else {
          ForEach(displayedRelayCandidates) { relay in
            Toggle(isOn: relaySelectionBinding(relay.address)) {
              relayRow(relay)
            }
            .toggleStyle(.switch)
          }
        }
      } header: {
        Text(foundPublishedRelayList ? "Your Published Relays" : "Suggested Relays")
      } footer: {
        Text(
          foundPublishedRelayList
            ? "Relays are independent servers that store your posts and deliver posts from the people you follow. These come from this identity's published relay list (NIP-65). Confirm the ones this device should connect to."
            : "Relays are independent servers that store your posts and deliver posts from the people you follow. Your device connects to them directly. Each one you connect to can keep a copy of what you publish and may increase battery and data use, so connect only to the ones you want."
        )
      }
      .listRowBackground(Color(.secondarySystemGroupedBackground))

      Section {
        HStack(spacing: 8) {
          TextField("wss://one.example, wss://two.example", text: $customRelay)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.go)
            .focused($customRelayFieldIsFocused)
            .onSubmit {
              guard hasRelaySelection else { return }
              confirmSelectedRelays()
            }

          if !customRelay.isEmpty {
            Button {
              customRelay = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear relay")
          }
        }
      } header: {
        Text("Custom")
      } footer: {
        Text("Paste one relay, or several separated by commas.")
      }
      .listRowBackground(Color(.secondarySystemGroupedBackground))

      if let relayErrorMessage {
        Section {
          Label(relayErrorMessage, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.red)
        }
        .listRowBackground(Color(.secondarySystemGroupedBackground))
      }
    }
    .listStyle(.insetGrouped)
    .scrollContentBackground(.hidden)
    .background(Color(.systemGroupedBackground))
    .disabled(isConfirmingRelays)
    .navigationTitle("Relay")
    .navigationBarTitleDisplayMode(.inline)
    .safeAreaInset(edge: .bottom) {
      bottomAction(
        title: isConfirmingRelays
          ? "Publishing Relays…"
          : (foundPublishedRelayList ? "Use These Relays" : "Continue"),
        isEnabled: hasRelaySelection && !isConfirmingRelays
      ) {
        confirmSelectedRelays()
      }
      .padding(.horizontal)
      .padding(.vertical, 10)
      .background(.bar)
    }
    .onChange(of: customRelay) { _, address in
      relayErrorMessage = nil
    }
  }

  private var displayedRelayCandidates: [WelcomeRelayCandidate] {
    relayCandidates
  }

  private var hasRelaySelection: Bool {
    displayedRelayCandidates.contains {
      selectedRelayAddresses.contains($0.address) && ($0.reads || $0.writes)
    } || !PublishedRelayListPolicy.normalizedRelayURLs(from: customRelay).isEmpty
  }

  private func relayRow(_ relay: WelcomeRelayCandidate) -> some View {
    HStack(spacing: 12) {
      Image(systemName: "antenna.radiowaves.left.and.right")
        .foregroundStyle(.secondary)
        .frame(width: 24)

      VStack(alignment: .leading, spacing: 2) {
        Text(relayDisplayName(relay.address))
          .foregroundStyle(.primary)
        Text(relay.address)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        Text(foundPublishedRelayList ? relay.nip65RoleLabel : relay.purposeLabel)
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var interestsView: some View {
    welcomeList {
      Section {
        interestPills(WelcomeInterest.defaultTags)
      } header: {
        Text("Suggested")
      } footer: {
        Text("Choose a few topics to create your first My Verse watcher.")
      }

      if !normalizedRelayInterests.isEmpty {
        Section {
          interestPills(normalizedRelayInterests)
        } header: {
          Text("From Your Relay")
        } footer: {
          Text("These topics come from recent posts received while you set up the app.")
        }
      }
    }
    .navigationTitle("Interests")
    .navigationBarTitleDisplayMode(.inline)
    .safeAreaInset(edge: .bottom) {
      VStack(spacing: 6) {
        bottomAction(title: "Continue", isEnabled: !selectedInterests.isEmpty) {
          saveInterestsAndContinue()
        }

        Button("Skip") {
          selectedInterests.removeAll()
          onInterestsChange([])
          finishWelcome()
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .frame(minHeight: 36)
      }
      .padding(.horizontal)
      .padding(.top, 10)
      .background(.bar)
    }
  }

  private var normalizedRelayInterests: [String] {
    let defaultTags = Set(WelcomeInterest.defaultTags)
    var seen = Set<String>()

    return discoveredRelayInterests.compactMap { suggestion in
      let tag = WelcomeInterest.normalize(suggestion)
      guard !tag.isEmpty, !defaultTags.contains(tag), seen.insert(tag).inserted else {
        return nil
      }
      return tag
    }
  }

  private func interestPills(_ tags: [String]) -> some View {
    WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
      ForEach(tags, id: \.self) { tag in
        interestPill(tag)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.vertical, 4)
  }

  private func interestPill(_ tag: String) -> some View {
    let isSelected = selectedInterests.contains(tag)

    return Button {
      toggleInterest(tag)
    } label: {
      HStack(spacing: 5) {
        Text("#\(tag)")
          .font(.subheadline.weight(.medium))

        if isSelected {
          Image(systemName: "checkmark")
            .font(.caption.weight(.semibold))
        }
      }
      .foregroundStyle(isSelected ? Color.white : Color.primary)
      .padding(.horizontal, 12)
      .frame(minHeight: 36)
      .background(isSelected ? Color.accentColor : Color.secondary.opacity(0.12))
      .clipShape(Capsule())
      .overlay {
        Capsule()
          .strokeBorder(
            isSelected ? Color.clear : Color.secondary.opacity(0.22),
            lineWidth: 0.5
          )
      }
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// One stage for both modes: the avatar keeps its place in the view tree
  /// when the mode changes, so its 3D scene is not torn down and rebuilt.
  private var pendingIdentityView: some View {
    VStack(spacing: 16) {
      pendingIdentityAvatar
        .frame(width: 84, height: 84)

      if identityMode == .generate {
        HStack(spacing: 8) {
          Text(generatedPublicKey.accordionString(index: 12))
            .font(.system(size: 18, weight: .semibold, design: .monospaced))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)

          Button {
            rotatePendingKey()
          } label: {
            Image(systemName: "arrow.clockwise")
              .font(.body.weight(.semibold))
              .foregroundStyle(.primary)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("Generate Another Key")
        }
      } else {
        HStack(spacing: 8) {
          Group {
            if showsImportedKey {
              TextField("npub1... or nsec1...", text: $importKey)
            } else {
              SecureField("npub1... or nsec1...", text: $importKey)
            }
          }
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .focused($importFieldIsFocused)

          if !importKey.isEmpty {
            Button {
              importKey = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear Key")
          }

          Button {
            showsImportedKey.toggle()
          } label: {
            Image(systemName: showsImportedKey ? "eye.slash" : "eye")
              .foregroundStyle(.primary)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(showsImportedKey ? "Hide Key" : "Show Key")
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 50)
        .background(
          Color(.secondarySystemBackground),
          in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )

        Text("Use an nsec private key to interact. An npub public key creates a read-only identity.")
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }

      Spacer(minLength: 0)
    }
    .padding(.top, 36)
    .padding(.horizontal)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .navigationTitle("Identity")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      if identityMode == .importExisting {
        ToolbarItem(placement: .topBarLeading) {
          Button {
            identityMode = .generate
          } label: {
            Image(systemName: "chevron.backward")
              .fontWeight(.semibold)
              .foregroundStyle(.primary)
          }
          .buttonStyle(.plain)
          .tint(.primary)
          .accessibilityLabel("Back")
        }
      }
    }
    .safeAreaInset(edge: .bottom) {
      VStack(spacing: 12) {
        if identityMode == .generate {
          Button {
            identityMode = .importExisting
          } label: {
            Text("Use Existing Key")
              .font(.body.weight(.semibold))
              .underline()
          }
          .buttonStyle(.plain)
          .foregroundStyle(.primary)
          .frame(minHeight: 44)
        }

        if let identityErrorMessage {
          Label(identityErrorMessage, systemImage: "exclamationmark.triangle")
            .font(.footnote)
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
        }

        bottomAction(
          title: mode.needsRelaySelection ? "Continue" : "Start Exploring",
          isEnabled: selectedIdentityKey != nil,
          showsMulticolorShadow: true
        ) {
          continueFromIdentity()
        }

        Text(identityFooterCaption)
          .font(.footnote)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
      }
      .padding(.horizontal)
      .padding(.top, 10)
      .padding(.bottom, 8)
      .background {
        WelcomeSheetSurface(showsTopGlow: false)
      }
    }
    .onChange(of: identityMode) { _, mode in
      identityErrorMessage = nil
      importFieldIsFocused = mode == .importExisting
    }
    .onChange(of: importKey) { _, _ in
      identityErrorMessage = nil
    }
  }

  private var discoveringIdentityView: some View {
    VStack(spacing: 18) {
      ProgressView()
        .controlSize(.large)
      Text("Restoring Identity")
        .font(.title3.weight(.semibold))
      Text("Looking up this identity's profile and published relay list.")
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
    }
    .padding(32)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .navigationTitle("Identity")
    .navigationBarTitleDisplayMode(.inline)
  }

  private var relayConnectedView: some View {
    ContentUnavailableView(
      "Relay Connected",
      systemImage: "checkmark.circle",
      description: Text("Finishing setup.")
    )
  }

  /// The account's own picture once an imported key's profile is found;
  /// otherwise the same 3D identity as Add Key, gray until a valid key is
  /// entered. Both modes reach the 3D view through the same branch, so
  /// switching modes only updates it.
  @ViewBuilder
  private var pendingIdentityAvatar: some View {
    if identityMode == .importExisting,
       let publicKey = selectedIdentityPublicKeyHex,
       let url = selectedIdentityProfile?.avatarUrl {
      AvatarView(publicKey: publicKey, url: url, size: 84)
    } else {
      KeyIdentityAvatar3DView(
        identity: pending3DIdentity ?? "welcome-placeholder",
        isPlaceholder: pending3DIdentity == nil
      )
    }
  }

  private var pending3DIdentity: String? {
    identityMode == .generate ? generatedPublicKey : selectedIdentityPublicKeyHex
  }

  private var identityFooterCaption: String {
    if identityMode == .importExisting, selectedIdentityKey == nil {
      return "Waiting for a key."
    }
    return "The private key will be stored in Keychain when you start exploring."
  }

  private func bottomAction(
    title: String,
    isEnabled: Bool = true,
    showsMulticolorShadow: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(
      WelcomePrimaryButtonStyle(showsMulticolorShadow: showsMulticolorShadow)
    )
    .disabled(!isEnabled)
  }

  private func welcomeList<Content: View>(
    @ViewBuilder content: () -> Content
  ) -> some View {
    List {
      content()
    }
    .listStyle(.insetGrouped)
    .scrollContentBackground(.hidden)
    .background(Color.clear)
  }

  private func relaySelectionBinding(_ address: String) -> Binding<Bool> {
    Binding(
      get: { selectedRelayAddresses.contains(address) },
      set: { isSelected in
        if isSelected {
          selectedRelayAddresses.insert(address)
        } else {
          selectedRelayAddresses.remove(address)
        }
        relayErrorMessage = nil
      }
    )
  }

  private func confirmSelectedRelays() {
    guard !isConfirmingRelays else { return }
    var candidates = displayedRelayCandidates.filter {
      selectedRelayAddresses.contains($0.address)
    }

    var candidateAddresses = Set(candidates.map(\.address))
    for customURL in PublishedRelayListPolicy.normalizedRelayURLs(from: customRelay)
      where candidateAddresses.insert(customURL.absoluteString).inserted
    {
      candidates.append(
        WelcomeRelayCandidate(
          address: customURL.absoluteString,
          reads: true,
          writes: true,
          isDMInbox: false
        )
      )
    }

    let activeURLs = candidates.compactMap { URL(string: $0.address) }
    let roles = LocalRelayRoles(
      active: activeURLs,
      read: candidates.filter(\.reads).compactMap { URL(string: $0.address) },
      write: candidates.filter(\.writes).compactMap { URL(string: $0.address) },
      inbox: candidates.filter(\.isDMInbox).compactMap { URL(string: $0.address) }
    )
    guard !activeURLs.isEmpty, !roles.read.isEmpty || !roles.write.isEmpty else {
      relayErrorMessage = "Choose at least one valid relay for posts."
      return
    }

    relayErrorMessage = nil
    isConfirmingRelays = true
    Task { @MainActor in
      guard await onConfirmRelays(roles) else {
        relayErrorMessage = "Your relays were saved, but NIP-65 could not be published. Try again."
        isConfirmingRelays = false
        return
      }

      isConfirmingRelays = false
      didCompleteRelaySelection = true
      if let publicKey = selectedIdentityPublicKeyHex?.lowercased() {
        await ProfileMetadataHydrator.shared.hydrate(
          publicKeys: [publicKey],
          nostrData: nostrData,
          force: true
        )
      }
      if !mode.showsInterestStep {
        finishWelcome()
      }
    }
  }

  private func toggleInterest(_ tag: String) {
    if selectedInterests.contains(tag) {
      selectedInterests.remove(tag)
    } else {
      selectedInterests.insert(tag)
    }
    onInterestsChange(selectedInterests)
  }

  private func mergeRelayInterestSuggestions(_ suggestions: [String]) {
    var seen = Set(discoveredRelayInterests.map(WelcomeInterest.normalize))
    for suggestion in suggestions {
      let normalized = WelcomeInterest.normalize(suggestion)
      guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
      discoveredRelayInterests.append(normalized)
    }
  }

  private func saveInterestsAndContinue() {
    finishWelcome()
  }

  private func rotatePendingKey() {
    keyManager.regeneratePendingKeypair()
    identityErrorMessage = nil
  }

  private func continueFromIdentity() {
    guard let selectedIdentityKey else {
      identityErrorMessage = "Choose or enter a valid key."
      return
    }

    guard onStart(selectedIdentityKey, selectedInterests) else {
      identityErrorMessage = "This key could not be saved."
      return
    }

    identityErrorMessage = nil
    confirmedIdentityKey = keyManager.normalizedKey(selectedIdentityKey)
    didCompleteIdentitySelection = true

    guard mode.needsRelaySelection else {
      finishWelcome()
      return
    }

    if identityMode == .generate {
      prepareRecommendedRelays()
    } else {
      discoverImportedIdentity()
    }
  }

  private func discoverImportedIdentity() {
    guard let publicKey = selectedIdentityPublicKeyHex?.lowercased() else {
      prepareRecommendedRelays()
      return
    }

    let discoveryRelayURLs = PublishedRelayListPolicy.uniqueURLs(
      relayCandidates.compactMap {
        PublishedRelayListPolicy.normalizedRelayURL($0.address)
      }
        + nostrData.storedRelays.relayItems.compactMap {
          PublishedRelayListPolicy.normalizedRelayURL($0.address)
        }
    )
    isDiscoveringIdentity = true
    relayErrorMessage = nil
    Task {
      async let ownedRecovery = OwnedIdentityEventStore.shared.fetch(publicKey: publicKey)
      async let relayHarvest = PublishedRelayListCoordinator.shared.harvest(
        publicKey: publicKey,
        discoveryRelayURLs: discoveryRelayURLs,
        modelContainer: nostrData.modelContainer
      )
      async let profileHydration: Void = ProfileMetadataHydrator.shared.hydrate(
        publicKeys: [publicKey],
        nostrData: nostrData,
        force: true
      )
      let ownedEvents = await ownedRecovery ?? []
      if let ownedProfile = ownedEvents
        .filter({ $0.kind == .setMetadata })
        .max(by: {
          if $0.createdAt.timestamp == $1.createdAt.timestamp { return $0.id < $1.id }
          return $0.createdAt.timestamp < $1.createdAt.timestamp
        })
      {
        _ = nostrData.persistPublishedProfileMetadata(ownedProfile)
      }
      let harvest = await relayHarvest
      _ = await profileHydration

      guard selectedIdentityPublicKeyHex?.lowercased() == publicKey else {
        isDiscoveringIdentity = false
        return
      }
      let storedEvents = PublishedRelayListStore.events(
        ownerPublicKey: publicKey,
        in: ModelContext(nostrData.modelContainer)
      )
      var eventsByID = Dictionary(
        storedEvents.map { ($0.eventID, $0) },
        uniquingKeysWith: { first, _ in first }
      )
      for event in harvest.events {
        eventsByID[event.eventID] = event
      }
      if let currentOutbox = PublishedRelayListPolicy.currentAd(
        in: Array(eventsByID.values),
        kind: PublishedRelayListPolicy.outboxKind
      ) {
        preparePublishedRelays(from: currentOutbox)
      } else {
        prepareRecommendedRelays()
      }
      isDiscoveringIdentity = false
    }
  }

  private func preparePublishedRelays(from event: PublishedRelayListEvent) {
    var candidatesByAddress: [String: WelcomeRelayCandidate] = [:]
    for tag in event.tags {
      let address = tag.url.absoluteString
      let existing = candidatesByAddress[address]
      candidatesByAddress[address] = WelcomeRelayCandidate(
        address: address,
        reads: existing?.reads == true || tag.role == .read,
        writes: existing?.writes == true || tag.role == .write,
        isDMInbox: false
      )
    }
    relayCandidates = candidatesByAddress.values.sorted { $0.address < $1.address }
    selectedRelayAddresses = Set(relayCandidates.map(\.address))
    foundPublishedRelayList = !relayCandidates.isEmpty
    if relayCandidates.isEmpty {
      prepareRecommendedRelays()
    }
  }

  private func prepareRecommendedRelays() {
    relayCandidates = officialRecommendedRelays.compactMap { recommendation in
      guard let url = PublishedRelayListPolicy.normalizedRelayURL(recommendation.address) else {
        return nil
      }
      return WelcomeRelayCandidate(
        address: url.absoluteString,
        reads: recommendation.posts,
        writes: recommendation.posts,
        isDMInbox: recommendation.directMessages
      )
    }
    let defaultRelay = relayCandidates.first { $0.reads || $0.writes } ?? relayCandidates.first
    selectedRelayAddresses = Set(defaultRelay.map { [$0.address] } ?? [])
    foundPublishedRelayList = false
    isDiscoveringIdentity = false
  }

  @MainActor
  private func loadOfficialRecommendedRelays() async {
    officialRecommendedRelays = await OfficialRecommendedRelayPolicy
      .fetchCurrentRecommendations()
    isLoadingOfficialRecommendations = false

    if didCompleteIdentitySelection && !foundPublishedRelayList && !isDiscoveringIdentity {
      prepareRecommendedRelays()
    }
  }

  private func finishWelcome() {
    guard let selectedIdentityKey else {
      // Relay-only recovery already has an active identity in KeyManager.
      dismiss()
      return
    }
    guard onStart(selectedIdentityKey, selectedInterests) else {
      identityErrorMessage = "This key could not be saved."
      return
    }
    onFinish()
    dismiss()
  }

  private func relayDisplayName(_ relay: String) -> String {
    URL(string: relay)?.host ?? relay
  }
}

enum WelcomeFlowMode: Hashable {
  case full
  case relayOnly
  case identityOnly

  var needsRelaySelection: Bool {
    switch self {
    case .full, .relayOnly:
      return true
    case .identityOnly:
      return false
    }
  }

  var needsIdentitySelection: Bool {
    switch self {
    case .full, .identityOnly:
      return true
    case .relayOnly:
      return false
    }
  }

  var showsInterestStep: Bool {
    self == .full
  }
}

private struct WelcomeRelayCandidate: Identifiable, Hashable {
  var id: String { address }
  let address: String
  let reads: Bool
  let writes: Bool
  let isDMInbox: Bool

  var nip65RoleLabel: String {
    switch (reads, writes) {
    case (true, true): return "Read & Write"
    case (true, false): return "Read"
    case (false, true): return "Write"
    case (false, false): return "Relay"
    }
  }

  var purposeLabel: String {
    switch (reads || writes, isDMInbox) {
    case (true, true): return "Posts · Direct Messages"
    case (true, false): return "Posts"
    case (false, true): return "Direct Messages"
    case (false, false): return "Relay"
    }
  }
}

private enum WelcomeRoute: Hashable {
  case interests
  case pendingIdentity
}

/// Starter topics: Welcome's interests and the first hashtags a watcher offers.
enum WelcomeInterest {
  static let defaultTags = [
    "btc",
    "cars",
    "technology",
    "music",
    "art",
    "sports",
  ]

  static func normalize(_ value: String) -> String {
    value
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
      .lowercased()
  }
}

struct WelcomeSheetSurface: View {
  var showsTopGlow = true

  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    ZStack(alignment: .top) {
      Rectangle()
        .fill(Color(uiColor: .systemBackground).opacity(colorScheme == .dark ? 0.66 : 0.58))

      Rectangle()
        .fill(.ultraThinMaterial)
        .opacity(0.18)

      if showsTopGlow {
        LinearGradient(
          colors: [.purple, .blue, .green, .yellow, .orange, .red],
          startPoint: .leading,
          endPoint: .trailing
        )
        .frame(height: 2)
        .blur(radius: 12)
        .opacity(colorScheme == .dark ? 0.78 : 0.58)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
      }
    }
  }
}

private struct WelcomePrimaryButtonStyle: ButtonStyle {
  let showsMulticolorShadow: Bool

  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.body.weight(.semibold))
      .foregroundStyle(
        isEnabled ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel)
      )
      .frame(maxWidth: .infinity, minHeight: 50)
      .padding(.horizontal, 4)
      .background {
        ZStack {
          if showsMulticolorShadow, isEnabled {
            LinearGradient(
              colors: [.purple, .blue, .green, .yellow, .orange, .red],
              startPoint: .leading,
              endPoint: .trailing
            )
            .clipShape(Capsule())
            .blur(radius: 10)
            .opacity(0.9)
            .accessibilityHidden(true)
          }

          Capsule()
            .fill(
              isEnabled
                ? Color(uiColor: .label)
                : Color(uiColor: .secondarySystemFill)
            )
        }
      }
      .contentShape(Capsule())
      .scaleEffect(configuration.isPressed ? 0.96 : 1)
      .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
  }
}

struct ALogoView: View {
  let drawProgress: CGFloat

  init(drawProgress: CGFloat = 1) {
    self.drawProgress = drawProgress
  }

  var body: some View {
    GeometryReader { geometry in
      let side = min(geometry.size.width, geometry.size.height)
      let strokeWidth = side / 5

      ALogoSegmentsShape(progress: drawProgress)
        .stroke(
          Color.primary,
          style: StrokeStyle(
            lineWidth: strokeWidth,
            lineCap: .butt,
            lineJoin: .miter
          )
        )
        .frame(width: side, height: side)
        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
    }
    .clipped()
    .aspectRatio(1, contentMode: .fit)
    .scaleEffect(x: 0.9, y: 1, anchor: .bottom)
    .rotation3DEffect(
      .degrees(10),
      axis: (x: 1, y: 0, z: 0),
      anchor: .bottom,
      perspective: 0.46
    )
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("a")
  }
}

struct AppLaunchCurtain: View {
  let isReady: Bool
  let onInitialPassCompleted: () -> Void
  let onFinished: () -> Void

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var passID = 0
  @State private var completedPassID: Int?
  @State private var didCompleteInitialPass = false
  @State private var isFinishing = false
  @State private var curtainOpacity: CGFloat = 1

  var body: some View {
    GeometryReader { geometry in
      let logoSide = min(geometry.size.width * 0.15, 60)

      ZStack {
        Color(uiColor: .systemBackground)

        Group {
          if reduceMotion {
            ALogoView()
          } else {
            ALogoSnakePass(passID: passID) { completedPassID in
              self.completedPassID = completedPassID
            }
            .id(passID)
          }
        }
        .frame(width: logoSide, height: logoSide)
      }
      .frame(width: geometry.size.width, height: geometry.size.height)
    }
    .ignoresSafeArea()
    .overlay(alignment: .bottom) {
      LogicOmnipresenceCredit()
        .padding(.bottom, 16)
        .safeAreaPadding(.bottom)
    }
    .opacity(curtainOpacity)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("a, from Logic Omnipresence")
    .onAppear {
      guard reduceMotion else { return }
      completeInitialPassIfNeeded()
      finishIfReady()
    }
    .onChange(of: completedPassID) { _, completedPassID in
      guard completedPassID != nil else { return }
      completeInitialPassIfNeeded()

      if isReady {
        finish()
      } else {
        passID += 1
      }
    }
    .onChange(of: isReady) { _, isReady in
      guard didCompleteInitialPass, isReady else { return }
      finish()
    }
  }

  private func completeInitialPassIfNeeded() {
    guard !didCompleteInitialPass else { return }
    didCompleteInitialPass = true
    onInitialPassCompleted()
  }

  private func finishIfReady() {
    guard isReady else { return }
    finish()
  }

  private func finish() {
    guard !isFinishing else { return }
    isFinishing = true

    withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.24), completionCriteria: .logicallyComplete) {
      curtainOpacity = 0
    } completion: {
      onFinished()
    }
  }
}

private struct LogicOmnipresenceCredit: View {
  var body: some View {
    VStack(spacing: 4) {
      Text("from")
        .foregroundStyle(.secondary)

      HStack(spacing: 6) {
        LogicOmnipresenceMark()
          .frame(width: 18, height: 18)
          .accessibilityHidden(true)

        Text("Logic Omnipresence")
          .foregroundStyle(.primary)
      }
    }
    .font(.footnote.weight(.medium))
  }
}

/// The brand circle: a radial gradient whose center sits off the lower left,
/// so the visible face runs from deep blue into cyan.
private struct LogicOmnipresenceMark: View {
  var body: some View {
    GeometryReader { geometry in
      let side = min(geometry.size.width, geometry.size.height)

      Circle()
        .fill(
          RadialGradient(
            stops: [
              .init(color: Color(red: 0, green: 46 / 255, blue: 142 / 255), location: 0),
              .init(color: Color(red: 0, green: 71 / 255, blue: 220 / 255), location: 0.519297),
              .init(color: Color(red: 0, green: 238 / 255, blue: 1), location: 1),
            ],
            center: UnitPoint(x: -88 / 486, y: 515 / 486),
            startRadius: 0,
            endRadius: 754.304 / 486 * side
          )
        )
    }
  }
}

struct ALogoSnakePass: View {
  static let fullyDrawnProgress: CGFloat = 0.35

  let passID: Int
  let initialProgress: CGFloat
  let onCompleted: (Int) -> Void

  @State private var progress: CGFloat

  init(
    passID: Int,
    initialProgress: CGFloat = 0,
    onCompleted: @escaping (Int) -> Void
  ) {
    let initialProgress = min(max(initialProgress, 0), 1)
    self.passID = passID
    self.initialProgress = initialProgress
    self.onCompleted = onCompleted
    _progress = State(initialValue: initialProgress)
  }

  var body: some View {
    GeometryReader { geometry in
      let side = min(geometry.size.width, geometry.size.height)
      let strokeWidth = side / 5

      ALogoSnakeShape(progress: progress)
        .stroke(
          Color.primary,
          style: StrokeStyle(
            lineWidth: strokeWidth,
            lineCap: .butt,
            lineJoin: .miter
          )
        )
        .frame(width: side, height: side)
        .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
    }
    .clipped()
    .aspectRatio(1, contentMode: .fit)
    .scaleEffect(x: 0.9, y: 1, anchor: .bottom)
    .rotation3DEffect(
      .degrees(10),
      axis: (x: 1, y: 0, z: 0),
      anchor: .bottom,
      perspective: 0.46
    )
    .onAppear {
      let remainingDuration = 0.92 * TimeInterval(1 - initialProgress)
      withAnimation(.linear(duration: remainingDuration), completionCriteria: .logicallyComplete) {
        progress = 1
      } completion: {
        onCompleted(passID)
      }
    }
    .accessibilityHidden(true)
  }
}

struct ALogoSnakeLoader: View {
  let startsFullyDrawn: Bool

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var passID = 0
  @State private var isFirstPass = true

  init(startsFullyDrawn: Bool = false) {
    self.startsFullyDrawn = startsFullyDrawn
  }

  var body: some View {
    Group {
      if reduceMotion {
        ALogoView()
      } else {
        ZStack {
          ALogoView()
            .opacity(0)

          ALogoSnakePass(
            passID: passID,
            initialProgress: startsFullyDrawn && isFirstPass
              ? ALogoSnakePass.fullyDrawnProgress
              : 0
          ) { completedPassID in
            guard completedPassID == passID else { return }
            isFirstPass = false
            passID += 1
          }
          .id(passID)
        }
      }
    }
    .accessibilityHidden(true)
  }
}

private struct ALogoSnakeShape: Shape {
  var progress: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func path(in rect: CGRect) -> Path {
    let headProgress = min(max(progress / 0.35, 0), 1)
    let tailProgress = min(max((progress - 0.65) / 0.35, 0), 1)
    var path = Path()
    var hasStartedPath = false

    for segment in ALogoGeometry.segments {
      let startProgress = segment.drawProgress(for: tailProgress)
      let endProgress = segment.drawProgress(for: headProgress)
      guard endProgress > startProgress else { continue }

      let startPoint = ALogoGeometry.point(segment.point(at: startProgress), in: rect)
      let endPoint = ALogoGeometry.point(segment.point(at: endProgress), in: rect)

      if hasStartedPath {
        path.addLine(to: startPoint)
      } else {
        path.move(to: startPoint)
        hasStartedPath = true
      }
      path.addLine(to: endPoint)
    }

    return path
  }
}

private enum ALogoGeometry {
  private static let sourceSize: CGFloat = 50
  static let segments = [
    ALogoSegment(
      start: CGPoint(x: 25, y: 20),
      end: CGPoint(x: 25, y: 45),
      progressRange: 0...0.14,
      easing: .easeOutCubic
    ),
    ALogoSegment(
      start: CGPoint(x: 25, y: 45),
      end: CGPoint(x: 5, y: 45),
      progressRange: 0.14...0.26,
      easing: .smoothStep
    ),
    ALogoSegment(
      start: CGPoint(x: 5, y: 45),
      end: CGPoint(x: 5, y: 5),
      progressRange: 0.26...0.50,
      easing: .easeInOutCubic
    ),
    ALogoSegment(
      start: CGPoint(x: 5, y: 5),
      end: CGPoint(x: 45, y: 5),
      progressRange: 0.50...0.74,
      easing: .smootherStep
    ),
    ALogoSegment(
      start: CGPoint(x: 45, y: 5),
      end: CGPoint(x: 45, y: 50),
      progressRange: 0.74...1,
      easing: .easeInCubic
    ),
  ]

  static func point(_ sourcePoint: CGPoint, in rect: CGRect) -> CGPoint {
    CGPoint(
      x: rect.minX + (sourcePoint.x / sourceSize) * rect.width,
      y: rect.minY + (sourcePoint.y / sourceSize) * rect.height
    )
  }
}

private struct ALogoSegmentsShape: Shape {
  var progress: CGFloat

  var animatableData: CGFloat {
    get { progress }
    set { progress = newValue }
  }

  func path(in rect: CGRect) -> Path {
    var path = Path()
    guard let firstSegment = ALogoGeometry.segments.first else { return path }

    path.move(to: ALogoGeometry.point(firstSegment.start, in: rect))

    for segment in ALogoGeometry.segments {
      let segmentProgress = segment.drawProgress(for: progress)
      guard segmentProgress > 0 else { break }

      let sourcePoint = CGPoint(
        x: segment.start.x + (segment.end.x - segment.start.x) * segmentProgress,
        y: segment.start.y + (segment.end.y - segment.start.y) * segmentProgress
      )
      path.addLine(to: ALogoGeometry.point(sourcePoint, in: rect))

      guard segmentProgress >= 1 else { break }
    }

    return path
  }
}

private struct ALogoSegment {
  let start: CGPoint
  let end: CGPoint
  let progressRange: ClosedRange<CGFloat>
  let easing: ALogoEasing

  func point(at progress: CGFloat) -> CGPoint {
    CGPoint(
      x: start.x + (end.x - start.x) * progress,
      y: start.y + (end.y - start.y) * progress
    )
  }

  func drawProgress(for overallProgress: CGFloat) -> CGFloat {
    let duration = progressRange.upperBound - progressRange.lowerBound
    guard duration > 0 else { return overallProgress >= progressRange.upperBound ? 1 : 0 }

    let localProgress = min(
      max((overallProgress - progressRange.lowerBound) / duration, 0),
      1
    )
    return easing.value(at: localProgress)
  }
}

private enum ALogoEasing {
  case easeOutCubic
  case smoothStep
  case easeInOutCubic
  case smootherStep
  case easeInCubic

  func value(at progress: CGFloat) -> CGFloat {
    switch self {
    case .easeOutCubic:
      let inverse = 1 - progress
      return 1 - inverse * inverse * inverse
    case .smoothStep:
      return progress * progress * (3 - 2 * progress)
    case .easeInOutCubic:
      if progress < 0.5 {
        return 4 * progress * progress * progress
      }
      let inverse = -2 * progress + 2
      return 1 - inverse * inverse * inverse / 2
    case .smootherStep:
      return progress * progress * progress * (progress * (progress * 6 - 15) + 10)
    case .easeInCubic:
      return progress * progress * progress
    }
  }
}

struct WelcomeView_Previews: PreviewProvider {
  static var previews: some View {
    Group {
      AppLaunchCurtain(
        isReady: true,
        onInitialPassCompleted: {},
        onFinished: {}
      )
        .previewDisplayName("App Launch")

      ZStack {
        Color(uiColor: .systemGroupedBackground)
          .ignoresSafeArea()
        WelcomeView(
          mode: .full,
          relayInterestSuggestions: ["nostr", "design", "swift"],
          onConfirmRelays: { _ in true },
          onInterestsChange: { _ in },
          onStart: { _, _ in true },
          onFinish: {}
        )
        .environmentObject(KeyManager())
      }
      .previewDisplayName("Welcome")
    }
  }
}
