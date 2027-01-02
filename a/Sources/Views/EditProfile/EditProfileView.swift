import Foundation
import ImageIO
import Kingfisher
import NostrKit
import PhotosUI
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct ProfileEditorAlert: Identifiable {
  let id = UUID()
  let title: String
  let message: String
}

/// The two pictures a profile publishes: its photo (`picture`) and its banner
/// (`banner`, NIP-24). Both are picked, uploaded and removed the same way.
enum ProfileImageSlot: Hashable, Sendable {
  case photo
  case banner

  var title: String {
    switch self {
    case .photo: return "Photo"
    case .banner: return "Banner"
    }
  }

  /// Both share the avatar's byte budget; a banner keeps more pixels.
  var maximumByteCount: Int64 { MediaUploadPolicy.maximumProfileImageByteCount }

  var optimizedLongEdge: Int {
    switch self {
    case .photo: return MediaUploadPolicy.optimizedProfileImageLongEdge
    case .banner: return MediaUploadPolicy.optimizedProfileBannerLongEdge
    }
  }

  /// A picked picture's attachment keeps a 320 px thumbnail, enough for an
  /// avatar. A banner is previewed across the whole row, so it is decoded larger.
  var previewPixelSize: Int? {
    switch self {
    case .photo: return nil
    case .banner: return 1_200
    }
  }
}

/// What the editor holds for one picture: the address the profile publishes
/// today, or a picked picture that is uploaded when the profile is saved.
struct ProfileImageDraft {
  var address = ""
  var attachment: ComposerAttachment?
  var preview: UIImage?
  var pickerItem: PhotosPickerItem?
  var isImporting = false
  var importTask: Task<Void, Never>?

  var normalizedAddress: String {
    address.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A picture to show or replace: a picked one, or a published address.
  var hasImage: Bool {
    attachment != nil || !normalizedAddress.isEmpty
  }

  var url: URL? {
    guard !normalizedAddress.isEmpty, let url = URL(string: normalizedAddress), url.scheme != nil
    else {
      return nil
    }
    return url
  }

  /// The picked picture, as large as its slot decoded it.
  var previewImage: UIImage? {
    if let preview { return preview }
    return attachment?.thumbnailData.flatMap { UIImage(data: $0) }
  }
}

private struct ImportedProfileImage: Sendable {
  let attachment: ComposerAttachment
  let preview: UIImage?
}

enum ProfileImagePreview {
  /// The picture at `url`, decoded no larger than `maximumPixelSize`.
  static func decode(contentsOf url: URL, maximumPixelSize: Int) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(
        source,
        0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ] as CFDictionary
      )
    else {
      return nil
    }
    return UIImage(cgImage: image)
  }
}

struct EditProfileView: View {
  @EnvironmentObject private var contentSafety: ContentSafetyStore

  let publicKey: String

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var keyManager: KeyManager
  @EnvironmentObject private var nostrData: NostrData
  @Query private var userProfiles: [RUserProfile]
  @ObservedObject private var fileCloudProviders = FileCloudProviderStore.shared

  @State private var usernameInput = ""
  @State private var aboutInput = ""
  @State private var nip05Input = ""
  @State private var photo = ProfileImageDraft()
  @State private var banner = ProfileImageDraft()
  @State private var isSaving = false
  @State private var isCheckingNIP05 = false
  @State private var didEditFields = false
  @State private var saveStatus: String?
  @State private var profileAlert: ProfileEditorAlert?
  @State private var nip05CheckStatus: NIP05VerificationStatus?
  @State private var nip05CheckURL: URL?
  @State private var nip05CheckTask: Task<Void, Never>?

  init(publicKey: String) {
    self.publicKey = publicKey

    let profilePublicKey = publicKey
    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { $0.publicKey == profilePublicKey }
    )
    descriptor.fetchLimit = 1
    _userProfiles = Query(descriptor)
  }

  init(userProfile: RUserProfile) {
    self.init(publicKey: userProfile.publicKey)
  }

  var body: some View {
    Form {
      Section {
        PhotosPicker(
          selection: $banner.pickerItem,
          matching: .images,
          preferredItemEncoding: .current
        ) {
          bannerPickerLabel
        }
        .buttonStyle(.plain)
        .disabled(isSaving || banner.isImporting)
        .listRowInsets(EdgeInsets())

        if banner.hasImage {
          Button(role: .destructive) {
            removeImage(.banner)
          } label: {
            DestructiveLabel("Remove Banner", systemImage: "trash")
          }
          .disabled(isSaving || banner.isImporting)
        }
      } footer: {
        bannerFooter
      }

      Section {
        HStack {
          Spacer()

          PhotosPicker(
            selection: $photo.pickerItem,
            matching: .images,
            preferredItemEncoding: .current
          ) {
            profilePhotoPickerLabel
          }
          .buttonStyle(.plain)
          .disabled(isSaving || photo.isImporting)

          Spacer()
        }

        if photo.hasImage {
          Button(role: .destructive) {
            removeImage(.photo)
          } label: {
            DestructiveLabel("Remove Photo", systemImage: "trash")
          }
          .disabled(isSaving || photo.isImporting)
        }
      } footer: {
        profilePhotoFooter
      }

      Section {
        HStack {
          Text("Name")
          TextField("name", text: usernameBinding)
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }

        VStack(alignment: .leading, spacing: 8) {
          Text("Description")
          TextField("About you", text: aboutBinding, axis: .vertical)
            .lineLimit(3...7)
        }
      } footer: {
        footerText
      }

      Section {
        HStack {
          Text("NIP-05")
          TextField("name@example.com", text: nip05Binding)
            .multilineTextAlignment(.trailing)
            .textInputAutocapitalization(.never)
            .keyboardType(.emailAddress)
            .textContentType(.emailAddress)
            .autocorrectionDisabled()
        }

        if !normalizedNIP05.isEmpty {
          nip05VerificationRow
        }
      } footer: {
        nip05FooterText
      }
    }
    .disabled(isSaving)
    .navigationTitle("Edit Profile")
    .navigationBarTitleDisplayMode(.inline)
    .navigationBarBackButtonHidden(isSaving)
    .toolbar {
      ToolbarItem(placement: .navigationBarTrailing) {
        Button {
          Task {
            await saveProfile()
          }
        } label: {
          if isSaving {
            ProgressView()
          } else {
            Text("Save")
          }
        }
        .disabled(!canSave)
      }
    }
    .onAppear {
      seedFieldsIfNeeded()
    }
    .onChange(of: userProfile.createdAt) { _, _ in
      seedFieldsIfNeeded()
    }
    .onChange(of: photo.pickerItem) { _, item in
      startImport(item, for: .photo)
    }
    .onChange(of: banner.pickerItem) { _, item in
      startImport(item, for: .banner)
    }
    .onDisappear {
      nip05CheckTask?.cancel()
      photo.importTask?.cancel()
      banner.importTask?.cancel()
      cleanupImages()
    }
    .interactiveDismissDisabled(isSaving || isImportingImage)
    .alert(item: $profileAlert) { alert in
      Alert(
        title: Text(alert.title),
        message: Text(alert.message),
        dismissButton: .default(Text("OK"))
      )
    }
  }

  private var userProfile: RUserProfile {
    userProfiles.first ?? RUserProfile.createEmpty(withPublicKey: publicKey)
  }

  private var usernameBinding: Binding<String> {
    Binding(
      get: { usernameInput },
      set: {
        usernameInput = $0
        didEditFields = true
      }
    )
  }

  private var aboutBinding: Binding<String> {
    Binding(
      get: { aboutInput },
      set: {
        aboutInput = $0
        didEditFields = true
      }
    )
  }

  private var nip05Binding: Binding<String> {
    Binding(
      get: { nip05Input },
      set: {
        nip05Input = $0
        didEditFields = true
        resetNIP05Check()
      }
    )
  }

  private var normalizedUsername: String {
    let trimmed = usernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "@"))
  }

  private var normalizedAbout: String {
    aboutInput.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var normalizedNIP05: String {
    let trimmed =
      nip05Input
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()

    guard !trimmed.isEmpty else { return "" }
    guard !trimmed.contains("@"), trimmed.contains(".") else {
      return trimmed
    }

    return "_@\(trimmed)"
  }

  private var parsedNIP05: NIP05? {
    NIP05.parse(normalizedNIP05)
  }

  private var usernameIsValid: Bool {
    normalizedUsername.isEmpty || normalizedUsername.isValidUsername()
  }

  private var nip05IsValid: Bool {
    normalizedNIP05.isEmpty || parsedNIP05 != nil
  }

  private var hasChanges: Bool {
    normalizedUsername != userProfile.name
      || normalizedAbout != userProfile.about
      || normalizedNIP05 != userProfile.nip05
      || photo.normalizedAddress != userProfile.picture
      || photo.attachment != nil
      || banner.normalizedAddress != userProfile.banner
      || banner.attachment != nil
  }

  private var selectedSigningPublicKey: String? {
    guard let privateKeyHex = keyManager.selectedPrivateKeyHex else { return nil }
    return privkey_to_pubkey(privkey: privateKeyHex)
  }

  private var canSignCurrentProfile: Bool {
    selectedSigningPublicKey == publicKey
  }

  private var canSave: Bool {
    usernameIsValid && nip05IsValid && hasChanges && canSignCurrentProfile && !isSaving
      && !isImportingImage
  }

  private var isImportingImage: Bool {
    photo.isImporting || banner.isImporting
  }

  /// The camera mark both picture pickers wear in their corner.
  private var cameraBadge: some View {
    Image(systemName: "camera.fill")
      .font(.system(size: 14, weight: .semibold))
      .foregroundStyle(.primary)
      .frame(width: 32, height: 32)
      .background(.regularMaterial, in: Circle())
      .overlay {
        Circle()
          .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
      }
  }

  private var bannerPickerLabel: some View {
    ZStack(alignment: .bottomTrailing) {
      bannerPreview

      cameraBadge
        .padding(10)
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityLabel(banner.hasImage ? "Change Banner" : "Add Banner")
  }

  /// The banner as the profile shows it: the same golden ratio frame, the picture
  /// covering it, so what is cropped here is what is cropped there.
  private var bannerPreview: some View {
    Rectangle()
      .fill(Color.secondary.opacity(0.12))
      .aspectRatio(ProfileBannerImage.aspectRatio, contentMode: .fit)
      .overlay { bannerPreviewContent }
      .clipped()
  }

  @ViewBuilder
  private var bannerPreviewContent: some View {
    ZStack {
      if let image = banner.previewImage {
        Image(uiImage: image)
          .resizable()
          .coveringMediaFrame()
      } else if let url = banner.url {
        KFImage(url)
          .setProcessor(ProfileBannerImage.processor)
          .resizable()
          .cancelOnDisappear(true)
          .coveringMediaFrame()
      } else {
        VStack(spacing: 6) {
          Image(systemName: "photo.badge.plus")
            .font(.title2)
          Text("Add Banner")
            .font(.subheadline)
        }
        .foregroundStyle(.tint)
      }

      if banner.isImporting {
        Color.black.opacity(0.22)
        ProgressView()
          .tint(.white)
      }
    }
  }

  private var profilePhotoPickerLabel: some View {
    VStack(spacing: 8) {
      ZStack(alignment: .bottomTrailing) {
        profilePhotoPreview

        cameraBadge
      }

      Text(photo.hasImage ? "Change Photo" : "Add Photo")
        .font(.subheadline)
        .foregroundStyle(.tint)
    }
    .contentShape(Rectangle())
    .accessibilityElement(children: .combine)
    .accessibilityLabel(photo.hasImage ? "Change Profile Photo" : "Add Profile Photo")
  }

  @ViewBuilder
  private var profilePhotoPreview: some View {
    ZStack {
      if photo.attachment != nil {
        if let image = photo.previewImage {
          Image(uiImage: image)
            .resizable()
            .scaledToFill()
        } else {
          Image(systemName: "photo")
            .font(.system(size: 30, weight: .regular))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.secondary.opacity(0.08))
        }
      } else {
        AvatarView(
          publicKey: publicKey,
          url: photo.url,
          size: 96,
          animatesFallbackEyes: false
        )
      }

      if photo.isImporting {
        Color.black.opacity(0.22)
        ProgressView()
          .tint(.white)
      }
    }
    .frame(width: 96, height: 96)
    .clipShape(Circle())
  }

  @ViewBuilder
  private var profilePhotoFooter: some View {
    if let saveStatus {
      Text(saveStatus)
    } else if photo.attachment != nil {
      uploadServiceFooter
    }
  }

  @ViewBuilder
  private var bannerFooter: some View {
    if banner.attachment != nil {
      uploadServiceFooter
    } else {
      Text("A wide picture across the top of your profile.")
    }
  }

  @ViewBuilder
  private var uploadServiceFooter: some View {
    if let provider = fileCloudProviders.selectedProvider {
      Text("Upload service: \(provider.title)")
    } else {
      Text("Select a media upload service in Settings before saving.")
    }
  }

  @ViewBuilder
  private var footerText: some View {
    if !canSignCurrentProfile {
      Text("A private key is required to publish profile changes.")
    } else if !usernameIsValid {
      Text("Use letters, numbers, underscores, or hyphens.")
    }
  }

  @ViewBuilder
  private var nip05FooterText: some View {
    if !nip05IsValid {
      Text("Use name@domain.com, or domain.com to save _@domain.com.")
    } else {
      Text(
        "Your domain must return this public key from /.well-known/nostr.json. The badge appears after it validates."
      )
    }
  }

  @ViewBuilder
  private var nip05VerificationRow: some View {
    if !nip05IsValid {
      Label("Invalid identifier", systemImage: "exclamationmark.triangle")
        .foregroundStyle(.orange)
    } else {
      Button {
        checkNIP05()
      } label: {
        HStack {
          Label("Check Verification", systemImage: nip05VerificationSystemImage)
          Spacer()

          if isCheckingNIP05 {
            ProgressView()
          } else if let nip05CheckStatus {
            Text(nip05CheckStatusLabel(for: nip05CheckStatus))
              .foregroundStyle(nip05CheckStatus == .verified ? .green : .secondary)
          } else if let parsedNIP05 {
            Text(parsedNIP05.displayIdentifier)
              .foregroundStyle(.secondary)
          }
        }
      }
      .disabled(isCheckingNIP05)

      if let nip05CheckURL {
        Link(destination: nip05CheckURL) {
          Label("Proof URL", systemImage: "link")
        }
        .font(.subheadline)
      }
    }
  }

  private func seedFieldsIfNeeded() {
    guard !didEditFields else { return }

    usernameInput = userProfile.name
    aboutInput = userProfile.about
    nip05Input = userProfile.nip05
    photo.address = userProfile.picture
    banner.address = userProfile.banner
  }

  @MainActor
  private func saveProfile() async {
    guard canSave else { return }

    guard keyManager.selectedPrivateKeyHex != nil else {
      EfimerousManager.shared.showMessage("Private key required")
      return
    }

    isSaving = true
    guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .editProfile) else {
      isSaving = false
      return
    }

    let relayUrls = selectedRelayURLs()
    guard !relayUrls.isEmpty else {
      isSaving = false
      EfimerousManager.shared.showMessage("Select at least one relay")
      return
    }

    do {
      let name = normalizedUsername
      let about = normalizedAbout
      let nip05 = normalizedNIP05
      let picture = try await resolvedAddress(for: .photo, privateKeyHex: privateKeyHex)
      let bannerAddress = try await resolvedAddress(for: .banner, privateKeyHex: privateKeyHex)
      saveStatus = "Publishing"
      let draft = NIP01.profileMetadata(
        name: name,
        about: about,
        picture: picture,
        banner: bannerAddress,
        nip05: nip05,
        lud06: userProfile.lud06,
        lud16: userProfile.lud16
      )
      let profileEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)

      await OwnedIdentityEventStore.shared.enqueue(profileEvent.event)

      publish(profileEvent, to: relayUrls)
    } catch is CancellationError {
      isSaving = false
      saveStatus = nil
    } catch {
      isSaving = false
      saveStatus = nil
      presentAlert(title: "Couldn't Save Profile", message: userFacingMessage(for: error))
    }
  }

  /// The address to publish for `slot`: the one already published, or the
  /// address a picked picture gets once it is prepared and uploaded. An
  /// upload is remembered, so saving again after a failed publish does not
  /// upload the same picture twice.
  @MainActor
  private func resolvedAddress(
    for slot: ProfileImageSlot,
    privateKeyHex: String
  ) async throws -> String {
    guard var attachment = imageDraft(slot).attachment else {
      return imageDraft(slot).normalizedAddress
    }
    if let uploaded = attachment.uploadResult {
      return uploaded.url.absoluteString
    }

    guard let provider = fileCloudProviders.selectedProvider else {
      throw FileCloudUploadError.noProvider
    }
    guard MediaUploadPolicy.supports(.image, provider: provider) else {
      throw ComposerAttachmentError.providerDoesNotSupport(provider.title, attachment.kindLabel)
    }

    let attemptID = MediaUploadDebug.makeAttemptID()
    saveStatus = "Preparing \(slot.title)"
    let prepared = try await ComposerAttachmentProcessor.prepare(
      attachment,
      fullQuality: false,
      maximumByteCount: slot.maximumByteCount,
      optimizedImageLongEdge: slot.optimizedLongEdge
    )
    defer {
      if let disposableURL = prepared.disposableURL {
        ComposerAttachmentFileStore.remove(disposableURL)
      }
    }

    saveStatus = "Uploading \(slot.title)"
    let uploaded = try await FileCloudUploader.upload(
      prepared.uploadFile,
      using: provider,
      privateKeyHex: privateKeyHex,
      attemptID: attemptID
    )
    attachment.uploadResult = uploaded
    updateImage(slot) { $0.attachment = attachment }
    return uploaded.url.absoluteString
  }

  private func selectedRelayURLs() -> [URL] {
    NostrData.shared.storedRelays.activeRelayAddresses.compactMap { URL(string: $0) }
  }

  private func publish(_ profileEvent: PostEventContent, to relayUrls: [URL]) {
    var completedCount = 0
    var failedCount = 0
    var didPersistAcceptedEvent = false

    for relayUrl in relayUrls {
      profileEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
        Task { @MainActor in
          completedCount += 1

          switch result {
          case .success:
            if !didPersistAcceptedEvent {
              didPersistAcceptedEvent = nostrData.persistPublishedProfileMetadata(
                profileEvent.event)
            }
          case .failure:
            failedCount += 1
          }

          guard completedCount == relayUrls.count else { return }
          finishSaving(
            relayCount: relayUrls.count,
            failedCount: failedCount,
            didPersistAcceptedEvent: didPersistAcceptedEvent
          )
        }
      }
    }
  }

  @MainActor
  private func finishSaving(
    relayCount: Int,
    failedCount: Int,
    didPersistAcceptedEvent: Bool
  ) {
    isSaving = false
    saveStatus = nil

    guard failedCount < relayCount else {
      presentAlert(
        title: "Couldn't Save Profile",
        message: "No selected relay accepted the profile update."
      )
      return
    }

    if didPersistAcceptedEvent {
      EfimerousManager.shared.showMessage("Profile updated")
    } else {
      EfimerousManager.shared.showMessage("Profile saved. Sync pending")
    }

    didEditFields = false
    cleanupImages()
    dismiss()
  }

  private func imageDraft(_ slot: ProfileImageSlot) -> ProfileImageDraft {
    switch slot {
    case .photo: return photo
    case .banner: return banner
    }
  }

  private func updateImage(
    _ slot: ProfileImageSlot,
    _ change: (inout ProfileImageDraft) -> Void
  ) {
    switch slot {
    case .photo: change(&photo)
    case .banner: change(&banner)
    }
  }

  @MainActor
  private func startImport(_ item: PhotosPickerItem?, for slot: ProfileImageSlot) {
    guard let item else { return }

    imageDraft(slot).importTask?.cancel()
    let task = Task {
      await importImage(item, for: slot)
    }
    updateImage(slot) { $0.importTask = task }
  }

  @MainActor
  private func importImage(_ item: PhotosPickerItem, for slot: ProfileImageSlot) async {
    updateImage(slot) { $0.isImporting = true }
    var importedURL: URL?
    defer {
      updateImage(slot) {
        $0.isImporting = false
        $0.pickerItem = nil
        $0.importTask = nil
      }
    }

    do {
      guard
        let transferredFile = try await item.loadTransferable(
          type: ComposerTransferredFile.self
        )
      else {
        throw ComposerAttachmentError.couldNotPrepare(slot.title)
      }
      importedURL = transferredFile.url
      try Task.checkCancellation()

      let suggestedType = item.supportedContentTypes.first { $0.conforms(to: .image) }
      let imported = try await Task.detached(priority: .userInitiated) {
        let attachment = try ComposerAttachment(
          sourceURL: transferredFile.url,
          suggestedContentType: suggestedType
        )
        let preview = slot.previewPixelSize.flatMap {
          ProfileImagePreview.decode(contentsOf: transferredFile.url, maximumPixelSize: $0)
        }
        return ImportedProfileImage(attachment: attachment, preview: preview)
      }.value
      try Task.checkCancellation()

      guard imported.attachment.kind == .image else {
        throw ComposerAttachmentError.couldNotPrepare(slot.title)
      }

      cleanupImage(slot)
      updateImage(slot) {
        $0.attachment = imported.attachment
        $0.preview = imported.preview
      }
      didEditFields = true
      importedURL = nil
    } catch is CancellationError {
      if let importedURL {
        ComposerAttachmentFileStore.remove(importedURL)
      }
    } catch {
      if let importedURL {
        ComposerAttachmentFileStore.remove(importedURL)
      }
      presentAlert(title: "Couldn't Add \(slot.title)", message: userFacingMessage(for: error))
    }
  }

  /// Drops both a picked picture and the published address of `slot`, so the
  /// profile publishes none.
  @MainActor
  private func removeImage(_ slot: ProfileImageSlot) {
    cleanupImage(slot)
    updateImage(slot) { $0.address = "" }
    didEditFields = true
  }

  @MainActor
  private func cleanupImage(_ slot: ProfileImageSlot) {
    guard let attachment = imageDraft(slot).attachment else { return }
    ComposerAttachmentFileStore.remove(attachment.sourceURL)
    updateImage(slot) {
      $0.attachment = nil
      $0.preview = nil
    }
  }

  @MainActor
  private func cleanupImages() {
    cleanupImage(.photo)
    cleanupImage(.banner)
  }

  private func userFacingMessage(for error: Error) -> String {
    if let uploadError = error as? FileCloudUploadError {
      return uploadError.userMessage
    }

    let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    return message.isEmpty ? "The profile could not be saved." : message
  }

  @MainActor
  private func presentAlert(title: String, message: String) {
    profileAlert = ProfileEditorAlert(title: title, message: message)
  }

  private var nip05VerificationSystemImage: String {
    switch nip05CheckStatus {
    case .verified:
      return "checkmark.seal.fill"
    case .invalid:
      return "xmark.seal"
    case .checking:
      return "checkmark.seal"
    case .unchecked, .none:
      return "checkmark.seal"
    }
  }

  private func nip05CheckStatusLabel(for status: NIP05VerificationStatus) -> String {
    switch status {
    case .verified:
      return "Verified"
    case .invalid:
      return "Not Found"
    case .checking:
      return "Checking"
    case .unchecked:
      return "Ready"
    }
  }

  private func resetNIP05Check() {
    nip05CheckTask?.cancel()
    nip05CheckTask = nil
    nip05CheckStatus = nil
    nip05CheckURL = parsedNIP05?.url
    isCheckingNIP05 = false
  }

  @MainActor
  private func checkNIP05() {
    guard let parsedNIP05 else { return }

    let identifier = normalizedNIP05
    nip05CheckTask?.cancel()
    isCheckingNIP05 = true
    nip05CheckStatus = .checking
    nip05CheckURL = parsedNIP05.url

    nip05CheckTask = Task {
      let result = await NIP05Verifier.verify(publicKey: publicKey, nip05: identifier)

      await MainActor.run {
        guard normalizedNIP05 == identifier else { return }

        isCheckingNIP05 = false
        nip05CheckStatus = result?.status ?? .invalid
        nip05CheckURL = result?.verificationURL ?? parsedNIP05.url

        if result?.isVerified == true {
          EfimerousManager.shared.showMessage("NIP-05 verified")
        } else {
          EfimerousManager.shared.showMessage("NIP-05 not configured yet")
        }
      }
    }
  }
}
