// a

import Combine
import CryptoKit
import Foundation
import NostrKit
import Security
import SwiftData
import UniformTypeIdentifiers
import secp256k1

enum MessagingProtocolKind: String, Codable, Hashable, Sendable {
  case nip17
  case marmot
}

struct MessagingConversation: Hashable, Sendable {
  enum Kind: Hashable, Sendable {
    case direct(peerPublicKey: String)
    case group(id: String)
  }

  let kind: Kind
  let participants: [String]
  let subject: String?

  static func direct(
    currentUserPublicKey: String,
    peerPublicKey: String
  ) -> MessagingConversation {
    MessagingConversation(
      kind: .direct(peerPublicKey: peerPublicKey),
      participants: [currentUserPublicKey, peerPublicKey].sorted(),
      subject: nil
    )
  }
}

struct MessagingFileAttachment: Codable, Hashable, Sendable {
  static let eventKind = 15
  static let encryptionAlgorithm = "aes-gcm"

  let url: String
  let mimeType: String
  let decryptionKey: String
  let decryptionNonce: String
  let encryptedHash: String
  let originalHash: String?
  let encryptedByteCount: Int64?
  let dimensions: String?
  let fileName: String?

  init(
    url: String,
    mimeType: String,
    decryptionKey: String,
    decryptionNonce: String,
    encryptedHash: String,
    originalHash: String? = nil,
    encryptedByteCount: Int64? = nil,
    dimensions: String? = nil,
    fileName: String? = nil
  ) {
    self.url = url
    self.mimeType = mimeType
    self.decryptionKey = decryptionKey
    self.decryptionNonce = decryptionNonce
    self.encryptedHash = encryptedHash
    self.originalHash = originalHash
    self.encryptedByteCount = encryptedByteCount
    self.dimensions = dimensions
    self.fileName = fileName
  }

  init?(content: String, tags: [EventTag]) {
    func value(_ id: String) -> String? {
      tags.first { $0.id == id }?.otherInformation.first
    }

    let normalizedURL = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let parsedURL = URL(string: normalizedURL),
      ["http", "https"].contains(parsedURL.scheme?.lowercased()),
      let mimeType = value("file-type"),
      value("encryption-algorithm")?.lowercased() == Self.encryptionAlgorithm,
      let decryptionKey = value("decryption-key"),
      let decryptionNonce = value("decryption-nonce"),
      let encryptedHash = value("x")
    else {
      return nil
    }

    self.init(
      url: normalizedURL,
      mimeType: mimeType,
      decryptionKey: decryptionKey,
      decryptionNonce: decryptionNonce,
      encryptedHash: encryptedHash.lowercased(),
      originalHash: value("ox")?.lowercased(),
      encryptedByteCount: value("size").flatMap(Int64.init),
      dimensions: value("dim"),
      fileName: value("filename")
    )
  }

  var eventTags: [EventTag] {
    var tags = [
      EventTag(id: "file-type", otherInformation: mimeType),
      EventTag(id: "encryption-algorithm", otherInformation: Self.encryptionAlgorithm),
      EventTag(id: "decryption-key", otherInformation: decryptionKey),
      EventTag(id: "decryption-nonce", otherInformation: decryptionNonce),
      EventTag(id: "x", otherInformation: encryptedHash),
    ]

    if let originalHash, !originalHash.isEmpty {
      tags.append(EventTag(id: "ox", otherInformation: originalHash))
    }
    if let encryptedByteCount {
      tags.append(EventTag(id: "size", otherInformation: String(encryptedByteCount)))
    }
    if let dimensions, !dimensions.isEmpty {
      tags.append(EventTag(id: "dim", otherInformation: dimensions))
    }
    if let fileName, !fileName.isEmpty {
      tags.append(EventTag(id: "filename", otherInformation: fileName))
    }

    return tags
  }

  var displayLabel: String {
    guard let type = UTType(mimeType: mimeType) else { return "Attachment" }
    if type.conforms(to: .image) { return "Photo" }
    if type.conforms(to: .movie) || type.conforms(to: .video) { return "Video" }
    if type.conforms(to: .audio) { return "Audio" }
    return fileName?.isEmpty == false ? fileName! : "File"
  }
}

struct MessagingLocalAttachment: Codable, Hashable, Sendable {
  let fileURL: URL
  let mimeType: String
  let fileName: String

  var displayLabel: String {
    guard let type = UTType(mimeType: mimeType) else { return fileName }
    if type.conforms(to: .image) { return "Photo" }
    if type.conforms(to: .movie) || type.conforms(to: .video) { return "Video" }
    if type.conforms(to: .audio) { return "Audio" }
    return fileName.isEmpty ? "File" : fileName
  }
}

struct MessagingPlaintextMessage: Hashable, Sendable {
  let id: String
  let conversation: MessagingConversation
  let senderPublicKey: String
  let content: String
  let createdAt: Date
  let eventKind: Int
  let attachment: MessagingFileAttachment?

  init(
    id: String,
    conversation: MessagingConversation,
    senderPublicKey: String,
    content: String,
    createdAt: Date,
    eventKind: Int = 14,
    attachment: MessagingFileAttachment? = nil
  ) {
    self.id = id
    self.conversation = conversation
    self.senderPublicKey = senderPublicKey
    self.content = content
    self.createdAt = createdAt
    self.eventKind = eventKind
    self.attachment = attachment
  }
}

struct MessagingEncryptedEnvelope {
  let id: String
  let protocolKind: MessagingProtocolKind
  let recipientPublicKey: String
  let event: Event
}

struct MessagingPublishRoute {
  let envelope: MessagingEncryptedEnvelope
  let relayURLs: [URL]
  let isRequired: Bool
}

struct MessagingSendRequest {
  let message: MessagingPlaintextMessage
  let senderPrivateKeyHex: String
  let relayURLs: [URL]
}

struct MessagingSendResult {
  let wrapEventIds: [String]
  let relayURLs: [URL]
}

struct MessagingTransportReceipt {
  let acceptedRelayURLs: [URL]
}

struct MessagingSendFailure: LocalizedError {
  let underlyingError: Error
  let wrapEventIds: [String]

  var errorDescription: String? {
    if let localizedError = underlyingError as? LocalizedError,
      let description = localizedError.errorDescription
    {
      return description
    }

    return underlyingError.localizedDescription
  }

  var userMessage: String {
    if let messagingError = underlyingError as? MessagingError {
      return messagingError.userMessage
    }

    if let nestedFailure = underlyingError as? MessagingSendFailure {
      return nestedFailure.userMessage
    }

    return errorDescription ?? "Message could not be sent."
  }
}

protocol MessagingCryptoProvider {
  var protocolKind: MessagingProtocolKind { get }

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope]

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage
}

protocol MessagingTransport {
  func publish(
    _ routes: [MessagingPublishRoute],
    authPrivateKeyHex: String?,
    completion: @escaping (Result<MessagingTransportReceipt, Error>) -> Void
  )
}

protocol MessagingRelayResolver {
  func resolveRoutes(
    for envelopes: [MessagingEncryptedEnvelope],
    senderPublicKey: String,
    peerPublicKey: String,
    localRelayURLs: [URL],
    completion: @escaping (Result<[MessagingPublishRoute], Error>) -> Void
  )
}

enum MessagingError: LocalizedError {
  case emptyMessage
  case messageTooLong
  case missingRelay
  case invalidConversation
  case invalidKey
  case invalidRecipient
  case recipientInboxUnavailable
  case recipientInboxLookupFailed
  case encryptionFailed
  case decryptionUnavailable(protocolKind: MessagingProtocolKind)
  case cryptoUnavailable(protocolKind: MessagingProtocolKind)
  case transportUnavailable
  case localPersistenceFailed
  case relayListHarvestIncomplete
  case relayListWouldDropWriteRelays([String])
  case publishFailed(details: [String])

  var errorDescription: String? {
    switch self {
    case .emptyMessage:
      return "Message is empty."
    case .messageTooLong:
      return "Message is too long."
    case .missingRelay:
      return "No active relay is available."
    case .invalidConversation:
      return "This conversation cannot be encrypted yet."
    case .invalidKey:
      return "The active private key is not valid."
    case .invalidRecipient:
      return "The recipient public key is not valid."
    case .recipientInboxUnavailable:
      return "The recipient has not published NIP-17 DM relays."
    case .recipientInboxLookupFailed:
      return "The recipient's NIP-17 DM relays could not be checked."
    case .encryptionFailed:
      return "The message could not be encrypted."
    case .decryptionUnavailable(let protocolKind):
      return "\(protocolKind.title) inbox decryption is not connected yet."
    case .cryptoUnavailable(let protocolKind):
      return "\(protocolKind.title) messaging is not available yet."
    case .transportUnavailable:
      return "Message transport is not available yet."
    case .localPersistenceFailed:
      return "The message could not be saved on this device."
    case .relayListHarvestIncomplete:
      return "Published relay lists could not be read before signing a replacement."
    case .relayListWouldDropWriteRelays:
      return "The replacement would remove a previously advertised write relay."
    case .publishFailed:
      return "No relay accepted the message."
    }
  }

  var userMessage: String {
    switch self {
    case .emptyMessage:
      return "Write a message first."
    case .messageTooLong:
      return "Keep the message shorter and try again."
    case .missingRelay:
      return "Enable at least one relay before sending."
    case .invalidConversation:
      return "Only direct messages are available right now."
    case .invalidKey:
      return "Select a valid saved key before sending."
    case .invalidRecipient:
      return "That public key does not look valid."
    case .recipientInboxUnavailable:
      return "This user has not advertised DM relays yet."
    case .recipientInboxLookupFailed:
      return "Could not check this user's DM relays. Check your connection and try again."
    case .encryptionFailed:
      return "The message could not be encrypted."
    case .decryptionUnavailable:
      return "Secure inbox sync is coming next. This device can send encrypted messages now."
    case .cryptoUnavailable:
      return "Secure messaging is not enabled yet. No message was sent."
    case .transportUnavailable:
      return "Message delivery is not connected yet. No message was sent."
    case .localPersistenceFailed:
      return "The message could not be saved on this device. Nothing was sent."
    case .relayListHarvestIncomplete:
      return "Could not read your published relay lists, so nothing was replaced. Check your connection and try again."
    case .relayListWouldDropWriteRelays(let relayURLs):
      let relayNames = relayURLs.compactMap { URL(string: $0)?.host }.prefix(3)
      let detail = relayNames.isEmpty ? "a previous write relay" : relayNames.joined(separator: ", ")
      return "Keep \(detail) enabled for Write until its post history has been migrated. Nothing was replaced."
    case .publishFailed(let details):
      let uniqueDetails = Array(Set(details)).sorted()
      if !uniqueDetails.isEmpty {
        let relayDetails = uniqueDetails.prefix(2).joined(separator: " ")
        return "No relay accepted the message. \(relayDetails)"
      }

      return "No relay accepted the message. Check your relay list."
    }
  }
}

enum NIP17MissingRemoteFileStore {
  static let defaultsKey = "nip17.missingRemoteFileHashes"

  static func contains(_ encryptedHash: String, defaults: UserDefaults = .standard) -> Bool {
    hashes(in: defaults).contains(normalize(encryptedHash))
  }

  static func remember(_ encryptedHash: String, defaults: UserDefaults = .standard) {
    var stored = hashes(in: defaults)
    stored.insert(normalize(encryptedHash))
    defaults.set(Array(stored), forKey: defaultsKey)
  }

  static func forget(_ encryptedHash: String, defaults: UserDefaults = .standard) {
    var stored = hashes(in: defaults)
    stored.remove(normalize(encryptedHash))
    defaults.set(Array(stored), forKey: defaultsKey)
  }

  private static func normalize(_ encryptedHash: String) -> String {
    encryptedHash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  private static func hashes(in defaults: UserDefaults) -> Set<String> {
    Set(defaults.stringArray(forKey: defaultsKey) ?? [])
  }
}

enum MessagingFileError: LocalizedError, Equatable {
  case invalidDescriptor
  case encryptionFailed
  case downloadFailed
  case downloadTimedOut
  case remoteFileUnavailable
  case fileTooLarge
  case integrityCheckFailed
  case decryptionFailed

  var isRetryable: Bool {
    switch self {
    case .downloadFailed, .downloadTimedOut:
      return true
    case .invalidDescriptor, .encryptionFailed, .remoteFileUnavailable, .fileTooLarge,
      .integrityCheckFailed, .decryptionFailed:
      return false
    }
  }

  var errorDescription: String? {
    switch self {
    case .invalidDescriptor:
      return "The encrypted attachment information is invalid."
    case .encryptionFailed:
      return "The attachment could not be encrypted."
    case .downloadFailed:
      return "The encrypted attachment could not be downloaded."
    case .downloadTimedOut:
      return "The attachment download timed out."
    case .remoteFileUnavailable:
      return "This attachment is no longer available from its file server."
    case .fileTooLarge:
      return "The encrypted attachment exceeds the download limit."
    case .integrityCheckFailed:
      return "The attachment failed its integrity check."
    case .decryptionFailed:
      return "The attachment could not be decrypted."
    }
  }
}

struct NIP17EncryptedFile: Sendable {
  let uploadFile: FileCloudUploadFile
  let disposableURL: URL
  let mimeType: String
  let decryptionKey: String
  let decryptionNonce: String
  let encryptedHash: String
  let originalHash: String
  let dimensions: String?
  let fileName: String

  func attachment(uploadURL: URL) -> MessagingFileAttachment {
    MessagingFileAttachment(
      url: uploadURL.absoluteString,
      mimeType: mimeType,
      decryptionKey: decryptionKey,
      decryptionNonce: decryptionNonce,
      encryptedHash: encryptedHash,
      originalHash: originalHash,
      encryptedByteCount: uploadFile.byteCount,
      dimensions: dimensions,
      fileName: fileName
    )
  }
}

enum NIP17FileCrypto {
  private static let authenticationTagByteCount = 16
  private static let maximumEncryptedByteCount = MediaUploadPolicy.maximumUploadByteCount
    + Int64(authenticationTagByteCount)
  private static let encryptedCacheByteLimit: Int64 = 256 * 1_024 * 1_024
  private static let streamChunkSize = 256 * 1_024
  private static let loadCoordinator = NIP17AttachmentLoadCoordinator()
  private static let downloadSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 30
    configuration.timeoutIntervalForResource = 90
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
  }()

  static func encrypt(_ file: FileCloudUploadFile) async throws -> NIP17EncryptedFile {
    try await Task.detached(priority: .userInitiated) {
      guard file.byteCount > 0,
        file.byteCount <= MediaUploadPolicy.maximumUploadByteCount
      else {
        throw MessagingFileError.fileTooLarge
      }

      do {
        let plaintext = try Data(contentsOf: file.fileURL, options: .mappedIfSafe)
        let key = SymmetricKey(size: .bits256)
        let nonce = AES.GCM.Nonce()
        let sealedBox = try AES.GCM.seal(plaintext, using: key, nonce: nonce)
        var encryptedData = sealedBox.ciphertext
        encryptedData.append(sealedBox.tag)

        guard Int64(encryptedData.count) <= maximumEncryptedByteCount else {
          throw MessagingFileError.fileTooLarge
        }

        let encryptedURL = try encryptedOutputURL()
        do {
          try encryptedData.write(
            to: encryptedURL,
            options: [.atomic, .completeFileProtection]
          )
        } catch {
          try? FileManager.default.removeItem(at: encryptedURL)
          throw error
        }

        let keyData = key.withUnsafeBytes { Data($0) }
        let nonceData = Data(nonce)
        let dimensions = file.metadataTags.first { $0.first == "dim" }?.dropFirst().first

        return NIP17EncryptedFile(
          uploadFile: FileCloudUploadFile(
            fileURL: encryptedURL,
            fileName: encryptedURL.lastPathComponent,
            mimeType: "application/octet-stream",
            byteCount: Int64(encryptedData.count)
          ),
          disposableURL: encryptedURL,
          mimeType: file.mimeType,
          decryptionKey: hex_encode(keyData),
          decryptionNonce: hex_encode(nonceData),
          encryptedHash: sha256Hex(encryptedData),
          originalHash: sha256Hex(plaintext),
          dimensions: dimensions,
          fileName: file.fileName
        )
      } catch let error as MessagingFileError {
        throw error
      } catch {
        throw MessagingFileError.encryptionFailed
      }
    }.value
  }

  static func downloadAndDecrypt(_ attachment: MessagingFileAttachment) async throws -> URL {
    try await loadCoordinator.value(for: attachment.encryptedHash.lowercased()) {
      try await performDownloadAndDecrypt(attachment)
    }
  }

  static func cachedDecryptedURL(for attachment: MessagingFileAttachment) -> URL? {
    guard let url = try? decryptedOutputURL(for: attachment),
      FileManager.default.fileExists(atPath: url.path)
    else {
      return nil
    }
    return url
  }

  static func cacheDecryptedSource(
    _ sourceURL: URL,
    for attachment: MessagingFileAttachment
  ) async throws -> URL {
    try await Task.detached(priority: .utility) {
      let destinationURL = try decryptedOutputURL(for: attachment)
      if sourceURL.standardizedFileURL == destinationURL.standardizedFileURL {
        return destinationURL
      }

      if let originalHash = attachment.originalHash,
        try sha256Hex(at: sourceURL) != originalHash.lowercased()
      {
        throw MessagingFileError.integrityCheckFailed
      }

      let stagedURL = destinationURL.deletingLastPathComponent()
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("plaintext")
      defer { try? FileManager.default.removeItem(at: stagedURL) }

      try? FileManager.default.removeItem(at: destinationURL)
      try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: stagedURL.path
      )
      try FileManager.default.moveItem(at: stagedURL, to: destinationURL)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutableURL = destinationURL
      try? mutableURL.setResourceValues(values)
      return destinationURL
    }.value
  }

  private static func performDownloadAndDecrypt(
    _ attachment: MessagingFileAttachment
  ) async throws -> URL {
    // ATS blocks cleartext loads; the encrypted-hash check below authenticates
    // the bytes, so an http descriptor is fetched over https from the same host.
    guard var components = URL(string: attachment.url).flatMap({
      URLComponents(url: $0, resolvingAgainstBaseURL: false)
    }),
      ["http", "https"].contains(components.scheme?.lowercased())
    else {
      throw MessagingFileError.invalidDescriptor
    }
    components.scheme = "https"
    guard let remoteURL = components.url,
      hex_decode(attachment.encryptedHash)?.count == 32
    else {
      throw MessagingFileError.invalidDescriptor
    }

    let cachedURL = try decryptedOutputURL(for: attachment)
    if cachedDecryptedURL(for: attachment) != nil {
      return cachedURL
    }

    let encryptedCacheURL = try encryptedBlobCacheURL(for: attachment)
    let encryptedSourceURL: URL
    if isValidEncryptedBlob(at: encryptedCacheURL, attachment: attachment) {
      encryptedSourceURL = encryptedCacheURL
      touchCacheEntry(encryptedCacheURL)
    } else {
      try? FileManager.default.removeItem(at: encryptedCacheURL)
      encryptedSourceURL = try await downloadEncryptedBlob(
        from: remoteURL,
        attachment: attachment,
        cacheURL: encryptedCacheURL
      )
    }
    defer {
      if encryptedSourceURL != encryptedCacheURL {
        try? FileManager.default.removeItem(at: encryptedSourceURL)
      }
    }

    let encryptedData = try Data(contentsOf: encryptedSourceURL, options: .mappedIfSafe)
    let plaintext = try decrypt(encryptedData, attachment: attachment)

    do {
      try plaintext.write(to: cachedURL, options: [.atomic, .completeFileProtection])
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutableURL = cachedURL
      try? mutableURL.setResourceValues(values)
      return cachedURL
    } catch {
      try? FileManager.default.removeItem(at: cachedURL)
      throw MessagingFileError.decryptionFailed
    }
  }

  private static func downloadEncryptedBlob(
    from remoteURL: URL,
    attachment: MessagingFileAttachment,
    cacheURL: URL
  ) async throws -> URL {

    let (downloadedURL, response): (URL, URLResponse)
    do {
      let request = URLRequest(
        url: remoteURL,
        cachePolicy: .reloadIgnoringLocalCacheData,
        timeoutInterval: 30
      )
      (downloadedURL, response) = try await downloadSession.download(for: request)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
      throw CancellationError()
    } catch let error as URLError where error.code == .timedOut {
      throw MessagingFileError.downloadTimedOut
    } catch {
      throw MessagingFileError.downloadFailed
    }
    var shouldRemoveDownloadedFile = true
    defer {
      if shouldRemoveDownloadedFile {
        try? FileManager.default.removeItem(at: downloadedURL)
      }
    }

    guard let httpResponse = response as? HTTPURLResponse else {
      throw MessagingFileError.downloadFailed
    }
    guard (200..<300).contains(httpResponse.statusCode) else {
      switch httpResponse.statusCode {
      case 408, 425, 429, 500...599:
        throw MessagingFileError.downloadFailed
      default:
        throw MessagingFileError.remoteFileUnavailable
      }
    }

    let byteCount = try downloadedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard byteCount > authenticationTagByteCount,
      Int64(byteCount) <= maximumEncryptedByteCount,
      attachment.encryptedByteCount.map({ Int64(byteCount) == $0 }) ?? true
    else {
      throw MessagingFileError.fileTooLarge
    }

    guard try sha256Hex(at: downloadedURL) == attachment.encryptedHash.lowercased() else {
      throw MessagingFileError.integrityCheckFailed
    }

    do {
      let stagedURL = cacheURL.deletingLastPathComponent()
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension("download")
      defer { try? FileManager.default.removeItem(at: stagedURL) }
      try FileManager.default.copyItem(at: downloadedURL, to: stagedURL)
      try FileManager.default.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: stagedURL.path
      )
      try FileManager.default.moveItem(at: stagedURL, to: cacheURL)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      var mutableURL = cacheURL
      try? mutableURL.setResourceValues(values)
      try? pruneEncryptedBlobCache(protecting: cacheURL)
      return cacheURL
    } catch {
      shouldRemoveDownloadedFile = false
      return downloadedURL
    }
  }

  static func decrypt(
    _ encryptedData: Data,
    attachment: MessagingFileAttachment
  ) throws -> Data {
    guard encryptedData.count > authenticationTagByteCount,
      let keyData = decodedSecret(attachment.decryptionKey, expectedByteCount: 32),
      let nonceData = decodedSecret(attachment.decryptionNonce, expectedByteCount: 12)
    else {
      throw MessagingFileError.invalidDescriptor
    }

    do {
      let ciphertextEnd = encryptedData.count - authenticationTagByteCount
      let ciphertext = encryptedData[..<ciphertextEnd]
      let tag = encryptedData[ciphertextEnd...]
      let sealedBox = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: nonceData),
        ciphertext: ciphertext,
        tag: tag
      )
      let plaintext = try AES.GCM.open(
        sealedBox,
        using: SymmetricKey(data: keyData)
      )

      if let originalHash = attachment.originalHash,
        sha256Hex(plaintext) != originalHash.lowercased()
      {
        throw MessagingFileError.integrityCheckFailed
      }

      return plaintext
    } catch let error as MessagingFileError {
      throw error
    } catch {
      throw MessagingFileError.decryptionFailed
    }
  }

  private static func encryptedOutputURL() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("a-encrypted-dm-uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("bin")
  }

  private static func encryptedBlobCacheURL(
    for attachment: MessagingFileAttachment
  ) throws -> URL {
    guard let cachesDirectory = FileManager.default.urls(
      for: .cachesDirectory,
      in: .userDomainMask
    ).first else {
      throw MessagingFileError.downloadFailed
    }
    let directory = cachesDirectory
      .appendingPathComponent("a-encrypted-dm-attachments", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
      .appendingPathComponent(attachment.encryptedHash.lowercased())
      .appendingPathExtension("bin")
  }

  private static func decryptedOutputURL(
    for attachment: MessagingFileAttachment
  ) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("a-decrypted-dm-attachments", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let preferredExtension = attachment.fileName.flatMap {
      let value = URL(fileURLWithPath: $0).pathExtension
      return value.isEmpty ? nil : value
    } ?? UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension
    let baseURL = directory.appendingPathComponent(attachment.encryptedHash.lowercased())
    return preferredExtension.map { baseURL.appendingPathExtension($0) } ?? baseURL
  }

  private static func decodedSecret(
    _ value: String,
    expectedByteCount: Int
  ) -> Data? {
    if let bytes = hex_decode(value), bytes.count == expectedByteCount {
      return Data(bytes)
    }
    if let data = Data(base64Encoded: value), data.count == expectedByteCount {
      return data
    }
    return nil
  }

  private static func sha256Hex(_ data: Data) -> String {
    hex_encode(Data(CryptoKit.SHA256.hash(data: data)))
  }

  private static func sha256Hex(at url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }

    var hasher = CryptoKit.SHA256()
    while let chunk = try handle.read(upToCount: streamChunkSize), !chunk.isEmpty {
      try Task.checkCancellation()
      hasher.update(data: chunk)
    }
    return hex_encode(Data(hasher.finalize()))
  }

  private static func isValidEncryptedBlob(
    at url: URL,
    attachment: MessagingFileAttachment
  ) -> Bool {
    guard FileManager.default.fileExists(atPath: url.path),
      let byteCount = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      byteCount > authenticationTagByteCount,
      Int64(byteCount) <= maximumEncryptedByteCount,
      attachment.encryptedByteCount.map({ Int64(byteCount) == $0 }) ?? true,
      (try? sha256Hex(at: url)) == attachment.encryptedHash.lowercased()
    else {
      return false
    }
    return true
  }

  private static func touchCacheEntry(_ url: URL) {
    try? FileManager.default.setAttributes(
      [.modificationDate: Date()],
      ofItemAtPath: url.path
    )
  }

  private static func pruneEncryptedBlobCache(protecting protectedURL: URL) throws {
    let directory = protectedURL.deletingLastPathComponent()
    let resourceKeys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
    let files = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: Array(resourceKeys),
      options: [.skipsHiddenFiles]
    )
    var entries: [(url: URL, byteCount: Int64, modifiedAt: Date)] = []
    var totalByteCount: Int64 = 0

    for file in files where file.pathExtension == "bin" {
      let values = try? file.resourceValues(forKeys: resourceKeys)
      let byteCount = Int64(values?.fileSize ?? 0)
      totalByteCount += byteCount
      entries.append((file, byteCount, values?.contentModificationDate ?? .distantPast))
    }

    guard totalByteCount > encryptedCacheByteLimit else { return }
    for entry in entries.sorted(by: { $0.modifiedAt < $1.modifiedAt })
    where entry.url != protectedURL && totalByteCount > encryptedCacheByteLimit
    {
      try? FileManager.default.removeItem(at: entry.url)
      totalByteCount -= entry.byteCount
    }
  }
}

private actor NIP17AttachmentLoadCoordinator {
  private var tasks: [String: Task<URL, Error>] = [:]

  func value(
    for key: String,
    operation: @Sendable @escaping () async throws -> URL
  ) async throws -> URL {
    if let task = tasks[key] {
      return try await task.value
    }

    let task = Task { try await operation() }
    tasks[key] = task
    do {
      let value = try await task.value
      tasks[key] = nil
      return value
    } catch {
      tasks[key] = nil
      throw error
    }
  }
}

extension MessagingProtocolKind {
  var title: String {
    switch self {
    case .nip17:
      return "NIP-17"
    case .marmot:
      return "Marmot"
    }
  }
}

struct NIP17MessagingCryptoProvider: MessagingCryptoProvider {
  let protocolKind: MessagingProtocolKind = .nip17

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope] {
    guard case .direct(let peerPublicKey) = message.conversation.kind else {
      throw MessagingError.invalidConversation
    }

    guard isValidKeyHex(senderPrivateKeyHex) else {
      throw MessagingError.invalidKey
    }

    guard isValidKeyHex(peerPublicKey) else {
      throw MessagingError.invalidRecipient
    }

    let senderKeyPair: KeyPair
    do {
      senderKeyPair = try KeyPair(privateKey: senderPrivateKeyHex)
    } catch {
      throw MessagingError.invalidKey
    }

    let senderPublicKey = senderKeyPair.publicKey
    guard message.senderPublicKey == senderPublicKey else {
      throw MessagingError.invalidKey
    }

    let recipients = uniquePublicKeys([peerPublicKey, senderPublicKey])
    let rumor = try NIP17Rumor.from(message: message, authorPublicKey: senderPublicKey)
    guard message.id == rumor.id else {
      throw MessagingError.invalidConversation
    }
    let rumorJSON = try rumor.jsonString()

    return try recipients.map { recipientPublicKey in
      let conversationKey = try NIP44.conversationKey(
        privateKeyHex: senderPrivateKeyHex,
        publicKeyHex: recipientPublicKey
      )
      let sealedRumor = try NIP44.encrypt(rumorJSON, conversationKey: conversationKey)
      let seal = try NostrEventFactory.signedEvent(
        privateKeyHex: senderPrivateKeyHex,
        kind: .custom(13),
        tags: [],
        content: sealedRumor,
        createdAt: NostrEventFactory.randomPastTimestamp()
      )
      let sealJSON = try seal.jsonString()

      guard let wrapperPrivateKeyHex = generate_new_keypair().privkey else {
        throw MessagingError.encryptionFailed
      }

      do {
        _ = try KeyPair(privateKey: wrapperPrivateKeyHex)
      } catch {
        throw MessagingError.encryptionFailed
      }

      let wrapperConversationKey = try NIP44.conversationKey(
        privateKeyHex: wrapperPrivateKeyHex,
        publicKeyHex: recipientPublicKey
      )
      let wrappedSeal = try NIP44.encrypt(sealJSON, conversationKey: wrapperConversationKey)
      let giftWrap = try NostrEventFactory.signedEvent(
        privateKeyHex: wrapperPrivateKeyHex,
        kind: .custom(1059),
        tags: [.pubKey(publicKey: recipientPublicKey)],
        content: wrappedSeal,
        createdAt: NostrEventFactory.randomPastTimestamp()
      )

      return MessagingEncryptedEnvelope(
        id: giftWrap.id,
        protocolKind: protocolKind,
        recipientPublicKey: recipientPublicKey,
        event: giftWrap
      )
    }
  }

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage {
    guard envelope.event.kind == .custom(1059) else {
      throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
    }
    try NostrEventFactory.validateEventSignature(envelope.event)

    let recipientKeyPair: KeyPair
    do {
      recipientKeyPair = try KeyPair(privateKey: recipientPrivateKeyHex)
    } catch {
      throw MessagingError.invalidKey
    }

    let recipientPublicKey = recipientKeyPair.publicKey
    let isAddressedToRecipient = envelope.event.tags.contains { tag in
      tag.id == "p" && tag.otherInformation.first == recipientPublicKey
    }
    guard isAddressedToRecipient else {
      throw MessagingError.invalidRecipient
    }

    let giftWrapConversationKey = try NIP44.conversationKey(
      privateKeyHex: recipientPrivateKeyHex,
      publicKeyHex: envelope.event.publicKey
    )
    let sealJSON = try NIP44.decrypt(envelope.event.content, conversationKey: giftWrapConversationKey)
    let seal = try JSONDecoder().decode(Event.self, from: Data(sealJSON.utf8))
    guard seal.kind == .custom(13),
      seal.tags.isEmpty
    else {
      throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
    }
    try NostrEventFactory.validateEventSignature(seal)

    let sealConversationKey = try NIP44.conversationKey(
      privateKeyHex: recipientPrivateKeyHex,
      publicKeyHex: seal.publicKey
    )
    let rumorJSON = try NIP44.decrypt(seal.content, conversationKey: sealConversationKey)
    let rumor = try JSONDecoder().decode(NIP17Rumor.self, from: Data(rumorJSON.utf8))
    guard seal.publicKey == rumor.publicKey else {
      throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
    }
    let rumorKind = rumor.kind.integerValue
    guard rumorKind == 14 || rumorKind == MessagingFileAttachment.eventKind else {
      throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
    }
    guard rumor.id == (try rumor.computedID()) else {
      throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
    }

    let taggedPublicKeys = rumor.taggedPublicKeys
    let peerPublicKey: String
    if rumor.publicKey == recipientPublicKey {
      // Self-chat rumors may omit the author's p tag.
      peerPublicKey = taggedPublicKeys.first { $0 != recipientPublicKey } ?? recipientPublicKey
    } else {
      guard taggedPublicKeys.contains(recipientPublicKey) else {
        throw MessagingError.invalidRecipient
      }
      peerPublicKey = rumor.publicKey
    }

    let attachment: MessagingFileAttachment?
    if rumorKind == MessagingFileAttachment.eventKind {
      guard let parsedAttachment = MessagingFileAttachment(
        content: rumor.content,
        tags: rumor.tags
      ) else {
        throw MessagingError.decryptionUnavailable(protocolKind: envelope.protocolKind)
      }
      attachment = parsedAttachment
    } else {
      attachment = nil
    }

    return MessagingPlaintextMessage(
      id: rumor.id,
      conversation: .direct(currentUserPublicKey: recipientPublicKey, peerPublicKey: peerPublicKey),
      senderPublicKey: rumor.publicKey,
      content: rumor.content,
      createdAt: Date(timeIntervalSince1970: Double(rumor.createdAt.timestamp)),
      eventKind: rumorKind,
      attachment: attachment
    )
  }

  private func isValidKeyHex(_ value: String) -> Bool {
    let normalized = value.lowercased()
    let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
    return normalized.count == 64
      && normalized.unicodeScalars.allSatisfy { hexCharacters.contains($0) }
  }

  private func uniquePublicKeys(_ publicKeys: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []

    for publicKey in publicKeys where !seen.contains(publicKey) {
      seen.insert(publicKey)
      result.append(publicKey)
    }

    return result
  }
}

struct NostrMessagingTransport: MessagingTransport {
  func publish(
    _ routes: [MessagingPublishRoute],
    authPrivateKeyHex: String?,
    completion: @escaping (Result<MessagingTransportReceipt, Error>) -> Void
  ) {
    guard !routes.isEmpty else {
      completion(.failure(MessagingError.encryptionFailed))
      return
    }

    let targets = routes.flatMap { route in
      route.relayURLs.map { relayURL in
        (route: route, relayURL: relayURL)
      }
    }
    let requiredEnvelopeIDs = Set(routes.filter(\.isRequired).map(\.envelope.id))

    guard !targets.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    let completionQueue = DispatchQueue(label: "nostr.messaging.transport.\(UUID().uuidString)")
    var completed = 0
    var accepted = 0
    var failed = 0
    var acceptedEnvelopeIDs = Set<String>()
    var acceptedRelayURLsByKey: [String: URL] = [:]
    var failureDetails: [String] = []
    var didFinishTransport = false

    func finishTransport(_ result: Result<MessagingTransportReceipt, Error>) {
      guard !didFinishTransport else { return }

      didFinishTransport = true
      DispatchQueue.main.async {
        completion(result)
      }
    }

    for target in targets {
      NostrAuthenticatedPublisher.publish(
        target.route.envelope.event,
        to: target.relayURL,
        authPrivateKeyHex: authPrivateKeyHex
      ) { result in
        completionQueue.async {
          completed += 1

          switch result {
          case .success(let relayURL):
            accepted += 1
            acceptedEnvelopeIDs.insert(target.route.envelope.id)
            acceptedRelayURLsByKey[relayURL.absoluteString.lowercased()] = relayURL
          case .failure(let error):
            failed += 1
            failureDetails.append(Self.failureMessage(from: error))
          }

          if requiredEnvelopeIDs.isSubset(of: acceptedEnvelopeIDs)
            || (requiredEnvelopeIDs.isEmpty && accepted > 0)
          {
            let receipt = MessagingTransportReceipt(
              acceptedRelayURLs: acceptedRelayURLsByKey.values.sorted {
                $0.absoluteString.localizedStandardCompare($1.absoluteString) == .orderedAscending
              }
            )
            finishTransport(.success(receipt))
            return
          }

          guard completed == targets.count else { return }

          if !didFinishTransport {
            finishTransport(.failure(MessagingError.publishFailed(details: failureDetails)))
          }
        }
      }
    }
  }

  private static func failureMessage(from error: Error) -> String {
    if let localizedError = error as? LocalizedError,
      let description = localizedError.errorDescription
    {
      return description
    }

    return error.localizedDescription
  }

}

enum NostrAuthenticatedPublisher {
  private static func relayAlreadyHasEvent(_ message: String) -> Bool {
    let normalized = message.lowercased()
    return normalized.contains("duplicate")
      || normalized.contains("already")
      || normalized.contains("have this event")
  }

  static func publish(
    _ event: Event,
    to relayURL: URL,
    authPrivateKeyHex: String?,
    completion: @escaping (Result<URL, Error>) -> Void
  ) {
    let completionQueue = DispatchQueue(label: "nostr.messaging.publish.\(UUID().uuidString)")
    completionQueue.async {
      do {
        let message = ClientMessage.event(event)
        let eventMessageString = try message.string()
        var socket: RelaySocket?
        var didComplete = false
        var authChallenge: String?
        var authEventID: String?
        var isAuthInFlight = false
        var didAuthenticate = false
        var didSendEvent = false
        var didRetryEventAfterAuth = false

        func finish(_ result: Result<URL, Error>) {
          completionQueue.async {
            guard !didComplete else { return }

            didComplete = true
            socket?.close()
            socket = nil
            completion(result)
          }
        }

        func send(_ text: String) {
          socket?.send(text) { error in
            if let error {
              finish(.failure(NostrPublishError.relayRejected(
                relayURL,
                error.localizedDescription
              )))
            }
          }
        }

        func sendEvent() {
          guard !didSendEvent else { return }

          didSendEvent = true
          send(eventMessageString)
        }

        func sendAuth(challenge: String) {
          guard let authPrivateKeyHex else {
            finish(.failure(NostrPublishError.relayRejected(
              relayURL,
              "auth-required: relay requested authentication"
            )))
            return
          }

          guard !isAuthInFlight,
            !didAuthenticate
          else {
            return
          }

          do {
            let auth = try NostrRelayAuth(
              challenge: challenge,
              relayURL: relayURL,
              privateKeyHex: authPrivateKeyHex
            )
            authEventID = auth.event.id
            isAuthInFlight = true
            send(try auth.messageString())
          } catch {
            finish(.failure(error))
          }
        }

        func resendEventAfterAuth() {
          guard didAuthenticate, !didRetryEventAfterAuth else { return }

          didRetryEventAfterAuth = true
          send(eventMessageString)
        }

        func handle(_ text: String) {
          if let relayOK = MessagingRelayOK(text: text) {
            if relayOK.eventId == event.id {
              if relayOK.accepted || Self.relayAlreadyHasEvent(relayOK.message) {
                finish(.success(relayURL))
              } else if relayOK.message.hasPrefix("auth-required:") {
                guard let authChallenge else {
                  finish(.failure(NostrPublishError.relayRejected(relayURL, relayOK.message)))
                  return
                }

                sendAuth(challenge: authChallenge)
              } else {
                finish(.failure(NostrPublishError.relayRejected(relayURL, relayOK.message)))
              }
              return
            }

            if relayOK.eventId == authEventID {
              isAuthInFlight = false
              if relayOK.accepted {
                didAuthenticate = true
                resendEventAfterAuth()
              } else {
                finish(.failure(NostrPublishError.relayRejected(relayURL, relayOK.message)))
              }
            }
            return
          }

          if let auth = MessagingRelayAuthChallenge(text: text) {
            authChallenge = auth.challenge
            sendAuth(challenge: auth.challenge)
          }
        }

        socket = RelayTransport.shared.open(relayURL, on: completionQueue) { _, socketEvent in
          switch socketEvent {
          case .frame(.text(let text)):
            handle(text)
          case .receiveFailed(let error):
            finish(.failure(NostrPublishError.relayRejected(
              relayURL,
              error.localizedDescription
            )))
          case .opened, .frame(.binary), .closed, .failed:
            break
          }
        }

        completionQueue.asyncAfter(deadline: .now() + 0.25) {
          if !isAuthInFlight && !didAuthenticate {
            sendEvent()
          }
        }

        completionQueue.asyncAfter(deadline: .now() + 12) {
          finish(.failure(NostrPublishError.relayTimeout(relayURL)))
        }
      } catch {
        completion(.failure(error))
      }
    }
  }
}

struct DeferredMessagingCryptoProvider: MessagingCryptoProvider {
  let protocolKind: MessagingProtocolKind

  init(protocolKind: MessagingProtocolKind = .nip17) {
    self.protocolKind = protocolKind
  }

  func seal(
    _ message: MessagingPlaintextMessage,
    senderPrivateKeyHex: String
  ) throws -> [MessagingEncryptedEnvelope] {
    throw MessagingError.cryptoUnavailable(protocolKind: protocolKind)
  }

  func open(
    _ envelope: MessagingEncryptedEnvelope,
    recipientPrivateKeyHex: String
  ) throws -> MessagingPlaintextMessage {
    throw MessagingError.cryptoUnavailable(protocolKind: envelope.protocolKind)
  }
}

struct DeferredMessagingTransport: MessagingTransport {
  func publish(
    _ routes: [MessagingPublishRoute],
    authPrivateKeyHex: String?,
    completion: @escaping (Result<MessagingTransportReceipt, Error>) -> Void
  ) {
    completion(.failure(MessagingError.transportUnavailable))
  }
}

struct NIP17MessagingRelayResolver: MessagingRelayResolver {
  static func discoveryRelayURLs(localRelayURLs: [URL]) -> [URL] {
    PublishedRelayListPolicy.uniqueURLs(
      localRelayURLs + PublishedRelayListPolicy.indexerRelayURLs
    )
  }

  func resolveRoutes(
    for envelopes: [MessagingEncryptedEnvelope],
    senderPublicKey: String,
    peerPublicKey: String,
    localRelayURLs: [URL],
    completion: @escaping (Result<[MessagingPublishRoute], Error>) -> Void
  ) {
    guard !localRelayURLs.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    if peerPublicKey == senderPublicKey {
      let routes = envelopes.map {
        MessagingPublishRoute(envelope: $0, relayURLs: localRelayURLs, isRequired: true)
      }
      completion(.success(routes))
      return
    }

    let discoveryRelayURLs = Self.discoveryRelayURLs(localRelayURLs: localRelayURLs)
    let lookups = DispatchGroup()
    var peerResult: Result<[URL], Error> = .failure(MessagingError.recipientInboxLookupFailed)
    var senderInboxURLs: [URL] = []
    lookups.enter()
    fetchInboxRelayURLs(for: peerPublicKey, from: discoveryRelayURLs) { result in
      peerResult = result
      lookups.leave()
    }
    lookups.enter()
    // The sender's list is published to their active relays, so keep this
    // lookup local instead of pairing both participants in indexer queries.
    fetchInboxRelayURLs(for: senderPublicKey, from: localRelayURLs) { result in
      senderInboxURLs = (try? result.get()) ?? []
      lookups.leave()
    }

    lookups.notify(queue: .main) {
      switch peerResult {
      case .success(let peerRelayURLs):
        guard !peerRelayURLs.isEmpty else {
          completion(.failure(MessagingError.recipientInboxUnavailable))
          return
        }

        let routes = envelopes.compactMap { envelope -> MessagingPublishRoute? in
          if envelope.recipientPublicKey == peerPublicKey {
            return MessagingPublishRoute(
              envelope: envelope,
              relayURLs: peerRelayURLs,
              isRequired: true
            )
          }

          // The sender's copy is the only way the conversation reaches the
          // sender's other devices, so it is required and goes to the sender's
          // advertised DM relays as well as the relays this device reads.
          if envelope.recipientPublicKey == senderPublicKey {
            return MessagingPublishRoute(
              envelope: envelope,
              relayURLs: PublishedRelayListPolicy.uniqueURLs(senderInboxURLs + localRelayURLs),
              isRequired: true
            )
          }

          return nil
        }

        guard routes.contains(where: \.isRequired) else {
          completion(.failure(MessagingError.invalidRecipient))
          return
        }

        completion(.success(routes))
      case .failure(let error):
        completion(.failure(error))
      }
    }
  }

  private func fetchInboxRelayURLs(
    for publicKey: String,
    from discoveryRelayURLs: [URL],
    completion: @escaping (Result<[URL], Error>) -> Void
  ) {
    let completionQueue = DispatchQueue(label: "nostr.messaging.dm-relays.\(UUID().uuidString)")
    var completed = 0
    var successfulLookups = 0
    var relayListEvents: [Event] = []

    for relayURL in discoveryRelayURLs {
      fetchInboxRelayEvent(from: relayURL, publicKey: publicKey) { result in
        completionQueue.async {
          completed += 1

          switch result {
          case .success(let event):
            successfulLookups += 1
            if let event,
              (try? NostrEventFactory.validateEventSignature(event)) != nil
            {
              relayListEvents.append(event)
            }
          case .failure:
            break
          }

          guard completed == discoveryRelayURLs.count else { return }

          let latestRelayList = relayListEvents.max {
            $0.createdAt.timestamp < $1.createdAt.timestamp
          }
          let allLookupsSucceeded = successfulLookups == discoveryRelayURLs.count
          DispatchQueue.main.async {
            if let latestRelayList {
              completion(.success(Self.relayURLs(from: latestRelayList)))
            } else if allLookupsSucceeded {
              completion(.success([]))
            } else {
              completion(.failure(MessagingError.recipientInboxLookupFailed))
            }
          }
        }
      }
    }
  }

  private func fetchInboxRelayEvent(
    from relayURL: URL,
    publicKey: String,
    completion: @escaping (Result<Event?, Error>) -> Void
  ) {
    let completionQueue = DispatchQueue(label: "nostr.messaging.dm-relay.\(UUID().uuidString)")
    completionQueue.async {
      do {
        let subscription = Subscription(filters: [
          .init(
            authors: [publicKey],
            eventKinds: [.custom(10050)],
            limit: 1
          )
        ])
        let requestMessage = try ClientMessage.subscribe(subscription).string()
        var socket: RelaySocket?
        var didComplete = false
        var latestEvent: Event?

        func finish(_ result: Result<Event?, Error>) {
          guard !didComplete else { return }

          didComplete = true
          if let closeMessage = try? ClientMessage.unsubscribe(subscription.id).string() {
            socket?.send(closeMessage)
          }
          socket?.close()
          socket = nil
          completion(result)
        }

        func handle(_ text: String) {
          guard let relayMessage = try? RelayMessage(text: text) else { return }
          switch relayMessage {
          case .event(let subscriptionID, let event):
            if subscriptionID == subscription.id,
              event.publicKey == publicKey,
              event.kind == .custom(10050)
            {
              latestEvent = event
            }
          case .other(let values):
            if values.count >= 2,
              values[0] == "EOSE",
              values[1] == subscription.id
            {
              finish(.success(latestEvent))
            }
          case .notice:
            break
          }
        }

        let openedSocket = RelayTransport.shared.open(relayURL, on: completionQueue) { _, socketEvent in
          guard !didComplete else { return }
          switch socketEvent {
          case .frame(.text(let text)):
            handle(text)
          case .receiveFailed(let error):
            finish(.failure(error))
          case .opened, .frame(.binary), .closed, .failed:
            break
          }
        }
        socket = openedSocket
        openedSocket.send(requestMessage) { error in
          completionQueue.async {
            guard !didComplete else { return }
            if let error {
              finish(.failure(error))
              return
            }

            completionQueue.asyncAfter(deadline: .now() + 8) {
              if let latestEvent {
                finish(.success(latestEvent))
              } else {
                finish(.failure(MessagingError.recipientInboxLookupFailed))
              }
            }
          }
        }
      } catch {
        completion(.failure(error))
      }
    }
  }

  private static func relayURLs(from event: Event) -> [URL] {
    uniqueRelayStrings(
      event.tags
        .filter { $0.id == "relay" }
        .compactMap { $0.otherInformation.first }
    )
    .compactMap { relayString in
      guard let url = URL(string: relayString),
        url.scheme == "wss",
        url.host != nil
      else {
        return nil
      }

      return url
    }
  }

  private static func uniqueRelayStrings(_ relayStrings: [String]) -> [String] {
    var seen = Set<String>()
    var result: [String] = []

    for relayString in relayStrings {
      let normalized = relayString
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .lowercased()
      guard !normalized.isEmpty,
        !seen.contains(normalized)
      else {
        continue
      }

      seen.insert(normalized)
      result.append(normalized)
    }

    return result
  }
}

struct MessagingParsedInboxMessage: Sendable {
  let message: MessagingPlaintextMessage
  let wrapEventIds: [String]
  let relayURLs: [String]

  init(
    message: MessagingPlaintextMessage,
    wrapEventIds: [String],
    relayURLs: [String] = []
  ) {
    self.message = message
    self.wrapEventIds = wrapEventIds
    self.relayURLs = relayURLs
  }
}

struct MessagingInboxEventParser {
  private let cryptoProvider: MessagingCryptoProvider

  init(cryptoProvider: MessagingCryptoProvider) {
    self.cryptoProvider = cryptoProvider
  }

  func parse(
    _ events: [Event],
    recipientPrivateKeyHex: String,
    recipientPublicKey: String
  ) -> [MessagingParsedInboxMessage] {
    var seenWrapEventIDs = Set<String>()
    var parsedByRumorID: [String: MessagingParsedInboxMessage] = [:]

    for event in events.sorted(by: eventOrder) {
      guard event.kind == .custom(1059),
        event.tags.contains(where: {
          $0.id == "p" && $0.otherInformation.first == recipientPublicKey
        }),
        seenWrapEventIDs.insert(event.id).inserted
      else {
        continue
      }

      let envelope = MessagingEncryptedEnvelope(
        id: event.id,
        protocolKind: .nip17,
        recipientPublicKey: recipientPublicKey,
        event: event
      )
      guard let plaintext = try? cryptoProvider.open(
        envelope,
        recipientPrivateKeyHex: recipientPrivateKeyHex
      ) else {
        continue
      }

      if let existing = parsedByRumorID[plaintext.id] {
        parsedByRumorID[plaintext.id] = MessagingParsedInboxMessage(
          message: existing.message,
          wrapEventIds: appendedUnique(existing.wrapEventIds, event.id)
        )
      } else {
        parsedByRumorID[plaintext.id] = MessagingParsedInboxMessage(
          message: plaintext,
          wrapEventIds: [event.id]
        )
      }
    }

    return parsedByRumorID.values.sorted {
      if $0.message.createdAt == $1.message.createdAt {
        return $0.message.id < $1.message.id
      }

      return $0.message.createdAt < $1.message.createdAt
    }
  }

  private func eventOrder(_ first: Event, _ second: Event) -> Bool {
    if first.createdAt.timestamp == second.createdAt.timestamp {
      return first.id < second.id
    }

    return first.createdAt.timestamp < second.createdAt.timestamp
  }

  private func appendedUnique(_ values: [String], _ value: String) -> [String] {
    guard !value.isEmpty, !values.contains(value) else { return values }
    return values + [value]
  }
}

struct MessagingInboxSyncSummary: Equatable, Sendable {
  let insertedMessageCount: Int
  let fetchedGiftWrapCount: Int
  let decryptedGiftWrapCount: Int
  let completedRelayCount: Int
}

enum MessagingInboxSyncPolicy {
  static let initialHistoryInterval: TimeInterval = 60 * 60 * 24 * 14
  static let giftWrapTimestampOverlap: TimeInterval = 60 * 60 * 48 + 60 * 5
  static let liveSubscriptionOverlap: TimeInterval = 60 * 5

  static func since(lastSuccessfulSyncAt: Date?, now: Date) -> Date {
    if let lastSuccessfulSyncAt {
      return lastSuccessfulSyncAt.addingTimeInterval(-giftWrapTimestampOverlap)
    }
    return now.addingTimeInterval(-initialHistoryInterval)
  }

  static func nextUntil(
    pageTimestamps: [Int],
    sinceTimestamp: Int,
    currentUntil: Int?
  ) -> Int? {
    guard let oldestTimestamp = pageTimestamps.min(), oldestTimestamp > sinceTimestamp else {
      return nil
    }

    let candidate = oldestTimestamp - 1
    guard currentUntil.map({ candidate < $0 }) ?? true else { return nil }
    return candidate
  }
}

/// Owns one long-lived NIP-17 gift-wrap subscription per configured DM relay.
/// Incremental sync still owns checkpoints and catch-up; this listener closes
/// the foreground gap so conversations created on another device appear now.
private final class MessagingInboxLiveSubscription {
  private let connections: [MessagingInboxLiveRelayConnection]

  init(
    recipientPublicKey: String,
    privateKeyHex: String,
    relayURLs: [URL],
    onGiftWrap: @escaping (Event, URL) -> Void
  ) {
    let since = Date().addingTimeInterval(-MessagingInboxSyncPolicy.liveSubscriptionOverlap)
    connections = relayURLs.map { relayURL in
      MessagingInboxLiveRelayConnection(
        relayURL: relayURL,
        recipientPublicKey: recipientPublicKey,
        privateKeyHex: privateKeyHex,
        since: since,
        onGiftWrap: onGiftWrap
      )
    }
  }

  func start() {
    connections.forEach { $0.start() }
  }

  func stop() {
    connections.forEach { $0.stop() }
  }

  deinit {
    stop()
  }
}

private final class MessagingInboxLiveRelayConnection: NSObject, @unchecked Sendable {
  private let relayURL: URL
  private let recipientPublicKey: String
  private let privateKeyHex: String
  private let onGiftWrap: (Event, URL) -> Void
  private let subscription: NostrKit.Subscription
  private let stateQueue = DispatchQueue(label: "nostr.messaging.live.relay.\(UUID().uuidString)")

  private var socket: RelaySocket?
  private var reconnectWorkItem: DispatchWorkItem?
  private var stopped = true
  private var reconnectAttempt = 0
  private var reconnectScheduled = false
  private var authEventID: String?
  private var isAuthInFlight = false
  private var didAuthenticate = false

  init(
    relayURL: URL,
    recipientPublicKey: String,
    privateKeyHex: String,
    since: Date,
    onGiftWrap: @escaping (Event, URL) -> Void
  ) {
    self.relayURL = relayURL
    self.recipientPublicKey = recipientPublicKey
    self.privateKeyHex = privateKeyHex
    self.onGiftWrap = onGiftWrap
    subscription = NostrKit.Subscription(filters: [
      .init(
        eventKinds: [.custom(1059)],
        pubKeyTags: [recipientPublicKey],
        since: Timestamp(date: since)
      )
    ])
    super.init()
  }

  func start() {
    stateQueue.async { [weak self] in
      guard let self, self.stopped else { return }
      self.stopped = false
      self.connect()
    }
  }

  func stop() {
    stateQueue.async { [weak self] in
      guard let self else { return }
      self.stopped = true
      self.reconnectWorkItem?.cancel()
      self.reconnectWorkItem = nil
      self.reconnectScheduled = false
      if let message = try? ClientMessage.unsubscribe(self.subscription.id).string() {
        self.socket?.send(message)
      }
      self.socket?.close()
      self.socket = nil
    }
  }

  private func connect() {
    guard !stopped, socket == nil else { return }
    authEventID = nil
    isAuthInFlight = false
    didAuthenticate = false
    reconnectScheduled = false

    socket = RelayTransport.shared.open(relayURL, on: stateQueue) { [weak self] socket, socketEvent in
      self?.handle(socketEvent, from: socket)
    }
  }

  /// Events from a socket this connection already replaced are ignored.
  private func handle(_ socketEvent: RelaySocketEvent, from socket: RelaySocket) {
    guard !stopped, socket === self.socket else { return }
    switch socketEvent {
    case .opened:
      reconnectAttempt = 0
      sendSubscription()
    case .frame(.text(let text)):
      handle(text)
    case .receiveFailed, .closed:
      scheduleReconnect()
    case .frame(.binary), .failed:
      break
    }
  }

  private func handle(_ text: String) {
    if let relayOK = MessagingRelayOK(text: text), relayOK.eventId == authEventID {
      isAuthInFlight = false
      if relayOK.accepted {
        didAuthenticate = true
        sendSubscription()
      } else {
        scheduleReconnect()
      }
      return
    }

    if let challenge = MessagingRelayAuthChallenge(text: text) {
      sendAuth(challenge: challenge.challenge)
      return
    }

    guard let relayMessage = try? RelayMessage(text: text) else { return }
    switch relayMessage {
    case .event(let subscriptionID, let event):
      guard subscriptionID == subscription.id,
        event.kind == .custom(1059),
        event.tags.contains(where: {
          $0.id == "p" && $0.otherInformation.first == recipientPublicKey
        })
      else {
        return
      }
      onGiftWrap(event, relayURL)
    case .other(let values):
      guard let closed = MessagingRelayClosed(values: values),
        closed.subscriptionID == subscription.id
      else {
        return
      }
      if closed.isAuthRequired {
        if didAuthenticate {
          sendSubscription()
        }
      } else {
        scheduleReconnect()
      }
    case .notice:
      break
    }
  }

  private func sendSubscription() {
    guard !stopped,
      let socket,
      let message = try? ClientMessage.subscribe(subscription).string()
    else {
      return
    }
    socket.send(message) { [weak self] error in
      guard error != nil else { return }
      self?.stateQueue.async { self?.scheduleReconnect() }
    }
  }

  private func sendAuth(challenge: String) {
    guard !isAuthInFlight, !didAuthenticate, let socket else { return }
    do {
      let auth = try NostrRelayAuth(
        challenge: challenge,
        relayURL: relayURL,
        privateKeyHex: privateKeyHex
      )
      authEventID = auth.event.id
      isAuthInFlight = true
      socket.send(try auth.messageString()) { [weak self] error in
        guard error != nil else { return }
        self?.stateQueue.async { self?.scheduleReconnect() }
      }
    } catch {
      scheduleReconnect()
    }
  }

  private func scheduleReconnect() {
    guard !stopped, !reconnectScheduled else { return }
    reconnectScheduled = true
    socket?.close()
    socket = nil

    reconnectAttempt += 1
    let delay = min(pow(2, Double(min(reconnectAttempt, 5))), 30)
    let workItem = DispatchWorkItem { [weak self] in
      guard let self, !self.stopped else { return }
      self.connect()
    }
    reconnectWorkItem = workItem
    stateQueue.asyncAfter(deadline: .now() + delay, execute: workItem)
  }
}

struct MessagingHistoryBackfillSummary: Equatable, Sendable {
  let insertedMessageCount: Int
  let advancedRelayCount: Int
  let reachedHistoryStart: Bool
  var failedRelayURLs: [URL] = []
}

enum MessagingHistoryBackfillPolicy {
  /// Relays that fail or stall are excluded for the rest of the activation.
  /// Every `.loaded` result either advanced a cursor or excluded a relay, so a
  /// caller that keeps paging always terminates.
  static func outcome(
    for summary: MessagingHistoryBackfillSummary?,
    relayCount: Int,
    unreachableRelayKeys: inout Set<String>,
    didLoadPage: inout Bool
  ) -> MessagingHistoryBackfillOutcome {
    guard let summary else { return .failed }

    let newlyUnreachable = summary.failedRelayURLs
      .map { $0.absoluteString.lowercased() }
      .filter { unreachableRelayKeys.insert($0).inserted }
    if summary.failedRelayURLs.count < relayCount {
      didLoadPage = true
    }

    if summary.insertedMessageCount > 0 || summary.advancedRelayCount > 0 {
      return .loaded(insertedMessageCount: summary.insertedMessageCount)
    }
    if summary.reachedHistoryStart {
      return .reachedHistoryStart
    }
    if !newlyUnreachable.isEmpty {
      return .loaded(insertedMessageCount: 0)
    }
    return .failed
  }

  /// Once every relay is excluded, history is complete only if at least one
  /// relay answered during this activation.
  static func outcomeWithoutReachableRelays(didLoadPage: Bool) -> MessagingHistoryBackfillOutcome {
    didLoadPage ? .reachedHistoryStart : .failed
  }
}

enum MessagingHistoryCursorPolicy {
  enum PageOutcome: Equatable {
    case advanced(until: Int)
    case reachedHistoryStart
    case unchanged
  }

  /// Only an empty page closed by EOSE proves a relay holds nothing older: relays
  /// silently cap `limit` below what was requested, so a short page is not an end.
  static func outcome(pageTimestamps: [Int], completedByEOSE: Bool) -> PageOutcome {
    guard completedByEOSE else { return .unchanged }
    if let oldestTimestamp = pageTimestamps.min() {
      return .advanced(until: oldestTimestamp - 1)
    }
    return .reachedHistoryStart
  }
}

private struct MessagingGiftWrapPage {
  let events: [Event]
  let completedByEOSE: Bool
}

enum ConversationInboxRelayPolicy {
  static func supplementalURLs(
    advertised: [URL],
    configuredRelays: [URL],
    allowsExternalRelayReads: Bool
  ) -> [URL] {
    let advertised = PublishedRelayListPolicy.uniqueURLs(advertised)
    guard !allowsExternalRelayReads else { return advertised }
    let configured = Set(configuredRelays.map(PublishedRelayListPolicy.normalizedString))
    return advertised.filter { configured.contains(PublishedRelayListPolicy.normalizedString($0)) }
  }
}

private struct MessagingRelayGiftWrapBatch {
  let relayURL: URL
  let events: [Event]
  let completedByEOSE: Bool
}

struct MessagingInboxSync {
  private static let persistenceQueue = DispatchQueue(label: "nostr.messaging.inbox.persistence")
  private static let giftWrapOpenAttemptVersion = 1

  private let cryptoProvider: MessagingCryptoProvider
  private let subscriptionLimit = 100
  /// Where received gift wraps are kept: they are signed, encrypted events,
  /// so the event store holds them like any other, and a wrap this device
  /// has not opened yet can be opened from there without the relays. The
  /// decrypted messages never go there; they stay in `RDirectMessage`.
  private let store: NostrEventStore
  private let ingester: RelayEventIngester

  init(
    cryptoProvider: MessagingCryptoProvider = NIP17MessagingCryptoProvider(),
    store: NostrEventStore = .shared,
    ingester: RelayEventIngester = .shared
  ) {
    self.cryptoProvider = cryptoProvider
    self.store = store
    self.ingester = ingester
  }

  /// Gift wraps can only be filtered by their recipient on the relay. Open
  /// the returned envelopes locally and retain only this conversation.
  func recoverConversation(
    peerPublicKey: String,
    recipientPublicKey: String,
    recipientPrivateKeyHex: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    onMessagesRecovered: @MainActor (Int) -> Void
  ) async {
    // Keep this one-shot work separate from the account inbox and its cursors.
    // Every advertised relay can run, with a small batch of sockets at a time.
    for start in stride(from: 0, to: relayURLs.count, by: PublishedRelayListPolicy.maxInboxRelays) {
      guard !Task.isCancelled else { return }
      let end = min(start + PublishedRelayListPolicy.maxInboxRelays, relayURLs.count)
      await withTaskGroup(of: MessagingGiftWrapPage.self) { group in
        for url in relayURLs[start..<end] {
          group.addTask {
            await queryGiftWrapPage(
              from: url,
              recipientPublicKey: recipientPublicKey,
              authPrivateKeyHex: recipientPrivateKeyHex
            )
          }
        }
        for await page in group {
          guard !Task.isCancelled else { return }
          guard !page.events.isEmpty else { continue }
          let inserted = await persistConversationPage(
            page.events,
            peerPublicKey: peerPublicKey,
            recipientPublicKey: recipientPublicKey,
            recipientPrivateKeyHex: recipientPrivateKeyHex,
            modelContainer: modelContainer
          )
          if inserted > 0 { await onMessagesRecovered(inserted) }
        }
      }
    }
  }

  private func persistConversationPage(
    _ events: [Event],
    peerPublicKey: String,
    recipientPublicKey: String,
    recipientPrivateKeyHex: String,
    modelContainer: ModelContainer
  ) async -> Int {
    await withCheckedContinuation { continuation in
      Self.persistenceQueue.async {
        let context = ModelContext(modelContainer)
        do {
          let stored = try Self.persistGiftWraps(
            batches: [],
            storedEvents: events,
            recipientPrivateKeyHex: recipientPrivateKeyHex,
            recipientPublicKey: recipientPublicKey,
            context: context,
            cryptoProvider: cryptoProvider,
            peerPublicKey: peerPublicKey
          )
          try context.save()
          // These relays were contacted for this conversation only. They
          // must not become account inbox routes through gift-wrap receipts.
          events.filter { stored.openedWrapIDs.contains($0.id) }.forEach(ingester.submit)
          continuation.resume(returning: stored.insertedMessageCount)
        } catch {
          #if DEBUG
            print("[Messaging][Conversation] Could not save recovered wraps")
          #endif
          continuation.resume(returning: 0)
        }
      }
    }
  }

  func officialCursor(publicKey: String, endpoint: URL, modelContainer: ModelContainer) async throws -> Int64 {
    try await withCheckedThrowingContinuation { continuation in
      Self.persistenceQueue.async {
        continuation.resume(with: Result {
          let id = "\(publicKey)|\(endpoint.absoluteString)"
          var descriptor = FetchDescriptor<RMessagingOfficialInboxCursor>(predicate: #Predicate { $0.id == id })
          descriptor.fetchLimit = 1
          return try ModelContext(modelContainer).fetch(descriptor).first?.sequence ?? 0
        })
      }
    }
  }

  func ingestOfficialPage(
    _ page: ModerationOfficialInboxPage, endpoint: URL, ownerPublicKey: String,
    privateKey: String, publicKey: String, modelContainer: ModelContainer
  ) async throws -> Int {
    let ingester = ingester
    return try await withCheckedThrowingContinuation { continuation in
      Self.persistenceQueue.async {
        continuation.resume(with: Result {
          let cryptoProvider = NIP17MessagingCryptoProvider()
          let context = ModelContext(modelContainer)
          let events = try page.events.map { try JSONDecoder().decode(Event.self, from: Data($0.utf8)) }
          // A valid outer wrap alone does not prove the principal authored the message.
          for event in events {
            let message = try cryptoProvider.open(MessagingEncryptedEnvelope(
              id: event.id, protocolKind: .nip17, recipientPublicKey: publicKey, event: event
            ), recipientPrivateKeyHex: privateKey)
            guard message.senderPublicKey == ownerPublicKey else { throw MessagingError.invalidConversation }
          }
          // Only a page that passed that check is kept.
          events.forEach(ingester.submit)
          let result = try Self.persistGiftWraps(
            batches: [MessagingRelayGiftWrapBatch(relayURL: endpoint, events: events, completedByEOSE: false)],
            recipientPrivateKeyHex: privateKey, recipientPublicKey: publicKey, context: context, cryptoProvider: cryptoProvider
          )
          let id = "\(publicKey)|\(endpoint.absoluteString)"
          var descriptor = FetchDescriptor<RMessagingOfficialInboxCursor>(predicate: #Predicate { $0.id == id })
          descriptor.fetchLimit = 1
          if let cursor = try context.fetch(descriptor).first {
            guard page.cursor >= cursor.sequence else { throw MessagingError.invalidConversation }
            cursor.sequence = page.cursor
          } else {
            context.insert(RMessagingOfficialInboxCursor(recipientPublicKey: publicKey, endpoint: endpoint.absoluteString, sequence: page.cursor))
          }
          // A failed local save must never advance the HTTP cursor.
          try context.save()
          return result.insertedMessageCount
        })
      }
    }
  }

  func sync(
    recipientPrivateKeyHex: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    completion: @escaping (Result<MessagingInboxSyncSummary, Error>) -> Void
  ) {
    let relayURLs = Self.uniqueRelayURLs(relayURLs)
    guard !relayURLs.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    guard let recipientPublicKey = privkey_to_pubkey(privkey: recipientPrivateKeyHex) else {
      completion(.failure(MessagingError.invalidKey))
      return
    }

    let syncStartedAt = Date()
    let store = store
    let ingester = ingester
    let cryptoProvider = cryptoProvider
    Self.persistenceQueue.async {
      // Wraps the event store already holds and this device has not opened
      // yet (or may open now, after an update) are opened before the relays
      // are asked for anything.
      let storedInsertedCount: Int
      do {
        storedInsertedCount = try Self.openStoredGiftWraps(
          recipientPrivateKeyHex: recipientPrivateKeyHex,
          recipientPublicKey: recipientPublicKey,
          modelContainer: modelContainer,
          cryptoProvider: cryptoProvider,
          store: store
        )
      } catch {
        print("[Messaging][Inbox] Could not open stored gift wraps: \(error)")
        storedInsertedCount = 0
      }
      let checkpoints = Self.loadCheckpoints(
        recipientPublicKey: recipientPublicKey,
        modelContainer: modelContainer
      )
      let completionQueue = DispatchQueue(label: "nostr.messaging.inbox.\(UUID().uuidString)")
      var completedRelayRequests = 0
      var batches: [MessagingRelayGiftWrapBatch] = []
      var firstError: Error?

      for relayURL in relayURLs {
        let normalizedRelayURL = Self.normalizedRelayURL(relayURL)
        let since = MessagingInboxSyncPolicy.since(
          lastSuccessfulSyncAt: checkpoints[normalizedRelayURL],
          now: syncStartedAt
        )
        fetchGiftWraps(
          from: relayURL,
          recipientPublicKey: recipientPublicKey,
          authPrivateKeyHex: recipientPrivateKeyHex,
          since: since
        ) { result in
          completionQueue.async {
            completedRelayRequests += 1
            switch result {
            case .success(let batch):
              batches.append(batch)
            case .failure(let error):
              firstError = firstError ?? error
            }

            guard completedRelayRequests == relayURLs.count else { return }
            guard !batches.isEmpty else {
              DispatchQueue.main.async {
                completion(.failure(firstError ?? MessagingError.transportUnavailable))
              }
              return
            }
            batches.flatMap(\.events).forEach(ingester.submit)

            Self.persistenceQueue.async {
              do {
                let relaySummary = try Self.persist(
                  batches: batches,
                  recipientPrivateKeyHex: recipientPrivateKeyHex,
                  recipientPublicKey: recipientPublicKey,
                  syncStartedAt: syncStartedAt,
                  modelContainer: modelContainer,
                  cryptoProvider: cryptoProvider
                )
                let summary = MessagingInboxSyncSummary(
                  insertedMessageCount: relaySummary.insertedMessageCount + storedInsertedCount,
                  fetchedGiftWrapCount: relaySummary.fetchedGiftWrapCount,
                  decryptedGiftWrapCount: relaySummary.decryptedGiftWrapCount,
                  completedRelayCount: relaySummary.completedRelayCount
                )

                #if DEBUG
                  print(
                    "[Messaging][Inbox] pubkey=\(recipientPublicKey.prefix(8)) relays=\(batches.count) completed=\(summary.completedRelayCount) wraps=\(summary.fetchedGiftWrapCount) decrypted=\(summary.decryptedGiftWrapCount) inserted=\(summary.insertedMessageCount)"
                  )
                #endif

                DispatchQueue.main.async {
                  completion(.success(summary))
                }
              } catch {
                DispatchQueue.main.async {
                  completion(.failure(error))
                }
              }
            }
          }
        }
      }
    }
  }

  /// Gift wraps are addressed to the account, not to a conversation, so history
  /// older than the initial sync window is paged per relay for the whole inbox.
  func backfill(
    recipientPrivateKeyHex: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    completion: @escaping (Result<MessagingHistoryBackfillSummary, Error>) -> Void
  ) {
    let relayURLs = Self.uniqueRelayURLs(relayURLs)
    guard !relayURLs.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    guard let recipientPublicKey = privkey_to_pubkey(privkey: recipientPrivateKeyHex) else {
      completion(.failure(MessagingError.invalidKey))
      return
    }

    let ingester = ingester
    Self.persistenceQueue.async {
      let context = ModelContext(modelContainer)
      let cursors = Self.loadHistoryCursors(recipientPublicKey: recipientPublicKey, context: context)
      // A relay without a cursor was only covered by the incremental window, so it
      // pages from that boundary even when other relays already reached older wraps.
      let initialUntil = Timestamp(
        date: Date().addingTimeInterval(-MessagingInboxSyncPolicy.initialHistoryInterval)
      ).timestamp

      let pendingRelays = relayURLs.compactMap { relayURL -> (url: URL, until: Int)? in
        let cursor = cursors[Self.normalizedRelayURL(relayURL)]
        guard cursor?.reachedHistoryStart != true else { return nil }
        return (relayURL, cursor.map { Timestamp(date: $0.until).timestamp } ?? initialUntil)
      }

      guard !pendingRelays.isEmpty else {
        DispatchQueue.main.async {
          completion(
            .success(
              MessagingHistoryBackfillSummary(
                insertedMessageCount: 0,
                advancedRelayCount: 0,
                reachedHistoryStart: true
              )
            )
          )
        }
        return
      }

      let completionQueue = DispatchQueue(label: "nostr.messaging.history.\(UUID().uuidString)")
      var results: [(relayURL: URL, page: MessagingGiftWrapPage)] = []
      var failedRelayURLs: [URL] = []
      var completedRelayRequests = 0

      for relay in pendingRelays {
        fetchGiftWrapPage(
          from: relay.url,
          recipientPublicKey: recipientPublicKey,
          authPrivateKeyHex: recipientPrivateKeyHex,
          sinceTimestamp: 0,
          untilTimestamp: relay.until
        ) { result in
          completionQueue.async {
            completedRelayRequests += 1
            switch result {
            case .success(let page):
              results.append((relay.url, page))
            case .failure:
              failedRelayURLs.append(relay.url)
            }

            guard completedRelayRequests == pendingRelays.count else { return }
            results.flatMap(\.page.events).forEach(ingester.submit)
            guard !results.isEmpty else {
              DispatchQueue.main.async {
                completion(
                  .success(
                    MessagingHistoryBackfillSummary(
                      insertedMessageCount: 0,
                      advancedRelayCount: 0,
                      reachedHistoryStart: false,
                      failedRelayURLs: failedRelayURLs
                    )
                  )
                )
              }
              return
            }

            Self.persistenceQueue.async {
              let outcome = Result {
                var summary = try Self.persistBackfill(
                  results: results,
                  relayURLs: relayURLs,
                  recipientPrivateKeyHex: recipientPrivateKeyHex,
                  recipientPublicKey: recipientPublicKey,
                  modelContainer: modelContainer,
                  cryptoProvider: cryptoProvider
                )
                let stalledRelayURLs = results
                  .filter { !$0.page.completedByEOSE }
                  .map(\.relayURL)
                summary.failedRelayURLs = failedRelayURLs + stalledRelayURLs
                return summary
              }
              DispatchQueue.main.async {
                completion(outcome)
              }
            }
          }
        }
      }
    }
  }

  /// Persists one gift wrap delivered by a long-lived inbox subscription.
  /// The receipt table deduplicates the same wrap when multiple DM relays
  /// deliver it or when the regular checkpoint sync overlaps live delivery.
  func ingestLiveGiftWrap(
    _ event: Event,
    relayURL: URL,
    recipientPrivateKeyHex: String,
    recipientPublicKey: String,
    modelContainer: ModelContainer,
    completion: @escaping (Result<MessagingInboxSyncSummary, Error>) -> Void
  ) {
    guard event.kind == .custom(1059),
      event.tags.contains(where: {
        $0.id == "p" && $0.otherInformation.first == recipientPublicKey
      })
    else {
      completion(.failure(MessagingError.invalidConversation))
      return
    }

    ingester.submit(event)
    Self.persistenceQueue.async {
      let result = Result { () -> MessagingInboxSyncSummary in
        let context = ModelContext(modelContainer)
        let stored = try Self.persistGiftWraps(
          batches: [
            MessagingRelayGiftWrapBatch(
              relayURL: relayURL,
              events: [event],
              completedByEOSE: false
            )
          ],
          recipientPrivateKeyHex: recipientPrivateKeyHex,
          recipientPublicKey: recipientPublicKey,
          context: context,
          cryptoProvider: cryptoProvider
        )
        try context.save()
        return MessagingInboxSyncSummary(
          insertedMessageCount: stored.insertedMessageCount,
          fetchedGiftWrapCount: stored.fetchedGiftWrapCount,
          decryptedGiftWrapCount: stored.decryptedGiftWrapCount,
          completedRelayCount: 0
        )
      }
      DispatchQueue.main.async {
        completion(result)
      }
    }
  }

  private static func persistBackfill(
    results: [(relayURL: URL, page: MessagingGiftWrapPage)],
    relayURLs: [URL],
    recipientPrivateKeyHex: String,
    recipientPublicKey: String,
    modelContainer: ModelContainer,
    cryptoProvider: MessagingCryptoProvider
  ) throws -> MessagingHistoryBackfillSummary {
    let context = ModelContext(modelContainer)
    let stored = try persistGiftWraps(
      batches: results.map {
        MessagingRelayGiftWrapBatch(
          relayURL: $0.relayURL,
          events: $0.page.events,
          completedByEOSE: $0.page.completedByEOSE
        )
      },
      recipientPrivateKeyHex: recipientPrivateKeyHex,
      recipientPublicKey: recipientPublicKey,
      context: context,
      cryptoProvider: cryptoProvider
    )

    var advancedRelayCount = 0
    for result in results {
      let outcome = MessagingHistoryCursorPolicy.outcome(
        pageTimestamps: result.page.events.map(\.createdAt.timestamp),
        completedByEOSE: result.page.completedByEOSE
      )
      let relayURL = normalizedRelayURL(result.relayURL)
      let cursorID = RMessagingHistoryCursor.cursorID(
        recipientPublicKey: recipientPublicKey,
        relayURL: relayURL
      )
      let descriptor = FetchDescriptor<RMessagingHistoryCursor>(
        predicate: #Predicate { $0.id == cursorID }
      )
      guard outcome != .unchanged else { continue }
      advancedRelayCount += 1
      let existing = try context.fetch(descriptor).first
      let cursor = existing ?? RMessagingHistoryCursor(
        recipientPublicKey: recipientPublicKey, relayURL: relayURL, until: .distantPast
      )

      switch outcome {
      case .advanced(let until):
        let untilDate = Date(timeIntervalSince1970: Double(until))
        cursor.until = existing == nil ? untilDate : min(cursor.until, untilDate)
      case .reachedHistoryStart:
        cursor.reachedHistoryStart = true
      case .unchanged:
        break
      }
      if existing == nil { context.insert(cursor) }
    }

    try context.save()

    let cursors = loadHistoryCursors(recipientPublicKey: recipientPublicKey, context: context)
    let reachedHistoryStart = relayURLs.allSatisfy {
      cursors[normalizedRelayURL($0)]?.reachedHistoryStart == true
    }

    #if DEBUG
      print(
        "[Messaging][History] pubkey=\(recipientPublicKey.prefix(8)) relays=\(results.count)/\(relayURLs.count) wraps=\(stored.fetchedGiftWrapCount) inserted=\(stored.insertedMessageCount) start=\(reachedHistoryStart)"
      )
    #endif

    return MessagingHistoryBackfillSummary(
      insertedMessageCount: stored.insertedMessageCount,
      advancedRelayCount: advancedRelayCount,
      reachedHistoryStart: reachedHistoryStart
    )
  }

  private static func loadHistoryCursors(
    recipientPublicKey: String,
    context: ModelContext
  ) -> [String: RMessagingHistoryCursor] {
    let publicKey = recipientPublicKey
    let descriptor = FetchDescriptor<RMessagingHistoryCursor>(
      predicate: #Predicate { $0.recipientPublicKey == publicKey }
    )
    let cursors = ((try? context.fetch(descriptor)) ?? [])
      .filter { $0.id == RMessagingHistoryCursor.cursorID(recipientPublicKey: publicKey, relayURL: $0.relayURL) }
    return Dictionary(
      cursors.map { (normalizedRelayURL($0.relayURL), $0) },
      uniquingKeysWith: { first, _ in first }
    )
  }

  private func fetchGiftWraps(
    from relayURL: URL,
    recipientPublicKey: String,
    authPrivateKeyHex: String,
    since: Date,
    completion: @escaping (Result<MessagingRelayGiftWrapBatch, Error>) -> Void
  ) {
    let sinceTimestamp = Timestamp(date: since).timestamp
    let stateQueue = DispatchQueue(label: "nostr.messaging.inbox.pages.\(UUID().uuidString)")
    var eventsByID: [String: Event] = [:]
    var currentUntil: Int?

    func finish(completedByEOSE: Bool) {
      completion(
        .success(
          MessagingRelayGiftWrapBatch(
            relayURL: relayURL,
            events: Array(eventsByID.values),
            completedByEOSE: completedByEOSE
          )
        )
      )
    }

    func fetchNextPage() {
      fetchGiftWrapPage(
        from: relayURL,
        recipientPublicKey: recipientPublicKey,
        authPrivateKeyHex: authPrivateKeyHex,
        sinceTimestamp: sinceTimestamp,
        untilTimestamp: currentUntil
      ) { result in
        stateQueue.async {
          switch result {
          case .failure(let error):
            if eventsByID.isEmpty {
              completion(.failure(error))
            } else {
              finish(completedByEOSE: false)
            }
          case .success(let page):
            for event in page.events {
              eventsByID[event.id] = eventsByID[event.id] ?? event
            }

            guard page.completedByEOSE,
              page.events.count >= subscriptionLimit,
              let nextUntil = MessagingInboxSyncPolicy.nextUntil(
                pageTimestamps: page.events.map(\.createdAt.timestamp),
                sinceTimestamp: sinceTimestamp,
                currentUntil: currentUntil
              )
            else {
              finish(completedByEOSE: page.completedByEOSE)
              return
            }

            currentUntil = nextUntil
            fetchNextPage()
          }
        }
      }
    }

    fetchNextPage()
  }

  private func fetchGiftWrapPage(
    from relayURL: URL,
    recipientPublicKey: String,
    authPrivateKeyHex: String,
    sinceTimestamp: Int,
    untilTimestamp: Int?,
    completion: @escaping (Result<MessagingGiftWrapPage, Error>) -> Void
  ) {
    Task {
      let page = await queryGiftWrapPage(
        from: relayURL,
        recipientPublicKey: recipientPublicKey,
        authPrivateKeyHex: authPrivateKeyHex,
        sinceTimestamp: sinceTimestamp,
        untilTimestamp: untilTimestamp
      )
      guard page.completedByEOSE || !page.events.isEmpty else {
        completion(.failure(MessagingError.transportUnavailable))
        return
      }
      completion(.success(page))
    }
  }

  private func queryGiftWrapPage(
    from relayURL: URL,
    recipientPublicKey: String,
    authPrivateKeyHex: String,
    sinceTimestamp: Int? = nil,
    untilTimestamp: Int? = nil
  ) async -> MessagingGiftWrapPage {
    let result = await NostrOneShotQuery.events(
      matching: EventFilter(
        eventKinds: [.custom(1059)],
        pubKeyTags: [recipientPublicKey],
        since: sinceTimestamp.map(Timestamp.init(timestamp:)),
        until: untilTimestamp.map(Timestamp.init(timestamp:)),
        limit: subscriptionLimit
      ),
      from: relayURL,
      timeout: 8,
      ingestReceivedEvents: false,
      authPrivateKeyHex: authPrivateKeyHex
    )
    let events = result.events.filter { event in
      event.kind == .custom(1059) && event.tags.contains {
        $0.id == "p" && $0.otherInformation.first == recipientPublicKey
      }
    }
    #if DEBUG
      if !result.didComplete && result.outcome != .cancelled {
        print("[Messaging][Inbox] relay=\(relayURL.host ?? "unknown") outcome=\(result.outcome.rawValue) wraps=\(events.count)")
      }
    #endif
    return MessagingGiftWrapPage(events: events, completedByEOSE: result.didComplete)
  }

  private static func loadCheckpoints(
    recipientPublicKey: String,
    modelContainer: ModelContainer
  ) -> [String: Date] {
    let context = ModelContext(modelContainer)
    let publicKey = recipientPublicKey
    let descriptor = FetchDescriptor<RMessagingRelayCheckpoint>(
      predicate: #Predicate { $0.recipientPublicKey == publicKey }
    )
    let checkpoints = ((try? context.fetch(descriptor)) ?? [])
      .filter { $0.id == RMessagingRelayCheckpoint.checkpointID(recipientPublicKey: publicKey, relayURL: $0.relayURL) }
    return Dictionary(
      checkpoints.map { (normalizedRelayURL($0.relayURL), $0.lastSuccessfulSyncAt) },
      uniquingKeysWith: max
    )
  }

  private static func persist(
    batches: [MessagingRelayGiftWrapBatch],
    recipientPrivateKeyHex: String,
    recipientPublicKey: String,
    syncStartedAt: Date,
    modelContainer: ModelContainer,
    cryptoProvider: MessagingCryptoProvider
  ) throws -> MessagingInboxSyncSummary {
    let context = ModelContext(modelContainer)
    let stored = try persistGiftWraps(
      batches: batches,
      recipientPrivateKeyHex: recipientPrivateKeyHex,
      recipientPublicKey: recipientPublicKey,
      context: context,
      cryptoProvider: cryptoProvider
    )

    var completedRelayCount = 0
    for batch in batches where batch.completedByEOSE {
      completedRelayCount += 1
      let relayURL = normalizedRelayURL(batch.relayURL)
      let checkpointID = RMessagingRelayCheckpoint.checkpointID(
        recipientPublicKey: recipientPublicKey,
        relayURL: relayURL
      )
      let descriptor = FetchDescriptor<RMessagingRelayCheckpoint>(
        predicate: #Predicate { $0.id == checkpointID }
      )
      if let checkpoint = try context.fetch(descriptor).first {
        checkpoint.lastSuccessfulSyncAt = max(checkpoint.lastSuccessfulSyncAt, syncStartedAt)
      } else {
        context.insert(
          RMessagingRelayCheckpoint(
            recipientPublicKey: recipientPublicKey,
            relayURL: relayURL,
            lastSuccessfulSyncAt: syncStartedAt
          )
        )
      }
    }

    try context.save()
    return MessagingInboxSyncSummary(
      insertedMessageCount: stored.insertedMessageCount,
      fetchedGiftWrapCount: stored.fetchedGiftWrapCount,
      decryptedGiftWrapCount: stored.decryptedGiftWrapCount,
      completedRelayCount: completedRelayCount
    )
  }

  /// Opens the gift wraps the event store holds for `recipientPublicKey`
  /// that have no receipt yet, or whose receipt failed with an older opener
  /// version, exactly as if a relay had delivered them. Returns how many
  /// messages were added.
  @discardableResult
  static func openStoredGiftWraps(
    recipientPrivateKeyHex: String,
    recipientPublicKey: String,
    modelContainer: ModelContainer,
    cryptoProvider: MessagingCryptoProvider,
    store: NostrEventStore
  ) throws -> Int {
    let storedIDs = store.eventIDsNow(
      matching: StoreFilter(kinds: [1059], tags: ["p": [recipientPublicKey]])
    )
    guard !storedIDs.isEmpty else { return 0 }

    let context = ModelContext(modelContainer)
    let publicKey = recipientPublicKey
    let receipts = try context.fetch(FetchDescriptor<RMessagingGiftWrapReceipt>(
      predicate: #Predicate { $0.recipientPublicKey == publicKey }
    ))
    let receiptsByGiftWrapID = Dictionary(
      receipts.map { ($0.giftWrapEventID, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    let idsToOpen = storedIDs.filter { id in
      guard let receipt = receiptsByGiftWrapID[id] else { return true }
      return receipt.rumorID == nil
        && (receipt.lastOpenAttemptVersion ?? 0) < giftWrapOpenAttemptVersion
    }
    guard !idsToOpen.isEmpty else { return 0 }

    var events: [Event] = []
    for start in stride(from: 0, to: idsToOpen.count, by: 500) {
      let chunk = Array(idsToOpen[start..<min(start + 500, idsToOpen.count)])
      events += store.eventsNow(matching: StoreFilter(ids: chunk, kinds: [1059]))
    }
    let stored = try persistGiftWraps(
      batches: [],
      storedEvents: events,
      recipientPrivateKeyHex: recipientPrivateKeyHex,
      recipientPublicKey: recipientPublicKey,
      context: context,
      cryptoProvider: cryptoProvider
    )
    try context.save()
    return stored.insertedMessageCount
  }

  private struct StoredGiftWraps {
    let insertedMessageCount: Int
    let fetchedGiftWrapCount: Int
    let decryptedGiftWrapCount: Int
    let openedWrapIDs: Set<String>
  }

  private static func persistGiftWraps(
    batches: [MessagingRelayGiftWrapBatch],
    storedEvents: [Event] = [],
    recipientPrivateKeyHex: String,
    recipientPublicKey: String,
    context: ModelContext,
    cryptoProvider: MessagingCryptoProvider,
    peerPublicKey: String? = nil
  ) throws -> StoredGiftWraps {
    let publicKey = recipientPublicKey
    let receiptDescriptor = FetchDescriptor<RMessagingGiftWrapReceipt>(
      predicate: #Predicate { $0.recipientPublicKey == publicKey }
    )
    let existingReceipts = try context.fetch(receiptDescriptor)
    var receiptsByGiftWrapID = Dictionary(
      existingReceipts.map { ($0.giftWrapEventID, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var giftWrapsByID: [String: Event] = [:]
    var relayURLsByGiftWrapID: [String: Set<String>] = [:]

    for batch in batches {
      let relayURL = normalizedRelayURL(batch.relayURL)
      for event in batch.events {
        giftWrapsByID[event.id] = giftWrapsByID[event.id] ?? event
        relayURLsByGiftWrapID[event.id, default: []].insert(relayURL)
      }
    }
    // Wraps read from the event store: no relay is credited with them.
    for event in storedEvents {
      giftWrapsByID[event.id] = giftWrapsByID[event.id] ?? event
    }

    // A receipt records relay provenance even if the wrap could not be opened.
    // Retry legacy failures once when opening rules change, without repeatedly
    // decrypting a permanently invalid wrap every time a relay redelivers it.
    let eventsToOpen = giftWrapsByID.values.filter { event in
      guard let receipt = receiptsByGiftWrapID[event.id] else { return true }
      return receipt.rumorID == nil
        && (receipt.lastOpenAttemptVersion ?? 0) < giftWrapOpenAttemptVersion
    }
    let attemptedEventIDs = Set(eventsToOpen.map(\.id))
    let parsedWithoutRelays = MessagingInboxEventParser(cryptoProvider: cryptoProvider).parse(
      eventsToOpen,
      recipientPrivateKeyHex: recipientPrivateKeyHex,
      recipientPublicKey: recipientPublicKey
    ).filter { parsed in
      guard let peerPublicKey else { return true }
      return parsed.message.conversation.kind == .direct(peerPublicKey: peerPublicKey)
    }
    let parsedMessages = parsedWithoutRelays.map { parsedMessage in
      MessagingParsedInboxMessage(
        message: parsedMessage.message,
        wrapEventIds: parsedMessage.wrapEventIds,
        relayURLs: Set(
          parsedMessage.wrapEventIds.flatMap { relayURLsByGiftWrapID[$0] ?? [] }
        ).sorted()
      )
    }
    let rumorIDByGiftWrapID = Dictionary(
      parsedMessages.flatMap { parsedMessage in
        parsedMessage.wrapEventIds.map { ($0, parsedMessage.message.id) }
      },
      uniquingKeysWith: { first, _ in first }
    )

    let inserted = persistMessages(
      parsedMessages,
      activePublicKey: recipientPublicKey,
      context: context,
      protocolKind: cryptoProvider.protocolKind
    )

    for event in giftWrapsByID.values {
      if peerPublicKey != nil, rumorIDByGiftWrapID[event.id] == nil { continue }
      let observedRelayURLs = Array(relayURLsByGiftWrapID[event.id] ?? []).sorted()
      if let receipt = receiptsByGiftWrapID[event.id] {
        receipt.relayURLs = mergedUnique(receipt.relayURLs, observedRelayURLs)
        if attemptedEventIDs.contains(event.id) {
          receipt.lastOpenAttemptVersion = giftWrapOpenAttemptVersion
        }
        if let recoveredID = rumorIDByGiftWrapID[event.id] {
          receipt.rumorID = recoveredID
        }
        if let rumorID = receipt.rumorID {
          mergeRelayURLs(
            observedRelayURLs,
            intoMessagesWithRumorID: rumorID,
            context: context
          )
        }
      } else {
        let receipt = RMessagingGiftWrapReceipt(
          giftWrapEventID: event.id,
          recipientPublicKey: recipientPublicKey,
          createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
          rumorID: rumorIDByGiftWrapID[event.id],
          relayURLs: observedRelayURLs,
          lastOpenAttemptVersion: giftWrapOpenAttemptVersion
        )
        context.insert(receipt)
        receiptsByGiftWrapID[event.id] = receipt
      }
    }

    return StoredGiftWraps(
      insertedMessageCount: inserted,
      fetchedGiftWrapCount: giftWrapsByID.count,
      decryptedGiftWrapCount: parsedMessages.reduce(0) { count, message in
        count + message.wrapEventIds.count
      },
      openedWrapIDs: Set(rumorIDByGiftWrapID.keys)
    )
  }

  private static func persistMessages(
    _ messages: [MessagingParsedInboxMessage],
    activePublicKey: String,
    context: ModelContext,
    protocolKind: MessagingProtocolKind
  ) -> Int {
    var inserted = 0

    for decryptedMessage in messages {
      let message = decryptedMessage.message
      guard case .direct(let peerPublicKey) = message.conversation.kind else { continue }

      let existingMessages = existingMessages(rumorId: message.id, in: context)
      if let existing = existingMessages.first {
        var wrapEventIDs = existing.wrapEventIds
        var relayURLs = existing.relayURLs
        for duplicate in existingMessages.dropFirst() {
          wrapEventIDs = mergedUnique(wrapEventIDs, duplicate.wrapEventIds)
          relayURLs = mergedUnique(relayURLs, duplicate.relayURLs)
          context.delete(duplicate)
        }

        existing.rumorId = message.id
        existing.conversationID = RDirectMessage.conversationID(activePublicKey, peerPublicKey)
        existing.senderPublicKey = message.senderPublicKey
        existing.recipientPublicKey =
          message.senderPublicKey == activePublicKey ? peerPublicKey : activePublicKey
        existing.content = message.content
        existing.createdAt = message.createdAt
        existing.deliveryState = "sent"
        existing.errorMessage = nil
        existing.peerPubkey = peerPublicKey
        existing.isFromCurrentUser = message.senderPublicKey == activePublicKey
        existing.wrapEventIds = mergedUnique(wrapEventIDs, decryptedMessage.wrapEventIds)
        existing.relayURLs = mergedUnique(relayURLs, decryptedMessage.relayURLs)
        existing.protocolKind = protocolKind.rawValue
        existing.eventKind = message.eventKind
        existing.attachment = message.attachment
        existing.localAttachment = nil
        continue
      }

      let recipientPublicKey =
        message.senderPublicKey == activePublicKey ? peerPublicKey : activePublicKey
      context.insert(
        RDirectMessage(
          id: message.id,
          rumorId: message.id,
          conversationID: RDirectMessage.conversationID(activePublicKey, peerPublicKey),
          peerPubkey: peerPublicKey,
          senderPublicKey: message.senderPublicKey,
          recipientPublicKey: recipientPublicKey,
          content: message.content,
          createdAt: message.createdAt,
          isFromCurrentUser: message.senderPublicKey == activePublicKey,
          deliveryState: "sent",
          errorMessage: nil,
          wrapEventIds: decryptedMessage.wrapEventIds,
          relayURLs: decryptedMessage.relayURLs,
          protocolKind: protocolKind.rawValue,
          eventKind: message.eventKind,
          attachment: message.attachment
        )
      )
      inserted += 1
    }

    return inserted
  }

  private static func mergeRelayURLs(
    _ relayURLs: [String],
    intoMessagesWithRumorID rumorID: String,
    context: ModelContext
  ) {
    for message in existingMessages(rumorId: rumorID, in: context) {
      message.relayURLs = mergedUnique(message.relayURLs, relayURLs)
    }
  }

  private static func existingMessages(
    rumorId: String,
    in context: ModelContext
  ) -> [RDirectMessage] {
    let rumorDescriptor = FetchDescriptor<RDirectMessage>(
      predicate: #Predicate { $0.rumorId == rumorId || $0.id == rumorId }
    )
    return ((try? context.fetch(rumorDescriptor)) ?? []).sorted(by: Self.prefersExistingMessage)
  }

  private static func prefersExistingMessage(
    _ first: RDirectMessage,
    _ second: RDirectMessage
  ) -> Bool {
    let firstIsSent = first.deliveryState == "sent"
    let secondIsSent = second.deliveryState == "sent"
    if firstIsSent != secondIsSent {
      return firstIsSent
    }

    if first.wrapEventIds.count != second.wrapEventIds.count {
      return first.wrapEventIds.count > second.wrapEventIds.count
    }

    return first.id < second.id
  }

  private static func mergedUnique(_ current: [String], _ incoming: [String]) -> [String] {
    var seen = Set<String>()
    return (current + incoming).filter { eventID in
      let normalized = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
      return !normalized.isEmpty && seen.insert(normalized).inserted
    }
  }

  private static func uniqueRelayURLs(_ relayURLs: [URL]) -> [URL] {
    var seen = Set<String>()
    return relayURLs.filter { seen.insert(normalizedRelayURL($0)).inserted }
  }

  private static func normalizedRelayURL(_ relayURL: URL) -> String {
    var components = URLComponents(url: relayURL, resolvingAgainstBaseURL: false)
    let scheme = components?.scheme?.lowercased()
    let host = components?.host?.lowercased()
    components?.scheme = scheme
    components?.host = host
    components?.fragment = nil
    if components?.path == "/" {
      components?.path = ""
    }
    return components?.url?.absoluteString ?? relayURL.absoluteString
  }

  private static func normalizedRelayURL(_ relayURL: String) -> String {
    URL(string: relayURL).map(normalizedRelayURL) ?? relayURL
  }

}

enum MessagingHistoryBackfillOutcome: Equatable, Sendable {
  case loaded(insertedMessageCount: Int)
  case reachedHistoryStart
  case failed
}

@MainActor
final class MessagingInboxCoordinator: ObservableObject {
  @Published private(set) var revisionsByPublicKey: [String: Int] = [:]
  @Published private(set) var syncingPublicKeys = Set<String>()
  @Published private(set) var backfillingPublicKeys = Set<String>()
  @Published private(set) var officialInboxError: String?
  private var officialSyncingKeys = Set<String>()

  /// `liveRelayURLs` receive new wraps (active relays plus the current 10050).
  /// `historyRelayURLs` add every 10050 version ever seen and every relay that
  /// delivered a wrap, because older ads keep holding wraps after replacement.
  private struct Configuration: Equatable {
    let privateKeyHex: String
    let publicKey: String
    let activeRelayURLs: [URL]
    let liveRelayURLs: [URL]
    let historyRelayURLs: [URL]

    static func == (lhs: Configuration, rhs: Configuration) -> Bool {
      lhs.isSameLiveScope(as: rhs)
        && lhs.historyRelayURLs.map(\.absoluteString) == rhs.historyRelayURLs.map(\.absoluteString)
    }

    func isSameLiveScope(as other: Configuration) -> Bool {
      publicKey == other.publicKey
        && privateKeyHex == other.privateKeyHex
        && activeRelayURLs.map(\.absoluteString) == other.activeRelayURLs.map(\.absoluteString)
        && liveRelayURLs.map(\.absoluteString) == other.liveRelayURLs.map(\.absoluteString)
    }
  }

  private let modelContainer: ModelContainer
  private let inboxSync: MessagingInboxSync
  private let minimumRefreshInterval: TimeInterval
  private var activeConfiguration: Configuration?
  private var lastRefreshStartedAt: [String: Date] = [:]
  private var conversationRecoveryStartedAt: [String: Date] = [:]
  private var pendingRefreshPublicKeys = Set<String>()
  private var historyBackfillTasks: [String: Task<MessagingHistoryBackfillOutcome, Never>] = [:]
  private var automaticHistoryBackfillTask: Task<Void, Never>?
  private var automaticHistoryBackfillID: UUID?
  private var liveSubscription: MessagingInboxLiveSubscription?
  /// Relays that failed a history page in this activation. Old 10050 relays are
  /// often gone; excluding them keeps paging the reachable ones instead of
  /// reporting the whole history as failed. Cleared on the next activation.
  private var unreachableHistoryRelayKeys = Set<String>()
  private var didLoadHistoryPage = false
  private let sentCopyRepair = MessagingSentCopyRepair()
  private var sentCopyRepairTask: Task<Void, Never>?
  private var sentCopyRepairID: UUID?
  /// Continues a partial republish in this activation. Reset when the pass
  /// finishes or the inbox stops, so a rate limit cannot spin forever.
  private var sentCopyRepairAttempts = 0

  init(
    modelContainer: ModelContainer,
    inboxSync: MessagingInboxSync = MessagingInboxSync(),
    minimumRefreshInterval: TimeInterval = 30
  ) {
    self.modelContainer = modelContainer
    self.inboxSync = inboxSync
    self.minimumRefreshInterval = minimumRefreshInterval
  }

  var activePublicKey: String? {
    activeConfiguration?.publicKey
  }

  func refreshOfficialInbox(client: ModerationClient, privateKey: String?) async {
    guard let privateKey, let publicKey = privkey_to_pubkey(privkey: privateKey),
      client.configuration.isConfigured, officialSyncingKeys.insert(publicKey).inserted else { return }
    defer { officialSyncingKeys.remove(publicKey) }
    do {
      var cursor = try await inboxSync.officialCursor(publicKey: publicKey, endpoint: client.configuration.endpoint, modelContainer: modelContainer)
      // Bound foreground work. Further pages resume from the durable cursor next pass.
      for _ in 0..<4 {
        try Task.checkCancellation()
        let page: ModerationOfficialInboxPage = try await client.request("inbox?after=\(cursor)", privateKey: privateKey)
        guard page.cursor >= cursor, !page.hasMore || page.cursor > cursor else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        let inserted = try await inboxSync.ingestOfficialPage(page, endpoint: client.configuration.endpoint,
          ownerPublicKey: client.configuration.ownerPublicKey, privateKey: privateKey, publicKey: publicKey, modelContainer: modelContainer)
        if inserted > 0 { revisionsByPublicKey[publicKey, default: 0] += 1 }
        cursor = page.cursor
        if !page.hasMore { break }
      }
      officialInboxError = nil
    } catch is CancellationError {
    } catch let error as URLError where error.code == .cancelled {
    } catch {
      officialInboxError = error.localizedDescription
    }
  }

  func revision(for publicKey: String?) -> Int {
    guard let publicKey else { return 0 }
    return revisionsByPublicKey[publicKey, default: 0]
  }

  func activate(
    privateKeyHex: String?,
    relayURLs: [URL],
    forceRefresh: Bool = false
  ) {
    guard let privateKeyHex,
      let publicKey = privkey_to_pubkey(privkey: privateKeyHex)
    else {
      deactivateInbox()
      return
    }

    let relayURLs = Self.uniqueRelayURLs(relayURLs)
    let configuration = makeConfiguration(
      privateKeyHex: privateKeyHex, publicKey: publicKey, activeRelayURLs: relayURLs
    )
    guard !configuration.historyRelayURLs.isEmpty else {
      deactivateInbox()
      return
    }

    apply(configuration, forceRefresh: forceRefresh)
  }

  /// Re-reads the relay-list ledger after a harvest so recovered inbox relays
  /// join the live and history scopes without the caller computing them.
  func relayListsDidChange() {
    guard let configuration = activeConfiguration else { return }
    apply(
      makeConfiguration(
        privateKeyHex: configuration.privateKeyHex,
        publicKey: configuration.publicKey,
        activeRelayURLs: configuration.activeRelayURLs
      ),
      forceRefresh: false
    )
  }

  func isBackfillingHistory(for publicKey: String?) -> Bool {
    guard let publicKey else { return false }
    return backfillingPublicKeys.contains(publicKey) || syncingPublicKeys.contains(publicKey)
  }

  func suspend() {
    deactivateInbox()
  }

  private func makeConfiguration(
    privateKeyHex: String,
    publicKey: String,
    activeRelayURLs: [URL]
  ) -> Configuration {
    Configuration(
      privateKeyHex: privateKeyHex,
      publicKey: publicKey,
      activeRelayURLs: activeRelayURLs,
      liveRelayURLs: Self.uniqueRelayURLs(
        PublishedRelayListStore.inboxLiveURLs(
          ownerPublicKey: publicKey,
          activeRelayURLs: activeRelayURLs,
          modelContainer: modelContainer
        )
      ),
      historyRelayURLs: Self.uniqueRelayURLs(
        PublishedRelayListStore.inboxRecoveryURLs(
          ownerPublicKey: publicKey,
          activeRelayURLs: activeRelayURLs,
          modelContainer: modelContainer
        )
      )
    )
  }

  private func apply(_ configuration: Configuration, forceRefresh: Bool) {
    guard let previous = activeConfiguration else {
      activeConfiguration = configuration
      resetHistoryScope()
      startLiveSubscription(configuration)
      refreshIfNeeded(for: configuration.publicKey, force: true)
      return
    }

    if !previous.isSameLiveScope(as: configuration) {
      stopActiveNetworkWork()
      activeConfiguration = configuration
      resetHistoryScope()
      startLiveSubscription(configuration)
      refreshIfNeeded(for: configuration.publicKey, force: true)
      return
    }

    guard previous != configuration else {
      refreshIfNeeded(for: configuration.publicKey, force: forceRefresh)
      return
    }

    // Only the history scope changed: keep the live socket and let an in-flight
    // page finish; the automatic loop sees the new configuration and yields.
    automaticHistoryBackfillTask = nil
    automaticHistoryBackfillID = nil
    activeConfiguration = configuration
    resetHistoryScope()
    refreshIfNeeded(for: configuration.publicKey, force: true)
  }

  private func resetHistoryScope() {
    unreachableHistoryRelayKeys.removeAll()
    didLoadHistoryPage = false
  }

  func refreshIfNeeded(for publicKey: String? = nil, force: Bool = false) {
    guard let configuration = activeConfiguration,
      publicKey == nil || publicKey == configuration.publicKey
    else {
      return
    }

    if syncingPublicKeys.contains(configuration.publicKey) {
      if force {
        pendingRefreshPublicKeys.insert(configuration.publicKey)
      }
      return
    }

    if !force,
      let lastRefreshStartedAt = lastRefreshStartedAt[configuration.publicKey],
      Date().timeIntervalSince(lastRefreshStartedAt) < minimumRefreshInterval
    {
      return
    }

    startRefresh(configuration)
  }

  func recoverConversation(
    peerPublicKey: String,
    for publicKey: String,
    allowsExternalRelayReads: Bool
  ) async {
    guard peerPublicKey != publicKey,
      let configuration = activeConfiguration, configuration.publicKey == publicKey
    else { return }

    let scope = "\(publicKey)|\(peerPublicKey)|\(allowsExternalRelayReads)"
    let now = Date()
    conversationRecoveryStartedAt = conversationRecoveryStartedAt.filter {
      now.timeIntervalSince($0.value) < minimumRefreshInterval
    }
    guard conversationRecoveryStartedAt[scope] == nil else { return }
    conversationRecoveryStartedAt[scope] = now
    defer {
      if Task.isCancelled, conversationRecoveryStartedAt[scope] == now {
        conversationRecoveryStartedAt.removeValue(forKey: scope)
      }
    }

    _ = await PublishedRelayListHarvester.harvest(
      publicKey: peerPublicKey,
      relayURLs: NIP17MessagingRelayResolver.discoveryRelayURLs(localRelayURLs: configuration.activeRelayURLs),
      modelContainer: modelContainer,
      kinds: [PublishedRelayListPolicy.inboxKind]
    )
    guard !Task.isCancelled, let current = activeConfiguration,
      current.isSameLiveScope(as: configuration) else { return }

    let relayLists = PublishedRelayListStore.events(
      ownerPublicKey: peerPublicKey, kind: PublishedRelayListPolicy.inboxKind,
      in: ModelContext(modelContainer)
    )
    let inbox = PublishedRelayListPolicy.currentAd(in: relayLists, kind: PublishedRelayListPolicy.inboxKind)
    let relayURLs = ConversationInboxRelayPolicy.supplementalURLs(
      advertised: inbox?.urls ?? [],
      configuredRelays: current.activeRelayURLs,
      allowsExternalRelayReads: allowsExternalRelayReads
    )
    await inboxSync.recoverConversation(
      peerPublicKey: peerPublicKey,
      recipientPublicKey: publicKey,
      recipientPrivateKeyHex: current.privateKeyHex,
      relayURLs: relayURLs,
      modelContainer: modelContainer
    ) { [weak self] _ in
      guard let self, self.activePublicKey == publicKey else { return }
      self.revisionsByPublicKey[publicKey, default: 0] += 1
    }
  }

  func loadOlderHistory(for publicKey: String) async -> MessagingHistoryBackfillOutcome {
    guard let configuration = activeConfiguration, configuration.publicKey == publicKey else {
      return .failed
    }

    if let inFlight = historyBackfillTasks[publicKey] {
      return await inFlight.value
    }

    let reachableRelayURLs = configuration.historyRelayURLs.filter {
      !unreachableHistoryRelayKeys.contains($0.absoluteString.lowercased())
    }
    guard !reachableRelayURLs.isEmpty else {
      return MessagingHistoryBackfillPolicy.outcomeWithoutReachableRelays(didLoadPage: didLoadHistoryPage)
    }

    let inboxSync = inboxSync
    let modelContainer = modelContainer
    let task = Task { () -> MessagingHistoryBackfillSummary? in
      let result = await withCheckedContinuation { continuation in
        inboxSync.backfill(
          recipientPrivateKeyHex: configuration.privateKeyHex,
          relayURLs: reachableRelayURLs,
          modelContainer: modelContainer
        ) { continuation.resume(returning: $0) }
      }
      return try? result.get()
    }
    let outcomeTask = Task { [weak self] () -> MessagingHistoryBackfillOutcome in
      let summary = await task.value
      guard let self, !Task.isCancelled else { return .failed }
      return self.recordHistoryPage(summary, relayCount: reachableRelayURLs.count)
    }
    historyBackfillTasks[publicKey] = outcomeTask
    let outcome = await outcomeTask.value
    if historyBackfillTasks[publicKey] == outcomeTask {
      historyBackfillTasks[publicKey] = nil
    }

    if case .loaded(let insertedMessageCount) = outcome, insertedMessageCount > 0 {
      revisionsByPublicKey[publicKey, default: 0] += 1
    }
    return outcome
  }

  /// Every `.loaded` result either advanced a cursor or excluded a relay, so
  /// callers that keep paging always terminate.
  private func recordHistoryPage(
    _ summary: MessagingHistoryBackfillSummary?,
    relayCount: Int
  ) -> MessagingHistoryBackfillOutcome {
    MessagingHistoryBackfillPolicy.outcome(
      for: summary,
      relayCount: relayCount,
      unreachableRelayKeys: &unreachableHistoryRelayKeys,
      didLoadPage: &didLoadHistoryPage
    )
  }

  private func startRefresh(_ configuration: Configuration) {
    syncingPublicKeys.insert(configuration.publicKey)
    lastRefreshStartedAt[configuration.publicKey] = Date()

    inboxSync.sync(
      recipientPrivateKeyHex: configuration.privateKeyHex,
      relayURLs: configuration.historyRelayURLs,
      modelContainer: modelContainer
    ) { [weak self] result in
      Task { @MainActor [weak self] in
        guard let self else { return }

        syncingPublicKeys.remove(configuration.publicKey)
        if case .success = result {
          revisionsByPublicKey[configuration.publicKey, default: 0] += 1
          startAutomaticHistoryBackfill(configuration)
          startSentCopyRepairIfDue(configuration)
        } else if automaticHistoryBackfillTask == nil {
          backfillingPublicKeys.remove(configuration.publicKey)
        }

        let shouldRefreshAgain = pendingRefreshPublicKeys.remove(configuration.publicKey) != nil
        guard shouldRefreshAgain,
          activeConfiguration?.publicKey == configuration.publicKey
        else {
          return
        }
        refreshIfNeeded(for: configuration.publicKey, force: true)
      }
    }
  }

  private func startLiveSubscription(_ configuration: Configuration) {
    let inboxSync = inboxSync
    let modelContainer = modelContainer
    let subscription = MessagingInboxLiveSubscription(
      recipientPublicKey: configuration.publicKey,
      privateKeyHex: configuration.privateKeyHex,
      relayURLs: configuration.liveRelayURLs
    ) { [weak self] event, relayURL in
      inboxSync.ingestLiveGiftWrap(
        event,
        relayURL: relayURL,
        recipientPrivateKeyHex: configuration.privateKeyHex,
        recipientPublicKey: configuration.publicKey,
        modelContainer: modelContainer
      ) { [weak self] result in
        guard let self,
          self.activeConfiguration == configuration,
          case .success(let summary) = result,
          summary.insertedMessageCount > 0
        else {
          return
        }
        self.revisionsByPublicKey[configuration.publicKey, default: 0] += 1
      }
    }
    liveSubscription = subscription
    subscription.start()
  }

  /// A fresh install must discover peers whose last message is outside the
  /// incremental window. Continue the persisted relay cursors in the
  /// background; every inserted page refreshes the inbox while progress
  /// survives suspension and relaunch.
  private func startAutomaticHistoryBackfill(_ configuration: Configuration) {
    guard activeConfiguration == configuration,
      automaticHistoryBackfillTask == nil
    else {
      return
    }

    let taskID = UUID()
    automaticHistoryBackfillID = taskID
    backfillingPublicKeys.insert(configuration.publicKey)
    automaticHistoryBackfillTask = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.automaticHistoryBackfillID == taskID {
          self.automaticHistoryBackfillTask = nil
          self.automaticHistoryBackfillID = nil
          self.backfillingPublicKeys.remove(configuration.publicKey)
        }
      }
      while !Task.isCancelled, self.activeConfiguration == configuration {
        guard case .loaded = await self.loadOlderHistory(for: configuration.publicKey) else {
          return
        }
      }
    }
  }

  private func startSentCopyRepairIfDue(_ configuration: Configuration) {
    guard sentCopyRepairTask == nil else { return }
    if sentCopyRepairAttempts == 0,
      !MessagingSentCopyRepair.isAuditDue(for: configuration.publicKey)
    {
      return
    }
    guard sentCopyRepairAttempts < 8 else { return }

    sentCopyRepairAttempts += 1
    let taskID = UUID()
    sentCopyRepairID = taskID
    let modelContainer = modelContainer
    let repair = sentCopyRepair
    let publicKey = configuration.publicKey
    let privateKeyHex = configuration.privateKeyHex
    let relayURLs = configuration.liveRelayURLs
    sentCopyRepairTask = Task { [weak self] in
      let summary = await repair.run(
        privateKeyHex: privateKeyHex,
        relayURLs: relayURLs,
        modelContainer: modelContainer
      )
      guard let self, self.sentCopyRepairID == taskID else { return }
      self.sentCopyRepairTask = nil
      self.sentCopyRepairID = nil
      guard !Task.isCancelled else { return }

      if summary.didComplete {
        self.sentCopyRepairAttempts = 0
        UserDefaults.standard.set(
          Date(),
          forKey: MessagingSentCopyRepair.lastAuditKey(for: publicKey)
        )
        return
      }

      guard summary.didReachRelays,
        self.sentCopyRepairAttempts < 8,
        let latest = self.activeConfiguration,
        latest.publicKey == publicKey
      else {
        return
      }

      try? await Task.sleep(for: .seconds(20))
      guard !Task.isCancelled,
        self.sentCopyRepairID == nil,
        let latest = self.activeConfiguration,
        latest.publicKey == publicKey
      else {
        return
      }
      self.startSentCopyRepairIfDue(latest)
    }
  }

  private func deactivateInbox() {
    stopActiveNetworkWork()
    activeConfiguration = nil
  }

  private func stopActiveNetworkWork() {
    liveSubscription?.stop()
    liveSubscription = nil
    automaticHistoryBackfillTask?.cancel()
    automaticHistoryBackfillTask = nil
    automaticHistoryBackfillID = nil
    historyBackfillTasks.values.forEach { $0.cancel() }
    historyBackfillTasks.removeAll()
    sentCopyRepairTask?.cancel()
    sentCopyRepairTask = nil
    sentCopyRepairID = nil
    sentCopyRepairAttempts = 0
    backfillingPublicKeys.removeAll()
    pendingRefreshPublicKeys.removeAll()
  }

  private static func uniqueRelayURLs(_ relayURLs: [URL]) -> [URL] {
    var seen = Set<String>()
    return relayURLs
      .sorted { $0.absoluteString < $1.absoluteString }
      .filter { seen.insert($0.absoluteString.lowercased()).inserted }
  }
}

struct MessagingStoredWrapLookup: Sendable {
  var ids: Set<String>
  var relayURLs: [URL]
}

struct MessagingSentCopyRepairSummary: Equatable, Sendable {
  var checkedCount = 0
  var republishedCount = 0
  var unrecoverableCount = 0
  var didReachRelays = false
  /// Every sent message was confirmed on a relay, or rebuilt and accepted.
  /// A partial pass stays false so the next sync can continue.
  var didComplete = false
}

/// NIP-17 senders read their own history only from the copy gift-wrapped to
/// themselves. Relays drop wraps and older builds treated that copy as
/// optional, so sent messages that exist only on this device are re-sealed from
/// the stored rumor (same rumor id, so other devices deduplicate) and
/// published again to the relays the sender's devices read.
struct MessagingSentCopyRepair {
  static let auditInterval: TimeInterval = 60 * 60 * 24
  private static let idsPerRequest = 100
  private static let requestTimeout: TimeInterval = 10

  private let cryptoProvider: MessagingCryptoProvider
  private let transport: MessagingTransport
  var republishSpacing: Duration = .milliseconds(300)
  var lookupStoredWrapIDs: @Sendable ([String], String, [URL]) async -> MessagingStoredWrapLookup?

  init(
    cryptoProvider: MessagingCryptoProvider = NIP17MessagingCryptoProvider(),
    transport: MessagingTransport = NostrMessagingTransport()
  ) {
    self.cryptoProvider = cryptoProvider
    self.transport = transport
    self.lookupStoredWrapIDs = { wrapIDs, recipientPublicKey, relayURLs in
      await Self.storedSelfWrapIDs(
        wrapIDs,
        recipientPublicKey: recipientPublicKey,
        relayURLs: relayURLs
      )
    }
  }

  struct SentRow: Sendable {
    let rowID: String
    let rumorID: String
    let peerPublicKey: String
    let content: String
    let createdAt: Date
    let eventKind: Int
    let attachment: MessagingFileAttachment?
    let wrapEventIDs: [String]
  }

  static func lastAuditKey(for publicKey: String) -> String {
    "messaging.sentCopyRepair.lastAudit.\(publicKey.lowercased())"
  }

  static func isAuditDue(for publicKey: String, now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
    guard let last = defaults.object(forKey: lastAuditKey(for: publicKey)) as? Date else { return true }
    return now.timeIntervalSince(last) >= auditInterval
  }

  static func sentRows(senderPublicKey: String, modelContainer: ModelContainer) -> [SentRow] {
    let context = ModelContext(modelContainer)
    let publicKey = senderPublicKey
    let sentState = "sent"
    let descriptor = FetchDescriptor<RDirectMessage>(
      predicate: #Predicate {
        $0.senderPublicKey == publicKey && $0.isFromCurrentUser && $0.deliveryState == sentState
      },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    return ((try? context.fetch(descriptor)) ?? []).compactMap { row in
      guard row.protocolKind == MessagingProtocolKind.nip17.rawValue,
        !row.peerPubkey.isEmpty,
        row.peerPubkey != publicKey
      else {
        return nil
      }
      return SentRow(
        rowID: row.id,
        rumorID: row.rumorId,
        peerPublicKey: row.peerPubkey,
        content: row.content,
        createdAt: row.createdAt,
        eventKind: row.eventKind,
        attachment: row.attachment,
        wrapEventIDs: row.wrapEventIds
      )
    }
  }

  /// Wrap ids addressed to `recipientPublicKey` that at least one relay holds,
  /// plus the relays that actually answered the request. Nil when no relay
  /// answered (offline: nothing can be concluded). Republishing only to the
  /// relays that answered avoids counting a write-only relay as success.
  static func storedSelfWrapIDs(
    _ wrapIDs: [String],
    recipientPublicKey: String,
    relayURLs: [URL]
  ) async -> MessagingStoredWrapLookup? {
    let chunks = stride(from: 0, to: wrapIDs.count, by: idsPerRequest).map {
      Array(wrapIDs[$0..<min($0 + idsPerRequest, wrapIDs.count)])
    }
    let requests = chunks.isEmpty ? [[String(repeating: "0", count: 64)]] : chunks

    return await withTaskGroup(of: (answered: Bool, relayURL: URL, ids: [String]).self) { group in
      for relayURL in relayURLs {
        group.addTask {
          var answered = false
          var ids: [String] = []
          for chunk in requests {
            let result = await NostrOneShotQuery.events(
              matching: EventFilter(ids: chunk, eventKinds: [.custom(1059)]),
              from: relayURL,
              timeout: requestTimeout
            )
            guard result.didComplete else { return (answered, relayURL, ids) }
            answered = true
            ids += result.events
              .filter { event in
                event.tags.contains { $0.id == "p" && $0.otherInformation.first == recipientPublicKey }
              }
              .map(\.id)
          }
          return (answered, relayURL, ids)
        }
      }

      var anyAnswered = false
      var stored = Set<String>()
      var answeredRelayURLs: [URL] = []
      for await result in group {
        anyAnswered = anyAnswered || result.answered
        stored.formUnion(result.ids)
        if result.answered {
          answeredRelayURLs.append(result.relayURL)
        }
      }
      guard anyAnswered else { return nil }
      return MessagingStoredWrapLookup(ids: stored, relayURLs: answeredRelayURLs)
    }
  }

  func run(
    privateKeyHex: String,
    relayURLs: [URL],
    modelContainer: ModelContainer,
    maximumRepublishCount: Int = 300
  ) async -> MessagingSentCopyRepairSummary {
    var summary = MessagingSentCopyRepairSummary()
    guard let publicKey = privkey_to_pubkey(privkey: privateKeyHex), !relayURLs.isEmpty else {
      return summary
    }

    let rows = Self.sentRows(senderPublicKey: publicKey, modelContainer: modelContainer)
    summary.checkedCount = rows.count
    guard !rows.isEmpty else {
      summary.didReachRelays = true
      summary.didComplete = true
      return summary
    }

    guard let stored = await lookupStoredWrapIDs(
      rows.flatMap(\.wrapEventIDs),
      publicKey,
      relayURLs
    ) else {
      return summary
    }
    summary.didReachRelays = true

    let publishRelayURLs = stored.relayURLs.isEmpty ? relayURLs : stored.relayURLs
    let missing = rows.filter { row in !row.wrapEventIDs.contains(where: stored.ids.contains) }
    var republishedWrapIDs: [String: String] = [:]
    var stoppedEarly = false
    var processedCount = 0
    for row in missing.prefix(maximumRepublishCount) {
      if processedCount > 0, republishSpacing > .zero {
        try? await Task.sleep(for: republishSpacing)
      }
      processedCount += 1
      if Task.isCancelled {
        stoppedEarly = true
        break
      }
      guard let envelope = selfCopy(of: row, senderPublicKey: publicKey, privateKeyHex: privateKeyHex) else {
        summary.unrecoverableCount += 1
        continue
      }
      let didPublish = await publish(envelope, to: publishRelayURLs, privateKeyHex: privateKeyHex)
      if didPublish {
        republishedWrapIDs[row.rowID] = envelope.event.id
        summary.republishedCount += 1
      } else {
        stoppedEarly = true
        break
      }
    }

    if !republishedWrapIDs.isEmpty {
      let context = ModelContext(modelContainer)
      for (rowID, wrapID) in republishedWrapIDs {
        let id = rowID
        var descriptor = FetchDescriptor<RDirectMessage>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        if let row = try? context.fetch(descriptor).first, !row.wrapEventIds.contains(wrapID) {
          row.wrapEventIds = row.wrapEventIds + [wrapID]
        }
      }
      try? context.save()
    }

    let handledCount = summary.republishedCount + summary.unrecoverableCount
    summary.didComplete = !stoppedEarly && !Task.isCancelled && handledCount == missing.count

    #if DEBUG
      print(
        "[Messaging][SentCopyRepair] pubkey=\(publicKey.prefix(8)) checked=\(summary.checkedCount) missing=\(missing.count) republished=\(summary.republishedCount) unrecoverable=\(summary.unrecoverableCount) complete=\(summary.didComplete)"
      )
    #endif
    return summary
  }

  /// Rebuilds the original rumor; sealing fails unless its id matches the stored
  /// rumor id, so a repair can never introduce a second copy of a message.
  func selfCopy(of row: SentRow, senderPublicKey: String, privateKeyHex: String) -> MessagingEncryptedEnvelope? {
    let message = MessagingPlaintextMessage(
      id: row.rumorID,
      conversation: .direct(currentUserPublicKey: senderPublicKey, peerPublicKey: row.peerPublicKey),
      senderPublicKey: senderPublicKey,
      content: row.content,
      createdAt: row.createdAt,
      eventKind: row.eventKind,
      attachment: row.attachment
    )
    let envelopes = try? cryptoProvider.seal(message, senderPrivateKeyHex: privateKeyHex)
    return envelopes?.first { $0.recipientPublicKey == senderPublicKey }
  }

  private func publish(
    _ envelope: MessagingEncryptedEnvelope,
    to relayURLs: [URL],
    privateKeyHex: String
  ) async -> Bool {
    await withCheckedContinuation { continuation in
      transport.publish(
        [MessagingPublishRoute(envelope: envelope, relayURLs: relayURLs, isRequired: true)],
        authPrivateKeyHex: privateKeyHex
      ) { result in
        continuation.resume(returning: (try? result.get()) != nil)
      }
    }
  }
}

final class MessagingService {
  private let cryptoProvider: MessagingCryptoProvider
  private let transport: MessagingTransport
  private let relayResolver: MessagingRelayResolver
  private let ownedIdentityEventSink: @Sendable (Event) async -> Void

  init(
    cryptoProvider: MessagingCryptoProvider = NIP17MessagingCryptoProvider(),
    transport: MessagingTransport = NostrMessagingTransport(),
    relayResolver: MessagingRelayResolver = NIP17MessagingRelayResolver(),
    ownedIdentityEventSink: @escaping @Sendable (Event) async -> Void = { event in
      OwnedIdentityEventStore.shared.enqueue(event)
    }
  ) {
    self.cryptoProvider = cryptoProvider
    self.transport = transport
    self.relayResolver = relayResolver
    self.ownedIdentityEventSink = ownedIdentityEventSink
  }

  func buildDirectMessage(
    currentUserPublicKey: String,
    peerPublicKey: String,
    content: String,
    createdAt: Date = Date()
  ) throws -> MessagingPlaintextMessage {
    let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedContent.isEmpty else {
      throw MessagingError.emptyMessage
    }

    guard Self.isValidPublicKeyHex(currentUserPublicKey) else {
      throw MessagingError.invalidKey
    }

    guard Self.isValidPublicKeyHex(peerPublicKey) else {
      throw MessagingError.invalidRecipient
    }

    let conversation = MessagingConversation.direct(
      currentUserPublicKey: currentUserPublicKey,
      peerPublicKey: peerPublicKey
    )
    let draft = MessagingPlaintextMessage(
      id: "",
      conversation: conversation,
      senderPublicKey: currentUserPublicKey,
      content: trimmedContent,
      createdAt: createdAt
    )
    let rumor = try NIP17Rumor.from(message: draft, authorPublicKey: currentUserPublicKey)

    return MessagingPlaintextMessage(
      id: rumor.id,
      conversation: conversation,
      senderPublicKey: currentUserPublicKey,
      content: trimmedContent,
      createdAt: Date(timeIntervalSince1970: Double(rumor.createdAt.timestamp))
    )
  }

  func buildFileMessage(
    currentUserPublicKey: String,
    peerPublicKey: String,
    attachment: MessagingFileAttachment,
    createdAt: Date = Date()
  ) throws -> MessagingPlaintextMessage {
    guard Self.isValidPublicKeyHex(currentUserPublicKey) else {
      throw MessagingError.invalidKey
    }
    guard Self.isValidPublicKeyHex(peerPublicKey) else {
      throw MessagingError.invalidRecipient
    }
    guard URL(string: attachment.url) != nil else {
      throw MessagingFileError.invalidDescriptor
    }

    let conversation = MessagingConversation.direct(
      currentUserPublicKey: currentUserPublicKey,
      peerPublicKey: peerPublicKey
    )
    let draft = MessagingPlaintextMessage(
      id: "",
      conversation: conversation,
      senderPublicKey: currentUserPublicKey,
      content: attachment.url,
      createdAt: createdAt,
      eventKind: MessagingFileAttachment.eventKind,
      attachment: attachment
    )
    let rumor = try NIP17Rumor.from(message: draft, authorPublicKey: currentUserPublicKey)

    return MessagingPlaintextMessage(
      id: rumor.id,
      conversation: conversation,
      senderPublicKey: currentUserPublicKey,
      content: attachment.url,
      createdAt: Date(timeIntervalSince1970: Double(rumor.createdAt.timestamp)),
      eventKind: MessagingFileAttachment.eventKind,
      attachment: attachment
    )
  }

  /// Signs a kind 10050 replacement. Callers must go through
  /// `PublishedRelayListCoordinator`, which reads every published version first.
  func publishInboxRelayList(
    privateKeyHex: String,
    relayURLs: [URL],
    publishRelayURLs: [URL],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    let relayURLs = Array(relayURLs.prefix(PublishedRelayListPolicy.maxInboxRelays))
    let tags = relayURLs.map { EventTag(id: "relay", otherInformation: $0.absoluteString) }
    publishReplaceableRelayList(
      privateKeyHex: privateKeyHex,
      kind: PublishedRelayListPolicy.inboxKind,
      tags: tags,
      publishRelayURLs: PublishedRelayListPolicy.uniqueURLs(
        relayURLs + publishRelayURLs + PublishedRelayListPolicy.indexerRelayURLs
      ),
      completion: completion
    )
  }

  /// Signs a kind 10002 replacement. Callers must go through
  /// `PublishedRelayListCoordinator`, which reads every published version first.
  func publishOutboxRelayList(
    privateKeyHex: String,
    tags relayTags: [PublishedRelayTag],
    publishRelayURLs: [URL],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    var rolesByURL: [String: (url: URL, read: Bool, write: Bool)] = [:]
    var order: [String] = []
    for tag in relayTags {
      let key = tag.url.absoluteString.lowercased()
      if rolesByURL[key] == nil {
        rolesByURL[key] = (tag.url, false, false)
        order.append(key)
      }
      if tag.role == .read { rolesByURL[key]?.read = true }
      if tag.role == .write { rolesByURL[key]?.write = true }
    }
    let tags = order.compactMap { key -> EventTag? in
      guard let entry = rolesByURL[key] else { return nil }
      switch (entry.read, entry.write) {
      case (true, true):
        return EventTag(id: "r", otherInformation: entry.url.absoluteString)
      case (true, false):
        return EventTag(id: "r", otherInformation: entry.url.absoluteString, "read")
      case (false, true):
        return EventTag(id: "r", otherInformation: entry.url.absoluteString, "write")
      case (false, false):
        return nil
      }
    }
    let writeURLs = order.compactMap { key in
      rolesByURL[key].flatMap { $0.write ? $0.url : nil }
    }
    publishReplaceableRelayList(
      privateKeyHex: privateKeyHex,
      kind: PublishedRelayListPolicy.outboxKind,
      tags: tags,
      publishRelayURLs: PublishedRelayListPolicy.uniqueURLs(
        writeURLs + publishRelayURLs + PublishedRelayListPolicy.indexerRelayURLs
      ),
      completion: completion
    )
  }

  private func publishReplaceableRelayList(
    privateKeyHex: String,
    kind: Int,
    tags: [EventTag],
    publishRelayURLs: [URL],
    completion: @escaping (Result<Void, Error>) -> Void
  ) {
    guard let publicKey = privkey_to_pubkey(privkey: privateKeyHex) else {
      completion(.failure(MessagingError.invalidKey))
      return
    }

    guard !tags.isEmpty, !publishRelayURLs.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    do {
      let event = try NostrEventFactory.signedEvent(
        privateKeyHex: privateKeyHex,
        kind: .custom(kind),
        tags: tags,
        content: "",
        createdAt: Timestamp(date: Date())
      )
      Task { [ownedIdentityEventSink] in
        await ownedIdentityEventSink(event)
      }
      let envelope = MessagingEncryptedEnvelope(
        id: event.id,
        protocolKind: .nip17,
        recipientPublicKey: publicKey,
        event: event
      )
      transport.publish(
        [MessagingPublishRoute(envelope: envelope, relayURLs: publishRelayURLs, isRequired: true)],
        authPrivateKeyHex: privateKeyHex
      ) { result in
        switch result {
        case .success:
          completion(.success(()))
        case .failure(let error):
          completion(.failure(error))
        }
      }
    } catch {
      completion(.failure(error))
    }
  }

  func send(
    _ request: MessagingSendRequest,
    authorizePublication: @escaping @MainActor () throws -> Void,
    completion: @escaping (Result<MessagingSendResult, Error>) -> Void
  ) {
    let content = request.message.content.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !content.isEmpty else {
      completion(.failure(MessagingError.emptyMessage))
      return
    }

    guard !request.relayURLs.isEmpty else {
      completion(.failure(MessagingError.missingRelay))
      return
    }

    do {
      let envelopes = try cryptoProvider.seal(
        request.message,
        senderPrivateKeyHex: request.senderPrivateKeyHex
      )
      let wrapEventIds = envelopes.map(\.id)
      guard case .direct(let peerPublicKey) = request.message.conversation.kind else {
        completion(.failure(MessagingSendFailure(
          underlyingError: MessagingError.invalidConversation,
          wrapEventIds: wrapEventIds
        )))
        return
      }

      relayResolver.resolveRoutes(
        for: envelopes,
        senderPublicKey: request.message.senderPublicKey,
        peerPublicKey: peerPublicKey,
        localRelayURLs: request.relayURLs
      ) { [transport] result in
        switch result {
        case .success(let routes):
          Task { @MainActor in
            do { try authorizePublication() }
            catch { completion(.failure(error)); return }
            transport.publish(
              routes,
              authPrivateKeyHex: request.senderPrivateKeyHex,
              completion: { result in
                switch result {
                case .success(let receipt):
                  completion(.success(MessagingSendResult(
                    wrapEventIds: wrapEventIds,
                    relayURLs: receipt.acceptedRelayURLs
                  )))
                case .failure(let error):
                  completion(.failure(MessagingSendFailure(
                    underlyingError: error,
                    wrapEventIds: wrapEventIds
                  )))
                }
              }
            )
          }
        case .failure(let error):
          completion(.failure(MessagingSendFailure(
            underlyingError: error,
            wrapEventIds: wrapEventIds
          )))
        }
      }
    } catch {
      completion(.failure(error))
    }
  }

  private static func isValidPublicKeyHex(_ value: String) -> Bool {
    let normalized = value.lowercased()
    let hexCharacters = CharacterSet(charactersIn: "0123456789abcdef")
    return normalized.count == 64
      && normalized.unicodeScalars.allSatisfy { hexCharacters.contains($0) }
  }
}

private struct NIP17Rumor: Codable {
  let id: String
  let publicKey: String
  let createdAt: Timestamp
  let kind: EventKind
  let tags: [EventTag]
  let content: String

  enum CodingKeys: String, CodingKey {
    case id
    case publicKey = "pubkey"
    case createdAt = "created_at"
    case kind
    case tags
    case content
  }

  var taggedPublicKeys: [String] {
    tags
      .filter { $0.id == "p" }
      .compactMap { $0.otherInformation.first }
  }

  static func from(message: MessagingPlaintextMessage, authorPublicKey: String) throws -> NIP17Rumor {
    let createdAt = Timestamp(date: message.createdAt)
    var tags = message.conversation.participants
      .filter { $0 != authorPublicKey }
      .map { EventTag.pubKey(publicKey: $0) }

    let kind: EventKind
    switch message.eventKind {
    case 14:
      guard message.attachment == nil else {
        throw MessagingError.invalidConversation
      }
      kind = .custom(14)
    case MessagingFileAttachment.eventKind:
      guard let attachment = message.attachment,
        attachment.url == message.content
      else {
        throw MessagingFileError.invalidDescriptor
      }
      tags.append(contentsOf: attachment.eventTags)
      kind = .custom(MessagingFileAttachment.eventKind)
    default:
      throw MessagingError.invalidConversation
    }

    let serializable = NostrSerializableEvent(
      publicKey: authorPublicKey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: message.content
    )
    let serialized = try NostrCanonicalJSON.encode(serializable)
    let eventID = Data(CryptoKit.SHA256.hash(data: serialized)).nostrHex

    return NIP17Rumor(
      id: eventID,
      publicKey: authorPublicKey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: message.content
    )
  }

  func computedID() throws -> String {
    let serializable = NostrSerializableEvent(
      publicKey: publicKey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content
    )
    let serialized = try NostrCanonicalJSON.encode(serializable)
    return Data(CryptoKit.SHA256.hash(data: serialized)).nostrHex
  }

  func jsonString() throws -> String {
    let data = try NostrCanonicalJSON.encode(self)
    guard let json = String(data: data, encoding: .utf8) else {
      throw MessagingError.encryptionFailed
    }

    return json
  }
}

private extension Event {
  func jsonString() throws -> String {
    let data = try NostrCanonicalJSON.encode(self)
    guard let json = String(data: data, encoding: .utf8) else {
      throw MessagingError.encryptionFailed
    }

    return json
  }
}

enum NIP44 {
  private static let versionByte: UInt8 = 2
  private static let minPlaintextBytes = 1
  private static let maxPlaintextBytes = 1_048_576
  private static let extendedPrefixThreshold = 65_536
  private static let nonceBytes = 32
  private static let chachaNonceBytes = 12
  private static let macBytes = 32
  private static let hkdfSalt = Data("nip44-v2".utf8)
  private static let xCoordinateECDH: secp256k1.KeyAgreement.PrivateKey.HashFunctionType = {
    output,
    x,
    _,
    _ in
    guard let output, let x else { return 0 }
    output.update(from: x, count: 32)
    return 1
  }

  static func conversationKey(privateKeyHex: String, publicKeyHex: String) throws -> Data {
    let privateKeyData = try Data(nostrHex: privateKeyHex)
    let publicKeyData = try Data(nostrHex: publicKeyHex)
    guard publicKeyData.count == 32 else {
      throw MessagingError.invalidRecipient
    }

    do {
      let privateKey = try secp256k1.KeyAgreement.PrivateKey(rawRepresentation: privateKeyData)
      var compressedPublicKey = Data([0x02])
      compressedPublicKey.append(publicKeyData)
      let publicKey = try secp256k1.KeyAgreement.PublicKey(
        rawRepresentation: compressedPublicKey,
        format: .compressed
      )
      let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(
        with: publicKey,
        handler: xCoordinateECDH
      )
      let sharedSecretData = sharedSecret.withUnsafeBytes { Data($0) }
      return hkdfExtract(inputKeyMaterial: sharedSecretData, salt: hkdfSalt)
    } catch {
      throw MessagingError.invalidKey
    }
  }

  static func encrypt(_ plaintext: String, conversationKey: Data) throws -> String {
    let nonce = try Data.secureRandom(count: nonceBytes)
    return try encrypt(plaintext, conversationKey: conversationKey, nonce: nonce)
  }

  static func encrypt(_ plaintext: String, conversationKey: Data, nonce: Data) throws -> String {
    let plaintextData = Data(plaintext.utf8)
    guard plaintextData.count >= minPlaintextBytes else {
      throw MessagingError.emptyMessage
    }
    guard plaintextData.count <= maxPlaintextBytes else {
      throw MessagingError.messageTooLong
    }
    guard conversationKey.count == 32, nonce.count == nonceBytes else {
      throw MessagingError.encryptionFailed
    }

    let keys = hkdfExpand(pseudorandomKey: conversationKey, info: nonce, outputByteCount: 76)
    let chachaKey = Data(keys[0..<32])
    let chachaNonce = Data(keys[32..<44])
    let hmacKey = Data(keys[44..<76])
    let paddedPlaintext = try pad(plaintextData)
    let ciphertext = try ChaCha20.xor(data: paddedPlaintext, key: chachaKey, nonce: chachaNonce)
    let mac = hmac(key: hmacKey, data: nonce + ciphertext)

    var payload = Data([versionByte])
    payload.append(nonce)
    payload.append(ciphertext)
    payload.append(mac)
    return payload.base64EncodedString()
  }

  static func decrypt(_ payload: String, conversationKey: Data) throws -> String {
    guard let payloadData = Data(base64Encoded: payload),
      payloadData.count >= 1 + nonceBytes + 2 + macBytes,
      payloadData.first == versionByte
    else {
      throw MessagingError.encryptionFailed
    }

    let nonce = Data(payloadData[1..<(1 + nonceBytes)])
    let macStartIndex = payloadData.count - macBytes
    let ciphertext = Data(payloadData[(1 + nonceBytes)..<macStartIndex])
    let expectedMac = Data(payloadData[macStartIndex..<payloadData.count])

    let keys = hkdfExpand(pseudorandomKey: conversationKey, info: nonce, outputByteCount: 76)
    let chachaKey = Data(keys[0..<32])
    let chachaNonce = Data(keys[32..<44])
    let hmacKey = Data(keys[44..<76])
    let actualMac = hmac(key: hmacKey, data: nonce + ciphertext)
    guard constantTimeEquals(actualMac, expectedMac) else {
      throw MessagingError.encryptionFailed
    }

    let paddedPlaintext = try ChaCha20.xor(data: ciphertext, key: chachaKey, nonce: chachaNonce)
    let plaintext = try unpad(paddedPlaintext)
    guard let decrypted = String(data: plaintext, encoding: .utf8) else {
      throw MessagingError.encryptionFailed
    }

    return decrypted
  }

  private static func pad(_ plaintext: Data) throws -> Data {
    let unpaddedLength = plaintext.count
    guard unpaddedLength <= maxPlaintextBytes else {
      throw MessagingError.messageTooLong
    }

    let paddedLength = paddedLength(for: unpaddedLength)
    var padded = Data()
    if unpaddedLength >= extendedPrefixThreshold {
      padded.append(contentsOf: [0, 0])
      padded.appendUInt32BE(UInt32(unpaddedLength))
    } else {
      padded.appendUInt16BE(UInt16(unpaddedLength))
    }
    padded.append(plaintext)
    padded.append(Data(repeating: 0, count: paddedLength - unpaddedLength))
    return padded
  }

  private static func unpad(_ paddedPlaintext: Data) throws -> Data {
    guard paddedPlaintext.count >= 2 else {
      throw MessagingError.encryptionFailed
    }

    let firstTwoBytes = paddedPlaintext.uint16BE(at: 0)
    let prefixLength: Int
    let unpaddedLength: Int

    if firstTwoBytes == 0 {
      guard paddedPlaintext.count >= 6 else {
        throw MessagingError.encryptionFailed
      }

      unpaddedLength = Int(paddedPlaintext.uint32BE(at: 2))
      guard unpaddedLength >= extendedPrefixThreshold else {
        throw MessagingError.encryptionFailed
      }
      prefixLength = 6
    } else {
      unpaddedLength = Int(firstTwoBytes)
      prefixLength = 2
    }

    let paddedLength = paddedLength(for: unpaddedLength)
    guard paddedPlaintext.count == paddedLength + prefixLength,
      unpaddedLength >= minPlaintextBytes,
      unpaddedLength <= maxPlaintextBytes,
      unpaddedLength <= paddedPlaintext.count - prefixLength
    else {
      throw MessagingError.encryptionFailed
    }

    return Data(paddedPlaintext[prefixLength..<(prefixLength + unpaddedLength)])
  }

  private static func paddedLength(for unpaddedLength: Int) -> Int {
    if unpaddedLength <= 32 {
      return 32
    }

    let nextPower = 1 << (Int(log2(Double(unpaddedLength - 1))) + 1)
    let chunk = nextPower <= 256 ? 32 : nextPower / 8
    return chunk * (((unpaddedLength - 1) / chunk) + 1)
  }

  private static func hkdfExtract(inputKeyMaterial: Data, salt: Data) -> Data {
    hmac(key: salt, data: inputKeyMaterial)
  }

  private static func hkdfExpand(
    pseudorandomKey: Data,
    info: Data,
    outputByteCount: Int
  ) -> Data {
    var output = Data()
    var previousBlock = Data()
    var counter: UInt8 = 1

    while output.count < outputByteCount {
      var input = Data()
      input.append(previousBlock)
      input.append(info)
      input.append(counter)
      previousBlock = hmac(key: pseudorandomKey, data: input)
      output.append(previousBlock)
      counter &+= 1
    }

    return Data(output.prefix(outputByteCount))
  }

  private static func hmac(key: Data, data: Data) -> Data {
    let authenticationCode = CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(
      for: data,
      using: SymmetricKey(data: key)
    )
    return Data(authenticationCode)
  }

  private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var difference: UInt8 = 0

    for index in lhs.indices {
      difference |= lhs[index] ^ rhs[index]
    }

    return difference == 0
  }
}

private enum ChaCha20 {
  static func xor(data: Data, key: Data, nonce: Data) throws -> Data {
    guard key.count == 32, nonce.count == 12 else {
      throw MessagingError.encryptionFailed
    }

    var output = Data(count: data.count)
    var counter: UInt32 = 0
    var offset = 0

    while offset < data.count {
      let block = block(key: key, nonce: nonce, counter: counter)
      let blockSize = min(64, data.count - offset)

      for index in 0..<blockSize {
        output[offset + index] = data[offset + index] ^ block[index]
      }

      counter &+= 1
      offset += blockSize
    }

    return output
  }

  private static func block(key: Data, nonce: Data, counter: UInt32) -> [UInt8] {
    var state: [UInt32] = [
      0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
      key.uint32LE(at: 0), key.uint32LE(at: 4), key.uint32LE(at: 8), key.uint32LE(at: 12),
      key.uint32LE(at: 16), key.uint32LE(at: 20), key.uint32LE(at: 24), key.uint32LE(at: 28),
      counter, nonce.uint32LE(at: 0), nonce.uint32LE(at: 4), nonce.uint32LE(at: 8),
    ]
    let originalState = state

    for _ in 0..<10 {
      quarterRound(&state, 0, 4, 8, 12)
      quarterRound(&state, 1, 5, 9, 13)
      quarterRound(&state, 2, 6, 10, 14)
      quarterRound(&state, 3, 7, 11, 15)
      quarterRound(&state, 0, 5, 10, 15)
      quarterRound(&state, 1, 6, 11, 12)
      quarterRound(&state, 2, 7, 8, 13)
      quarterRound(&state, 3, 4, 9, 14)
    }

    for index in state.indices {
      state[index] &+= originalState[index]
    }

    var result: [UInt8] = []
    result.reserveCapacity(64)
    for word in state {
      result.append(UInt8(truncatingIfNeeded: word))
      result.append(UInt8(truncatingIfNeeded: word >> 8))
      result.append(UInt8(truncatingIfNeeded: word >> 16))
      result.append(UInt8(truncatingIfNeeded: word >> 24))
    }

    return result
  }

  private static func quarterRound(
    _ state: inout [UInt32],
    _ a: Int,
    _ b: Int,
    _ c: Int,
    _ d: Int
  ) {
    state[a] &+= state[b]
    state[d] = rotateLeft(state[d] ^ state[a], by: 16)
    state[c] &+= state[d]
    state[b] = rotateLeft(state[b] ^ state[c], by: 12)
    state[a] &+= state[b]
    state[d] = rotateLeft(state[d] ^ state[a], by: 8)
    state[c] &+= state[d]
    state[b] = rotateLeft(state[b] ^ state[c], by: 7)
  }

  private static func rotateLeft(_ value: UInt32, by count: UInt32) -> UInt32 {
    (value << count) | (value >> (32 - count))
  }
}

struct MessagingRelayOK {
  let eventId: String
  let accepted: Bool
  let message: String

  init?(text: String) {
    guard let data = text.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
      json.count >= 4,
      (json.first as? String) == "OK",
      let eventId = json[1] as? String,
      let accepted = json[2] as? Bool,
      let message = json[3] as? String
    else {
      return nil
    }

    self.eventId = eventId
    self.accepted = accepted
    self.message = message
  }
}

struct MessagingRelayAuthChallenge {
  let challenge: String

  init?(text: String) {
    guard let data = text.data(using: .utf8),
      let json = try? JSONSerialization.jsonObject(with: data) as? [Any],
      json.count >= 2,
      (json.first as? String) == "AUTH",
      let challenge = json[1] as? String
    else {
      return nil
    }

    self.challenge = challenge
  }
}

private struct MessagingRelayClosed {
  let subscriptionID: String
  let message: String

  init?(values: [String]) {
    guard values.count >= 3,
      values[0] == "CLOSED"
    else {
      return nil
    }

    self.subscriptionID = values[1]
    self.message = values[2]
  }

  var isAuthRequired: Bool {
    message.hasPrefix("auth-required:")
  }
}

struct NostrRelayAuth {
  let event: Event

  init(challenge: String, relayURL: URL, privateKeyHex: String) throws {
    event = try NostrEventFactory.signedEvent(
      privateKeyHex: privateKeyHex,
      kind: .custom(22242),
      tags: [
        EventTag(id: "relay", otherInformation: relayURL.absoluteString),
        EventTag(id: "challenge", otherInformation: challenge),
      ],
      content: "",
      createdAt: Timestamp(date: Date())
    )
  }

  func messageString() throws -> String {
    let data = try NostrCanonicalJSON.encode(NostrRelayAuthMessage(event: event))
    guard let message = String(data: data, encoding: .utf8) else {
      throw MessagingError.encryptionFailed
    }

    return message
  }
}

private struct NostrRelayAuthMessage: Encodable {
  let event: Event

  func encode(to encoder: Encoder) throws {
    var container = encoder.unkeyedContainer()
    try container.encode("AUTH")
    try container.encode(event)
  }
}

private extension Data {
  var nostrHex: String {
    hex_encode(self)
  }

  init(nostrHex: String) throws {
    guard let bytes = hex_decode(nostrHex), bytes.count == 32 else {
      throw MessagingError.invalidKey
    }
    self = Data(bytes)
  }

  init(nostrHex: String, expectedByteCount: Int) throws {
    guard let bytes = hex_decode(nostrHex), bytes.count == expectedByteCount else {
      throw MessagingError.invalidKey
    }
    self = Data(bytes)
  }

  static func secureRandom(count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
      throw MessagingError.encryptionFailed
    }
    return Data(bytes)
  }

  mutating func appendUInt16BE(_ value: UInt16) {
    append(UInt8((value >> 8) & 0xff))
    append(UInt8(value & 0xff))
  }

  mutating func appendUInt32BE(_ value: UInt32) {
    append(UInt8((value >> 24) & 0xff))
    append(UInt8((value >> 16) & 0xff))
    append(UInt8((value >> 8) & 0xff))
    append(UInt8(value & 0xff))
  }

  func uint16BE(at offset: Int) -> UInt16 {
    UInt16(self[offset]) << 8
      | UInt16(self[offset + 1])
  }

  func uint32BE(at offset: Int) -> UInt32 {
    UInt32(self[offset]) << 24
      | UInt32(self[offset + 1]) << 16
      | UInt32(self[offset + 2]) << 8
      | UInt32(self[offset + 3])
  }

  func uint32LE(at offset: Int) -> UInt32 {
    UInt32(self[offset])
      | UInt32(self[offset + 1]) << 8
      | UInt32(self[offset + 2]) << 16
      | UInt32(self[offset + 3]) << 24
  }
}
