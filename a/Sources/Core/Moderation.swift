import CryptoKit
import Foundation
import NostrKit
import SwiftUI

struct ModerationConfiguration {
  let ownerPublicKey: String
  let policyPublicKey: String
  let endpoint: URL

  static let current = ModerationConfiguration(
    ownerPublicKey: Bundle.main.object(forInfoDictionaryKey: "ModerationOwnerPublicKey") as? String ?? "",
    policyPublicKey: Bundle.main.object(forInfoDictionaryKey: "ModerationPolicyPublicKey") as? String ?? "",
    endpoint: URL(string: "https://a.logicomnipresence.com/api/moderation/")!
  )

  var isConfigured: Bool {
    Self.isIdentifier(ownerPublicKey) && Self.isIdentifier(policyPublicKey)
  }

  static func isIdentifier(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

enum ModerationRole: String, Codable {
  case owner, admin, moderator
  var canManageTeam: Bool { self != .moderator }
}

struct ModerationSession: Decodable {
  let publicKey: String
  let role: ModerationRole?
}

enum ModerationEvidenceLookup {
  @MainActor
  static func fetch(_ reference: NostrEventReference, from relays: [URL]) async -> Event? {
    guard !Task.isCancelled, let filter = EmbeddedEventLookup.filterJSON(["ids": [reference.id], "limit": 1])
    else { return nil }
    let page = await EmbeddedEventLookup.query(
      filterJSON: filter, relays: relays, stopsAtFirstEvent: true,
      accepting: { EmbeddedEventLookup.matches($0, reference) }
    )
    return page.events.first
  }
}

struct ModerationPolicy: Codable, Equatable {
  let schemaVersion: Int
  let revision: Int64
  let blockedPublicKeys: [String]
  let hiddenEventIDs: [String]

  static func verified(_ data: Data, publicKey: String) throws -> ModerationPolicy {
    let event = try JSONDecoder().decode(Event.self, from: data)
    guard ModerationConfiguration.isIdentifier(publicKey), event.publicKey == publicKey,
      event.kind.integerValue == 30078,
      event.tags.filter({ $0.id == "d" }).count == 1,
      event.tags.first(where: { $0.id == "d" })?.otherInformation == ["a-social-media-moderation"]
    else { throw ModerationClientError.invalidPolicy }
    try NostrEventFactory.validateEventSignature(event)
    let policy = try JSONDecoder().decode(Self.self, from: Data(event.content.utf8))
    guard policy.schemaVersion == 1, policy.revision >= 0,
      policy.blockedPublicKeys.count + policy.hiddenEventIDs.count <= 10000,
      policy.blockedPublicKeys.allSatisfy(ModerationConfiguration.isIdentifier),
      policy.hiddenEventIDs.allSatisfy(ModerationConfiguration.isIdentifier)
    else { throw ModerationClientError.invalidPolicy }
    return policy
  }
}

enum ModerationClientError: LocalizedError {
  case notConfigured, signingRequired, invalidPolicy, identityChanged
  case server(Int, String)
  var errorDescription: String? {
    switch self {
    case .notConfigured: return "Moderation is not configured yet. Contact Safety Support."
    case .signingRequired: return "Select a private key to continue."
    case .invalidPolicy: return "The moderation policy could not be verified."
    case .identityChanged: return "The selected identity changed. Please try again."
    case .server(_, let message): return message
    }
  }
}

struct ModerationCase: Decodable, Identifiable {
  let id: String
  let targetType: String
  let targetId: String
  let targetAuthorPubkey: String?
  let reason: String
  let userContext: String?
  let status: String
  let createdAt: Double
  let reporterPubkey: String?
  let evidenceJson: String?
  let relayHintsJson: String
  let reportCount: Int?
  let resolvedByReportId: String?
  let moderationVersion: Int?

  var relayHints: [String] {
    (try? JSONDecoder().decode([String].self, from: Data(relayHintsJson.utf8))) ?? []
  }
}

struct ModerationAppeal: Decodable, Identifiable, Equatable {
  let id: String
  let reportId: String
  let context: String
  let status: String
  let createdAt: Double
}

struct ModerationAuditEntry: Decodable, Identifiable {
  let id: String
  let actorPubkey: String
  let action: String
  let reason: String
  let createdAt: Double
}

struct ModerationCaseDetail: Decodable {
  let report: ModerationCase
  let appeals: [ModerationAppeal]
  let audit: [ModerationAuditEntry]
  let relatedReports: Int
  let restrictions: [ModerationAccountStatus.Restriction]?
  let canRestrictAuthor: Bool?
  let pendingReview: ModerationReview?
}

struct ModerationReview: Decodable, Identifiable {
  let id: String
  let reportId: String
  let reviewerPubkey: String
  let action: String
  let scope: String
  let reason: String
  let reportVersion: Int
  let createdAt: Double
}

struct ModerationOfficialNotification: Decodable, Identifiable, Sendable {
  let id: String
  let recipientPubkey: String
  let content: String
  let createdAt: Double

  func encryptedBody(privateKey: String, ownerPublicKey: String) throws -> Data {
    guard privkey_to_pubkey(privkey: privateKey) == ownerPublicKey else {
      throw ModerationClientError.signingRequired
    }
    guard recipientPubkey != ownerPublicKey else { throw MessagingError.invalidRecipient }
    let message = try MessagingService().buildDirectMessage(
      currentUserPublicKey: ownerPublicKey, peerPublicKey: recipientPubkey,
      content: content, createdAt: Date(timeIntervalSince1970: createdAt)
    )
    let envelopes = try NIP17MessagingCryptoProvider().seal(message, senderPrivateKeyHex: privateKey)
    struct Submission: Encodable { let events: [Event] }
    return try JSONEncoder().encode(Submission(events: envelopes.map(\.event)))
  }
}

struct ModerationNotificationQueue: Decodable {
  let notifications: [ModerationOfficialNotification]
  let pendingCount: Int
}

struct ModerationOfficialInboxPage: Decodable {
  let events: [String]
  let cursor: Int64
  let hasMore: Bool
}

enum ModerationOfficialMessage {
  static func content(audience: String, reportID: String, decisionID: String, action: String, scope: String, reason: String) -> String {
    let outcome: String
    if action == "allow" { outcome = "The restrictions associated with this case have been lifted." }
    else if action == "dismiss" { outcome = "The report was reviewed and dismissed." }
    else if scope == "targetAndAuthor" { outcome = "The reported post and its author have been restricted in a social media." }
    else { outcome = "The reported content or account has been restricted in a social media." }
    let introduction = audience == "reporter" ? "Your report has been resolved." : "A moderation decision concerns your account or content."
    return "a social media - Safety\n\n\(introduction)\n\(outcome)\n\nReason: \(reason)\nCase: \(reportID)\nDecision: \(decisionID)"
      + (audience == "author" && action == "block" ? "\n\nYou can appeal in Settings > Safety & Appeals, or contact global@logicomnipresence.com. Restrictions apply only within a social media, not across Nostr." : "")
  }
}

struct ModerationQueue: Decodable {
  struct Summary: Decodable {
    let openCount: Int
    let overdueCount: Int
    let nextDeadline: Double?
    let reportCount: Int?
  }
  let reports: [ModerationCase]
  let nextCursor: Int64?
  let summary: Summary?
}

struct ModerationTeam: Decodable {
  struct Member: Decodable, Identifiable {
    let pubkey: String
    let role: ModerationRole
    var id: String { pubkey }
  }
  let ownerPublicKey: String
  let roles: [Member]
}

struct ModerationAccountStatus: Decodable, Equatable {
  struct Restriction: Decodable, Identifiable, Equatable {
    let reportId: String
    let targetType: String
    let targetId: String
    let reason: String
    let updatedAt: Double?
    var id: String { "\(targetType):\(targetId):\(reportId)" }
    var notificationID: String {
      let identity = "\(targetType):\(targetId):\(reportId):\(updatedAt ?? 0):\(reason)"
      return hex_encode(Data(SHA256.hash(data: Data(identity.utf8))))
    }
  }
  let restrictions: [Restriction]
  let appeals: [ModerationAppeal]
}

struct ModerationAccountNotice: Identifiable, Equatable {
  let restriction: ModerationAccountStatus.Restriction
  let hasOpenAppeal: Bool
  var id: String { restriction.notificationID }
  var title: String {
    restriction.targetType == "pubkey" ? "Account restricted in a" : "Post restricted in a"
  }
  var route: AppNavigation.Route {
    hasOpenAppeal ? .moderationAccount : .moderationAppeal(reportID: restriction.reportId)
  }
}

struct ModerationAcknowledgement: Decodable { let status: String }

struct ModerationClient {
  let configuration: ModerationConfiguration
  let session: URLSession

  init(configuration: ModerationConfiguration = .current, session: URLSession = .shared) {
    self.configuration = configuration
    self.session = session
  }

  func request<T: Decodable>(
    _ path: String, privateKey: String?, method: String = "GET", body: Data? = nil
  ) async throws -> T {
    guard configuration.isConfigured else { throw ModerationClientError.notConfigured }
    guard let privateKey else { throw ModerationClientError.signingRequired }
    guard let url = URL(string: path, relativeTo: configuration.endpoint)?.absoluteURL,
      url.host == configuration.endpoint.host, url.path.hasPrefix(configuration.endpoint.path)
    else { throw URLError(.badURL) }
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.httpMethod = method
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(try NIP98.authorizationHeader(
      privateKeyHex: privateKey, url: url, method: method, payload: body,
      requestID: UUID().uuidString
    ), forHTTPHeaderField: "Authorization")
    let data = try await response(request)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(T.self, from: data)
  }

  func policy() async throws -> Data {
    guard configuration.isConfigured else { throw ModerationClientError.notConfigured }
    return try await response(URLRequest(
      url: configuration.endpoint.appendingPathComponent("policy"),
      cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20
    ))
  }

  func deliverOfficialNotification(_ notification: ModerationOfficialNotification, privateKey: String) async throws {
    try await deliverOfficialNotification(notification, to: "admin/notifications/\(notification.id)", privateKey: privateKey)
  }

  func deliverOfficialNotification(_ notification: ModerationOfficialNotification, to path: String, privateKey: String) async throws {
    let owner = configuration.ownerPublicKey
    let body = try await Task.detached(priority: .userInitiated) {
      try notification.encryptedBody(privateKey: privateKey, ownerPublicKey: owner)
    }.value
    let _: ModerationAcknowledgement = try await request(
      path, privateKey: privateKey, method: "POST", body: body
    )
  }

  func deliverOfficialDecision(_ decisionID: String, privateKey: String) async throws {
    // Bound each pass; any remaining work stays durable and visible in Official Messages.
    for _ in 0..<20 {
      try Task.checkCancellation()
      let queue: ModerationNotificationQueue = try await request(
        "admin/notifications?commit=\(decisionID)", privateKey: privateKey
      )
      guard !queue.notifications.isEmpty else { return }
      for notification in queue.notifications {
        try Task.checkCancellation()
        try await deliverOfficialNotification(notification, privateKey: privateKey)
      }
    }
  }

  private func response(_ request: URLRequest) async throws -> Data {
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    var data = Data()
    for try await byte in bytes {
      guard data.count < 2_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
      data.append(byte)
    }
    guard (200...299).contains(http.statusCode) else {
      struct Failure: Decodable { let error: String }
      let message = (try? JSONDecoder().decode(Failure.self, from: data).error)
        ?? "Moderation is temporarily unavailable. Please try again."
      throw ModerationClientError.server(http.statusCode, message)
    }
    return data
  }
}

@MainActor
final class ModerationStore: ObservableObject {
  @Published private(set) var role: ModerationRole?
  @Published private(set) var publicKey: String?
  @Published private(set) var policyError: String?
  @Published private(set) var accountStatus: ModerationAccountStatus?
  @Published private var acknowledgedNotices: Set<String> = []
  let client: ModerationClient
  private let defaults: UserDefaults
  private var revision: Int64 = -1
  private var lastRefresh: Date?
  private var refreshing = false
  private let cacheKey = "moderation.signedPolicy.v1"
  private let accountStatusLoader: @MainActor (String) async throws -> ModerationAccountStatus
  private var identityGeneration = UUID()
  private var accountStatusRequest: UUID?
  private var lastAccountRefresh: Date?

  init(
    client: ModerationClient = ModerationClient(), defaults: UserDefaults = .standard,
    accountStatusLoader: (@MainActor (String) async throws -> ModerationAccountStatus)? = nil
  ) {
    self.client = client
    self.defaults = defaults
    self.accountStatusLoader = accountStatusLoader ?? { key in
      try await client.request("my-status", privateKey: key)
    }
  }

  func activate(publicKey: String?) {
    if self.publicKey != publicKey {
      identityGeneration = UUID()
      accountStatusRequest = nil
      lastAccountRefresh = nil
      accountStatus = nil
      acknowledgedNotices = Set(publicKey.flatMap {
        defaults.stringArray(forKey: noticeStorageKey(publicKey: $0))
      } ?? [])
    }
    self.publicKey = publicKey
    role = nil
  }

  var accountNotice: ModerationAccountNotice? {
    guard let status = accountStatus else { return nil }
    let pending = status.restrictions.filter { !acknowledgedNotices.contains($0.notificationID) }
    guard let restriction = pending.first(where: { $0.targetType == "pubkey" }) ?? pending.first else { return nil }
    return ModerationAccountNotice(
      restriction: restriction,
      hasOpenAppeal: status.appeals.contains { $0.reportId == restriction.reportId && $0.status == "open" }
    )
  }

  func acknowledgeNotice(_ id: String) {
    guard let publicKey, let restrictions = accountStatus?.restrictions,
      let restriction = restrictions.first(where: { $0.notificationID == id }) else { return }
    acknowledgedNotices.formUnion(restrictions.filter { $0.reportId == restriction.reportId }.map(\.notificationID))
    defaults.set(Array(acknowledgedNotices), forKey: noticeStorageKey(publicKey: publicKey))
  }

  func refreshAccountStatus(publicKey identity: String?, privateKey: String?, force: Bool = false) async {
    guard !Task.isCancelled, let identity, identity == publicKey, let privateKey,
      privkey_to_pubkey(privkey: privateKey) == identity,
      client.configuration.isConfigured,
      force || (accountStatusRequest == nil && lastAccountRefresh.map { Date().timeIntervalSince($0) >= 300 } != false)
    else { return }
    let generation = identityGeneration
    let request = UUID()
    accountStatusRequest = request
    defer { if accountStatusRequest == request { accountStatusRequest = nil } }
    do {
      let status = try await accountStatusLoader(privateKey)
      guard !Task.isCancelled, identityGeneration == generation, publicKey == identity,
        accountStatusRequest == request else { return }
      if accountStatus != status { accountStatus = status }
      let activeIDs = Set(status.restrictions.map(\.notificationID))
      let retained = acknowledgedNotices.intersection(activeIDs)
      if retained != acknowledgedNotices {
        acknowledgedNotices = retained
        defaults.set(Array(retained), forKey: noticeStorageKey(publicKey: identity))
      }
      lastAccountRefresh = Date()
    } catch {
      guard !Task.isCancelled, identityGeneration == generation, accountStatusRequest == request else { return }
      // Keep this identity's last known status on transient network failures.
      lastAccountRefresh = Date()
    }
  }

  private func noticeStorageKey(publicKey: String) -> String {
    "moderation.acknowledgedNotices.v1.\(publicKey)"
  }

  func refreshSession(keyManager: KeyManager) async {
    let identity = keyManager.selectedPublicKeyHex
    activate(publicKey: identity)
    guard let key = keyManager.selectedPrivateKeyHex, client.configuration.isConfigured else { return }
    do {
      let session: ModerationSession = try await client.request("session", privateKey: key)
      guard !Task.isCancelled, keyManager.selectedPublicKeyHex == identity,
        publicKey == identity, session.publicKey == identity else { return }
      role = session.role
    } catch {
      if publicKey == identity, keyManager.selectedPublicKeyHex == identity { role = nil }
    }
  }

  func restorePolicy(into safety: ContentSafetyStore) {
    guard client.configuration.isConfigured,
      let data = defaults.data(forKey: cacheKey),
      let policy = try? ModerationPolicy.verified(data, publicKey: client.configuration.policyPublicKey)
    else { return }
    revision = policy.revision
    safety.applyModerationPolicy(policy)
  }

  func refreshPolicy(into safety: ContentSafetyStore, force: Bool = false) async {
    guard client.configuration.isConfigured, !refreshing,
      force || lastRefresh.map({ Date().timeIntervalSince($0) >= 300 }) != false else { return }
    refreshing = true
    defer { refreshing = false }
    do {
      let data = try await client.policy()
      let policy = try ModerationPolicy.verified(data, publicKey: client.configuration.policyPublicKey)
      guard policy.revision >= revision else { throw ModerationClientError.invalidPolicy }
      defaults.set(data, forKey: cacheKey)
      revision = policy.revision
      safety.applyModerationPolicy(policy)
      lastRefresh = Date()
      policyError = nil
    } catch is CancellationError {
    } catch let error as URLError where error.code == .cancelled {
    } catch {
      policyError = error.localizedDescription
      lastRefresh = Date()
    }
  }
}
