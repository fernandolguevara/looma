// a

import Kingfisher
import SDWebImageSwiftUI
import SwiftData
import SwiftUI

// MARK: - Settings View

struct SettingsView: View {

  // MARK: - Properties

  /// Main coordinator observable class with app storaged properties
  @EnvironmentObject var coordinator: Coordinator
  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject private var moderation: ModerationStore
  @EnvironmentObject private var keyManager: KeyManager

  @State private var playNotificationSounds = false

  @State private var sendReadReceipts = false
  @State private var isClearingImageCache = false
  @State private var isWipingLocalData = false
  @State private var showWipeDataConfirmation = false
  @ObservedObject private var fileCloudProviders = FileCloudProviderStore.shared

  var body: some View {
    List {

      Section {
        SelectedSettingsAccountRow()
      } header: {
        Text("Account")
      }

      // Accessibility selection
      Section(header: Text("App Font Size")) {
        VStack {

          HStack {
            Text("aA")
              .font(.system(size: 14))
            Slider(
              value: selectedFontSizeBinding,
              in: 0...CGFloat(Coordinator.FontSize.allCases.count - 1),
              step: 1
            )
            Text("aA")
              .font(.system(size: 26))
          }
        }
      }

      // Saturation section
      Section(header: Text("Saturation")) {
        Slider(value: saturationBinding, in: 0.00...0.99, step: 0.01)
      }

      // Appearance section
      Section(header: Text("Appearance")) {

        Picker("Select a theme", selection: themeModeBinding) {
          Text("Auto").tag(0)
          Text("Light").tag(1)
          Text("Dark").tag(2)
        }
        .pickerStyle(SegmentedPickerStyle())

        accentColorSelector
      }

      Section(
        footer: Text("Posts in feeds and on profiles show the author above the text and use the full width of the screen.")
      ) {
        Toggle("Full-Width Posts", isOn: $coordinator.fullWidthFeedPosts)
      }

      // Notifications section
      Section(header: Text("Notifications")) {

        settingsMenu(
          title: "Notify Me About",
          selectedTitle: notifyMeAboutTitle,
          options: [
            (0, "Messages"),
            (1, "Mentions"),
            (2, "Anything"),
          ],
          selection: notifyMeAboutBinding
        )

        Toggle("Play notification sounds", isOn: $playNotificationSounds)

        Toggle("Send read receipts", isOn: $sendReadReceipts)

      }

      Section(header: Text("Safety")) {
        if moderation.client.configuration.isConfigured {
          NavigationLink(value: AppNavigation.Route.moderationAccount) {
            Label("Safety & Appeals", systemImage: "checkmark.shield")
          }
          if moderation.role != nil {
            NavigationLink(value: AppNavigation.Route.moderation) {
              Label("Moderation", systemImage: "person.badge.shield.checkmark")
            }
          }
        }
        if let reportURL = AppSafetyContact.reportURL() {
          Link(destination: reportURL) {
            Label("Contact Safety Support", systemImage: "envelope")
          }
        }

        NavigationLink(value: AppNavigation.Route.safety) {
          Label("Blocked & Hidden", systemImage: "hand.raised")
        }
      }

      if keyManager.selectedPublicKeyHex != nil {
        Section {
          NavigationLink(value: AppNavigation.Route.signingActionSettings) {
            Label("Advanced", systemImage: "gearshape.2")
          }
        } footer: {
          Text("Advanced settings apply only to the selected account.")
        }
      }

      Section(header: Text("About")) {
        NavigationLink(value: AppNavigation.Route.aboutAndLegal) {
          Label("About & Legal", systemImage: "info.circle")
        }
      }

      Section(
        header: Text("Sensitive Content"),
        footer: Text("Hide posts marked with general warnings, such as spoilers, strong language, non-graphic violence, or distressing themes. NSFW content and unrecognized warnings remain hidden regardless of this setting. Nudity, explicit sexual content, and graphic violence are not permitted in a.")
      ) {
        Toggle("Hide posts with general content warnings", isOn: $coordinator.hideGeneralContentWarnings)
      }

      // Storage section
      Section(
        header: Text("Media Safety"),
        footer: Text("Ask First keeps attachments from downloading until you load them. Hidden sensitive content is never downloaded. Autoplay starts videos muted. Only one video plays at a time.")
      ) {
        settingsMenu(
          title: "Load Attachments",
          selectedTitle: coordinator.attachmentLoadingModeTitle,
          options: [
            (Coordinator.AttachmentLoadingMode.askFirst.rawValue, Coordinator.AttachmentLoadingMode.askFirst.title),
            (
              Coordinator.AttachmentLoadingMode.automatically.rawValue,
              Coordinator.AttachmentLoadingMode.automatically.title
            ),
          ],
          selection: attachmentLoadingModeBinding
        )

        Toggle("Always blur loaded media", isOn: $coordinator.blurredImages)
        Toggle("Autoplay videos", isOn: autoplayVideosBinding)
      }

      Section(
        header: Text("Storage"),
        footer: Text("Wipe Local Data clears cached events, profiles, contact lists, pending posts, and logs. Keys and relays stay saved.")
      ) {

        Button {
          clearImageCache()
        } label: {
          HStack {
            Label("Clear Image Cache", systemImage: "photo.stack")
            Spacer()
            if isClearingImageCache {
              ProgressView()
            }
          }
        }
        .disabled(isClearingImageCache)

        Button(role: .destructive) {
          showWipeDataConfirmation = true
        } label: {
          HStack {
            DestructiveLabel("Wipe Local Data", systemImage: "trash")
            Spacer()
            if isWipingLocalData {
              ProgressView()
            }
          }
        }
        .disabled(isWipingLocalData)
      }

      Section(
        header: Text("Media"),
        footer: Text(
          "Attachments are uploaded directly from this device to the service you choose."
        )
      ) {
        NavigationLink(value: AppNavigation.Route.mediaUpload) {
          HStack {
            Label("Media Upload", systemImage: "arrow.up.doc")
            Spacer()
            Text(fileCloudProviders.selectedProviderTitle)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
        }
      }
    }
    .tint(coordinator.accentColorSwitcher)
    .accentColor(coordinator.accentColorSwitcher)
    .task(id: keyManager.selectedKey) {
      await moderation.refreshSession(keyManager: keyManager)
    }
    .confirmationDialog(
      "Wipe Local Data?",
      isPresented: $showWipeDataConfirmation,
      titleVisibility: .visible
    ) {
      Button("Wipe Local Data", role: .destructive) {
        wipeLocalData()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("Cached Nostr data will be removed from this device. Your keys and relays will not be deleted.")
    }
  }

  private func clearImageCache() {
    guard !isClearingImageCache else { return }

    isClearingImageCache = true
    clearImageCaches {
      isClearingImageCache = false
      EfimerousManager.shared.showMessage("Image cache cleared")
    }
  }

  private var themeModeBinding: Binding<Int> {
    Binding(
      get: { coordinator.themeMode },
      set: { coordinator.setThemeMode($0) }
    )
  }

  private var accentColorBinding: Binding<Int> {
    Binding(
      get: { coordinator.accentColor },
      set: { coordinator.setAccentColor($0) }
    )
  }

  private var notifyMeAboutBinding: Binding<Int> {
    Binding(
      get: { coordinator.notifyMeAbout },
      set: { coordinator.setNotifyMeAbout($0) }
    )
  }

  private var autoplayVideosBinding: Binding<Bool> {
    Binding(
      get: { coordinator.autoplayVideos },
      set: { isEnabled in
        coordinator.autoplayVideos = isEnabled
        EventVideoPlaybackCenter.shared.setAutoplay(isEnabled)
      }
    )
  }

  private var attachmentLoadingModeBinding: Binding<Int> {
    Binding(
      get: { coordinator.attachmentLoadingMode },
      set: { coordinator.setAttachmentLoadingMode($0) }
    )
  }

  private var saturationBinding: Binding<Double> {
    Binding(
      get: { coordinator.saturationColor },
      set: { coordinator.setSaturationColor($0) }
    )
  }

  private var selectedFontSizeBinding: Binding<CGFloat> {
    Binding(
      get: { coordinator.selectedFontSizeValue },
      set: { coordinator.selectedFontSizeValue = $0 }
    )
  }

  private var notifyMeAboutTitle: String {
    switch coordinator.notifyMeAbout {
    case 1: return "Mentions"
    case 2: return "Anything"
    default: return "Messages"
    }
  }

  private var accentColorSelector: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("Accent Color", systemImage: "circle.fill")
          .symbolRenderingMode(.palette)
          .foregroundStyle(coordinator.accentColorSwitcher, .secondary)

        Spacer()

        Text(coordinator.accentColorTitle)
          .foregroundColor(.secondary)
      }

      LazyVGrid(
        columns: [GridItem(.adaptive(minimum: 34), spacing: 12)],
        alignment: .leading,
        spacing: 12
      ) {
        ForEach(Coordinator.AccentColorOption.allCases) { option in
          accentColorSwatch(option)
        }
      }
      .padding(.vertical, 2)
    }
  }

  private func accentColorSwatch(_ option: Coordinator.AccentColorOption) -> some View {
    Button {
      accentColorBinding.wrappedValue = option.rawValue
    } label: {
      ZStack {
        Circle()
          .fill(option.color)
          .frame(width: 28, height: 28)

        if coordinator.selectedAccentColor == option {
          Image(systemName: "checkmark")
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(.white)
        }
      }
      .padding(3)
      .overlay {
        Circle()
          .stroke(
            coordinator.selectedAccentColor == option
              ? option.color
              : Color.secondary.opacity(0.22),
            lineWidth: coordinator.selectedAccentColor == option ? 2 : 1
          )
      }
    }
    .buttonStyle(.plain)
    .accessibilityLabel(option.title)
    .accessibilityValue(coordinator.selectedAccentColor == option ? "Selected" : "")
  }

  private func settingsMenu(
    title: String,
    selectedTitle: String,
    options: [(Int, String)],
    selection: Binding<Int>
  ) -> some View {
    Menu {
      ForEach(options.indices, id: \.self) { index in
        let option = options[index]
        Button {
          selection.wrappedValue = option.0
        } label: {
          if selection.wrappedValue == option.0 {
            Label(option.1, systemImage: "checkmark")
          } else {
            Text(option.1)
          }
        }
      }
    } label: {
      HStack {
        Text(title)
          .foregroundColor(.primary)

        Spacer()

        Text(selectedTitle)
          .foregroundColor(coordinator.accentColorSwitcher)

        Image(systemName: "chevron.up.chevron.down")
          .font(.caption2.weight(.semibold))
          .foregroundColor(coordinator.accentColorSwitcher.opacity(0.85))
      }
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func wipeLocalData() {
    guard !isWipingLocalData else { return }

    isWipingLocalData = true
    clearImageCaches {
      let didWipeData = nostrData.wipeLocalDataPreservingKeysAndRelays()
      if didWipeData {
        VideoFeedStore.shared.reset()
        VideoPlayabilityStore.shared.removeAll()
      }
      isWipingLocalData = false
      EfimerousManager.shared.showMessage(didWipeData ? "Local data wiped" : "Couldn't wipe data")
    }
  }

  private func clearImageCaches(completion: @escaping () -> Void) {
    let group = DispatchGroup()

    ImageCache.default.clearMemoryCache()
    group.enter()
    ImageCache.default.clearDiskCache {
      group.leave()
    }

    SDImageCache.shared.clearMemory()
    group.enter()
    SDImageCache.shared.clearDisk {
      group.leave()
    }

    URLCache.shared.removeAllCachedResponses()

    group.notify(queue: .main) {
      completion()
    }
  }
}

/// Advanced account settings, behind device-owner authentication. A keypair
/// configures which signing actions authenticate; every account, read-only
/// included, configures relay read privacy, since reading also reveals the
/// device's IP address to a relay.
struct SigningActionSettingsGate: View {
  @EnvironmentObject private var keyManager: KeyManager

  @ViewBuilder
  var body: some View {
    if keyManager.selectedPublicKeyHex != nil {
      KeyAccessGate(
        title: "Unlock Advanced Settings",
        message: "Authenticate before changing this account's security settings.",
        reason: "Change this account's security settings.",
        navigationTitle: "Advanced"
      ) {
        SigningActionSettingsView()
      }
    } else {
      ContentUnavailableView(
        "No Account Selected",
        systemImage: "person.crop.circle.badge.questionmark",
        description: Text("Add or select an account to change its settings.")
      )
      .navigationTitle("Advanced")
      .navigationBarTitleDisplayMode(.inline)
    }
  }
}

private struct SigningActionSettingsView: View {
  @EnvironmentObject private var keyManager: KeyManager

  var body: some View {
    List {
      Section {
        SelectedSettingsAccountRow()
      } header: {
        Text("Selected Account")
      }

      if keyManager.canSignWithSelectedIdentity {
        Section {
          ForEach(SigningAction.allCases) { action in
            Toggle(isOn: authenticationBinding(for: action)) {
              Label(action.title, systemImage: action.systemImage)
            }
            .disabled(!KeyAccessAuthenticator.isAvailable)
          }
        } header: {
          Text("Require Authentication")
        } footer: {
          Text(
            KeyAccessAuthenticator.isAvailable
              ? "When enabled, Face ID, Touch ID, or the device passcode is required before this account signs the action. These choices are stored separately for each keypair."
              : "Set a device passcode to configure action authentication."
          )
        }
      }

      Section {
        Toggle(
          "External Relay Reads",
          isOn: Binding(
            get: { keyManager.requiresAuthenticationForExternalRelayReads },
            set: { keyManager.setRequiresAuthenticationForExternalRelayReads($0) }
          )
        )
        .disabled(!KeyAccessAuthenticator.isAvailable)
      } header: {
        Text("Relay Privacy")
      } footer: {
        Text(
          "When enabled, an event or profile that is unavailable on this account's configured relays waits for Face ID, Touch ID, or the device passcode before contacting a relay named by the link or the author's relay list. That relay can see your IP address and what you request. Missing names and pictures in feeds and lists are not looked up on authors' own relays."
        )
      }
    }
    .navigationTitle("Advanced")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func authenticationBinding(for action: SigningAction) -> Binding<Bool> {
    Binding(
      get: { keyManager.requiresAuthentication(for: action) },
      set: { keyManager.setRequiresAuthentication($0, for: action) }
    )
  }
}

private struct SelectedSettingsAccountRow: View {
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @Query private var profiles: [RUserProfile]

  private var publicKey: String? { keyManager.selectedPublicKeyHex }

  private var profile: RUserProfile? {
    guard let publicKey else { return nil }
    return profiles.first { $0.publicKey == publicKey }
  }

  private var displayName: String {
    guard let name = profile?.name, name.isValidName() else { return "Anonymous" }
    return name
  }

  var body: some View {
    Group {
      if let publicKey {
        HStack(spacing: 12) {
          AvatarView(
            publicKey: publicKey,
            url: profile?.avatarUrl,
            size: 44,
            animatesFallbackEyes: false
          )

          VStack(alignment: .leading, spacing: 3) {
            Text(displayName)
              .font(.body.weight(.semibold))
              .lineLimit(1)

            StoredKeyCaption(
              access: keyManager.canSignWithSelectedIdentity ? "Private Key" : "Read-only",
              npub: (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 8)
            )
          }
        }
        .padding(.vertical, 3)
      } else {
        Label("No account selected", systemImage: "person.crop.circle.badge.questionmark")
          .foregroundStyle(.secondary)
      }
    }
    .task(id: publicKey) {
      guard let publicKey else { return }
      // The selected account's own profile: its own write relays are not
      // someone else's, so External Relay Reads does not hold them back.
      ProfileMetadataHydrator.shared.requestMissingProfiles(
        publicKeys: [publicKey],
        nostrData: nostrData,
        allowsExternalRelayReads: true
      )
    }
  }
}

struct SafetySettingsView: View {
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData

  private var blockedPublicKeys: [String] {
    contentSafety.blockedPublicKeys.sorted()
  }

  private var hiddenEventIDs: [String] {
    contentSafety.hiddenEventIDs.sorted()
  }

  var body: some View {
    List {
      Section {
        if blockedPublicKeys.isEmpty {
          ContentUnavailableView(
            "No Blocked Accounts",
            systemImage: "person.crop.circle.badge.checkmark"
          )
        } else {
          ForEach(blockedPublicKeys, id: \.self) { publicKey in
            HStack(spacing: 12) {
              AvatarView(publicKey: publicKey, url: nil, size: 36)

              VStack(alignment: .leading, spacing: 2) {
                Text(bech32_pubkey(publicKey) ?? publicKey)
                  .lineLimit(1)
                Text("Blocked account")
                  .font(.caption)
                  .foregroundStyle(.secondary)
              }
            }
            .swipeActions {
              Button("Unblock") {
                unblock(publicKey)
              }
              .tint(.accentColor)
            }
          }
        }
      } header: {
        Text("Blocked Accounts")
      } footer: {
        Text("Blocked accounts are hidden across feeds, profiles, activity, search, and messages for the active key.")
      }

      Section {
        if hiddenEventIDs.isEmpty {
          ContentUnavailableView(
            "No Hidden Posts",
            systemImage: "eye"
          )
        } else {
          ForEach(hiddenEventIDs, id: \.self) { eventID in
            Label(eventID.accordionString(index: 10), systemImage: "eye.slash")
              .swipeActions {
                Button("Restore") {
                  contentSafety.unhideEvent(eventID)
                  EfimerousManager.shared.showMessage("Post restored")
                }
                .tint(.accentColor)
              }
          }
        }
      } header: {
        Text("Hidden Posts")
      } footer: {
        Text("Hide Post and Report remove posts immediately on this device. Swipe to restore them.")
      }
    }
    .navigationTitle("Safety")
    .navigationBarTitleDisplayMode(.inline)
  }

  private func unblock(_ publicKey: String) {
    guard keyManager.selectedPrivateKeyHex != nil else {
      performUnblock(publicKey, privateKeyHex: nil)
      return
    }

    Task { @MainActor in
      guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .blockList) else {
        return
      }
      performUnblock(publicKey, privateKeyHex: privateKeyHex)
    }
  }

  private func performUnblock(_ publicKey: String, privateKeyHex: String?) {
    guard contentSafety.unblock(publicKey) else { return }

    NostrModerationService().reconcileAndPublishMuteList(
      mutation: .unblock(publicKey),
      localBlockedPublicKeys: contentSafety.blockedPublicKeys,
      privateKeyHex: privateKeyHex,
      nostrData: nostrData,
      relayURLs: activeRelayURLs
    ) { result in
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

  private var activeRelayURLs: [URL] {
    nostrData.storedRelays.activeRelayAddresses.compactMap(URL.init(string:))
  }
}

struct MediaUploadSettingsView: View {
  @ObservedObject private var providerStore: FileCloudProviderStore
  @State private var editingProvider: FileCloudProvider?
  @State private var showResetConfirmation = false

  init(providerStore: FileCloudProviderStore = .shared) {
    self.providerStore = providerStore
  }

  var body: some View {
    List {
      Section {
        Toggle(
          "Full Quality",
          isOn: Binding(
            get: { providerStore.usesFullQualityUploads },
            set: { providerStore.setUsesFullQualityUploads($0) }
          )
        )
      } header: {
        Text("Photos and Videos")
      } footer: {
        Text(
          "Uploads compatible originals without reducing quality. File limits still apply, and capture location is included only when you choose it for an attachment."
        )
      }

      Section {
        if providerStore.enabledProviders.isEmpty {
          Text("No active providers")
            .foregroundColor(.secondary)
        } else {
          ForEach(providerStore.enabledProviders) { provider in
            Button {
              providerStore.select(provider)
            } label: {
              HStack {
                Text(provider.title)
                  .foregroundColor(.primary)
                Spacer()
                if providerStore.selectedProvider?.id == provider.id {
                  Image(systemName: "checkmark")
                    .foregroundColor(.accentColor)
                }
              }
            }
          }
        }
      } header: {
        Text("Upload Service")
      } footer: {
        Text(
          "The selected service is used for public attachments. Encrypted messages use an enabled Blossom service so the encrypted bytes remain unchanged."
        )
      }

      Section {
        ForEach(providerStore.builtInProviders) { provider in
          Button {
            editingProvider = provider
          } label: {
            providerRow(provider)
          }
          .buttonStyle(.plain)
        }
      } header: {
        Text("Built-In Services")
      } footer: {
        Text(
          "Built-in service addresses and upload types are maintained by a. You can enable or disable them."
        )
      }

      Section {
        if providerStore.customProviders.isEmpty {
          Text("No custom services")
            .foregroundStyle(.secondary)
        } else {
          ForEach(providerStore.customProviders) { provider in
            Button {
              editingProvider = provider
            } label: {
              providerRow(provider)
            }
            .buttonStyle(.plain)
          }
          .onDelete(perform: providerStore.deleteCustomProviders)
        }
      } header: {
        Text("Custom Services")
      } footer: {
        Text(
          "Files are sent directly from this device. Services may receive the file, your network address, and signed authorization when required. Direct-message files are encrypted before upload."
        )
      }
    }
    .navigationTitle("Media Upload")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        Button {
          editingProvider = FileCloudProvider(
            id: UUID().uuidString,
            title: "",
            endpoint: "https://",
            uploadMode: .nip96,
            isEnabled: true
          )
        } label: {
          Image(systemName: "plus")
        }
        .accessibilityLabel("Add Upload Service")
      }

      ToolbarItem(placement: .navigationBarTrailing) {
        Menu {
          Button("Reset to Defaults", role: .destructive) {
            showResetConfirmation = true
          }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More Media Upload Options")
      }
    }
    .sheet(item: $editingProvider) { provider in
      NavigationStack {
        FileCloudProviderEditorView(
          provider: provider,
          providerStore: providerStore
        )
      }
    }
    .confirmationDialog(
      "Reset media upload?",
      isPresented: $showResetConfirmation,
      titleVisibility: .visible
    ) {
      Button("Reset Defaults", role: .destructive) {
        providerStore.resetToDefaults()
      }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This enables the default service and removes every custom service.")
    }
  }

  private func providerRow(_ provider: FileCloudProvider) -> some View {
    HStack(spacing: 12) {
      Image(systemName: provider.isEnabled ? "externaldrive.fill" : "externaldrive")
        .foregroundColor(provider.isEnabled ? .accentColor : .secondary)

      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Text(provider.title)
            .foregroundColor(.primary)

          if providerStore.selectedProvider?.id == provider.id {
            Image(systemName: "checkmark.circle.fill")
              .foregroundColor(.accentColor)
              .font(.caption)
          }
        }

        Text(provider.endpoint)
          .font(.caption)
          .foregroundColor(.secondary)
          .lineLimit(1)

        Text(provider.uploadMode.title)
          .font(.caption2)
          .foregroundColor(.secondary)
      }

      Spacer()

      if !provider.isEnabled {
        Text("Off")
          .font(.caption)
          .foregroundColor(.secondary)
      }
    }
    .contentShape(Rectangle())
  }
}

private struct FileCloudProviderEditorView: View {
  @ObservedObject var providerStore: FileCloudProviderStore
  @Environment(\.dismiss) private var dismiss
  @State private var provider: FileCloudProvider

  init(provider: FileCloudProvider, providerStore: FileCloudProviderStore) {
    self.providerStore = providerStore
    _provider = State(initialValue: provider)
  }

  var body: some View {
    List {
      if provider.isBuiltIn {
        Section {
          LabeledContent("Service", value: provider.title)

          LabeledContent("Upload Type", value: provider.uploadMode.title)

          VStack(alignment: .leading, spacing: 4) {
            Text("Upload URL")
            Text(provider.endpoint)
              .font(.footnote)
              .foregroundStyle(.secondary)
              .textSelection(.enabled)
          }

          Toggle("Enabled", isOn: $provider.isEnabled)
        } footer: {
          Text(provider.uploadMode.detail)
        }
      } else {
        Section {
          TextField("Service Name", text: $provider.title)
            .textInputAutocapitalization(.words)

          TextField("Upload URL", text: $provider.endpoint)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

          Picker("Upload Type", selection: $provider.uploadMode) {
            ForEach(FileCloudProvider.UploadMode.allCases) { mode in
              Text(mode.title).tag(mode)
            }
          }

          Toggle("Enabled", isOn: $provider.isEnabled)
        } footer: {
          Text(provider.uploadMode.detail)
        }
      }
    }
    .navigationTitle(provider.title.isEmpty ? "Upload Service" : provider.title)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button("Cancel") {
          dismiss()
        }
      }

      ToolbarItem(placement: .confirmationAction) {
        Button("Save") {
          saveProvider()
        }
        .disabled(!canSave)
      }
    }
  }

  private var canSave: Bool {
    !provider.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && isValidEndpoint
  }

  private var isValidEndpoint: Bool {
    guard let url = provider.endpointURL else { return false }
    return url.scheme == "https" && url.host?.isEmpty == false
  }

  private func saveProvider() {
    guard canSave else {
      EfimerousManager.shared.showMessage("Enter a valid upload URL")
      return
    }

    provider.title = provider.title.trimmingCharacters(in: .whitespacesAndNewlines)
    provider.endpoint = provider.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    providerStore.save(provider)
    EfimerousManager.shared.showMessage("Provider saved")
    dismiss()
  }
}

struct SettingsView_Previews: PreviewProvider {
  static var previews: some View {
    SettingsView()
      .environmentObject(Coordinator())
      .environmentObject(NostrData.shared)
      .environmentObject(KeyManager())
      .environmentObject(ContentSafetyStore())
      .environmentObject(ModerationStore())
  }
}
