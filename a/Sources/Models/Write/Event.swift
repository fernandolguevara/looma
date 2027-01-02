import Foundation
import CryptoKit
import NostrKit
import SwiftData
import SwiftUI
import secp256k1

enum NostrEventSigningError: LocalizedError {
  case invalidPrivateKey
  case invalidEvent
  case signingFailed

  var errorDescription: String? {
    switch self {
    case .invalidPrivateKey:
      return "The private key is invalid"
    case .invalidEvent:
      return "The event could not be encoded"
    case .signingFailed:
      return "The event could not be signed"
    }
  }
}

enum NostrCanonicalJSON {
  static func encode<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.withoutEscapingSlashes]
    return try encoder.encode(value)
  }
}

struct NostrSerializableEvent: Encodable {
  let id = 0
  let publicKey: String
  let createdAt: Timestamp
  let kind: EventKind
  let tags: [EventTag]
  let content: String

  func encode(to encoder: Encoder) throws {
    var container = encoder.unkeyedContainer()
    try container.encode(id)
    try container.encode(publicKey)
    try container.encode(createdAt)
    try container.encode(kind)
    try container.encode(tags)
    try container.encode(content)
  }
}

private struct NostrSignedEvent: Codable {
  let id: String
  let publicKey: String
  let createdAt: Timestamp
  let kind: EventKind
  let tags: [EventTag]
  let content: String
  let signature: String

  enum CodingKeys: String, CodingKey {
    case id
    case publicKey = "pubkey"
    case createdAt = "created_at"
    case kind
    case tags
    case content
    case signature = "sig"
  }
}

enum NostrEventFactory {
  private static let maxTimestampJitter = 60 * 60 * 24 * 2

  static func randomPastTimestamp() -> Timestamp {
    let jitter = Int.random(in: 0...maxTimestampJitter)
    return Timestamp(date: Date().addingTimeInterval(-Double(jitter)))
  }

  static func signedEvent(
    privateKeyHex: String,
    kind: EventKind,
    tags: [EventTag],
    content: String,
    createdAt: Timestamp
  ) throws -> Event {
    guard let privateKeyBytes = hex_decode(privateKeyHex), privateKeyBytes.count == 32 else {
      throw NostrEventSigningError.invalidPrivateKey
    }

    let privateKey = try secp256k1.Signing.PrivateKey(
      rawRepresentation: Data(privateKeyBytes)
    )
    let publicKey = hex_encode(Data(privateKey.publicKey.xonly.bytes))
    let serializableEvent = NostrSerializableEvent(
      publicKey: publicKey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content
    )
    let serializedEvent = try NostrCanonicalJSON.encode(serializableEvent)
    let eventID = hex_encode(Data(CryptoKit.SHA256.hash(data: serializedEvent)))
    let signature = try privateKey.schnorr.signature(for: serializedEvent)

    guard privateKey.publicKey.schnorr.isValidSignature(signature, for: serializedEvent) else {
      throw NostrEventSigningError.signingFailed
    }

    let signedEvent = NostrSignedEvent(
      id: eventID,
      publicKey: publicKey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
      signature: hex_encode(signature.rawRepresentation)
    )
    let signedEventJSON = try NostrCanonicalJSON.encode(signedEvent)

    guard let event = try? JSONDecoder().decode(Event.self, from: signedEventJSON) else {
      throw NostrEventSigningError.invalidEvent
    }
    return event
  }

  /// Whether the event's id is the hash of its content (NIP-01), without
  /// checking the signature.
  static func hasValidEventID(_ event: Event) -> Bool {
    let serializableEvent = NostrSerializableEvent(
      publicKey: event.publicKey,
      createdAt: event.createdAt,
      kind: event.kind,
      tags: event.tags,
      content: event.content
    )
    guard let serializedEvent = try? NostrCanonicalJSON.encode(serializableEvent) else { return false }
    return hex_encode(Data(CryptoKit.SHA256.hash(data: serializedEvent))) == event.id
  }

  static func validateEventSignature(_ event: Event) throws {
    let serializableEvent = NostrSerializableEvent(
      publicKey: event.publicKey,
      createdAt: event.createdAt,
      kind: event.kind,
      tags: event.tags,
      content: event.content
    )
    let serializedEvent = try NostrCanonicalJSON.encode(serializableEvent)
    let eventID = hex_encode(Data(CryptoKit.SHA256.hash(data: serializedEvent)))
    guard eventID == event.id,
      let publicKeyBytes = hex_decode(event.publicKey), publicKeyBytes.count == 32,
      let signatureBytes = hex_decode(event.signature), signatureBytes.count == 64
    else {
      throw NostrEventSigningError.invalidEvent
    }

    var compressedPublicKey = Data([0x02])
    compressedPublicKey.append(contentsOf: publicKeyBytes)
    let publicKey = try secp256k1.Signing.PublicKey(
      rawRepresentation: compressedPublicKey,
      format: .compressed
    )
    let signature = try secp256k1.Signing.SchnorrSignature(
      rawRepresentation: Data(signatureBytes)
    )
    guard publicKey.schnorr.isValidSignature(signature, for: serializedEvent) else {
      throw NostrEventSigningError.signingFailed
    }
  }
}

struct NostrWriteEventDraft {
  let kind: EventKind
  let tags: [EventTag]
  let content: String
  let nips: Set<NIP>

  enum NIP: String, Hashable {
    case nip01 = "NIP-01"
    case nip02 = "NIP-02"
    case nip09 = "NIP-09"
    case nip10 = "NIP-10"
    case nip22 = "NIP-22"
    case nip23 = "NIP-23"
    case nip24 = "NIP-24"
    case nip27 = "NIP-27"
    case nip92 = "NIP-92"
    case nip36 = "NIP-36"
    case nip25 = "NIP-25"
    case nip18 = "NIP-18"
    case nip51 = "NIP-51"
    case nip56 = "NIP-56"
    case nip68 = "NIP-68"
    case nip71 = "NIP-71"
    case nip88 = "NIP-88"
    case nipA0 = "NIP-A0"
  }
}

struct FileCloudUploadFile: Sendable {
  let fileURL: URL
  let fileName: String
  let mimeType: String
  let byteCount: Int64
  var metadataTags: [[String]] = []
}

struct FileCloudUploadResult: Sendable {
  let url: URL
  let metadataTags: [[String]]
}

enum MediaUploadDebug {
  static func makeAttemptID() -> String {
    String(UUID().uuidString.prefix(8)).uppercased()
  }

  static func log(_ attemptID: String, _ message: @autoclosure () -> String) {
    #if DEBUG
      print("[MediaUpload][\(attemptID)] \(message())")
    #endif
  }

  static func endpointLabel(_ url: URL?) -> String {
    guard let url else { return "invalid-url" }
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    components?.user = nil
    components?.password = nil
    components?.query = nil
    components?.fragment = nil
    return components?.url?.absoluteString ?? "invalid-url"
  }
}

enum MediaUploadContentKind: String, Sendable {
  case image
  case video
  case audio
  case file
}

enum MediaUploadPolicy {
  static let maximumImageCount = 4
  static let maximumUploadByteCount: Int64 = 20 * 1_024 * 1_024
  static let optimizedImageLongEdge = 2_560
  static let maximumProfileImageByteCount: Int64 = 5 * 1_024 * 1_024
  static let optimizedProfileImageLongEdge = 1_024
  /// A banner is a wide strip shown across the whole screen, so it keeps more
  /// pixels than an avatar. It shares the avatar's byte budget.
  static let optimizedProfileBannerLongEdge = 2_048

  static func maximumSourceByteCount(for kind: MediaUploadContentKind) -> Int64 {
    switch kind {
    case .image:
      return 60 * 1_024 * 1_024
    case .video:
      return 250 * 1_024 * 1_024
    case .audio, .file:
      return maximumUploadByteCount
    }
  }

  static func supports(_ kind: MediaUploadContentKind, provider: FileCloudProvider) -> Bool {
    switch provider.uploadMode {
    case .nostrImg:
      return kind == .image
    case .nostrBuild, .nip96:
      if provider.id == FileCloudProvider.nostrBuild.id {
        return kind != .file
      }
      return true
    case .blossom, .raw:
      return true
    }
  }

  static func canAdd(
    _ kind: MediaUploadContentKind,
    to existingKinds: [MediaUploadContentKind],
    maximumImageCount: Int = maximumImageCount
  ) -> Bool {
    guard !existingKinds.isEmpty else { return true }

    if kind == .image, existingKinds.allSatisfy({ $0 == .image }) {
      return existingKinds.count < maximumImageCount
    }

    return false
  }
}

struct FileCloudProvider: Identifiable, Codable, Equatable, Sendable {
  let id: String
  var title: String
  var endpoint: String
  var uploadMode: UploadMode
  var isEnabled: Bool

  var endpointURL: URL? {
    URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var isBuiltIn: Bool {
    Self.builtInProvider(id: id) != nil
  }

  enum UploadMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case nostrBuild
    case nip96
    case nostrImg
    case blossom
    case raw

    var id: String {
      rawValue
    }

    var title: String {
      switch self {
      case .nostrBuild: return "nostr.build"
      case .nip96: return "NIP-96"
      case .nostrImg: return "nostrimg"
      case .blossom: return "Blossom"
      case .raw: return "Raw body"
      }
    }

    var detail: String {
      switch self {
      case .nostrBuild: return "Multipart field fileToUpload with NIP-98 auth"
      case .nip96: return "Multipart field file with NIP-98 auth"
      case .nostrImg: return "Legacy image field"
      case .blossom: return "Immutable blob upload with BUD-11 auth"
      case .raw: return "Raw upload with file headers"
      }
    }

    var multipartFieldName: String? {
      switch self {
      case .nostrBuild: return "fileToUpload"
      case .nip96: return "file"
      case .nostrImg: return "image"
      case .blossom, .raw: return nil
      }
    }

    var requiresNIP98Authorization: Bool {
      switch self {
      case .nostrBuild, .nip96:
        return true
      case .nostrImg, .blossom, .raw:
        return false
      }
    }
  }

  static let nostrBuild = FileCloudProvider(
    id: "nostr-build",
    title: "nostr.build",
    endpoint: "https://nostr.build/api/v2/nip96/upload",
    uploadMode: .nip96,
    isEnabled: true
  )

  static let nostrImg = FileCloudProvider(
    id: "nostr-img",
    title: "nostrimg.com",
    endpoint: "https://nostrimg.com/api/upload",
    uploadMode: .nostrImg,
    isEnabled: false
  )

  static let blossom = FileCloudProvider(
    id: "blossom-nostr-download",
    title: "nostr.download Blossom",
    endpoint: "https://nostr.download/upload",
    uploadMode: .blossom,
    isEnabled: true
  )

  static let legacyNostrBuildBlossomID = "blossom-nostr-build"
  static let legacyPrimalBlossomID = "blossom-primal"

  static let voidCat = FileCloudProvider(
    id: "void-cat",
    title: "void.cat",
    endpoint: "https://void.cat/upload?cli=true",
    uploadMode: .raw,
    isEnabled: false
  )

  static var defaultProviders: [FileCloudProvider] {
    [.nostrBuild, .blossom, .nostrImg, .voidCat]
  }

  static var defaultProviderID: String {
    nostrBuild.id
  }

  static func builtInProvider(id: String) -> FileCloudProvider? {
    defaultProviders.first { $0.id == canonicalBuiltInID(id) }
  }

  static func canonicalBuiltInID(_ id: String) -> String {
    switch id {
    case legacyNostrBuildBlossomID, legacyPrimalBlossomID:
      return blossom.id
    default:
      return id
    }
  }

  static func legacyID(rawValue: Int) -> String {
    switch rawValue {
    case 0: return voidCat.id
    case 2: return nostrImg.id
    default: return nostrBuild.id
    }
  }
}

final class FileCloudProviderStore: ObservableObject {
  static let shared = FileCloudProviderStore()

  @Published private(set) var providers: [FileCloudProvider]
  @Published private(set) var selectedProviderID: String
  @Published private(set) var usesFullQualityUploads: Bool

  private let providersKey = "fileCloudProviders"
  private let selectedProviderIDKey = "selectedFileCloudProviderID"
  private let fullQualityUploadsKey = "usesFullQualityMediaUploads"
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    usesFullQualityUploads = defaults.bool(forKey: fullQualityUploadsKey)

    if let data = defaults.data(forKey: providersKey),
      let decodedProviders = try? JSONDecoder().decode([FileCloudProvider].self, from: data),
      !decodedProviders.isEmpty
    {
      providers = Self.refreshBuiltInProviders(decodedProviders)
    } else {
      providers = FileCloudProvider.defaultProviders
    }

    if let selectedID = defaults.string(forKey: selectedProviderIDKey), !selectedID.isEmpty {
      selectedProviderID = FileCloudProvider.canonicalBuiltInID(selectedID)
    } else if let legacyCloudService = defaults.object(forKey: "cloudService") as? Int {
      selectedProviderID = FileCloudProvider.legacyID(rawValue: legacyCloudService)
    } else {
      selectedProviderID = FileCloudProvider.defaultProviderID
    }

    normalizeSelection()

    persist()
  }

  private static func refreshBuiltInProviders(_ storedProviders: [FileCloudProvider]) -> [FileCloudProvider] {
    var seenProviderIDs = Set<String>()
    var providers = storedProviders.compactMap { provider -> FileCloudProvider? in
      let refreshedProvider: FileCloudProvider
      switch provider.id {
      case FileCloudProvider.nostrBuild.id:
        refreshedProvider = FileCloudProvider.nostrBuild
      case FileCloudProvider.nostrImg.id:
        refreshedProvider = FileCloudProvider.nostrImg
      case FileCloudProvider.blossom.id,
        FileCloudProvider.legacyNostrBuildBlossomID,
        FileCloudProvider.legacyPrimalBlossomID:
        refreshedProvider = FileCloudProvider.blossom
      case FileCloudProvider.voidCat.id:
        refreshedProvider = FileCloudProvider.voidCat
      default:
        refreshedProvider = provider
      }

      guard seenProviderIDs.insert(refreshedProvider.id).inserted else { return nil }
      var preservedProvider = refreshedProvider
      preservedProvider.isEnabled = provider.isEnabled
      return preservedProvider
    }

    for defaultProvider in FileCloudProvider.defaultProviders
    where !providers.contains(where: { $0.id == defaultProvider.id }) {
      providers.append(defaultProvider)
    }

    return providers
  }

  var enabledProviders: [FileCloudProvider] {
    providers.filter(\.isEnabled)
  }

  var builtInProviders: [FileCloudProvider] {
    providers.filter(\.isBuiltIn)
  }

  var customProviders: [FileCloudProvider] {
    providers.filter { !$0.isBuiltIn }
  }

  var selectedProvider: FileCloudProvider? {
    providers.first { $0.id == selectedProviderID && $0.isEnabled }
  }

  var selectedProviderTitle: String {
    selectedProvider?.title ?? "No provider"
  }

  var encryptedBlobProvider: FileCloudProvider? {
    encryptedBlobProviders.first
  }

  var encryptedBlobProviders: [FileCloudProvider] {
    var result: [FileCloudProvider] = []
    if let selectedProvider, selectedProvider.uploadMode == .blossom {
      result.append(selectedProvider)
    }

    result.append(contentsOf: providers.filter { provider in
      provider.isEnabled
        && provider.uploadMode == .blossom
        && !result.contains(where: { $0.id == provider.id })
    })

    return result
  }

  func select(_ provider: FileCloudProvider) {
    guard providers.contains(where: { $0.id == provider.id && $0.isEnabled }) else { return }

    selectedProviderID = provider.id
    persistSelection()
  }

  func setUsesFullQualityUploads(_ enabled: Bool) {
    guard usesFullQualityUploads != enabled else { return }
    usesFullQualityUploads = enabled
    defaults.set(enabled, forKey: fullQualityUploadsKey)
  }

  func save(_ provider: FileCloudProvider) {
    let hadSelectedProvider = selectedProvider != nil
    let savedProvider: FileCloudProvider
    if var builtInProvider = FileCloudProvider.builtInProvider(id: provider.id) {
      builtInProvider.isEnabled = provider.isEnabled
      savedProvider = builtInProvider
    } else {
      savedProvider = provider
    }

    let isNewProvider = !providers.contains { $0.id == savedProvider.id }

    if let index = providers.firstIndex(where: { $0.id == savedProvider.id }) {
      providers[index] = savedProvider
    } else {
      providers.append(savedProvider)
    }

    normalizeSelection(
      preferredProviderID: savedProvider.isEnabled && (isNewProvider || !hadSelectedProvider)
        ? savedProvider.id
        : nil
    )

    persist()
  }

  func deleteCustomProviders(at offsets: IndexSet) {
    let providerIDs = offsets.compactMap { index in
      customProviders.indices.contains(index) ? customProviders[index].id : nil
    }
    providers.removeAll { providerIDs.contains($0.id) && !$0.isBuiltIn }
    normalizeSelection()

    persist()
  }

  func resetToDefaults() {
    providers = FileCloudProvider.defaultProviders
    selectedProviderID = FileCloudProvider.defaultProviderID
    persist()
  }

  private func persist() {
    if let data = try? JSONEncoder().encode(providers) {
      defaults.set(data, forKey: providersKey)
    }

    persistSelection()
  }

  private func persistSelection() {
    defaults.set(selectedProviderID, forKey: selectedProviderIDKey)
  }

  private func normalizeSelection(preferredProviderID: String? = nil) {
    if let preferredProviderID,
      providers.contains(where: { $0.id == preferredProviderID && $0.isEnabled })
    {
      selectedProviderID = preferredProviderID
      return
    }

    if providers.contains(where: { $0.id == selectedProviderID && $0.isEnabled }) {
      return
    }

    selectedProviderID = ""
  }
}

enum FileCloudUploadError: LocalizedError {
  case noProvider
  case noEncryptedBlobProvider
  case authorizationRequired(String)
  case invalidEndpoint(String)
  case unsupportedServiceResponse(String)
  case transportFailed(String, String)
  case uploadFailed(String, Int, String)
  case invalidResponse(String)
  case unreadableFile(String)

  var errorDescription: String? {
    switch self {
    case .noProvider:
      return "No media upload service is active."
    case .noEncryptedBlobProvider:
      return "No encrypted attachment service is active."
    case .authorizationRequired(let provider):
      return "\(provider) needs a saved private key to upload."
    case .invalidEndpoint(let provider):
      return "\(provider) has an invalid upload URL."
    case .unsupportedServiceResponse(let provider):
      return "\(provider) did not return a file URL."
    case .transportFailed(let provider, let message):
      return "\(provider) could not be reached. \(message)"
    case .uploadFailed(let provider, let statusCode, let body):
      return "\(provider) rejected the upload (\(statusCode)). \(body)"
    case .invalidResponse(let provider):
      return "\(provider) returned an invalid response."
    case .unreadableFile(let fileName):
      return "\(fileName) could not be read for upload."
    }
  }

  var recoverySuggestion: String? {
    switch self {
    case .noProvider:
      return "Open Settings, then Media Upload, and enable a service."
    case .noEncryptedBlobProvider:
      return "Open Settings, then Media Upload, and enable a Blossom service."
    case .authorizationRequired:
      return "Save or select a private key before posting media."
    case .uploadFailed(_, 401, _), .uploadFailed(_, 403, _):
      return "This provider may require NIP-98 auth or a different endpoint."
    case .uploadFailed(_, 413, _):
      return "Try a smaller attachment."
    case .invalidEndpoint:
      return "Open Settings and edit the provider URL."
    case .transportFailed:
      return "Check the provider URL or try another service."
    case .unsupportedServiceResponse:
      return "Open Settings and try another upload mode."
    case .invalidResponse:
      return "Try another provider."
    default:
      return nil
    }
  }

  var userMessage: String {
    let base = errorDescription ?? "Upload failed."
    if let recoverySuggestion {
      return "\(base) \(recoverySuggestion)"
    }
    return base
  }
}

enum FileCloudUploader {
  private static let streamChunkSize = 256 * 1_024

  static func upload(
    _ file: FileCloudUploadFile,
    using provider: FileCloudProvider,
    privateKeyHex: String? = nil,
    attemptID: String = MediaUploadDebug.makeAttemptID()
  ) async throws -> FileCloudUploadResult {
    MediaUploadDebug.log(
      attemptID,
      "HASH start bytes=\(file.byteCount) mime=\(file.mimeType) extension=\(file.fileURL.pathExtension.lowercased())"
    )
    let payloadHash = try sha256Hex(of: file)
    MediaUploadDebug.log(attemptID, "HASH complete sha256=\(payloadHash.prefix(12))...")

    switch provider.uploadMode {
    case .blossom:
      return try await uploadBlossom(
        file,
        using: provider,
        privateKeyHex: privateKeyHex,
        payloadHash: payloadHash,
        attemptID: attemptID
      )
    case .raw:
      return try await uploadRaw(
        file,
        using: provider,
        privateKeyHex: privateKeyHex,
        payloadHash: payloadHash,
        attemptID: attemptID
      )
    case .nostrBuild, .nip96, .nostrImg:
      return try await uploadMultipart(
        file,
        using: provider,
        privateKeyHex: privateKeyHex,
        payloadHash: payloadHash,
        attemptID: attemptID
      )
    }
  }

  private static func uploadBlossom(
    _ file: FileCloudUploadFile,
    using provider: FileCloudProvider,
    privateKeyHex: String?,
    payloadHash: String,
    attemptID: String
  ) async throws -> FileCloudUploadResult {
    guard let endpoint = provider.endpointURL else {
      throw FileCloudUploadError.invalidEndpoint(provider.title)
    }
    guard let privateKeyHex,
      let privateKeyBytes = hex_decode(privateKeyHex),
      privateKeyBytes.count == 32
    else {
      throw FileCloudUploadError.authorizationRequired(provider.title)
    }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "PUT"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(file.mimeType, forHTTPHeaderField: "Content-Type")
    request.setValue(String(file.byteCount), forHTTPHeaderField: "Content-Length")
    request.setValue(payloadHash, forHTTPHeaderField: "X-SHA-256")
    request.setValue(
      try BlossomAuthorization.authorizationHeader(
        privateKeyHex: privateKeyHex,
        endpoint: endpoint,
        payloadHash: payloadHash
      ),
      forHTTPHeaderField: "Authorization"
    )

    MediaUploadDebug.log(
      attemptID,
      "REQUEST ready mode=blossom endpoint=\(MediaUploadDebug.endpointLabel(endpoint)) bodyBytes=\(file.byteCount) auth=true"
    )

    return try await performUpload(
      request: request,
      bodyFileURL: file.fileURL,
      file: file,
      payloadHash: payloadHash,
      provider: provider,
      fallbackMimeType: file.mimeType,
      attemptID: attemptID
    )
  }

  private static func uploadRaw(
    _ file: FileCloudUploadFile,
    using provider: FileCloudProvider,
    privateKeyHex: String?,
    payloadHash: String,
    attemptID: String
  ) async throws -> FileCloudUploadResult {
    guard let endpoint = provider.endpointURL else {
      throw FileCloudUploadError.invalidEndpoint(provider.title)
    }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue(file.mimeType, forHTTPHeaderField: "Content-Type")
    request.setValue(file.mimeType, forHTTPHeaderField: "V-Content-Type")
    request.setValue(file.fileName, forHTTPHeaderField: "V-Filename")
    request.setValue(String(file.byteCount), forHTTPHeaderField: "Content-Length")
    try authorizeIfNeeded(
      &request,
      provider: provider,
      privateKeyHex: privateKeyHex,
      payloadHash: payloadHash,
      attemptID: attemptID
    )

    MediaUploadDebug.log(
      attemptID,
      "REQUEST ready mode=raw endpoint=\(MediaUploadDebug.endpointLabel(endpoint)) bodyBytes=\(file.byteCount) auth=\(provider.uploadMode.requiresNIP98Authorization)"
    )

    return try await performUpload(
      request: request,
      bodyFileURL: file.fileURL,
      file: file,
      payloadHash: payloadHash,
      provider: provider,
      fallbackMimeType: file.mimeType,
      attemptID: attemptID
    )
  }

  private static func uploadMultipart(
    _ file: FileCloudUploadFile,
    using provider: FileCloudProvider,
    privateKeyHex: String?,
    payloadHash: String,
    attemptID: String
  ) async throws -> FileCloudUploadResult {
    guard let endpoint = provider.endpointURL else {
      throw FileCloudUploadError.invalidEndpoint(provider.title)
    }

    guard let fieldName = provider.uploadMode.multipartFieldName else {
      throw FileCloudUploadError.invalidResponse(provider.title)
    }

    let boundary = "UploadBoundary-\(UUID().uuidString)"
    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    let bodyFileURL = try multipartBodyFile(
      boundary: boundary,
      fieldName: fieldName,
      file: file,
      fields: multipartFields(for: file, provider: provider),
      attemptID: attemptID
    )
    defer { try? FileManager.default.removeItem(at: bodyFileURL) }

    if let bodyByteCount = try? bodyFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
      request.setValue(String(bodyByteCount), forHTTPHeaderField: "Content-Length")
    }
    try authorizeIfNeeded(
      &request,
      provider: provider,
      privateKeyHex: privateKeyHex,
      payloadHash: payloadHash,
      attemptID: attemptID
    )

    MediaUploadDebug.log(
      attemptID,
      "REQUEST ready mode=\(provider.uploadMode.rawValue) endpoint=\(MediaUploadDebug.endpointLabel(endpoint)) bodyBytes=\(request.value(forHTTPHeaderField: "Content-Length") ?? "unknown") fileBytes=\(file.byteCount) auth=\(provider.uploadMode.requiresNIP98Authorization)"
    )

    return try await performUpload(
      request: request,
      bodyFileURL: bodyFileURL,
      file: file,
      payloadHash: payloadHash,
      provider: provider,
      fallbackMimeType: file.mimeType,
      attemptID: attemptID
    )
  }

  private static func multipartFields(
    for file: FileCloudUploadFile,
    provider: FileCloudProvider
  ) -> [(String, String)] {
    switch provider.uploadMode {
    case .nip96:
      return [
        ("content_type", file.mimeType),
        ("size", "\(file.byteCount)"),
      ]
    case .nostrBuild, .nostrImg, .blossom, .raw:
      return []
    }
  }

  private static func authorizeIfNeeded(
    _ request: inout URLRequest,
    provider: FileCloudProvider,
    privateKeyHex: String?,
    payloadHash: String,
    attemptID: String
  ) throws {
    guard provider.uploadMode.requiresNIP98Authorization else {
      MediaUploadDebug.log(attemptID, "AUTH skipped mode=\(provider.uploadMode.rawValue)")
      return
    }
    guard let privateKeyHex,
      let privateKeyBytes = hex_decode(privateKeyHex),
      privateKeyBytes.count == 32
    else {
      MediaUploadDebug.log(attemptID, "AUTH failed reason=missing-or-invalid-private-key")
      throw FileCloudUploadError.authorizationRequired(provider.title)
    }

    request.setValue(
      try NIP98.authorizationHeader(
        privateKeyHex: privateKeyHex,
        url: request.url,
        method: request.httpMethod ?? "POST",
        payloadHash: payloadHash
      ),
      forHTTPHeaderField: "Authorization"
    )
    MediaUploadDebug.log(attemptID, "AUTH signed kind=27235 payload=\(payloadHash.prefix(12))...")
  }

  private static func multipartBodyFile(
    boundary: String,
    fieldName: String,
    file: FileCloudUploadFile,
    fields: [(String, String)],
    attemptID: String
  ) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("a-media-uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let bodyURL = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("multipart")
    guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil) else {
      throw FileCloudUploadError.unreadableFile(file.fileName)
    }

    let output = try FileHandle(forWritingTo: bodyURL)
    defer { try? output.close() }

    for field in fields {
      try output.write(contentsOf: Data("--\(boundary)\r\n".utf8))
      try output.write(
        contentsOf: Data(
          "Content-Disposition: form-data; name=\"\(field.0)\"\r\n\r\n\(field.1)\r\n".utf8
        )
      )
    }

    try output.write(contentsOf: Data("--\(boundary)\r\n".utf8))
    try output.write(
      contentsOf: Data(
        "Content-Disposition: form-data; name=\"\(fieldName)\"; filename=\"\(escapedFilename(file.fileName))\"\r\n".utf8
      )
    )
    try output.write(contentsOf: Data("Content-Type: \(file.mimeType)\r\n\r\n".utf8))

    let input = try FileHandle(forReadingFrom: file.fileURL)
    defer { try? input.close() }

    while let chunk = try input.read(upToCount: streamChunkSize), !chunk.isEmpty {
      try Task.checkCancellation()
      try output.write(contentsOf: chunk)
    }

    try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    MediaUploadDebug.log(
      attemptID,
      "MULTIPART built field=\(fieldName) extraFields=\(fields.map(\.0).joined(separator: ","))"
    )
    return bodyURL
  }

  private static func performUpload(
    request: URLRequest,
    bodyFileURL: URL,
    file: FileCloudUploadFile,
    payloadHash: String,
    provider: FileCloudProvider,
    fallbackMimeType: String,
    attemptID: String
  ) async throws -> FileCloudUploadResult {
    let data: Data
    let response: URLResponse
    let startedAt = Date()

    MediaUploadDebug.log(attemptID, "UPLOAD start provider=\(provider.title)")

    do {
      (data, response) = try await URLSession.shared.upload(for: request, fromFile: bodyFileURL)
    } catch {
      MediaUploadDebug.log(
        attemptID,
        "UPLOAD transport-failed elapsedMs=\(elapsedMilliseconds(since: startedAt)) error=\(error.localizedDescription)"
      )
      throw FileCloudUploadError.transportFailed(provider.title, error.localizedDescription)
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      MediaUploadDebug.log(attemptID, "UPLOAD invalid-response type=\(type(of: response))")
      throw FileCloudUploadError.invalidResponse(provider.title)
    }

    MediaUploadDebug.log(
      attemptID,
      "RESPONSE status=\(httpResponse.statusCode) elapsedMs=\(elapsedMilliseconds(since: startedAt)) bytes=\(data.count) contentType=\(httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "unknown")"
    )

    guard (200..<300).contains(httpResponse.statusCode) else {
      let body = uploadErrorMessage(from: data)
      MediaUploadDebug.log(attemptID, "RESPONSE rejected body=\(body)")
      throw FileCloudUploadError.uploadFailed(provider.title, httpResponse.statusCode, body)
    }

    guard let parsedResult = parseUploadResult(
      data,
      fallbackMimeType: fallbackMimeType
    ) else {
      MediaUploadDebug.log(
        attemptID,
        "PARSE failed body=\(clipped(String(data: data, encoding: .utf8) ?? "<non-utf8>"))"
      )
      throw FileCloudUploadError.unsupportedServiceResponse(provider.title)
    }

    let result = completingMetadata(
      parsedResult,
      file: file,
      payloadHash: payloadHash
    )
    if provider.uploadMode == .blossom {
      let returnedHash = result.metadataTags.first(where: { $0.first == "x" })?.dropFirst().first
      guard returnedHash?.lowercased() == payloadHash.lowercased() else {
        MediaUploadDebug.log(
          attemptID,
          "INTEGRITY failed expected=\(payloadHash.prefix(12)) returned=\(returnedHash?.prefix(12) ?? "missing")"
        )
        throw FileCloudUploadError.invalidResponse(provider.title)
      }
    }
    MediaUploadDebug.log(
      attemptID,
      "UPLOAD complete host=\(result.url.host ?? "unknown") extension=\(result.url.pathExtension.lowercased()) tags=\(result.metadataTags.compactMap(\.first).joined(separator: ","))"
    )
    return result
  }

  private static func elapsedMilliseconds(since date: Date) -> Int {
    Int(Date().timeIntervalSince(date) * 1_000)
  }

  private static func completingMetadata(
    _ result: FileCloudUploadResult,
    file: FileCloudUploadFile,
    payloadHash: String
  ) -> FileCloudUploadResult {
    var tags = result.metadataTags.filter { !$0.isEmpty }

    for tag in file.metadataTags where !tags.contains(where: { $0.first == tag.first }) {
      tags.append(tag)
    }
    if !tags.contains(where: { $0.first == "ox" }) {
      tags.append(["ox", payloadHash])
    }
    if !tags.contains(where: { $0.first == "size" }) {
      tags.append(["size", String(file.byteCount)])
    }

    return FileCloudUploadResult(url: result.url, metadataTags: tags)
  }

  private static func sha256Hex(of file: FileCloudUploadFile) throws -> String {
    guard FileManager.default.isReadableFile(atPath: file.fileURL.path) else {
      throw FileCloudUploadError.unreadableFile(file.fileName)
    }

    let handle = try FileHandle(forReadingFrom: file.fileURL)
    defer { try? handle.close() }

    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: streamChunkSize), !chunk.isEmpty {
      try Task.checkCancellation()
      hasher.update(data: chunk)
    }

    return hex_encode(Data(hasher.finalize()))
  }

  private static func escapedFilename(_ filename: String) -> String {
    filename
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: "\"", with: "_")
      .replacingOccurrences(of: "\r", with: "_")
      .replacingOccurrences(of: "\n", with: "_")
  }

  private static func parseUploadResult(
    _ data: Data,
    fallbackMimeType: String
  ) -> FileCloudUploadResult? {
    if let descriptor = try? JSONDecoder().decode(BlossomBlobDescriptor.self, from: data),
      let url = URL(string: descriptor.url),
      url.scheme?.hasPrefix("http") == true
    {
      return FileCloudUploadResult(
        url: url,
        metadataTags: [
          ["url", url.absoluteString],
          ["x", descriptor.sha256],
          ["size", String(descriptor.size)],
          ["m", descriptor.type ?? fallbackMimeType],
        ]
      )
    }

    if let tags = try? JSONDecoder().decode([[String]].self, from: data),
      let url = url(fromNIP94Tags: tags)
    {
      return FileCloudUploadResult(
        url: url,
        metadataTags: normalizedMetadataTags(tags, url: url, fallbackMimeType: fallbackMimeType)
      )
    }

    if let json = try? JSONSerialization.jsonObject(with: data) {
      if let tags = recursiveNostrBuildTags(in: json, fallbackMimeType: fallbackMimeType),
        let url = url(fromNIP94Tags: tags)
      {
        return FileCloudUploadResult(
          url: url,
          metadataTags: normalizedMetadataTags(tags, url: url, fallbackMimeType: fallbackMimeType)
        )
      }

      if let tags = recursiveNIP94Tags(in: json), let url = url(fromNIP94Tags: tags) {
        return FileCloudUploadResult(
          url: url,
          metadataTags: normalizedMetadataTags(tags, url: url, fallbackMimeType: fallbackMimeType)
        )
      }

      if let url = recursiveURL(in: json) {
        return FileCloudUploadResult(
          url: url,
          metadataTags: fallbackMetadataTags(url: url, fallbackMimeType: fallbackMimeType)
        )
      }
    }

    if let text = String(data: data, encoding: .utf8),
      let url = URL(string: text.trimmingCharacters(in: CharacterSet(charactersIn: "\"\n\r\t "))),
      url.scheme?.hasPrefix("http") == true
    {
      return FileCloudUploadResult(
        url: url,
        metadataTags: fallbackMetadataTags(url: url, fallbackMimeType: fallbackMimeType)
      )
    }

    return nil
  }

  private struct BlossomBlobDescriptor: Decodable {
    let url: String
    let sha256: String
    let size: Int64
    let type: String?
  }

  private static func url(fromNIP94Tags tags: [[String]]) -> URL? {
    tags.first { $0.first == "url" }
      .flatMap { $0.dropFirst().first }
      .flatMap(URL.init(string:))
  }

  private static func normalizedMetadataTags(
    _ tags: [[String]],
    url: URL,
    fallbackMimeType: String
  ) -> [[String]] {
    var normalizedTags = tags.filter { !$0.isEmpty }

    if !normalizedTags.contains(where: { $0.first == "url" }) {
      normalizedTags.insert(["url", url.absoluteString], at: 0)
    }

    if !normalizedTags.contains(where: { $0.first == "m" }) {
      normalizedTags.append(["m", fallbackMimeType])
    }

    return normalizedTags
  }

  private static func fallbackMetadataTags(
    url: URL,
    fallbackMimeType: String
  ) -> [[String]] {
    [["url", url.absoluteString], ["m", fallbackMimeType]]
  }

  private static func uploadErrorMessage(from data: Data) -> String {
    if let json = try? JSONSerialization.jsonObject(with: data),
      let message = recursiveString(in: json, keys: ["message", "error", "reason", "detail"])
    {
      return clipped(message)
    }

    if let text = String(data: data, encoding: .utf8),
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    {
      return clipped(text)
    }

    return "The service did not accept the file."
  }

  private static func clipped(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 180 else { return trimmed }
    return "\(trimmed.prefix(180))..."
  }

  private static func recursiveURL(in value: Any) -> URL? {
    if let string = value as? String,
      let url = URL(string: string),
      url.scheme?.hasPrefix("http") == true
    {
      return url
    }

    if let dictionary = value as? [String: Any] {
      for key in ["url", "link", "src", "href"] {
        if let nested = dictionary[key], let url = recursiveURL(in: nested) {
          return url
        }
      }

      for nested in dictionary.values {
        if let url = recursiveURL(in: nested) {
          return url
        }
      }
    }

    if let array = value as? [Any] {
      for nested in array {
        if let url = recursiveURL(in: nested) {
          return url
        }
      }
    }

    return nil
  }

  private static func recursiveString(in value: Any, keys: [String]) -> String? {
    if let string = value as? String, !string.isEmpty {
      return string
    }

    if let dictionary = value as? [String: Any] {
      for key in keys {
        if let nested = dictionary[key], let string = recursiveString(in: nested, keys: keys) {
          return string
        }
      }

      for nested in dictionary.values {
        if let string = recursiveString(in: nested, keys: keys) {
          return string
        }
      }
    }

    if let array = value as? [Any] {
      for nested in array {
        if let string = recursiveString(in: nested, keys: keys) {
          return string
        }
      }
    }

    return nil
  }

  private static func recursiveNostrBuildTags(
    in value: Any,
    fallbackMimeType: String
  ) -> [[String]]? {
    if let dictionary = value as? [String: Any] {
      if let tags = nostrBuildTags(from: dictionary, fallbackMimeType: fallbackMimeType) {
        return tags
      }

      for key in ["data", "file", "files", "result"] {
        if let nested = dictionary[key],
          let tags = recursiveNostrBuildTags(in: nested, fallbackMimeType: fallbackMimeType)
        {
          return tags
        }
      }

      for nested in dictionary.values {
        if let tags = recursiveNostrBuildTags(in: nested, fallbackMimeType: fallbackMimeType) {
          return tags
        }
      }
    }

    if let array = value as? [Any] {
      for nested in array {
        if let tags = recursiveNostrBuildTags(in: nested, fallbackMimeType: fallbackMimeType) {
          return tags
        }
      }
    }

    return nil
  }

  private static func nostrBuildTags(
    from dictionary: [String: Any],
    fallbackMimeType: String
  ) -> [[String]]? {
    guard let urlString = dictionary["url"] as? String,
      URL(string: urlString)?.scheme?.hasPrefix("http") == true
    else {
      return nil
    }

    var tags = [["url", urlString]]
    tags.append(["m", (dictionary["mime"] as? String) ?? fallbackMimeType])

    if let sha256 = stringValue(dictionary["sha256"]) {
      tags.append(["x", sha256])
    }

    if let originalSHA256 = stringValue(dictionary["original_sha256"]) {
      tags.append(["ox", originalSHA256])
    }

    if let size = stringValue(dictionary["size"]) {
      tags.append(["size", size])
    }

    if let dimensions = dictionary["dimensions"] as? [String: Any],
      let width = stringValue(dimensions["width"]),
      let height = stringValue(dimensions["height"])
    {
      tags.append(["dim", "\(width)x\(height)"])
    }

    if let blurhash = stringValue(dictionary["blurhash"]) {
      tags.append(["blurhash", blurhash])
    }

    return tags
  }

  private static func stringValue(_ value: Any?) -> String? {
    switch value {
    case let string as String:
      return string.isEmpty ? nil : string
    case let int as Int:
      return String(int)
    case let double as Double:
      return double.rounded() == double ? String(Int(double)) : String(double)
    case let number as NSNumber:
      return number.stringValue
    default:
      return nil
    }
  }

  private static func recursiveNIP94Tags(in value: Any) -> [[String]]? {
    if let dictionary = value as? [String: Any] {
      for key in ["tags", "nip94", "metadata"] {
        if let nested = dictionary[key], let tags = recursiveNIP94Tags(in: nested) {
          return tags
        }
      }

      for nested in dictionary.values {
        if let tags = recursiveNIP94Tags(in: nested) {
          return tags
        }
      }
    }

    guard let array = value as? [Any] else {
      return nil
    }

    let directTags = array.compactMap(tagStrings)
    if directTags.count == array.count, url(fromNIP94Tags: directTags) != nil {
      return directTags
    }

    for nested in array {
      if let tags = recursiveNIP94Tags(in: nested) {
        return tags
      }
    }

    return nil
  }

  private static func tagStrings(from value: Any) -> [String]? {
    guard let array = value as? [Any], !array.isEmpty else {
      return nil
    }

    var strings: [String] = []
    for item in array {
      guard let string = item as? String else {
        return nil
      }
      strings.append(string)
    }

    return strings
  }
}

enum NIP01 {
  private struct ProfileMetadata: Encodable {
    let name: String
    let about: String
    let picture: String?
    let banner: String?
    let nip05: String?
    let lud06: String?
    let lud16: String?
  }

  static func textNote(
    content: String,
    isSensitive: Bool = false,
    sensitiveReason: String? = nil,
    mediaMetadata: [[[String]]] = [],
    parseProfileMentions: Bool = true,
    quoteTarget: NIP18.QuoteTarget? = nil
  ) -> NostrWriteEventDraft {
    let enriched = socialContentTags(
      content: content,
      isSensitive: isSensitive,
      sensitiveReason: sensitiveReason,
      mediaMetadata: mediaMetadata,
      parseProfileMentions: parseProfileMentions,
      quoteTarget: quoteTarget,
      baseNIP: .nip01
    )

    return NostrWriteEventDraft(
      kind: .textNote,
      tags: enriched.tags,
      content: enriched.content,
      nips: enriched.nips
    )
  }

  /// Appends shared social tags (content warning, mentions, hashtags, imeta, quotes).
  static func socialContentTags(
    content: String,
    isSensitive: Bool,
    sensitiveReason: String?,
    mediaMetadata: [[[String]]],
    parseProfileMentions: Bool,
    quoteTarget: NIP18.QuoteTarget? = nil,
    baseNIP: NostrWriteEventDraft.NIP
  ) -> (content: String, tags: [EventTag], nips: Set<NostrWriteEventDraft.NIP>) {
    let normalizedContent = parseProfileMentions ? NIP27.normalizedContent(content) : content
    var tags: [EventTag] = []
    var nips: Set<NostrWriteEventDraft.NIP> = [baseNIP]

    if isSensitive {
      tags.append(NIP36.contentWarningTag(reason: sensitiveReason))
      nips.insert(.nip36)
    }

    if parseProfileMentions {
      let mentionTags = NIP27.profileMentionTags(in: normalizedContent)
      if !mentionTags.isEmpty {
        tags.append(contentsOf: mentionTags)
        nips.insert(.nip27)
      }
    }

    let hashtagTags = NIP24.hashtagTags(in: normalizedContent)
    if !hashtagTags.isEmpty {
      tags.append(contentsOf: hashtagTags)
      nips.insert(.nip24)
    }

    if !mediaMetadata.isEmpty {
      tags.append(contentsOf: mediaMetadata.map(NIP92.imetaTag))
      nips.insert(.nip92)
    }

    var quotedIDs = Set<String>()
    if let quoteTarget {
      tags.append(NIP18.quoteTag(for: quoteTarget))
      quotedIDs.insert(quoteTarget.eventID)
      nips.insert(.nip18)
    }

    let referenceQuoteTags = NIP18.quoteTags(referencedIn: normalizedContent, excluding: quotedIDs)
    if !referenceQuoteTags.isEmpty {
      tags.append(contentsOf: referenceQuoteTags)
      nips.insert(.nip18)
    }

    return (normalizedContent, tags, nips)
  }

  static func profileMetadata(
    name: String,
    about: String,
    picture: String?,
    banner: String? = nil,
    nip05: String? = nil,
    lud06: String? = nil,
    lud16: String? = nil
  ) -> NostrWriteEventDraft {
    let trimmedPicture = picture?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedBanner = banner?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedNIP05 = nip05?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let trimmedLUD06 = lud06?.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedLUD16 = lud16?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let metadata = ProfileMetadata(
      name: name,
      about: about,
      picture: trimmedPicture?.isEmpty == false ? trimmedPicture : nil,
      banner: trimmedBanner?.isEmpty == false ? trimmedBanner : nil,
      nip05: trimmedNIP05?.isEmpty == false ? trimmedNIP05 : nil,
      lud06: trimmedLUD06?.isEmpty == false ? trimmedLUD06 : nil,
      lud16: trimmedLUD16?.isEmpty == false ? trimmedLUD16 : nil
    )
    let contentData = try? JSONEncoder().encode(metadata)
    let content = contentData.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

    return NostrWriteEventDraft(
      kind: .setMetadata,
      tags: [],
      content: content,
      nips: [.nip01]
    )
  }
}

enum NIP24 {
  static func hashtagTags(in content: String) -> [EventTag] {
    normalizedHashtags(in: content).map { hashtag in
      EventTag(id: "t", otherInformation: hashtag)
    }
  }

  /// The distinct tags written in `content`, lowercased and without marker.
  static func hashtagNames(in content: String) -> [String] {
    normalizedHashtags(in: content)
  }

  static func hashtagRanges(in content: String) -> [Range<String.Index>] {
    let source = content as NSString

    return hashtagMatches(in: content).compactMap { match in
      guard match.numberOfRanges > 1 else { return nil }

      let marker = source.substring(
        with: NSRange(location: match.range.location, length: 1)
      )
      let value = source.substring(with: match.range(at: 1))

      if marker == "$", value.allSatisfy(\.isNumber) {
        return nil
      }

      return Range(match.range, in: content)
    }
  }

  private static func normalizedHashtags(in content: String) -> [String] {
    let source = content as NSString
    var seen = Set<String>()
    var hashtags: [String] = []

    for match in hashtagMatches(in: content) {
      guard match.numberOfRanges > 1 else { continue }

      let marker = source.substring(
        with: NSRange(location: match.range.location, length: 1)
      )
      let value = source
        .substring(with: match.range(at: 1))
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
        .precomposedStringWithCanonicalMapping

      if marker == "$", value.allSatisfy(\.isNumber) {
        continue
      }

      guard !value.isEmpty, seen.insert(value).inserted else {
        continue
      }

      hashtags.append(value)
    }

    return hashtags
  }

  /// Letters and digits of any script, so `#café` is one whole tag. `&` joins
  /// parts when letters or digits sit on both sides (`#B&W`), for `#` and `$`.
  private static let hashtagRegex: NSRegularExpression? = {
    let first = #"[\p{L}\p{N}_]"#
    let rest = #"[\p{L}\p{M}\p{N}_-]"#
    let ampersand = #"(?<=[\p{L}\p{M}\p{N}])&(?=[\p{L}\p{N}])"#
    return try? NSRegularExpression(
      pattern: #"(?<![\p{L}\p{M}\p{N}_])[$#](\#(first)(?:\#(rest)|\#(ampersand)){0,63})"#
    )
  }()

  private static func hashtagMatches(in content: String) -> [NSTextCheckingResult] {
    guard let hashtagRegex else { return [] }

    let source = content as NSString
    let matches = hashtagRegex.matches(
      in: content,
      range: NSRange(location: 0, length: source.length)
    )
    guard !matches.isEmpty else { return [] }
    return WebURLRanges.excludingURLs(matches, in: content)
  }
}

enum NIP10 {
  static func reply(
    content: String,
    rootEventID: String,
    replyEventID: String,
    rootPublicKey: String,
    replyPublicKey: String,
    rootRelayHint: String? = nil,
    replyRelayHint: String? = nil,
    rootAddress: String? = nil,
    participantPublicKeys: Set<String> = [],
    parseProfileMentions: Bool = true
  ) -> NostrWriteEventDraft {
    let normalizedContent = parseProfileMentions ? NIP27.normalizedContent(content) : content
    // A kind 1 reply under an addressable root (an article) names the root by
    // its coordinate, as NIP-10 clients do, and the note it answers by id.
    var tags: [EventTag] = [
      rootAddress.map {
        EventTag(id: "a", otherInformation: $0, rootRelayHint ?? "", "root")
      }
        ?? replyTag(
          eventID: rootEventID,
          relayHint: rootRelayHint,
          marker: "root",
          publicKey: rootPublicKey
        )
    ]
    var nips: Set<NostrWriteEventDraft.NIP> = [.nip01, .nip10]

    if rootAddress != nil || replyEventID != rootEventID {
      tags.append(
        replyTag(
          eventID: replyEventID,
          relayHint: replyRelayHint,
          marker: "reply",
          publicKey: replyPublicKey
        )
      )
    }

    var taggedPublicKeys = Set<String>()
    let involvedPublicKeys = participantPublicKeys.union([rootPublicKey, replyPublicKey])
    for publicKey in involvedPublicKeys
    where !publicKey.isEmpty && taggedPublicKeys.insert(publicKey).inserted
    {
      tags.append(EventTag(id: "p", otherInformation: publicKey))
    }

    if parseProfileMentions {
      let mentionTags = NIP27.profileMentionTags(in: normalizedContent)
      if !mentionTags.isEmpty {
        tags.append(contentsOf: mentionTags)
        nips.insert(.nip27)
      }
    }

    let hashtagTags = NIP24.hashtagTags(in: normalizedContent)
    if !hashtagTags.isEmpty {
      tags.append(contentsOf: hashtagTags)
      nips.insert(.nip24)
    }

    return NostrWriteEventDraft(
      kind: .textNote,
      tags: tags,
      content: normalizedContent,
      nips: nips
    )
  }

  private static func replyTag(
    eventID: String,
    relayHint: String?,
    marker: String,
    publicKey: String
  ) -> EventTag {
    EventTag(
      id: "e",
      otherInformation: eventID,
      relayHint ?? "",
      marker,
      publicKey.isEmpty ? nil : publicKey
    )
  }
}

enum NIP22 {
  static func comment(
    content: String,
    root: ThreadReference,
    parent: ThreadReference,
    participantPublicKeys: Set<String> = [],
    parseProfileMentions: Bool = true
  ) throws -> NostrWriteEventDraft {
    // A comment received under a kind 1 root is still a valid parent for
    // another NIP-22 comment. Preserve that root when replying to it.
    guard parent.commentProtocol == .nip22,
      root.commentProtocol == .nip22 || parent.nostrKind == 1111
        || parent.nostrKind == LookupOnlyEventKind.voiceReply
    else {
      throw ThreadProtocolValidationError.malformedNIP22
    }

    let normalizedContent = parseProfileMentions ? NIP27.normalizedContent(content) : content
    var tags = try rootTags(for: root)
    tags.append(contentsOf: try parentTags(for: parent))
    var nips: Set<NostrWriteEventDraft.NIP> = [.nip01, .nip22]

    var taggedPublicKeys = Set(
      tags
        .filter { $0.id.lowercased() == "p" }
        .compactMap { $0.otherInformation.first }
    )
    for publicKey in participantPublicKeys
    where !publicKey.isEmpty && taggedPublicKeys.insert(publicKey).inserted
    {
      tags.append(EventTag(id: "p", otherInformation: publicKey))
    }

    if parseProfileMentions {
      let mentionTags = NIP27.profileMentionTags(in: normalizedContent)
      for mentionTag in mentionTags {
        guard let publicKey = mentionTag.otherInformation.first else { continue }
        if taggedPublicKeys.insert(publicKey).inserted {
          tags.append(mentionTag)
        }
      }
      if !mentionTags.isEmpty {
        nips.insert(.nip27)
      }
    }

    let hashtagTags = NIP24.hashtagTags(in: normalizedContent)
    if !hashtagTags.isEmpty {
      tags.append(contentsOf: hashtagTags)
      nips.insert(.nip24)
    }

    return NostrWriteEventDraft(
      kind: .custom(1111),
      tags: tags,
      content: normalizedContent,
      nips: nips
    )
  }

  private static func rootTags(for reference: ThreadReference) throws -> [EventTag] {
    switch reference {
    case .event(let id, let kind, let publicKey, let relayHints):
      guard let kind else { throw ThreadProtocolValidationError.missingRootKind }
      let relayHint = relayHints.first ?? ""
      var tags = [
        EventTag(id: "E", otherInformation: id, relayHint, publicKey),
        EventTag(id: "K", otherInformation: String(kind)),
      ]
      if let publicKey, !publicKey.isEmpty {
        tags.append(EventTag(id: "P", otherInformation: publicKey, relayHint))
      }
      return tags

    case .address(let coordinate, _, let kind, let publicKey, let relayHints):
      guard kind != 1 else { throw ThreadProtocolValidationError.malformedNIP22 }
      let relayHint = relayHints.first ?? ""
      var tags = [
        EventTag(id: "A", otherInformation: coordinate, relayHint),
        EventTag(id: "K", otherInformation: String(kind)),
      ]
      if let publicKey, !publicKey.isEmpty {
        tags.append(EventTag(id: "P", otherInformation: publicKey, relayHint))
      }
      return tags

    case .external(let identifier, let kind, let hints):
      guard !identifier.isEmpty, !kind.isEmpty else {
        throw ThreadProtocolValidationError.missingRootKind
      }
      return [
        EventTag(id: "I", otherInformation: identifier, hints.first),
        EventTag(id: "K", otherInformation: kind),
      ]
    }
  }

  private static func parentTags(for reference: ThreadReference) throws -> [EventTag] {
    switch reference {
    case .event(let id, let kind, let publicKey, let relayHints):
      guard let kind else { throw ThreadProtocolValidationError.missingParentKind }
      let relayHint = relayHints.first ?? ""
      var tags = [
        EventTag(id: "e", otherInformation: id, relayHint, publicKey),
        EventTag(id: "k", otherInformation: String(kind)),
      ]
      if let publicKey, !publicKey.isEmpty {
        tags.append(EventTag(id: "p", otherInformation: publicKey, relayHint))
      }
      return tags

    case .address(
      let coordinate,
      let eventID,
      let kind,
      let publicKey,
      let relayHints
    ):
      let relayHint = relayHints.first ?? ""
      var tags = [EventTag(id: "a", otherInformation: coordinate, relayHint)]
      if let eventID, !eventID.isEmpty {
        tags.append(EventTag(id: "e", otherInformation: eventID, relayHint, publicKey))
      }
      tags.append(EventTag(id: "k", otherInformation: String(kind)))
      if let publicKey, !publicKey.isEmpty {
        tags.append(EventTag(id: "p", otherInformation: publicKey, relayHint))
      }
      return tags

    case .external(let identifier, let kind, let hints):
      guard !identifier.isEmpty, !kind.isEmpty else {
        throw ThreadProtocolValidationError.missingParentKind
      }
      return [
        EventTag(id: "i", otherInformation: identifier, hints.first),
        EventTag(id: "k", otherInformation: kind),
      ]
    }
  }
}

enum NIP27 {
  private struct ProfileReference {
    let publicKey: String
    let relayHint: String?
  }

  static func normalizedContent(_ content: String) -> String {
    let matches = profileMentionMatches(in: content)

    guard !matches.isEmpty else {
      return content
    }

    var normalizedContent = content
    for match in matches.reversed() {
      guard match.numberOfRanges > 1,
        let range = Range(match.range, in: normalizedContent),
        let tokenRange = Range(match.range(at: 1), in: normalizedContent)
      else {
        continue
      }

      let token = normalizedContent[tokenRange].lowercased()
      guard profileReference(from: token) != nil else {
        continue
      }

      normalizedContent.replaceSubrange(range, with: "nostr:\(token)")
    }

    return normalizedContent
  }

  static func displayContent(_ content: String) -> String {
    let matches = profileMentionMatches(in: content)
    guard !matches.isEmpty else {
      return content
    }

    let source = content as NSString
    var displayContent = content

    for match in matches.reversed() {
      guard match.numberOfRanges > 1,
        let range = Range(match.range, in: displayContent)
      else {
        continue
      }

      let matchedText = source.substring(with: match.range).lowercased()
      guard matchedText.hasPrefix("nostr:") else {
        continue
      }

      let token = source.substring(with: match.range(at: 1)).lowercased()
      guard profileReference(from: token) != nil else {
        continue
      }

      displayContent.replaceSubrange(range, with: "@\(token)")
    }

    return displayContent
  }

  static func profileMentionTags(in content: String) -> [EventTag] {
    profileReferences(in: content).map { reference in
      if let relayHint = reference.relayHint, !relayHint.isEmpty {
        return EventTag(id: "p", otherInformation: reference.publicKey, relayHint)
      }

      return EventTag(id: "p", otherInformation: reference.publicKey)
    }
  }

  static func profileMentionPublicKeys(in content: String) -> [String] {
    profileReferences(in: content).map(\.publicKey)
  }

  static func profileMentionTargets(in content: String) -> [NostrInlineProfileMentionTarget] {
    let source = content as NSString

    return profileMentionMatches(in: content).compactMap { match in
      guard match.numberOfRanges > 1,
        let range = Range(match.range, in: content)
      else {
        return nil
      }

      let token = source.substring(with: match.range(at: 1))

      guard let reference = profileReference(from: token) else {
        return nil
      }

      return NostrInlineProfileMentionTarget(range: range, publicKey: reference.publicKey)
    }
  }

  static func profileMentionRanges(in content: String) -> [Range<String.Index>] {
    let source = content as NSString

    return profileMentionMatches(in: content).compactMap { match in
      guard match.numberOfRanges > 1 else { return nil }

      let token = source
        .substring(with: match.range(at: 1))
        .lowercased()

      guard profileReference(from: token) != nil else {
        return nil
      }

      return Range(match.range, in: content)
    }
  }

  private static func profileReferences(in content: String) -> [ProfileReference] {
    let source = content as NSString
    var seen = Set<String>()
    var references: [ProfileReference] = []

    for match in profileMentionMatches(in: content) {
      guard match.numberOfRanges > 1 else { continue }

      let token = source
        .substring(with: match.range(at: 1))
        .lowercased()

      guard let reference = profileReference(from: token),
        seen.insert(reference.publicKey).inserted
      else {
        continue
      }

      references.append(reference)
    }

    return references
  }

  private static func profileMentionMatches(in content: String) -> [NSTextCheckingResult] {
    let pattern = "(?<![A-Za-z0-9_/:])(?:nostr:|@)?((?:npub|nprofile)1[023456789acdefghjklmnpqrstuvwxyz]+)"
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
      return []
    }

    let source = content as NSString
    return regex.matches(
      in: content,
      range: NSRange(location: 0, length: source.length)
    )
  }

  /// The key of an `npub` or `nprofile` token (without `nostr:`).
  static func profilePublicKey(fromToken token: String) -> String? {
    profileReference(from: token.lowercased())?.publicKey
  }

  private static func profileReference(from token: String) -> ProfileReference? {
    if case .pub(let publicKey)? = decode_bech32_key(token) {
      guard isValidPublicKeyHex(publicKey) else {
        return nil
      }

      return ProfileReference(publicKey: publicKey, relayHint: nil)
    }

    guard let decoded = try? NIP19Codec.decode(token),
      decoded.entity == .profile
    else {
      return nil
    }

    return profileReference(fromNProfileData: decoded.data)
  }

  private static func profileReference(fromNProfileData data: Data) -> ProfileReference? {
    var index = 0
    var publicKey: String?
    var relayHint: String?

    while index + 2 <= data.count {
      let type = data[index]
      let length = Int(data[index + 1])
      index += 2

      guard index + length <= data.count else {
        break
      }

      let value = Data(data[index..<index + length])
      index += length

      switch type {
      case 0 where length == 32:
        publicKey = hex_encode(value)
      case 1 where relayHint == nil:
        relayHint = String(data: value, encoding: .utf8)
      default:
        break
      }
    }

    guard let publicKey else {
      return nil
    }

    guard isValidPublicKeyHex(publicKey) else {
      return nil
    }

    return ProfileReference(publicKey: publicKey, relayHint: relayHint)
  }

  private static func isValidPublicKeyHex(_ value: String) -> Bool {
    let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
    return value.count == 64
      && value.unicodeScalars.allSatisfy { hexCharacters.contains($0) }
  }
}

struct NostrInlineProfileMentionTarget {
  let range: Range<String.Index>
  let publicKey: String
}

enum NostrInlineText {
  private static let addressDetector = try? NSDataDetector(
    types: NSTextCheckingResult.CheckingType.link.rawValue)

  /// Post text as written, with its addresses made tappable. A kind 1 note is
  /// plain text (NIP-10): reading it as markdown would let a label hide where
  /// its link goes. Only addresses written in full are linked (a scheme,
  /// "www." or an email), never a bare word with a dot.
  static func linkingWebAddresses(in content: String) -> AttributedString {
    var result = AttributedString(content)
    let range = NSRange(content.startIndex..., in: content)
    for match in addressDetector?.matches(in: content, range: range) ?? [] {
      guard let url = match.url, let written = Range(match.range, in: content),
        let linked = Range(written, in: result)
      else { continue }
      let text = content[written].lowercased()
      guard text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("www.")
        || url.scheme == "mailto"
      else { continue }
      result[linked].link = url
    }
    return result
  }

  /// Web addresses stay where they were written, only shorter.
  static func shorteningAddresses(in content: AttributedString) -> AttributedString {
    var result = AttributedString()
    for run in content.runs {
      guard let link = run.link,
        LinkPreviewDescriptor.detect(url: link.absoluteURL) != nil,
        String(content[run.range].characters).lowercased().hasPrefix("http")
      else {
        result.append(content[run.range])
        continue
      }
      var shortened = AttributedString(shortenedAddress(link.absoluteURL))
      shortened.link = link
      result.append(shortened)
    }
    return result
  }

  /// A web address as a post shows it: the site and the start of the path,
  /// without the scheme or "www.". The link still opens the whole address.
  static func shortenedAddress(_ url: URL) -> String {
    var site = url.host() ?? url.absoluteString
    if site.hasPrefix("www.") { site.removeFirst(4) }
    var path = url.path()
    if path == "/" { path = "" }
    let isCut = path.count > 6 || url.query() != nil || url.fragment() != nil
    return site + path.prefix(6) + (isCut ? "…" : "")
  }

  private static let profileURLScheme = "land-profile"
  private static let maximumMentionDisplayNameLength = 64

  static func displayContent(_ content: String) -> String {
    NIP27.displayContent(content)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func trimmingBoundaryWhitespace(from content: AttributedString) -> AttributedString {
    let plainText = String(content.characters)
    guard let firstContentIndex = plainText.firstIndex(where: { !isBoundaryWhitespace($0) }),
      let lastContentIndex = plainText.lastIndex(where: { !isBoundaryWhitespace($0) }),
      let lowerBound = AttributedString.Index(firstContentIndex, within: content),
      let upperBound = AttributedString.Index(
        plainText.index(after: lastContentIndex),
        within: content
      )
    else {
      return AttributedString()
    }

    return AttributedString(content[lowerBound..<upperBound])
  }

  static func profileMentionPublicKeys(in content: String) -> [String] {
    NIP27.profileMentionPublicKeys(in: content)
  }

  static func profileMentionTargets(in content: String) -> [NostrInlineProfileMentionTarget] {
    NIP27.profileMentionTargets(in: content)
  }

  static func profileURL(for publicKey: String) -> URL? {
    URL(string: "\(profileURLScheme)://\(publicKey)")
  }

  static func profilePublicKey(from url: URL) -> String? {
    guard url.scheme == profileURLScheme,
      let host = url.host,
      host.count == 64
    else {
      return nil
    }

    return host
  }

  private static let hashtagURLScheme = "land-hashtag"
  private static let hashtagURLCharacters = CharacterSet(
    charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_"
  )

  /// The hashtag a post refers to, normalized (lowercase, marker-free), or
  /// empty for anything that is not a `#`-tag. `#comment`, `#Comment` and
  /// `comment` all normalize to `comment`.
  static func normalizedHashtagName(_ rawHashtag: String) -> String {
    let trimmed = rawHashtag.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
      .precomposedStringWithCanonicalMapping
    let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
    guard !stripped.isEmpty, !stripped.contains("$"), !stripped.contains("#") else { return "" }
    return stripped
  }

  /// The #hashtag as a link inside a post: a bare word that opens the
  /// hashtag's feed. The tag is percent-encoded because `URL` would turn a
  /// raw non-ASCII host such as `café` into Punycode.
  static func hashtagURL(for rawHashtag: String) -> URL? {
    let normalized = normalizedHashtagName(rawHashtag)
    guard !normalized.isEmpty,
      let host = normalized.addingPercentEncoding(withAllowedCharacters: hashtagURLCharacters)
    else {
      return nil
    }
    return URL(string: "\(hashtagURLScheme)://\(host)")
  }

  static func hashtag(from url: URL) -> String? {
    guard url.scheme == hashtagURLScheme,
      let host = url.host(percentEncoded: false)
    else {
      return nil
    }
    let normalized = normalizedHashtagName(host)
    return normalized.isEmpty ? nil : normalized
  }

  static func resolvingProfileMentions(
    in content: AttributedString,
    displayNamesByPublicKey: [String: String]
  ) -> AttributedString {
    var resolved = AttributedString()

    for run in content.runs {
      guard let link = run.link,
        let publicKey = profilePublicKey(from: link)
      else {
        resolved.append(AttributedString(content[run.range]))
        continue
      }

      var mention = AttributedString(
        mentionLabel(
          publicKey: publicKey,
          displayName: displayNamesByPublicKey[publicKey]
        )
      )
      mention.link = link
      resolved.append(mention)
    }

    return resolved
  }

  private static func mentionLabel(publicKey: String, displayName: String?) -> String {
    let cleanedName = displayName?
      .components(separatedBy: .newlines)
      .joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "@")) ?? ""

    if !cleanedName.isEmpty {
      return "@\(String(cleanedName.prefix(maximumMentionDisplayNameLength)))"
    }

    let npub = bech32_pubkey(publicKey) ?? publicKey
    return "@\(npub.accordionString(index: 8))"
  }

  private static func isBoundaryWhitespace(_ character: Character) -> Bool {
    character.unicodeScalars.allSatisfy {
      CharacterSet.whitespacesAndNewlines.contains($0)
    }
  }

  static func emphasisRanges(in content: String) -> [Range<String.Index>] {
    let ranges = NIP24.hashtagRanges(in: content)

    return ranges.sorted { first, second in
      first.lowerBound < second.lowerBound
    }
  }
}

enum NIP92 {
  static func imetaTag(from nip94Tags: [[String]]) -> EventTag {
    let metadata = nip94Tags
      .filter { !$0.isEmpty }
      .map { $0.joined(separator: " ") }

    return eventTag(id: "imeta", values: metadata)
  }

  private static func eventTag(id: String, values: [String]) -> EventTag {
    let underlyingData = [id] + values

    guard let data = try? JSONEncoder().encode(underlyingData),
      let tag = try? JSONDecoder().decode(EventTag.self, from: data)
    else {
      return EventTag(id: id)
    }

    return tag
  }
}

enum NIP36 {
  static func contentWarningTag(reason: String? = nil) -> EventTag {
    let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)

    if let trimmedReason, !trimmedReason.isEmpty {
      return EventTag(id: "content-warning", otherInformation: trimmedReason)
    }

    return EventTag(id: "content-warning")
  }
}

enum NIP25 {
  static func reaction(
    eventID: String,
    publicKey: String,
    content: String,
    eventKind: Int = 1,
    relayHint: String? = nil,
    address: String? = nil
  ) -> NostrWriteEventDraft {
    let normalizedRelayHint = relayHint ?? ""
    var tags = [
      EventTag(id: "e", otherInformation: eventID, normalizedRelayHint, publicKey),
      EventTag(id: "p", otherInformation: publicKey, normalizedRelayHint),
      EventTag(id: "k", otherInformation: String(eventKind)),
    ]
    if let address, !address.isEmpty {
      tags.append(EventTag(id: "a", otherInformation: address, normalizedRelayHint, publicKey))
    }

    return NostrWriteEventDraft(
      kind: .custom(7),
      tags: tags,
      content: content,
      nips: [.nip25]
    )
  }
}

enum NIP88 {
  struct PollDraft {
    struct Choice: Identifiable {
      let id = UUID().uuidString.replacingOccurrences(of: "-", with: "")
      var text = ""
    }

    var choices = [Choice(), Choice()]
    var allowsMultipleAnswers = false
    var endsAt: Date?

    func canPublish(question: String, now: Date = .now) -> Bool {
      let labels = choices.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
      return !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        && (2...NostrPoll.maximumOptions).contains(labels.count)
        && labels.allSatisfy { !$0.isEmpty }
        && Set(labels.map { $0.lowercased() }).count == labels.count
        && (endsAt.map { $0 > now } ?? true)
    }

    func publication(
      question: String,
      relayURLs: [URL],
      contentWarning: ComposerContentWarning
    ) -> NostrWriteEventDraft? {
      guard canPublish(question: question), !relayURLs.isEmpty else { return nil }
      let content = NIP27.normalizedContent(question.trimmingCharacters(in: .whitespacesAndNewlines))
      var tags = choices.map {
        EventTag(id: "option", otherInformation: $0.id, $0.text.trimmingCharacters(in: .whitespacesAndNewlines))
      }
      tags += relayURLs.map { EventTag(id: "relay", otherInformation: $0.absoluteString) }
      tags.append(EventTag(id: "polltype", otherInformation: allowsMultipleAnswers ? "multiplechoice" : "singlechoice"))
      if let endsAt {
        tags.append(EventTag(id: "endsAt", otherInformation: String(Int64(endsAt.timeIntervalSince1970))))
      }
      tags += NIP24.hashtagTags(in: content)
      tags += NIP27.profileMentionTags(in: content)
      tags += NIP18.quoteTags(referencedIn: content, excluding: [])
      if contentWarning.isSensitive {
        tags.append(NIP36.contentWarningTag(reason: contentWarning.reason))
      }
      return NostrWriteEventDraft(kind: .custom(NostrPoll.kind), tags: tags, content: content, nips: [.nip88])
    }
  }

  /// A vote (kind 1018) for `optionIDs` in `poll`. A single-choice poll counts
  /// only one, so only one is written.
  static func response(
    to poll: NostrPoll,
    optionIDs: [String],
    relayHint: String? = nil
  ) -> NostrWriteEventDraft {
    let hint = relayHint ?? ""
    let choices = poll.isMultipleChoice ? optionIDs : Array(optionIDs.prefix(1))
    var tags = [
      EventTag(id: "e", otherInformation: poll.id, hint, poll.publicKey),
      EventTag(id: "p", otherInformation: poll.publicKey, hint),
    ]
    tags += choices.map { EventTag(id: "response", otherInformation: $0) }
    return NostrWriteEventDraft(
      kind: .custom(NostrPoll.responseKind),
      tags: tags,
      content: "",
      nips: [.nip88]
    )
  }
}

enum NIP68 {
  /// Builds a NIP-68 picture post (kind 20) from uploaded picture `imeta` metadata.
  static func picturePost(
    title: String,
    description: String,
    mediaMetadata: [[[String]]],
    isSensitive: Bool = false,
    sensitiveReason: String? = nil,
    parseProfileMentions: Bool = true
  ) -> NostrWriteEventDraft? {
    let boundedMetadata = Array(mediaMetadata.prefix(NostrPicturePost.maximumPictures))
    guard !boundedMetadata.isEmpty else { return nil }

    let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
    let enriched = NIP01.socialContentTags(
      content: trimmedDescription,
      isSensitive: isSensitive,
      sensitiveReason: sensitiveReason,
      mediaMetadata: boundedMetadata,
      parseProfileMentions: parseProfileMentions,
      baseNIP: .nip68
    )

    var tags: [EventTag] = []
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedTitle.isEmpty {
      tags.append(EventTag(id: "title", otherInformation: trimmedTitle))
    }
    tags.append(contentsOf: enriched.tags)

    return NostrWriteEventDraft(
      kind: .custom(LookupOnlyEventKind.picture),
      tags: tags,
      content: enriched.content,
      nips: enriched.nips
    )
  }
}

enum NIP71 {
  static func shortVideo(
    title: String,
    description: String,
    upload: FileCloudUploadResult,
    coverURL: URL? = nil,
    isSensitive: Bool = false,
    sensitiveReason: String? = nil,
    parseProfileMentions: Bool = true
  ) -> NostrWriteEventDraft? {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !title.isEmpty,
      let scheme = upload.url.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      upload.url.host?.isEmpty == false,
      let mimeType = upload.metadataTags.first(where: { $0.first == "m" })?.dropFirst().first,
      mimeType.lowercased().hasPrefix("video/")
    else { return nil }

    var videoMetadata = [["url", upload.url.absoluteString]]
      + upload.metadataTags.filter { !$0.isEmpty && $0.first != "url" }
    if let coverURL {
      videoMetadata.removeAll { $0.first == "image" }
      videoMetadata.append(["image", coverURL.absoluteString])
    }
    let enriched = NIP01.socialContentTags(
      content: description.trimmingCharacters(in: .whitespacesAndNewlines),
      isSensitive: isSensitive,
      sensitiveReason: sensitiveReason,
      mediaMetadata: [videoMetadata],
      parseProfileMentions: parseProfileMentions,
      baseNIP: .nip71
    )
    return NostrWriteEventDraft(
      kind: .custom(LookupOnlyEventKind.shortVideo),
      tags: [EventTag(id: "title", otherInformation: title)] + enriched.tags,
      content: enriched.content,
      nips: enriched.nips
    )
  }
}

enum NIPA0 {
  /// Converts normalized bars (`0...1`) and duration into NIP-A0 `imeta` fields.
  static func imetaMetadataTags(samples: [Double], duration: TimeInterval) -> [[String]] {
    var tags: [[String]] = []
    if duration.isFinite, duration > 0 {
      tags.append(["duration", String(format: "%.2f", duration)])
    }
    let validSamples = samples.filter(\.isFinite)
    if !validSamples.isEmpty {
      let encoded = validSamples.map { sample in
        String(min(100, max(0, Int((sample * 100).rounded()))))
      }.joined(separator: " ")
      tags.append(["waveform", encoded])
    }
    return tags
  }

  /// Builds a NIP-A0 root voice message (kind 1222) carrying the audio URL and `imeta`.
  static func voiceMessage(
    audioURL: URL,
    metadataTags: [[String]],
    isSensitive: Bool = false,
    sensitiveReason: String? = nil
  ) -> NostrWriteEventDraft? {
    guard let scheme = audioURL.scheme?.lowercased(),
      ["http", "https"].contains(scheme),
      audioURL.host?.isEmpty == false
    else { return nil }

    var tags: [EventTag] = [NIP92.imetaTag(from: metadataTags)]
    var nips: Set<NostrWriteEventDraft.NIP> = [.nipA0, .nip92]
    if isSensitive {
      tags.append(NIP36.contentWarningTag(reason: sensitiveReason))
      nips.insert(.nip36)
    }

    return NostrWriteEventDraft(
      kind: .custom(LookupOnlyEventKind.voiceMessage),
      tags: tags,
      content: audioURL.absoluteString,
      nips: nips
    )
  }
}

enum NIP18 {
  struct QuoteTarget: Hashable, Sendable {
    let eventID: String
    let publicKey: String
    let eventKind: Int
    let relayHint: String?

    init(
      eventID: String,
      publicKey: String,
      eventKind: Int = 1,
      relayHint: String? = nil
    ) {
      self.eventID = eventID
      self.publicKey = publicKey
      self.eventKind = eventKind
      self.relayHint = relayHint
    }
  }

  /// More references than this in one note stay text without a `q` tag.
  static let maximumReferenceQuoteTags = 20

  /// `q` tags for the notes, events and addressable events a note's text
  /// references (`nostr:note…`, `nevent…`, `naddr…`), each once, leaving out
  /// `excludedIDs`. Regular events carry their author; addresses do not.
  static func quoteTags(
    referencedIn content: String,
    excluding excludedIDs: Set<String> = []
  ) -> [EventTag] {
    var seen = excludedIDs
    var tags: [EventTag] = []

    for reference in NostrEventLinks.references(in: content, limit: maximumReferenceQuoteTags)
    where seen.insert(reference.id).inserted {
      let relayHint = reference.relayHints.first ?? ""
      if let publicKey = reference.publicKey {
        tags.append(EventTag(id: "q", otherInformation: reference.id, relayHint, publicKey))
      } else {
        tags.append(EventTag(id: "q", otherInformation: reference.id, relayHint))
      }
    }

    for match in NostrAddressLinks.matches(in: content)
    where match.reference.isAddressableKind
      && tags.count < maximumReferenceQuoteTags
      && seen.insert(match.reference.coordinate).inserted
    {
      tags.append(
        EventTag(
          id: "q",
          otherInformation: match.reference.coordinate,
          match.reference.relayHints.first ?? ""
        )
      )
    }

    return tags
  }

  static func quoteTag(for target: QuoteTarget) -> EventTag {
    EventTag(
      id: "q",
      otherInformation: target.eventID,
      target.relayHint ?? "",
      target.publicKey
    )
  }

  static func repost(
    eventID: String,
    publicKey: String,
    eventKind: Int = 1,
    relayHint: String? = nil,
    originalEventJSON: String = ""
  ) -> NostrWriteEventDraft {
    let normalizedRelayHint = relayHint ?? ""
    var tags = [
      EventTag(id: "e", otherInformation: eventID, normalizedRelayHint, publicKey),
      EventTag(id: "p", otherInformation: publicKey, normalizedRelayHint),
    ]
    if eventKind != 1 {
      tags.append(EventTag(id: "k", otherInformation: String(eventKind)))
    }

    return NostrWriteEventDraft(
      kind: .custom(eventKind == 1 ? 6 : 16),
      tags: tags,
      content: originalEventJSON,
      nips: [.nip18]
    )
  }

  /// Relay URLs with credentials or query parameters are private connection
  /// details and cannot become public event tags.
  static func shareableRelayURL(_ url: URL) -> URL? {
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == "wss", components.host?.isEmpty == false,
      components.user == nil, components.password == nil,
      components.query == nil, components.fragment == nil
    else { return nil }
    return url
  }

  enum RepostError: LocalizedError {
    case missingSource
    case expired

    var errorDescription: String? {
      switch self {
      case .missingSource: return "Couldn’t find a relay for the original post"
      case .expired: return "Original post expired"
      }
    }
  }

  @MainActor
  static func prepareRepost(
    of reference: NostrEventReference,
    relayURLs: [URL],
    allowsExternalRelayReads: Bool,
    modelContainer: ModelContainer
  ) async throws -> NostrWriteEventDraft {
    let store = NostrEventStore.shared
    if await store.isExpired(reference) { throw RepostError.expired }
    let original = try await store.event(id: reference.id)
    if let source = await store.sourceRelayURL(eventID: reference.id) {
      return try sourcedRepost(of: reference, original: original, relayURL: source)
    }
    await RelayEventIngester.shared.flushNow()
    if let source = await store.sourceRelayURL(eventID: reference.id) {
      return try await sourcedRepost(of: reference, original: store.event(id: reference.id), relayURL: source)
    }

    // Older cache entries may predate source tracking. Prove a relay serves
    // the original before advertising it. The repost's write relays alone
    // tell us nothing about where the original can be read.
    let plan = await EmbeddedEventLookup.relayReadPlan(
      hints: reference.relayHints,
      authorPublicKey: allowsExternalRelayReads ? reference.publicKey : nil,
      activeRelayURLs: relayURLs,
      modelContainer: modelContainer
    )
    let relays = allowsExternalRelayReads ? plan.allRelayURLs : plan.trustedRelayURLs
    guard let kind = reference.kind,
      let filter = EmbeddedEventLookup.filterJSON(["ids": [reference.id], "kinds": [kind], "limit": 1])
    else { throw RepostError.missingSource }
    _ = await EmbeddedEventLookup.query(
      filterJSON: filter, relays: relays, stopsAtFirstEvent: true,
      accepting: { EmbeddedEventLookup.matches($0, reference) }
    )
    try Task.checkCancellation()
    await RelayEventIngester.shared.flushNow()
    if await store.isExpired(reference) { throw RepostError.expired }
    guard let source = await store.sourceRelayURL(eventID: reference.id) else {
      throw RepostError.missingSource
    }
    return try await sourcedRepost(of: reference, original: store.event(id: reference.id), relayURL: source)
  }

  static func sourcedRepost(
    of reference: NostrEventReference,
    original: Event?,
    relayURL: URL
  ) throws -> NostrWriteEventDraft {
    guard let original, EmbeddedEventLookup.matches(original, reference),
      NostrEventVerifier.shared.isValid(original),
      let url = shareableRelayURL(relayURL)
    else { throw RepostError.missingSource }
    let json = original.tags.contains { $0.id == "-" }
      ? ""
      : String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
    let expiration = NIP40.expiration(of: original)
    guard !NIP40.hasExpired(expiration) else { throw RepostError.expired }
    let draft = repost(
      eventID: original.id, publicKey: original.publicKey, eventKind: original.kind.integerValue,
      relayHint: url.absoluteString, originalEventJSON: json
    )
    guard let expirationTimestamp = NIP40.timestamp(of: original) else { return draft }
    return NostrWriteEventDraft(
      kind: draft.kind,
      tags: draft.tags + [EventTag(id: "expiration", otherInformation: String(expirationTimestamp))],
      content: draft.content,
      nips: draft.nips
    )
  }
}

enum NIP09 {
  enum DeletionError: LocalizedError {
    case unavailable, noRelays

    var errorDescription: String? {
      switch self {
      case .unavailable: return "This post is unavailable for deletion"
      case .noRelays: return "No publication relays found for this post"
      }
    }
  }

  static func supports(kind: Int) -> Bool {
    TextNoteFeedPolicy.rawEventKinds.contains(kind) || kind == 1111 || kind == 7
  }

  static func canDelete(_ reference: NostrEventReference, as publicKey: String?) -> Bool {
    guard let publicKey, reference.publicKey == publicKey, reference.kind.map(supports(kind:)) == true
    else { return false }
    return hex_decode(reference.id)?.count == 32
  }

  static func deletion(of reference: NostrEventReference) throws -> NostrWriteEventDraft {
    guard let kind = reference.kind, supports(kind: kind), hex_decode(reference.id)?.count == 32
    else { throw DeletionError.unavailable }
    return NostrWriteEventDraft(
      kind: .custom(5),
      tags: [EventTag(id: "e", otherInformation: reference.id), EventTag(id: "k", otherInformation: String(kind))],
      content: "", nips: [.nip09]
    )
  }

  static func matches(_ event: Event, target: NostrEventReference) -> Bool {
    guard event.kind.integerValue == 5, canDelete(target, as: event.publicKey), let kind = target.kind
    else { return false }
    return event.tags.filter { $0.id == "e" }.map(\.otherInformation) == [[target.id]]
      && event.tags.filter { $0.id == "k" }.map(\.otherInformation) == [[String(kind)]]
      && !event.tags.contains { $0.id == "a" }
  }
}

/// Retries the same signed deletion on each relay until that relay confirms
/// it. One destination's refusal must not stop the remaining destinations.
@MainActor
enum PostDeletionPublisher {
  private struct Destination: Hashable {
    let eventID: String
    let relayURL: URL
  }

  private static var inFlight = Set<Destination>()

  static func legacyRelayURLs(for author: String, nostrData: NostrData) -> [URL] {
    nostrData.storedRelays.writeRelayAddresses.compactMap(URL.init(string:))
      + PublishedRelayListStore.writeURLs(ownerPublicKey: author, modelContainer: nostrData.modelContainer)
  }

  static func queueDeletion(
    of reference: NostrEventReference,
    privateKeyHex: String,
    legacyRelayURLs: [URL],
    store: NostrEventStore = .shared,
    ingester: RelayEventIngester = .shared
  ) async throws -> (request: Event, destinationCount: Int) {
    let draft = try NIP09.deletion(of: reference)
    let request = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft).event
    let count = try await store.queuePostDeletion(
      request,
      target: reference,
      legacyRelayURLs: legacyRelayURLs
    )
    await ingester.announceStoredEvents([request])
    return (request, count)
  }

  @discardableResult
  static func sendPending(
    author: String,
    targetID: String? = nil,
    store: NostrEventStore = .shared
  ) async -> Int {
    guard let pending = try? await store.pendingPostDeletions(author: author, targetID: targetID)
    else { return 0 }
    var destinations = pending.filter {
      inFlight.insert(Destination(eventID: $0.targetID, relayURL: $0.relayURL)).inserted
    }[...]
    // Snapshot before consuming the queue so cancellation also releases
    // work assigned to this run but not started.
    let reserved = destinations.map { Destination(eventID: $0.targetID, relayURL: $0.relayURL) }
    defer { inFlight.subtract(reserved) }

    return await withTaskGroup(of: Bool.self) { group in
      func startNext() {
        guard !Task.isCancelled, let delivery = destinations.popFirst() else { return }
        group.addTask {
          let accepted = await withCheckedContinuation { continuation in
            NostrEventPublishOperation(event: delivery.request, relayURL: delivery.relayURL) {
              if case .success = $0 { continuation.resume(returning: true) }
              else { continuation.resume(returning: false) }
            }.start()
          }
          guard accepted else { return false }
          do {
            try await store.confirmPostDeletion(delivery)
            return true
          } catch { return false }
        }
      }
      for _ in 0..<min(6, destinations.count) { startNext() }
      var confirmed = 0
      for await accepted in group {
        if accepted { confirmed += 1 }
        startNext()
      }
      return confirmed
    }
  }
}

enum NIP51 {
  static func mutedPublicKeys(
    from event: MuteListEvent,
    privateKeyHex: String?
  ) throws -> Set<String> {
    guard event.kind == 10000 else {
      throw MessagingError.invalidConversation
    }

    var publicKeys = Set(
      event.tags.compactMap { tag -> String? in
        guard tag.id == "p", let value = tag.values.first else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
      }
    )

    let encryptedContent = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !encryptedContent.isEmpty, let privateKeyHex else { return publicKeys }
    guard privkey_to_pubkey(privkey: privateKeyHex) == event.publicKey else {
      throw MessagingError.invalidKey
    }

    let conversationKey = try NIP44.conversationKey(
      privateKeyHex: privateKeyHex,
      publicKeyHex: event.publicKey
    )
    let plaintext = try NIP44.decrypt(encryptedContent, conversationKey: conversationKey)
    guard let data = plaintext.data(using: .utf8),
      let privateItems = try JSONSerialization.jsonObject(with: data) as? [[String]]
    else {
      throw MessagingError.invalidConversation
    }

    for item in privateItems where item.count >= 2 && item[0] == "p" {
      let normalized = item[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      if !normalized.isEmpty {
        publicKeys.insert(normalized)
      }
    }

    return publicKeys
  }

  static func privateMuteList(
    blockedPublicKeys: Set<String>,
    privateKeyHex: String
  ) throws -> NostrWriteEventDraft {
    guard let publicKeyHex = privkey_to_pubkey(privkey: privateKeyHex) else {
      throw MessagingError.invalidKey
    }

    let privateItems = blockedPublicKeys
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
      .sorted()
      .map { ["p", $0] }
    let data = try JSONSerialization.data(withJSONObject: privateItems)
    guard let plaintext = String(data: data, encoding: .utf8) else {
      throw MessagingError.encryptionFailed
    }

    let conversationKey = try NIP44.conversationKey(
      privateKeyHex: privateKeyHex,
      publicKeyHex: publicKeyHex
    )
    let encryptedContent = try NIP44.encrypt(plaintext, conversationKey: conversationKey)

    return NostrWriteEventDraft(
      kind: .custom(10000),
      tags: [],
      content: encryptedContent,
      nips: [.nip51]
    )
  }
}

enum NIP56 {
  enum ReportType: String, CaseIterable, Identifiable {
    case spam
    case nudity
    case profanity
    case illegal
    case malware
    case impersonation
    case other

    var id: String {
      rawValue
    }

    var title: String {
      switch self {
      case .spam: return "Spam"
      case .nudity: return "Nudity"
      case .profanity: return "Abusive Content"
      case .illegal: return "Illegal Content"
      case .malware: return "Malware"
      case .impersonation: return "Impersonation"
      case .other: return "Other"
      }
    }
  }

  static func report(
    eventID: String,
    publicKey: String,
    type: ReportType,
    note: String = ""
  ) -> NostrWriteEventDraft {
    report(
      target: .event(id: eventID, authorPublicKey: publicKey),
      type: type,
      note: note
    )
  }

  static func report(
    target: ModerationReportTarget,
    type: ReportType,
    note: String = ""
  ) -> NostrWriteEventDraft {
    let tags: [EventTag]
    switch target {
    case .event(let eventID, let authorPublicKey):
      tags = [
        EventTag(id: "e", otherInformation: eventID, type.rawValue),
        EventTag(id: "p", otherInformation: authorPublicKey),
      ]
    case .profile(let publicKey):
      tags = [
        EventTag(id: "p", otherInformation: publicKey, type.rawValue)
      ]
    }

    return NostrWriteEventDraft(
      kind: .custom(1984),
      tags: tags,
      content: note,
      nips: [.nip56]
    )
  }
}

enum NIP98 {
  static func authorizationHeader(
    privateKeyHex: String,
    url: URL?,
    method: String,
    payload: Data?,
    requestID: String? = nil
  ) throws -> String {
    let payloadHash = payload.flatMap { payload in
      payload.isEmpty ? nil : hex_encode(Data(SHA256.hash(data: payload)))
    }
    return try authorizationHeader(
      privateKeyHex: privateKeyHex,
      url: url,
      method: method,
      payloadHash: payloadHash,
      requestID: requestID
    )
  }

  static func authorizationHeader(
    privateKeyHex: String,
    url: URL?,
    method: String,
    payloadHash: String?,
    requestID: String? = nil
  ) throws -> String {
    guard let url else {
      throw FileCloudUploadError.invalidResponse("NIP-98")
    }

    var tags = [
      EventTag(id: "u", otherInformation: url.absoluteString),
      EventTag(id: "method", otherInformation: method.uppercased()),
    ]

    if let payloadHash, !payloadHash.isEmpty {
      tags.append(EventTag(id: "payload", otherInformation: payloadHash))
    }

    if let requestID {
      tags.append(EventTag(id: "request_id", otherInformation: requestID))
    }

    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(27235),
      tags: tags,
      content: "",
      createdAt: Timestamp(date: Date())
    )
    let data = try NostrCanonicalJSON.encode(event)

    return "Nostr \(data.base64EncodedString())"
  }
}

enum BlossomAuthorization {
  static func authorizationHeader(
    privateKeyHex: String,
    endpoint: URL,
    payloadHash: String,
    now: Date = Date()
  ) throws -> String {
    var tags = [
      EventTag(id: "t", otherInformation: "upload"),
      EventTag(id: "expiration", otherInformation: String(Int(now.timeIntervalSince1970) + 300)),
      EventTag(id: "x", otherInformation: payloadHash.lowercased()),
    ]
    if let host = endpoint.host, !host.isEmpty {
      tags.append(EventTag(id: "server", otherInformation: host))
    }

    let event = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(24242),
      tags: tags,
      content: "Authorize upload",
      createdAt: Timestamp(date: now)
    )
    let data = try NostrCanonicalJSON.encode(event)
    return "Nostr \(data.base64EncodedString())"
  }
}

enum NIP02 {
  static func followList(followedPublicKeys: [String]) -> NostrWriteEventDraft {
    let tags = uniquePublicKeys(followedPublicKeys.compactMap(normalizedPublicKey)).map { publicKey in
      EventTag(id: "p", otherInformation: publicKey, "", "")
    }

    return followList(tags: tags)
  }

  /// Mutates the complete NIP-02 list while preserving the original order,
  /// relay hint, and petname of every untouched contact.
  static func followList(
    preserving existingTags: [EventTag],
    targetPublicKey: String,
    shouldFollow: Bool
  ) -> NostrWriteEventDraft {
    followList(preserving: existingTags, applying: [(targetPublicKey, shouldFollow)])
  }

  /// Applies follow changes to the complete NIP-02 list. Every contact the
  /// changes do not name keeps its place, relay hint and petname; a contact
  /// already followed keeps its tag; a new follow goes at the end, in the
  /// order of the changes. A key named twice takes its last change.
  static func followList(
    preserving existingTags: [EventTag],
    applying changes: [(publicKey: String, shouldFollow: Bool)]
  ) -> NostrWriteEventDraft {
    var finalChanges: [String: Bool] = [:]
    var order: [String] = []
    for change in changes {
      guard let key = normalizedPublicKey(change.publicKey) else { continue }
      if finalChanges.updateValue(change.shouldFollow, forKey: key) == nil {
        order.append(key)
      }
    }

    var tags = normalizedFollowTags(existingTags).filter { tag in
      guard let key = normalizedPublicKey(tag.otherInformation.first ?? "") else { return false }
      return finalChanges[key] != false
    }
    let present = Set(tags.compactMap { normalizedPublicKey($0.otherInformation.first ?? "") })
    for key in order where finalChanges[key] == true && !present.contains(key) {
      tags.append(EventTag(id: "p", otherInformation: key, "", ""))
    }

    return followList(tags: tags)
  }

  static func normalizedFollowTags(_ tags: [EventTag]) -> [EventTag] {
    var seen = Set<String>()
    return tags.filter { tag in
      guard tag.id.lowercased() == "p",
        let value = tag.otherInformation.first,
        let publicKey = normalizedPublicKey(value)
      else {
        return false
      }
      return seen.insert(publicKey).inserted
    }
  }

  static func publicKeys(from tags: [EventTag]) -> [String] {
    normalizedFollowTags(tags).compactMap {
      normalizedPublicKey($0.otherInformation.first ?? "")
    }
  }

  private static func followList(tags: [EventTag]) -> NostrWriteEventDraft {

    return NostrWriteEventDraft(
      kind: .custom(3),
      tags: normalizedFollowTags(tags),
      content: "",
      nips: [.nip02]
    )
  }

  private static func normalizedPublicKey(_ publicKey: String) -> String? {
    let key = publicKey.lowercased()
    guard key.count == 64,
      key.allSatisfy(\.isHexDigit),
      hex_decode(key)?.count == 32
    else {
      return nil
    }
    return key
  }

  private static func uniquePublicKeys(_ publicKeys: [String]) -> [String] {
    var seen = Set<String>()
    var unique: [String] = []

    for publicKey in publicKeys where !seen.contains(publicKey) {
      seen.insert(publicKey)
      unique.append(publicKey)
    }

    return unique
  }
}

enum NostrPublishError: LocalizedError {
  case relayRejected(URL, String)
  case relayTimeout(URL)
  case relayClosed(URL, String)
  case relayDoesNotAdvertiseExpiration(URL)

  var errorDescription: String? {
    switch self {
    case .relayRejected(let relayURL, let message):
      return "\(relayURL.absoluteString) rejected the event: \(message)"
    case .relayTimeout(let relayURL):
      return "\(relayURL.absoluteString) did not confirm the event"
    case .relayClosed(let relayURL, let reason):
      return "\(relayURL.absoluteString) closed the connection: \(reason)"
    case .relayDoesNotAdvertiseExpiration(let relayURL):
      return "\(MediaUploadDebug.endpointLabel(relayURL)) does not advertise expiring posts"
    }
  }
}

private struct NIP01RelayOK {
  let eventId: String
  let accepted: Bool
  let message: String

  init?(text: String) {
    guard let data = text.data(using: .utf8),
      let payload = try? JSONSerialization.jsonObject(with: data) as? [Any],
      payload.count >= 4,
      payload[0] as? String == "OK",
      let eventId = payload[1] as? String,
      let accepted = payload[2] as? Bool,
      let message = payload[3] as? String
    else {
      return nil
    }

    self.eventId = eventId
    self.accepted = accepted
    self.message = message
  }

  var confirmsStoredEvent: Bool {
    guard !accepted else { return true }

    let normalizedMessage = message.lowercased()
    return normalizedMessage.contains("duplicate")
      || normalizedMessage.contains("already")
      || normalizedMessage.contains("have this event")
  }
}

private final class NostrEventPublishOperation {
  private let event: Event
  private let relayURL: URL
  private let completion: (Result<URL, Error>) -> Void
  private let stateQueue = DispatchQueue(label: "nostr.event.publish.state.\(UUID().uuidString)")

  private var socket: RelaySocket?
  private var timeoutWorkItem: DispatchWorkItem?
  private var didComplete = false

  init(
    event: Event,
    relayURL: URL,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    self.event = event
    self.relayURL = relayURL
    self.completion = completion
  }

  /// The socket's handler keeps the operation alive until `finish` closes it.
  func start() {
    stateQueue.async { [self] in
      let timeoutWorkItem = DispatchWorkItem { [weak self] in
        guard let self else { return }
        finish(.failure(NostrPublishError.relayTimeout(relayURL)))
      }
      self.timeoutWorkItem = timeoutWorkItem
      socket = RelayTransport.shared.open(relayURL, on: stateQueue) { socket, socketEvent in
        self.handle(socketEvent, on: socket)
      }
      DispatchQueue.global(qos: .utility).asyncAfter(
        deadline: .now() + 10,
        execute: timeoutWorkItem
      )
    }
  }

  private func handle(_ socketEvent: RelaySocketEvent, on socket: RelaySocket) {
    switch socketEvent {
    case .opened:
      guard !NIP40.hasExpired(NIP40.expiration(of: event)) else {
        finish(.failure(NIP18.RepostError.expired))
        return
      }
      do {
        let message = try ClientMessage.event(event).string()
        socket.send(message) { [weak self] error in
          guard let self, let error else { return }
          finish(.failure(error))
        }
      } catch {
        finish(.failure(error))
      }
    case .frame(.text(let text)):
      handleRelayMessage(text)
    case .frame(.binary(let data)):
      if let text = String(data: data, encoding: .utf8) {
        handleRelayMessage(text)
      }
    case .receiveFailed(let error), .failed(let error):
      finish(.failure(error))
    case .closed(let closeCode, let reason):
      let reasonText = reason
        .flatMap { String(data: $0, encoding: .utf8) }
        .flatMap { $0.isEmpty ? nil : $0 }
        ?? "code \(closeCode.rawValue)"
      finish(.failure(NostrPublishError.relayClosed(relayURL, reasonText)))
    }
  }

  private func handleRelayMessage(_ text: String) {
    // NOTICE, AUTH, and unrelated frames are not terminal publish responses.
    guard let relayOK = NIP01RelayOK(text: text), relayOK.eventId == event.id else { return }

    if relayOK.confirmsStoredEvent {
      finish(.success(relayURL))
    } else {
      finish(.failure(NostrPublishError.relayRejected(relayURL, relayOK.message)))
    }
  }

  private func finish(_ result: Result<URL, Error>) {
    stateQueue.async { [self] in
      guard !didComplete else { return }

      didComplete = true
      timeoutWorkItem?.cancel()
      timeoutWorkItem = nil
      socket?.close()
      socket = nil

      DispatchQueue.main.async { [completion] in
        completion(result)
      }
    }
  }
}

class PostEventContent {

  let event: Event
  let content: String
  let timestamp: Date
  let draft: NostrWriteEventDraft

  convenience init(privateKeyHex: String, content: String, timestamp: Date = Date()) throws {
    try self.init(
      privateKeyHex: privateKeyHex,
      draft: NIP01.textNote(content: content),
      timestamp: timestamp
    )
  }

  init(privateKeyHex: String, draft: NostrWriteEventDraft, timestamp: Date = Date()) throws {
    self.draft = draft
    self.event = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: draft.kind,
      tags: draft.tags,
      content: draft.content,
      createdAt: Timestamp(date: timestamp)
    )
    self.content = draft.content
    self.timestamp = timestamp
  }

  @MainActor
  func sendToNostr(relayUrl: URL, contentSafety: ContentSafetyStore, completion: ((Result<URL, Error>) -> Void)? = nil) {
    do {
      try contentSafety.requirePublication(as: event.publicKey)
      let expiration = NIP40.expiration(of: event)
      if NIP40.hasExpired(expiration) { throw NIP18.RepostError.expired }
      if let expiration, NIP18.repostKinds.contains(event.kind.integerValue) {
        Task { @MainActor in
          guard await NIP40.relaySupportsExpiration(relayUrl) else {
            completion?(.failure(NostrPublishError.relayDoesNotAdvertiseExpiration(relayUrl)))
            return
          }
          guard !NIP40.hasExpired(expiration) else {
            completion?(.failure(NIP18.RepostError.expired))
            return
          }
          do {
            try contentSafety.requirePublication(as: event.publicKey)
            self.publish(relayUrl: relayUrl, completion: completion)
          } catch {
            completion?(.failure(error))
          }
        }
        return
      }
      publish(relayUrl: relayUrl, completion: completion)
    } catch {
      completion?(.failure(error))
    }
  }

  func sendSafetyEventToNostr(relayUrl: URL, completion: ((Result<URL, Error>) -> Void)? = nil) {
    guard [1984, 10000].contains(event.kind.integerValue) else {
      completion?(.failure(AppPublicationError.notSafetyEvent))
      return
    }
    publish(relayUrl: relayUrl, completion: completion)
  }

  private func publish(relayUrl: URL, completion: ((Result<URL, Error>) -> Void)?) {
    NostrEventPublishOperation(
      event: event,
      relayURL: relayUrl,
      completion: { [event] result in
        Task { @MainActor in
          // Only the person's saved relays have a health record.
          guard NostrData.shared.storedRelays.relayItems.contains(where: {
            RelayHealthLog.key($0.address) == RelayHealthLog.key(relayUrl.absoluteString)
          }) else { return }
          var failure: Error?
          if case .failure(let error) = result {
            // An expired post is refused here, not by the relay.
            if error is NIP18.RepostError { return }
            failure = error
          }
          RelayHealthStore.shared.recordPublication(to: relayUrl.absoluteString, error: failure)
        }
        guard case .success = result, NIP09.supports(kind: event.kind.integerValue) else {
          completion?(result)
          return
        }
        Task { @MainActor in
          let hasLateDeletion = (try? await NostrEventStore.shared.recordPostPublication(
            eventID: event.id, relayURL: relayUrl
          )) == true
          completion?(result)
          if hasLateDeletion {
            await PostDeletionPublisher.sendPending(author: event.publicKey, targetID: event.id)
          }
        }
      }
    ).start()
  }
}
