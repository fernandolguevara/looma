// a

import SwiftUI

enum KeyCreationMode: String, CaseIterable, Hashable, Identifiable {
  case generate
  case importExisting

  var id: Self { self }

  var title: String {
    switch self {
    case .generate: return "Generate"
    case .importExisting: return "Import"
    }
  }

  var helpText: String {
    switch self {
    case .generate:
      return "Create a fresh private key on this device."
    case .importExisting:
      return "Paste an existing npub or nsec key."
    }
  }
}

private enum KeyCopyTarget {
  case generatedPublicKey
  case generatedPrivateKey
  case importedPublicKey
}

struct KeyGen: View {
  private static let identityPreviewSize: CGFloat = 112

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject var keyManager: KeyManager
  @FocusState private var focusedField: FocusedField?

  @State private var mode: KeyCreationMode
  @State private var generatedKeypair = Keypair(pubkey: "", privkey: nil)
  @State private var importKey = ""
  @State private var showsGeneratedPrivateKey = false
  @State private var showsImportedKey = false
  @State private var copiedTarget: KeyCopyTarget?
  @State private var didLoadPendingKeypair = false
  @State private var isGeneratingKeypair = false
  @State private var isSavingKey = false

  private enum FocusedField {
    case importKey
  }

  init(initialMode: KeyCreationMode = .generate) {
    _mode = State(initialValue: initialMode)
  }

  private var generatedPrivateKey: String? {
    generatedKeypair.privkey_bech32
  }

  private var normalizedImportKey: String? {
    keyManager.normalizedKey(importKey)
  }

  private var activeKey: String? {
    switch mode {
    case .generate:
      return generatedPrivateKey
    case .importExisting:
      return normalizedImportKey
    }
  }

  private var activePublicKey: String? {
    switch mode {
    case .generate:
      return generatedKeypair.pubkey_bech32.isEmpty ? nil : generatedKeypair.pubkey_bech32
    case .importExisting:
      guard let normalizedImportKey else { return nil }
      return keyManager.publicKey(for: normalizedImportKey)
    }
  }

  private var activeKeyIsStored: Bool {
    guard let activeKey else { return false }
    return keyManager.storedKeys.contains(activeKey)
  }

  private var activeKeyIsSelected: Bool {
    guard let activeKey else { return false }
    return keyManager.selectedKey == activeKey
  }

  private var primaryButtonTitle: String {
    guard activeKey != nil else { return "Save Key" }
    if activeKeyIsStored {
      return activeKeyIsSelected ? "Selected" : "Use Key"
    }
    return "Save Key"
  }

  private var primaryButtonIsDisabled: Bool {
    isSavingKey || isGeneratingKeypair || activeKey == nil || (activeKeyIsStored && activeKeyIsSelected)
  }

  var body: some View {
    Form {
      Section {
        identityPreview
          .listRowBackground(Color.clear)
      }

      Section {
        Picker("Key creation mode", selection: $mode) {
          ForEach(KeyCreationMode.allCases) { mode in
            Text(mode.title).tag(mode)
          }
        }
        .pickerStyle(.segmented)
      } footer: {
        Text(mode.helpText)
      }

      if mode == .generate {
        generatedKeyContent
      } else {
        importKeyContent
      }

      primaryActionSection
    }
    .navigationTitle("Add Key")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        if mode == .generate {
          Button {
            regenerateKeypair()
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .disabled(isGeneratingKeypair)
        }
      }
    }
    .onAppear {
      keyManager.loadKeys()
      loadPendingKeypairIfNeeded()
      if mode == .importExisting {
        DispatchQueue.main.async {
          focusedField = .importKey
        }
      }
    }
    .onChange(of: mode) { _, _ in
      resetTransientState()
      if mode == .importExisting {
        focusedField = .importKey
      } else {
        focusedField = nil
        loadPendingKeypairIfNeeded()
      }
    }
    .onChange(of: importKey) { _, _ in
      copiedTarget = nil
    }
  }

  private var primaryActionSection: some View {
    Section {
      Button {
        saveOrSelectActiveKey()
      } label: {
        Text(primaryButtonTitle)
          .fontWeight(.semibold)
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.plain)
      .foregroundColor(primaryButtonIsDisabled ? .secondary : .accentColor)
      .disabled(primaryButtonIsDisabled)
    } footer: {
      if mode == .importExisting, activeKey == nil {
        Text("Enter a valid key to continue.")
      } else {
        Text("Saved keys are stored in Keychain and appear in the sidebar.")
      }
    }
  }

  private var generatedKeyContent: some View {
    Section {
      keyValueRow(
        title: "Public Key",
        value: generatedKeypair.pubkey_bech32.accordionString(index: 14),
        copyValue: generatedKeypair.pubkey_bech32,
        copyTarget: .generatedPublicKey
      )

      privateKeyRow
    } header: {
      Text("Identity")
    } footer: {
      Text("The public key can be shared. Keep the private key private.")
    }
  }

  private var importKeyContent: some View {
    Section {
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
        .focused($focusedField, equals: .importKey)

        if !importKey.isEmpty {
          Button {
            importKey = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundColor(.secondary)
          }
          .buttonStyle(.borderless)
        }

        Button {
          showsImportedKey.toggle()
        } label: {
          Image(systemName: showsImportedKey ? "eye.slash" : "eye")
        }
        .buttonStyle(.borderless)
      }

      importValidationRow

      if let activePublicKey {
        keyValueRow(
          title: "Public Key",
          value: activePublicKey.accordionString(index: 14),
          copyValue: activePublicKey,
          copyTarget: .importedPublicKey
        )
      }
    } header: {
      Text("Identity")
    } footer: {
      Text("Use an nsec private key to post. An npub public key is read-only.")
    }
  }

  private var privateKeyRow: some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Private Key")
        Text(generatedPrivateKeyDisplayText)
          .font(.caption.monospaced())
          .foregroundColor(.secondary)
          .lineLimit(1)
      }

      Spacer()

      Button {
        showsGeneratedPrivateKey.toggle()
      } label: {
        Image(systemName: showsGeneratedPrivateKey ? "eye.slash" : "eye")
      }
      .buttonStyle(.borderless)

      if showsGeneratedPrivateKey, let generatedPrivateKey {
        copyButton(value: generatedPrivateKey, target: .generatedPrivateKey)
      }
    }
    .padding(.vertical, 2)
  }

  private var generatedPrivateKeyDisplayText: String {
    guard let generatedPrivateKey else { return "Unavailable" }
    return showsGeneratedPrivateKey ? generatedPrivateKey.accordionString(index: 14) : "Hidden"
  }

  @ViewBuilder
  private var importValidationRow: some View {
    if importKey.isEmpty {
      Label("Waiting for a key.", systemImage: "info.circle")
        .font(.footnote)
        .foregroundColor(.secondary)
    } else if let normalizedImportKey {
      Label(
        keyManager.storedKeys.contains(normalizedImportKey)
          ? "This key is already saved."
          : "\(keyManager.keyKindDescription(for: normalizedImportKey)) ready.",
        systemImage: "checkmark.circle"
      )
      .font(.footnote)
      .foregroundColor(.secondary)
    } else {
      Label("Enter a valid npub or nsec key.", systemImage: "exclamationmark.triangle")
        .font(.footnote)
        .foregroundColor(.red)
    }
  }

  private func keyValueRow(
    title: String,
    value: String,
    copyValue: String,
    copyTarget: KeyCopyTarget
  ) -> some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
        Text(value)
          .font(.caption.monospaced())
          .foregroundColor(.secondary)
          .lineLimit(1)
      }

      Spacer()

      copyButton(value: copyValue, target: copyTarget)
    }
    .padding(.vertical, 2)
  }

  private func copyButton(value: String, target: KeyCopyTarget) -> some View {
    Button {
      UIPasteboard.general.string = value
      copiedTarget = target
      EfimerousManager.shared.showMessage("Copied")

      DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
        if copiedTarget == target {
          copiedTarget = nil
        }
      }
    } label: {
      Label(
        copiedTarget == target ? "Copied" : "Copy",
        systemImage: copiedTarget == target ? "checkmark" : "doc.on.doc"
      )
    }
    .buttonStyle(.borderless)
  }

  /// Generate and Import share this fixed stage. The identity renderer can
  /// evolve without moving the fields when the selected mode changes.
  private var identityPreview: some View {
    VStack(spacing: 12) {
      Group {
        if let activePublicKey {
          AvatarView(publicKey: activePublicKey, size: Self.identityPreviewSize)
        } else {
          IdentityFaceAvatarView(
            identity: "key-manager-placeholder",
            animatesEyes: true
          )
          .grayscale(1)
          .clipShape(Circle())
          .accessibilityHidden(true)
        }
      }
      .frame(
        width: Self.identityPreviewSize,
        height: Self.identityPreviewSize
      )

      VStack(spacing: 4) {
        Text(mode == .generate ? "New Key" : "Import Key")
          .font(.title3.weight(.semibold))

        Text(
          activeKey.map(keyManager.keyKindDescription(for:))
            ?? "Waiting for a key"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity)
    .accessibilityElement(children: .combine)
  }

  private func saveOrSelectActiveKey() {
    guard let activeKey, !isSavingKey else { return }
    guard let keyToStore = keyManager.normalizedKey(activeKey) else {
      EfimerousManager.shared.showMessage("Could not save key")
      return
    }

    isSavingKey = true
    focusedField = nil

    if keyManager.storedKeys.contains(keyToStore) {
      keyManager.selectKey(keyToStore)
      if mode == .generate {
        keyManager.regeneratePendingKeypair()
      }
      EfimerousManager.shared.showMessage("Key selected")
      dismiss()
    } else if keyManager.saveKey(keyToStore) {
      if mode == .generate {
        keyManager.regeneratePendingKeypair()
      }
      EfimerousManager.shared.showMessage("Key saved")
      dismiss()
    } else {
      isSavingKey = false
      EfimerousManager.shared.showMessage("Could not save key")
    }
  }

  private func regenerateKeypair() {
    guard !isGeneratingKeypair else { return }

    isGeneratingKeypair = true
    let newKeypair = generate_new_keypair()

    guard newKeypair.privkey_bech32 != nil, !newKeypair.pubkey_bech32.isEmpty else {
      isGeneratingKeypair = false
      EfimerousManager.shared.showMessage("Could not generate key")
      return
    }

    withAnimation(.spring(response: 0.2, dampingFraction: 0.8, blendDuration: 0.2)) {
      generatedKeypair = newKeypair
      showsGeneratedPrivateKey = false
      resetTransientState()
    }
    isGeneratingKeypair = false
  }

  private func loadPendingKeypairIfNeeded() {
    guard !didLoadPendingKeypair else { return }
    didLoadPendingKeypair = true
    if keyManager.pendingKeypair.privkey_bech32 != nil,
      !keyManager.pendingKeypair.pubkey_bech32.isEmpty
    {
      generatedKeypair = keyManager.pendingKeypair
    } else {
      regenerateKeypair()
    }
  }

  private func resetTransientState() {
    copiedTarget = nil
  }
}

struct KeyGenerator_Previews: PreviewProvider {
  static var previews: some View {
    Group {
      NavigationStack {
        KeyGen(initialMode: .generate)
          .environmentObject(KeyManager())
      }
      .previewDisplayName("Generate")

      NavigationStack {
        KeyGen(initialMode: .importExisting)
          .environmentObject(KeyManager())
      }
      .previewDisplayName("Import")
    }
  }
}
