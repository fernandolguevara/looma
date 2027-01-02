// a

import PhotosUI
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
  @Environment(\.modelContext) private var modelContext
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @Query private var userProfiles: [RUserProfile]
  @State private var path: [WelcomeRoute] = []
  @State private var customRelay = ""
  @State private var selectedInterests = Set<String>()
  @State private var relayErrorMessage: String?
  @State private var identityMode: KeyCreationMode = .generate
  @State private var displayName = ""
  @State private var avatarPickerItem: PhotosPickerItem?
  @State private var avatarAttachment: ComposerAttachment?
  @State private var avatarPreview: UIImage?
  @State private var isImportingAvatar = false
  @State private var showsKeyDetails = false
  @State private var importKey = ""
  @State private var showsImportedKey = false
  @State private var identityErrorMessage: String?
  @State private var didCompleteRelaySelection: Bool
  @State private var didCompleteIdentitySelection: Bool
  @State private var confirmedIdentityKey: String?
  @State private var relayCandidates: [WelcomeRelayCandidate] = []
  @State private var officialRecommendedRelays: [OfficialRecommendedRelay] = []
  @State private var selectedRelayAddresses = Set<String>()
  @State private var showsRelayOptions = false
  @State private var isDiscoveringIdentity = false
  @State private var isLoadingOfficialRecommendations = true
  @State private var isConfirmingRelays = false
  @State private var relayConfirmStatus: String?
  @State private var foundPublishedRelayList = false
  @State private var discoveredRelayInterests: [String]
  @State private var followCandidates: [FollowSuggestionItem] = []
  @State private var selectedFollowPublicKeys = Set<String>()
  @State private var didSeedFollowSelection = false
  @State private var isPublishingFollows = false
  @State private var followErrorMessage: String?
  @State private var didScheduleProfilePublish = false
  @FocusState private var customRelayFieldIsFocused: Bool
  @FocusState private var importFieldIsFocused: Bool
  @FocusState private var displayNameFieldIsFocused: Bool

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
    .onChange(of: avatarPickerItem) { _, item in
      guard let item else { return }
      Task { await importAvatar(item) }
    }
    .sheet(isPresented: $showsKeyDetails) {
      keyDetailsSheet
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
    .task {
      await loadOfficialRecommendedRelays()
      await loadFollowSuggestions()
      if mode == .relayOnly {
        confirmedIdentityKey = keyManager.normalizedKey(keyManager.selectedKey)
        discoverImportedIdentity()
      }
    }
  }

  private var relaySelectionView: some View {
    List {
      Section {
        relaySummaryRow
      } header: {
        Text(foundPublishedRelayList ? "Published Relays" : "Suggested Relays")
      } footer: {
        Text(
          foundPublishedRelayList
            ? "Relays are independent servers that store your posts and deliver posts from the people you follow. These come from this identity's published relay list (NIP-65). Confirm the ones this device should connect to."
            : "Relays are independent servers that store your posts and deliver posts from the people you follow. Your device connects to them directly. Each one you connect to can keep a copy of what you publish and may increase battery and data use, so connect only to the ones you want."
        )
      }
      .listRowBackground(Color(.secondarySystemGroupedBackground))

      Section {
        DisclosureGroup(isExpanded: $showsRelayOptions) {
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
        } label: {
          HStack {
            Text(foundPublishedRelayList ? "Published Relays" : "Customize Relays")
              .foregroundStyle(.primary)
            Spacer()
            Text(relayOptionsSummaryLabel)
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
        }
      }
      .listRowBackground(Color(.secondarySystemGroupedBackground))

      if showsRelayOptions {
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
      }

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
          ? (relayConfirmStatus ?? "Connecting to relays…")
          : (foundPublishedRelayList ? "Use These Relays" : "Continue"),
        isEnabled: hasRelaySelection && !isConfirmingRelays,
        showsMulticolorShadow: true,
        isShimmering: isConfirmingRelays
      ) {
        confirmSelectedRelays()
      }
      .padding(.horizontal)
      .padding(.vertical, 10)
      .background {
        WelcomeSheetSurface(showsTopGlow: false)
      }
    }
    .onChange(of: customRelay) { _, _ in
      relayErrorMessage = nil
    }
    .onChange(of: showsRelayOptions) { _, isExpanded in
      if !isExpanded {
        customRelayFieldIsFocused = false
      } else {
        RelayMetadataStore.shared.loadIfNeeded(addresses: displayedRelayCandidates.map(\.address))
      }
    }
  }

  @ViewBuilder
  private var relaySummaryRow: some View {
    if isLoadingOfficialRecommendations && !foundPublishedRelayList && relayCandidates.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        Text("Preparing recommended relays…")
          .font(.body.weight(.semibold))
          .foregroundStyle(.primary)
          .skeletonShimmer()
        Text("Choosing default relays so you can get started right away.")
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.vertical, 4)
    } else {
      let selectedCount = activeSelectedRelayAddresses.count
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: hasRelaySelection ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
          .font(.title3)
          .foregroundStyle(hasRelaySelection ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
          .frame(width: 24)
          .padding(.top, 2)

        VStack(alignment: .leading, spacing: 4) {
          Text(relaySummaryTitle(selectedCount: selectedCount))
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)

          Text(relaySummaryMessage)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .padding(.vertical, 4)
    }
  }

  private var activeSelectedRelayAddresses: Set<String> {
    var addresses = Set(
      displayedRelayCandidates
        .map(\.address)
        .filter { selectedRelayAddresses.contains($0) }
    )
    for customURL in PublishedRelayListPolicy.normalizedRelayURLs(from: customRelay) {
      addresses.insert(customURL.absoluteString)
    }
    return addresses
  }

  private var relayOptionsSummaryLabel: String {
    if isLoadingOfficialRecommendations && !foundPublishedRelayList && relayCandidates.isEmpty {
      return "Loading…"
    }
    let count = activeSelectedRelayAddresses.count
    return "\(count) selected"
  }

  private func relaySummaryTitle(selectedCount: Int) -> String {
    guard hasRelaySelection else {
      return activeSelectedRelayAddresses.isEmpty ? "No Relays Selected" : "Choose a Relay for Posts"
    }
    if foundPublishedRelayList {
      return selectedCount == 1 ? "1 Published Relay Ready" : "\(selectedCount) Published Relays Ready"
    }
    return selectedCount == 1 ? "1 Relay Ready" : "\(selectedCount) Relays Ready"
  }

  private var relaySummaryMessage: String {
    guard hasRelaySelection else {
      return foundPublishedRelayList
        ? "Expand Published Relays below to turn on at least one relay or enter a custom address."
        : "Expand Customize Relays below to choose from the recommended list or add a custom relay address."
    }
    if foundPublishedRelayList {
      return "Your identity's relays are already selected. Tap Use These Relays below to continue, or expand Published Relays to review them or add a custom address."
    }
    return "Recommended relays are already selected so you can start right away. Tap Continue below to accept them, or expand Customize Relays if you want to pick different ones or add your own."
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
    let metadata = RelayMetadataStore.shared.snapshot(for: relay.address)
    let displayName = metadata?.document?.trimmedName ?? relayDisplayName(relay.address)

    return HStack(spacing: 12) {
      RelayIconView(iconURL: metadata?.document?.iconURL, size: 32)

      VStack(alignment: .leading, spacing: 2) {
        Text(displayName)
          .foregroundStyle(.primary)
          .lineLimit(1)
        Text(relay.address)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
        HStack(spacing: 5) {
          Text(foundPublishedRelayList ? relay.nip65RoleLabel : relay.purposeLabel)
          if let ms = metadata?.latencyMilliseconds {
            Text("·")
            Circle()
              .fill(ms < 800 ? Color.green : Color.orange)
              .frame(width: 6, height: 6)
            Text("\(ms) ms")
              .monospacedDigit()
          } else if RelayMetadataStore.shared.isLoading(relay.address) {
            Text("·")
            Text("Pinging…")
              .skeletonShimmer()
          }
        }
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
        Text("Topics")
      } footer: {
        Text("Choose a few topics to shape your feed.")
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

      if keyManager.selectedPrivateKeyHex != nil, !followCandidates.isEmpty {
        Section {
          ForEach(followCandidates) { account in
            let isSelected = selectedFollowPublicKeys.contains(account.publicKey)
            Button {
              toggleFollowSelection(account.publicKey)
            } label: {
              HStack(spacing: 12) {
                AvatarView(
                  publicKey: account.publicKey,
                  url: account.pictureURL,
                  size: 40
                )

                VStack(alignment: .leading, spacing: 2) {
                  Text(account.displayName)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                  if let subtitle = account.subtitle {
                    Text(subtitle)
                      .font(.caption)
                      .foregroundStyle(.secondary)
                      .lineLimit(1)
                  }
                }

                Spacer(minLength: 8)

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                  .font(.title3)
                  .foregroundStyle(isSelected ? Color.primary : Color(.tertiaryLabel))
              }
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
          }
        } header: {
          HStack {
            Text("Suggested People")
            Spacer()
            Button(allFollowSuggestionsSelected ? "Unselect all" : "Select all") {
              toggleAllFollowSuggestions()
            }
            .font(.subheadline.weight(.semibold))
            .textCase(nil)
            .foregroundStyle(.primary)
          }
        } footer: {
          if let followErrorMessage {
            Text(followErrorMessage)
              .foregroundStyle(.secondary)
          }
        }
      }
    }
    .disabled(isPublishingFollows)
    .navigationTitle("Personalize")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("Skip") {
          selectedInterests.removeAll()
          selectedFollowPublicKeys.removeAll()
          onInterestsChange([])
          finishWelcome()
        }
        .foregroundStyle(.secondary)
        .disabled(isPublishingFollows)
      }
    }
    .safeAreaInset(edge: .bottom) {
      VStack(spacing: 8) {
        if followErrorMessage != nil, !isPublishingFollows {
          Button("Continue Without Following", action: finishWelcome)
            .buttonStyle(.inlineAction)
        }
        bottomAction(
          title: isPublishingFollows ? "Updating follows…" : personalizeActionTitle,
          isEnabled: !isPublishingFollows,
          showsMulticolorShadow: true,
          isShimmering: isPublishingFollows
        ) {
          followSelectedPeopleAndFinish()
        }
      }
      .padding(.horizontal)
      .padding(.vertical, 10)
      .background {
        WelcomeSheetSurface(showsTopGlow: false)
      }
    }
    .sensoryFeedback(.selection, trigger: selectedFollowPublicKeys)
    .task(id: keyManager.selectedPublicKeyHex) {
      await loadFollowSuggestions()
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
    GlassEffectContainer(spacing: 8) {
      WrappingHStack(horizontalSpacing: 8, verticalSpacing: 8) {
        ForEach(tags, id: \.self) { tag in
          interestPill(tag)
        }
      }
    }
    .animation(.snappy(duration: 0.22), value: selectedInterests)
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
          .font(.subheadline.weight(.semibold))

        if isSelected {
          Image(systemName: "checkmark")
            .font(.caption.weight(.bold))
        }
      }
      .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
      .fixedSize()
      .padding(.horizontal, 14)
      .padding(.vertical, 6)
      .frame(minHeight: 36)
      .glassEffect(
        isSelected ? .regular.tint(.primary).interactive() : .regular.interactive(),
        in: .capsule
      )
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  /// One stage for both modes: the avatar keeps its place in the view tree
  /// when the mode changes, so its 3D scene is not torn down and rebuilt.
  private var pendingIdentityView: some View {
    ScrollView {
      VStack(spacing: 18) {
        ZStack(alignment: .bottomTrailing) {
          pendingIdentityAvatar
            .frame(width: 60, height: 60)
            .contentShape(Circle())
            .onTapGesture {
              guard identityMode == .generate else { return }
              if let previous = avatarAttachment {
                ComposerAttachmentFileStore.remove(previous.sourceURL)
                avatarAttachment = nil
                avatarPreview = nil
              }
              rotatePendingKey()
            }
            .accessibilityAddTraits(identityMode == .generate ? .isButton : [])
            .accessibilityLabel(identityMode == .generate ? "Generate Another Identity" : "Identity Avatar")

          if identityMode == .generate {
            PhotosPicker(selection: $avatarPickerItem, matching: .images) {
              Image(systemName: isImportingAvatar ? "ellipsis" : "camera.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(.systemBackground))
                .frame(width: 22, height: 22)
                .background(Color(.label), in: Circle())
                .overlay {
                  Circle()
                    .strokeBorder(Color(.systemBackground), lineWidth: 1.5)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Choose Profile Photo")
          }
        }
        .sensoryFeedback(.selection, trigger: generatedPublicKey)

        VStack(spacing: 6) {
          Text(identityMode == .generate ? "Create your profile" : "Sign in with your key")
            .font(.title3.weight(.bold))
            .foregroundStyle(.primary)

          Text(
            identityMode == .generate
              ? "Add a name and photo, or jump straight in."
              : "Paste your nsec to post, or npub to browse read-only."
          )
          .font(.subheadline)
          .foregroundStyle(.secondary)
          .multilineTextAlignment(.center)
        }

        if identityMode == .generate {
          VStack(spacing: 12) {
            HStack(spacing: 8) {
              TextField("Display name (optional)", text: $displayName)
                .textInputAutocapitalization(.words)
                .submitLabel(.done)
                .focused($displayNameFieldIsFocused)

              if !displayName.isEmpty {
                Button {
                  displayName = ""
                } label: {
                  Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Name")
              }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .background(
              Color(.secondarySystemBackground),
              in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )

            Button {
              showsKeyDetails = true
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "key")
                  .font(.caption.weight(.semibold))
                Text("Public ID · What is this?")
                  .font(.footnote.weight(.medium))
              }
              .foregroundStyle(.secondary)
              .padding(.horizontal, 12)
              .padding(.vertical, 6)
              .background(
                Color(.secondarySystemFill).opacity(0.6),
                in: Capsule()
              )
            }
            .buttonStyle(.plain)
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
          .padding(.horizontal, 14)
          .frame(minHeight: 48)
          .background(
            Color(.secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
          )
        }
      }
      .padding(.top, 20)
      .padding(.horizontal)
      .padding(.bottom, 16)
    }
    .scrollDismissesKeyboard(.interactively)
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
      VStack(spacing: 10) {
        if identityMode == .generate {
          Button {
            identityMode = .importExisting
          } label: {
            Text("Use Existing Key")
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .frame(maxWidth: .infinity, minHeight: 40)
          }
          .buttonStyle(.plain)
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
      if mode == .importExisting {
        displayNameFieldIsFocused = false
      }
    }
    .onChange(of: importKey) { _, _ in
      identityErrorMessage = nil
    }
  }

  private var keyDetailsSheet: some View {
    NavigationStack {
      List {
        Section {
          VStack(alignment: .leading, spacing: 4) {
            Text("Your Public ID")
              .font(.subheadline.weight(.semibold))
            Text(generatedPublicKey)
              .font(.system(.caption, design: .monospaced))
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }
          .padding(.vertical, 4)

          Button {
            UIPasteboard.general.string = generatedPublicKey
          } label: {
            Label("Copy Public ID", systemImage: "doc.on.doc")
          }

          Button {
            rotatePendingKey()
          } label: {
            Label("Generate Another Identity", systemImage: "arrow.clockwise")
          }
        } footer: {
          Text(
            "Your Nostr identity is a cryptographic key pair stored in your device's Keychain. Your public ID (npub) lets people find you; your private key stays on your device and signs your posts."
          )
        }
      }
      .navigationTitle("Your Nostr Key")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Done") {
            showsKeyDetails = false
          }
          .fontWeight(.semibold)
        }
      }
    }
  }

  private var discoveringIdentityView: some View {
    VStack(spacing: 12) {
      Text("Restoring identity…")
        .font(.title3.weight(.semibold))
        .skeletonShimmer()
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
    if identityMode == .generate, let avatarPreview {
      Image(uiImage: avatarPreview)
        .resizable()
        .scaledToFill()
        .frame(width: 60, height: 60)
        .clipShape(Circle())
    } else if identityMode == .importExisting,
       let publicKey = selectedIdentityPublicKeyHex,
       let url = selectedIdentityProfile?.avatarUrl {
      AvatarView(publicKey: publicKey, url: url, size: 60)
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
    isShimmering: Bool = false,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Text(title)
        .frame(maxWidth: .infinity)
        .skeletonShimmer(isActive: isShimmering)
    }
    .buttonStyle(
      WelcomePrimaryButtonStyle(
        showsMulticolorShadow: showsMulticolorShadow,
        isShimmering: isShimmering
      )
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
    relayConfirmStatus = foundPublishedRelayList ? "Connecting to your relays…" : "Saving relays…"
    Task { @MainActor in
      guard await onConfirmRelays(roles) else {
        relayErrorMessage = "Your relays were saved, but NIP-65 could not be published. Try again."
        isConfirmingRelays = false
        relayConfirmStatus = nil
        return
      }

      isConfirmingRelays = false
      relayConfirmStatus = nil
      didCompleteRelaySelection = true
      publishProfileInBackgroundIfNeeded(to: activeURLs)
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

  private var allFollowSuggestionsSelected: Bool {
    !followCandidates.isEmpty
      && followCandidates.allSatisfy { selectedFollowPublicKeys.contains($0.publicKey) }
  }

  private var personalizeActionTitle: String {
    let count = keyManager.selectedPrivateKeyHex == nil ? 0 : selectedFollowPublicKeys.count
    if count == 0 { return "Start Exploring" }
    if count == followCandidates.count, count > 1 { return "Follow all (\(count)) & Start" }
    return "Follow (\(count)) & Start"
  }

  private func toggleFollowSelection(_ publicKey: String) {
    if selectedFollowPublicKeys.contains(publicKey) {
      selectedFollowPublicKeys.remove(publicKey)
    } else {
      selectedFollowPublicKeys.insert(publicKey)
    }
  }

  private func toggleAllFollowSuggestions() {
    if allFollowSuggestionsSelected {
      selectedFollowPublicKeys.removeAll()
    } else {
      selectedFollowPublicKeys = Set(followCandidates.map(\.publicKey))
    }
  }

  @MainActor
  private func loadFollowSuggestions() async {
    let activeKey = selectedIdentityPublicKeyHex?.lowercased()
    var items: [FollowSuggestionItem] = []
    var seen = Set<String>()

    let profilesByKey = Dictionary(
      uniqueKeysWithValues: userProfiles.map { ($0.publicKey.lowercased(), $0) }
    )

    for account in ProfileSearchController.recommendedAccounts {
      let key = account.publicKey.lowercased()
      guard key != activeKey, !contentSafety.isBlocked(key), seen.insert(key).inserted else { continue }
      let stored = profilesByKey[key]
      items.append(
        FollowSuggestionItem(
          publicKey: key,
          displayName: stored?.name.isValidName() == true ? (stored?.name ?? account.fallbackName) : account.fallbackName,
          subtitle: stored?.nip05.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? stored?.about.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
          pictureURL: stored?.avatarUrl
        )
      )
    }

    let ranked = await ProfileSearchController.suggestedProfiles(
      in: modelContext.container,
      activePublicKey: activeKey
    )
    guard !Task.isCancelled, activeKey == selectedIdentityPublicKeyHex?.lowercased() else { return }
    for result in ranked where items.count < 12 {
      let key = result.publicKey.lowercased()
      guard key != activeKey, !contentSafety.isBlocked(key), seen.insert(key).inserted else { continue }
      let profile = result.profile
      items.append(
        FollowSuggestionItem(
          publicKey: key,
          displayName: profile?.name.isValidName() == true
            ? (profile?.name ?? (bech32_pubkey(key) ?? key).accordionString(index: 10))
            : (bech32_pubkey(key) ?? key).accordionString(index: 10),
          subtitle: profile?.nip05.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? profile?.about.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
          pictureURL: profile?.picture.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            .flatMap(URL.init(string:))
        )
      )
    }

    followCandidates = items
    if !didSeedFollowSelection {
      // Pre-select curated recommended accounts; leave extra discovered profiles unchecked.
      let recommendedKeys = Set(
        ProfileSearchController.recommendedAccounts.map { $0.publicKey.lowercased() }
      )
      selectedFollowPublicKeys = Set(
        items.map(\.publicKey).filter { recommendedKeys.contains($0) }
      )
      didSeedFollowSelection = true
    }

    let keysToHydrate = items.map(\.publicKey)
    guard !keysToHydrate.isEmpty else { return }
    ProfileMetadataHydrator.shared.requestMissingProfiles(
      publicKeys: keysToHydrate,
      nostrData: nostrData,
      allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
    )
  }

  private func followSelectedPeopleAndFinish() {
    guard !isPublishingFollows else { return }
    followErrorMessage = nil
    let targets = selectedFollowPublicKeys
    guard !targets.isEmpty, keyManager.selectedPrivateKeyHex != nil else {
      finishWelcome()
      return
    }
    guard let ownerPublicKey = selectedIdentityPublicKeyHex?.lowercased(),
      keyManager.selectedPublicKeyHex == ownerPublicKey
    else {
      followErrorMessage = "The selected account changed. Return to your account and try again."
      return
    }
    let relayURLs = nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    guard !relayURLs.isEmpty else {
      followErrorMessage = FollowListMutationError.noRelays.localizedDescription
      return
    }

    isPublishingFollows = true
    Task { @MainActor in
      defer { isPublishingFollows = false }
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .follow),
        keyManager.selectedPublicKeyHex == ownerPublicKey,
        privkey_to_pubkey(privkey: privateKeyHex) == ownerPublicKey
      else {
        followErrorMessage = "Couldn’t authorize these follows. Try again or continue without following."
        return
      }
      var failures: [String: String] = [:]
      await withTaskGroup(of: (String, String?).self) { group in
        for target in targets where target != ownerPublicKey {
          group.addTask {
            do {
              _ = try await NIP02FollowListCoordinator.shared.mutate(
                ownerPublicKey: ownerPublicKey,
                targetPublicKey: target,
                shouldFollow: true,
                privateKeyHex: privateKeyHex,
                relayURLs: relayURLs,
                acceptsIncompleteRead: false,
                modelContainer: nostrData.modelContainer,
                contentSafety: contentSafety
              )
              return (target, nil)
            } catch {
              return (target, error.localizedDescription)
            }
          }
        }
        for await (target, error) in group {
          failures[target] = error
        }
      }
      guard keyManager.selectedPublicKeyHex == ownerPublicKey else {
        followErrorMessage = "The selected account changed. Return to your account and try again."
        return
      }
      guard failures.isEmpty else {
        selectedFollowPublicKeys = Set(failures.keys)
        let messages = Set(failures.values)
        followErrorMessage = messages.count == 1 ? messages.first : "Some follows couldn’t be saved. Try again."
        return
      }
      finishWelcome()
    }
  }

  @MainActor
  private func importAvatar(_ item: PhotosPickerItem) async {
    isImportingAvatar = true
    defer {
      isImportingAvatar = false
      avatarPickerItem = nil
    }

    do {
      guard let transferredFile = try await item.loadTransferable(type: ComposerTransferredFile.self)
      else { return }
      let suggestedType = item.supportedContentTypes.first { $0.conforms(to: .image) }
      let result = try await Task.detached(priority: .userInitiated) {
        let attachment = try ComposerAttachment(
          sourceURL: transferredFile.url,
          suggestedContentType: suggestedType
        )
        let preview = ProfileImageSlot.photo.previewPixelSize.flatMap {
          ProfileImagePreview.decode(contentsOf: transferredFile.url, maximumPixelSize: $0)
        }
        return (attachment, preview)
      }.value

      guard result.0.kind == .image else {
        ComposerAttachmentFileStore.remove(result.0.sourceURL)
        return
      }
      if let previous = avatarAttachment {
        ComposerAttachmentFileStore.remove(previous.sourceURL)
      }
      avatarAttachment = result.0
      avatarPreview = result.1
    } catch {
      // Keep onboarding non-blocking if photo import fails.
    }
  }

  private func publishProfileInBackgroundIfNeeded(to relayURLs: [URL]) {
    guard !didScheduleProfilePublish, identityMode == .generate else { return }
    let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty || avatarAttachment != nil else { return }
    guard !relayURLs.isEmpty else { return }

    didScheduleProfilePublish = true
    let attachment = avatarAttachment
    let keyManager = keyManager
    let contentSafety = contentSafety

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .editProfile) else { return }

      var pictureURLString = ""
      if let attachment, let provider = FileCloudProviderStore.shared.selectedProvider,
        MediaUploadPolicy.supports(.image, provider: provider)
      {
        if let prepared = try? await ComposerAttachmentProcessor.prepare(
          attachment,
          fullQuality: false,
          maximumByteCount: ProfileImageSlot.photo.maximumByteCount,
          optimizedImageLongEdge: ProfileImageSlot.photo.optimizedLongEdge
        ) {
          defer {
            if let disposableURL = prepared.disposableURL {
              ComposerAttachmentFileStore.remove(disposableURL)
            }
          }
          if let uploaded = try? await FileCloudUploader.upload(
            prepared.uploadFile,
            using: provider,
            privateKeyHex: privateKeyHex
          ) {
            pictureURLString = uploaded.url.absoluteString
          }
        }
      }

      guard !trimmedName.isEmpty || !pictureURLString.isEmpty else { return }
      let draft = NIP01.profileMetadata(
        name: trimmedName,
        about: "",
        picture: pictureURLString,
        banner: "",
        nip05: "",
        lud06: "",
        lud16: ""
      )
      guard let profileEvent = try? PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
      else { return }

      await OwnedIdentityEventStore.shared.enqueue(profileEvent.event)
      for relayURL in relayURLs {
        profileEvent.sendToNostr(relayUrl: relayURL, contentSafety: contentSafety) { _ in }
      }
    }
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
    selectedRelayAddresses = WelcomeRelaySelectionPolicy.defaultSelectedAddresses(
      from: relayCandidates
    )
    foundPublishedRelayList = false
    isDiscoveringIdentity = false
    if !isLoadingOfficialRecommendations && relayCandidates.isEmpty {
      showsRelayOptions = true
    }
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
    publishProfileInBackgroundIfNeeded(
      to: nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
    )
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

enum WelcomeRelaySelectionPolicy {
  static let defaultRecommendedSelectionCount = 2

  /// Pre-selects the first two recommended relays while ensuring at least one
  /// selected relay can handle posts when any candidate supports them.
  static func defaultSelectedAddresses(from candidates: [WelcomeRelayCandidate]) -> Set<String> {
    var selected = Array(candidates.prefix(defaultRecommendedSelectionCount))
    if !selected.contains(where: { $0.reads || $0.writes }),
      let postCandidate = candidates.first(where: { $0.reads || $0.writes })
    {
      selected.append(postCandidate)
    }
    return Set(selected.map(\.address))
  }
}

struct WelcomeRelayCandidate: Identifiable, Hashable {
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

private struct FollowSuggestionItem: Identifiable, Hashable {
  var id: String { publicKey }
  let publicKey: String
  let displayName: String
  let subtitle: String?
  let pictureURL: URL?
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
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
  var isShimmering = false

  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    let isActiveAppearance = isEnabled || isShimmering
    configuration.label
      .font(.body.weight(.semibold))
      .foregroundStyle(
        isShimmering
          ? Color(uiColor: .label)
          : (isActiveAppearance ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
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
              isShimmering
                ? Color(uiColor: .secondarySystemFill)
                : (isEnabled ? Color(uiColor: .label) : Color(uiColor: .secondarySystemFill))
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
        .environmentObject(NostrData.shared)
        .environmentObject(ContentSafetyStore())
      }
      .previewDisplayName("Welcome")
    }
  }
}
