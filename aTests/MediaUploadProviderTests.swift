import ImageIO
import NostrKit
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import a

final class MediaUploadProviderTests: XCTestCase {
  private var defaults: UserDefaults!
  private var suiteName: String!

  override func setUp() {
    super.setUp()
    suiteName = "MediaUploadProviderTests.\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDown() {
    defaults.removePersistentDomain(forName: suiteName)
    defaults = nil
    suiteName = nil
    super.tearDown()
  }

  func testSavingCustomServiceSelectsAndPersistsIt() {
    let store = FileCloudProviderStore(defaults: defaults)
    let custom = customProvider(id: "custom")

    store.save(custom)

    XCTAssertEqual(store.selectedProvider, custom)
    XCTAssertEqual(store.customProviders, [custom])

    let reloadedStore = FileCloudProviderStore(defaults: defaults)
    XCTAssertEqual(reloadedStore.selectedProvider, custom)
    XCTAssertEqual(reloadedStore.customProviders, [custom])
  }

  func testDisablingSelectedServiceDoesNotSilentlySelectAnother() {
    let store = FileCloudProviderStore(defaults: defaults)
    var custom = customProvider(id: "custom")
    store.save(custom)
    XCTAssertEqual(store.selectedProvider?.id, custom.id)

    custom.isEnabled = false
    store.save(custom)

    XCTAssertNil(store.selectedProvider)
    XCTAssertEqual(store.selectedProviderID, "")
    XCTAssertTrue(
      store.enabledProviders.contains(where: { $0.id == FileCloudProvider.nostrBuild.id })
    )
  }

  func testDeletingSelectedCustomServicePreservesBuiltInsWithoutFallbackSelection() {
    let store = FileCloudProviderStore(defaults: defaults)
    let custom = customProvider(id: "custom")
    store.save(custom)

    store.deleteCustomProviders(at: IndexSet(integer: 0))

    XCTAssertTrue(store.customProviders.isEmpty)
    XCTAssertEqual(store.builtInProviders.count, FileCloudProvider.defaultProviders.count)
    XCTAssertNil(store.selectedProvider)
  }

  func testBuiltInServiceOnlyPersistsEnabledState() throws {
    let store = FileCloudProviderStore(defaults: defaults)
    var editedBuiltIn = FileCloudProvider.nostrBuild
    editedBuiltIn.title = "Changed"
    editedBuiltIn.endpoint = "https://example.com/upload"
    editedBuiltIn.uploadMode = .raw
    editedBuiltIn.isEnabled = false

    store.save(editedBuiltIn)

    let saved = try XCTUnwrap(
      store.builtInProviders.first(where: { $0.id == FileCloudProvider.nostrBuild.id })
    )
    XCTAssertEqual(saved.title, FileCloudProvider.nostrBuild.title)
    XCTAssertEqual(saved.endpoint, FileCloudProvider.nostrBuild.endpoint)
    XCTAssertEqual(saved.uploadMode, FileCloudProvider.nostrBuild.uploadMode)
    XCTAssertFalse(saved.isEnabled)
  }

  func testFullQualityDefaultsOffAndPersists() {
    let store = FileCloudProviderStore(defaults: defaults)

    XCTAssertFalse(store.usesFullQualityUploads)

    store.setUsesFullQualityUploads(true)

    XCTAssertTrue(FileCloudProviderStore(defaults: defaults).usesFullQualityUploads)
  }

  func testAttachmentPolicyAllowsOnlyFourImagesOrOneOtherKind() {
    XCTAssertTrue(MediaUploadPolicy.canAdd(.image, to: []))
    XCTAssertTrue(MediaUploadPolicy.canAdd(.image, to: [.image, .image, .image]))
    XCTAssertFalse(MediaUploadPolicy.canAdd(.image, to: [.image, .image, .image, .image]))
    XCTAssertFalse(MediaUploadPolicy.canAdd(.video, to: [.image]))
    XCTAssertFalse(MediaUploadPolicy.canAdd(.image, to: [.video]))
    XCTAssertFalse(MediaUploadPolicy.canAdd(.file, to: [.file]))
  }

  func testComposerEmptyRelaySelectionDoesNotFallBackToActiveRelays() {
    XCTAssertTrue(ComposerRelaySelection.urls(from: []).isEmpty)
    let write = "wss://write.example"
    let read = "wss://read.example"
    let available = [write, read]
    XCTAssertEqual(ComposerRelaySelection.addresses(available: available, write: [write], selection: nil), [write])
    XCTAssertTrue(ComposerRelaySelection.addresses(available: available, write: [write], selection: []).isEmpty)
    XCTAssertEqual(
      ComposerRelaySelection.addresses(available: available, write: [write], selection: [read, "wss://removed.example"]),
      [read]
    )

    let selected = ComposerRelaySelection.urls(
      from: ["wss://relay.example.com", "wss://relay.second.example"]
    )
    XCTAssertEqual(
      Set(selected.map(\.absoluteString)),
      ["wss://relay.example.com", "wss://relay.second.example"]
    )
  }

  func testDefaultNostrBuildConfigurationMatchesCurrentNIP96Endpoint() {
    XCTAssertEqual(
      FileCloudProvider.nostrBuild.endpoint,
      "https://nostr.build/api/v2/nip96/upload"
    )
    XCTAssertEqual(FileCloudProvider.nostrBuild.uploadMode, .nip96)
    XCTAssertTrue(MediaUploadPolicy.supports(.image, provider: .nostrBuild))
    XCTAssertTrue(MediaUploadPolicy.supports(.video, provider: .nostrBuild))
    XCTAssertTrue(MediaUploadPolicy.supports(.audio, provider: .nostrBuild))
    XCTAssertFalse(MediaUploadPolicy.supports(.file, provider: .nostrBuild))
  }

  func testBlossomIsTheDefaultEncryptedBlobProvider() {
    let store = FileCloudProviderStore(defaults: defaults)

    XCTAssertEqual(store.encryptedBlobProvider, FileCloudProvider.blossom)
    XCTAssertEqual(FileCloudProvider.blossom.id, "blossom-nostr-download")
    XCTAssertEqual(FileCloudProvider.blossom.endpoint, "https://nostr.download/upload")
    XCTAssertEqual(FileCloudProvider.blossom.uploadMode, .blossom)
    XCTAssertTrue(MediaUploadPolicy.supports(.file, provider: .blossom))
  }

  func testLegacyEncryptedBlossomProviderMigratesWithoutChangingEnabledState() throws {
    let legacy = FileCloudProvider(
      id: FileCloudProvider.legacyNostrBuildBlossomID,
      title: "nostr.build Blossom",
      endpoint: "https://blossom.nostr.build/upload",
      uploadMode: .blossom,
      isEnabled: false
    )
    defaults.set(try JSONEncoder().encode([legacy]), forKey: "fileCloudProviders")
    defaults.set(legacy.id, forKey: "selectedFileCloudProviderID")

    let store = FileCloudProviderStore(defaults: defaults)

    let migrated = try XCTUnwrap(
      store.providers.first(where: { $0.id == FileCloudProvider.blossom.id })
    )
    XCTAssertEqual(migrated.endpoint, FileCloudProvider.blossom.endpoint)
    XCTAssertFalse(migrated.isEnabled)
    XCTAssertFalse(store.providers.contains(where: { $0.id == legacy.id }))
    XCTAssertEqual(store.selectedProviderID, "")
  }

  func testLegacyBlossomSelectionFollowsProviderMigration() throws {
    let legacy = FileCloudProvider(
      id: FileCloudProvider.legacyPrimalBlossomID,
      title: "Primal Blossom",
      endpoint: "https://blossom.primal.net/upload",
      uploadMode: .blossom,
      isEnabled: true
    )
    defaults.set(try JSONEncoder().encode([legacy]), forKey: "fileCloudProviders")
    defaults.set(legacy.id, forKey: "selectedFileCloudProviderID")

    let store = FileCloudProviderStore(defaults: defaults)

    XCTAssertEqual(store.selectedProvider, FileCloudProvider.blossom)
    XCTAssertEqual(store.selectedProviderID, FileCloudProvider.blossom.id)
  }

  func testEncryptedBlobProvidersPreferSelectedBlossomAndDeduplicateIt() {
    let store = FileCloudProviderStore(defaults: defaults)
    let custom = FileCloudProvider(
      id: "custom-blossom",
      title: "Custom Blossom",
      endpoint: "https://blossom.example.com/upload",
      uploadMode: .blossom,
      isEnabled: true
    )

    store.save(custom)

    XCTAssertEqual(
      store.encryptedBlobProviders.map(\.id),
      [custom.id, FileCloudProvider.blossom.id]
    )
  }

  func testDisablingBlossomRemovesEncryptedBlobProvider() {
    let store = FileCloudProviderStore(defaults: defaults)
    var blossom = FileCloudProvider.blossom
    blossom.isEnabled = false

    store.save(blossom)

    XCTAssertNil(store.encryptedBlobProvider)
  }

  func testNIP98AuthorizationUsesTheProvidedFileHash() throws {
    let fileHash = String(repeating: "ab", count: 32)
    let header = try NIP98.authorizationHeader(
      privateKeyHex: String(repeating: "01", count: 32),
      url: URL(string: "https://upload.example.com/files"),
      method: "post",
      payloadHash: fileHash
    )
    let encodedEvent = String(header.dropFirst("Nostr ".count))
    let eventData = try XCTUnwrap(Data(base64Encoded: encodedEvent))
    let event = try JSONDecoder().decode(Event.self, from: eventData)

    XCTAssertEqual(event.kind, .custom(27235))
    XCTAssertEqual(event.tags.first(where: { $0.id == "method" })?.otherInformation, ["POST"])
    XCTAssertEqual(event.tags.first(where: { $0.id == "payload" })?.otherInformation, [fileHash])
    XCTAssertNoThrow(try NostrEventFactory.validateEventSignature(event))
  }

  func testBlossomAuthorizationScopesUploadToServerAndHash() throws {
    let fileHash = String(repeating: "cd", count: 32)
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let header = try BlossomAuthorization.authorizationHeader(
      privateKeyHex: String(repeating: "01", count: 32),
      endpoint: try XCTUnwrap(URL(string: "https://blossom.example.com/upload")),
      payloadHash: fileHash,
      now: now
    )
    let eventData = try XCTUnwrap(Data(base64Encoded: String(header.dropFirst("Nostr ".count))))
    let event = try JSONDecoder().decode(Event.self, from: eventData)

    XCTAssertEqual(event.kind, .custom(24242))
    XCTAssertEqual(event.content, "Authorize upload")
    XCTAssertEqual(event.tags.first(where: { $0.id == "t" })?.otherInformation, ["upload"])
    XCTAssertEqual(event.tags.first(where: { $0.id == "x" })?.otherInformation, [fileHash])
    XCTAssertEqual(
      event.tags.first(where: { $0.id == "server" })?.otherInformation,
      ["blossom.example.com"]
    )
    XCTAssertEqual(
      event.tags.first(where: { $0.id == "expiration" })?.otherInformation,
      ["1700000300"]
    )
    XCTAssertNoThrow(try NostrEventFactory.validateEventSignature(event))
  }

  func testTextNoteIncludesNIP92MetadataForUploadedAttachment() {
    let draft = NIP01.textNote(
      content: "https://cdn.example.com/photo.jpg",
      mediaMetadata: [
        [
          ["url", "https://cdn.example.com/photo.jpg"],
          ["m", "image/jpeg"],
          ["dim", "1200x800"],
        ]
      ]
    )
    let metadata = draft.tags.first(where: { $0.id == "imeta" })?.otherInformation

    XCTAssertTrue(draft.nips.contains(.nip92))
    XCTAssertEqual(
      metadata,
      [
        "url https://cdn.example.com/photo.jpg",
        "m image/jpeg",
        "dim 1200x800",
      ]
    )
  }

  func testProfileMetadataPublishesPictureWithoutDroppingExistingFields() throws {
    let draft = NIP01.profileMetadata(
      name: "alice",
      about: "hello",
      picture: "https://cdn.example.com/avatar.jpg",
      nip05: "alice@example.com",
      lud06: "lnurl1example",
      lud16: "alice@example.com"
    )
    let metadata = try JSONDecoder().decode(
      NostrProfileMetadata.self,
      from: XCTUnwrap(draft.content.data(using: .utf8))
    )

    XCTAssertEqual(draft.kind, .setMetadata)
    XCTAssertEqual(metadata.picture, "https://cdn.example.com/avatar.jpg")
    XCTAssertEqual(metadata.nip05, "alice@example.com")
    XCTAssertEqual(metadata.lud06, "lnurl1example")
    XCTAssertEqual(metadata.lud16, "alice@example.com")
  }

  func testProfileMetadataRepublishesTheBannerItCannotEdit() throws {
    let draft = NIP01.profileMetadata(
      name: "alice",
      about: "hello",
      picture: "https://cdn.example.com/avatar.jpg",
      banner: " https://cdn.example.com/banner.jpg ",
      nip05: "alice@example.com"
    )
    let metadata = try JSONDecoder().decode(
      NostrProfileMetadata.self,
      from: XCTUnwrap(draft.content.data(using: .utf8))
    )

    XCTAssertEqual(draft.kind, .setMetadata)
    XCTAssertEqual(metadata.banner, "https://cdn.example.com/banner.jpg")
    XCTAssertEqual(metadata.picture, "https://cdn.example.com/avatar.jpg")
  }

  func testProfileMetadataWithoutABannerPublishesNoBannerKey() {
    let draft = NIP01.profileMetadata(name: "alice", about: "", picture: nil, banner: "  ")

    XCTAssertFalse(draft.content.contains("banner"))
  }

  func testProfileImagePreparationUsesTheSmallerAvatarBudget() async throws {
    let sourceURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("jpg")
    let image = UIGraphicsImageRenderer(size: CGSize(width: 2_048, height: 1_024)).image {
      context in
      UIColor.systemTeal.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 2_048, height: 1_024))
    }
    try XCTUnwrap(image.jpegData(compressionQuality: 1)).write(to: sourceURL)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let attachment = try ComposerAttachment(
      sourceURL: sourceURL,
      suggestedContentType: .jpeg
    )
    let prepared = try await ComposerAttachmentProcessor.prepare(
      attachment,
      fullQuality: false,
      maximumByteCount: MediaUploadPolicy.maximumProfileImageByteCount,
      optimizedImageLongEdge: MediaUploadPolicy.optimizedProfileImageLongEdge
    )
    defer {
      if let disposableURL = prepared.disposableURL {
        ComposerAttachmentFileStore.remove(disposableURL)
      }
    }

    let source = try XCTUnwrap(
      CGImageSourceCreateWithURL(prepared.uploadFile.fileURL as CFURL, nil)
    )
    let properties = try XCTUnwrap(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    )
    let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0

    XCTAssertLessThanOrEqual(max(width, height), MediaUploadPolicy.optimizedProfileImageLongEdge)
    XCTAssertLessThanOrEqual(
      prepared.uploadFile.byteCount,
      MediaUploadPolicy.maximumProfileImageByteCount
    )
  }

  func testProfileBannerKeepsMorePixelsThanAnAvatarWithinTheSameByteBudget() {
    XCTAssertGreaterThan(
      ProfileImageSlot.banner.optimizedLongEdge,
      ProfileImageSlot.photo.optimizedLongEdge
    )
    XCTAssertEqual(
      ProfileImageSlot.banner.maximumByteCount,
      ProfileImageSlot.photo.maximumByteCount
    )
    // A banner spans the screen: enough pixels for a 3x display of it.
    XCTAssertGreaterThanOrEqual(ProfileImageSlot.banner.optimizedLongEdge, 1_200)
  }

  func testProfileBannerPreparationUsesTheBannerEdgeAndBudget() async throws {
    let sourceURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("jpg")
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4_096, height: 1_024), format: format)
      .image { context in
        UIColor.systemIndigo.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 4_096, height: 1_024))
      }
    try XCTUnwrap(image.jpegData(compressionQuality: 1)).write(to: sourceURL)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let attachment = try ComposerAttachment(sourceURL: sourceURL, suggestedContentType: .jpeg)
    let prepared = try await ComposerAttachmentProcessor.prepare(
      attachment,
      fullQuality: false,
      maximumByteCount: ProfileImageSlot.banner.maximumByteCount,
      optimizedImageLongEdge: ProfileImageSlot.banner.optimizedLongEdge
    )
    defer {
      if let disposableURL = prepared.disposableURL {
        ComposerAttachmentFileStore.remove(disposableURL)
      }
    }

    let source = try XCTUnwrap(
      CGImageSourceCreateWithURL(prepared.uploadFile.fileURL as CFURL, nil)
    )
    let properties = try XCTUnwrap(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    )
    let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
    let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0

    XCTAssertLessThanOrEqual(max(width, height), ProfileImageSlot.banner.optimizedLongEdge)
    XCTAssertGreaterThan(width, ProfileImageSlot.photo.optimizedLongEdge)
    XCTAssertLessThanOrEqual(
      prepared.uploadFile.byteCount,
      ProfileImageSlot.banner.maximumByteCount
    )
  }

  func testProfileImagePreviewIsDecodedNoLargerThanRequested() throws {
    let sourceURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("jpg")
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let image = UIGraphicsImageRenderer(size: CGSize(width: 3_000, height: 1_000), format: format)
      .image { context in
        UIColor.systemOrange.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 3_000, height: 1_000))
      }
    try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: sourceURL)
    defer { try? FileManager.default.removeItem(at: sourceURL) }

    let preview = try XCTUnwrap(
      ProfileImagePreview.decode(contentsOf: sourceURL, maximumPixelSize: 1_200)
    )
    let pixelWidth = preview.size.width * preview.scale
    XCTAssertLessThanOrEqual(pixelWidth, 1_200)
    XCTAssertEqual(preview.size.width / preview.size.height, 3, accuracy: 0.05)
    XCTAssertNil(
      ProfileImagePreview.decode(
        contentsOf: sourceURL.appendingPathExtension("missing"),
        maximumPixelSize: 1_200
      )
    )
  }

  func testProfileImageDraftReadsThePublishedAddress() {
    var draft = ProfileImageDraft()
    XCTAssertFalse(draft.hasImage)
    XCTAssertNil(draft.url)

    draft.address = "  https://cdn.example.com/banner.jpg \n"
    XCTAssertEqual(draft.normalizedAddress, "https://cdn.example.com/banner.jpg")
    XCTAssertEqual(draft.url?.absoluteString, "https://cdn.example.com/banner.jpg")
    XCTAssertTrue(draft.hasImage)

    // An address with no scheme is kept to publish unchanged but never loaded.
    draft.address = "cdn.example.com/banner.jpg"
    XCTAssertNil(draft.url)
    XCTAssertTrue(draft.hasImage)

    draft.address = "   "
    XCTAssertFalse(draft.hasImage)
  }

  private func customProvider(id: String) -> FileCloudProvider {
    FileCloudProvider(
      id: id,
      title: "Example Upload",
      endpoint: "https://upload.example.com/files",
      uploadMode: .nip96,
      isEnabled: true
    )
  }
}
