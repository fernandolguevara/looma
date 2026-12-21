import Foundation
import NostrKit
import SwiftUI

enum ContentPresentationDecision: Equatable, Sendable {
  case display
  case sensitiveUnavailable
}

// These are composer presets for NIP-36's free-text reason, not a Nostr taxonomy.
enum ComposerContentWarning: String, CaseIterable, Identifiable, Sendable {
  case none = "No content warning"
  case spoilers = "Spoilers"
  case strongLanguage = "Strong language"
  case nonGraphicViolence = "Non-graphic violence"
  case distressingThemes = "Distressing themes"
  case nudity = "Nudity or explicit sexual content"
  case graphicViolence = "Graphic violence or gore"

  var id: String { rawValue }
  var isSensitive: Bool { self != .none }
  var reason: String { isSensitive ? rawValue : "" }
  var isPublishable: Bool { self != .nudity && self != .graphicViolence }

  var publicationError: String? {
    isPublishable ? nil : "Nudity, explicit sexual content, and graphic violence cannot be posted in a. A content warning does not make this content permitted."
  }
}

enum ContentSafetyPolicy {
  private static func isGeneralWarning(_ reason: String) -> Bool {
    let normalizedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return ComposerContentWarning.allCases.contains {
      $0.isSensitive && $0.isPublishable && $0.reason.lowercased() == normalizedReason
    }
  }

  static func contentWarning(from tags: [NostrTag]) -> (isSensitive: Bool, reason: String) {
    let hashtags = tags.filter { $0.id.lowercased() == "t" }.compactMap { $0.values.first }
    if hasSensitiveHashtag(hashtags) { return (true, "NSFW") }
    let reasons = tags.filter { $0.id.lowercased() == "content-warning" }.map {
      ($0.values.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let first = reasons.first else { return (false, "") }
    // Cached summaries retain one reason: never discard a more restrictive warning.
    return (true, reasons.first(where: { !isGeneralWarning($0) }) ?? first)
  }

  static func hasSensitiveHashtag(_ hashtags: [String]) -> Bool {
    hashtags.contains {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
        .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        .lowercased() == "nsfw"
    }
  }

  static func presentationDecision(
    isSensitive: Bool,
    reason: String = "",
    hashtags: [String] = [],
    tags: [NostrTag] = [],
    hideGeneralWarnings: Bool = true
  ) -> ContentPresentationDecision {
    let taggedHashtags = tags.filter { $0.id.lowercased() == "t" }.compactMap { $0.values.first }
    guard !hasSensitiveHashtag(hashtags + taggedHashtags) else { return .sensitiveUnavailable }
    let warningTags = tags.filter { $0.id.lowercased() == "content-warning" }
    guard isSensitive || !warningTags.isEmpty else { return .display }
    let reasons = warningTags.isEmpty ? [reason] : warningTags.map { $0.values.first ?? "" }
    let onlyGeneralWarnings = reasons.allSatisfy(isGeneralWarning)
    return !hideGeneralWarnings && onlyGeneralWarnings ? .display : .sensitiveUnavailable
  }

  static func allowsAttachmentDownload(
    isSensitive: Bool,
    reason: String = "",
    hashtags: [String] = [],
    tags: [NostrTag] = [],
    hideGeneralWarnings: Bool = true
  ) -> Bool {
    presentationDecision(
      isSensitive: isSensitive, reason: reason, hashtags: hashtags, tags: tags,
      hideGeneralWarnings: hideGeneralWarnings
    ) == .display
  }
}

enum AppSafetyContact {
  static let email = "global@logicomnipresence.com"

  static var emailURL: URL? {
    var components = URLComponents()
    components.scheme = "mailto"
    components.path = email
    return components.url
  }

  static func reportURL(target: ModerationReportTarget? = nil) -> URL? {
    var components = URLComponents()
    components.scheme = "mailto"
    components.path = email
    var body = "Reason and context:\n\n"
    switch target {
    case .event(let id, let authorPublicKey):
      body += "Event ID: \(id)\nAuthor public key: \(authorPublicKey)\n"
    case .profile(let publicKey):
      body += "Public key: \(publicKey)\n"
    case nil:
      body += "Event ID or public key:\n"
    }
    components.queryItems = [
      URLQueryItem(name: "subject", value: "a safety report"),
      URLQueryItem(name: "body", value: body),
    ]
    return components.url
  }
}

struct ContentSafetySnapshot: Codable, Equatable, Sendable {
  var blockedPublicKeys: Set<String> = []
  var hiddenEventIDs: Set<String> = []
}

enum AppPublicationError: LocalizedError {
  case accountRestricted
  case notSafetyEvent

  var errorDescription: String? {
    switch self {
    case .accountRestricted:
      return "This identity is restricted in a and cannot publish or send messages. You can appeal in Settings > Safety & Appeals."
    case .notSafetyEvent:
      return "Only safety reports and mute lists can use the safety publication channel."
    }
  }
}

@MainActor
final class ContentSafetyStore: ObservableObject {
  static let guestScopeID = "guest"

  @Published private(set) var activeScopeID: String
  @Published private(set) var blockedPublicKeys: Set<String>
  @Published private(set) var hiddenEventIDs: Set<String>
  @Published private(set) var moderatedPublicKeys: Set<String> = []
  @Published private(set) var moderatedEventIDs: Set<String> = []

  private let defaults: UserDefaults
  private let storageKey: String

  init(
    defaults: UserDefaults = .standard,
    storageKey: String = "contentSafety.scopes.v1"
  ) {
    self.defaults = defaults
    self.storageKey = storageKey
    self.activeScopeID = Self.guestScopeID

    let snapshot = Self.loadScopes(from: defaults, storageKey: storageKey)[Self.guestScopeID]
      ?? ContentSafetySnapshot()
    self.blockedPublicKeys = snapshot.blockedPublicKeys
    self.hiddenEventIDs = snapshot.hiddenEventIDs
  }

  var snapshot: ContentSafetySnapshot {
    ContentSafetySnapshot(
      blockedPublicKeys: blockedPublicKeys,
      hiddenEventIDs: hiddenEventIDs
    )
  }

  func activate(ownerPublicKey: String?) {
    let scopeID = Self.normalized(ownerPublicKey) ?? Self.guestScopeID
    guard scopeID != activeScopeID else { return }

    let snapshot = loadScopes()[scopeID] ?? ContentSafetySnapshot()
    activeScopeID = scopeID
    blockedPublicKeys = snapshot.blockedPublicKeys
    hiddenEventIDs = snapshot.hiddenEventIDs
  }

  func isBlocked(_ publicKey: String) -> Bool {
    guard let publicKey = Self.normalized(publicKey) else { return false }
    return blockedPublicKeys.contains(publicKey) || moderatedPublicKeys.contains(publicKey)
  }

  func canPublish(as publicKey: String?) -> Bool {
    guard let publicKey = Self.normalized(publicKey) else { return false }
    return !moderatedPublicKeys.contains(publicKey)
  }

  func requirePublication(as publicKey: String) throws {
    guard canPublish(as: publicKey) else { throw AppPublicationError.accountRestricted }
  }

  func isEventHidden(_ eventID: String) -> Bool {
    guard let eventID = Self.normalized(eventID) else { return false }
    return hiddenEventIDs.contains(eventID) || moderatedEventIDs.contains(eventID)
  }

  func applyModerationPolicy(_ policy: ModerationPolicy) {
    let publicKeys = Set(policy.blockedPublicKeys)
    let eventIDs = Set(policy.hiddenEventIDs)
    if moderatedPublicKeys != publicKeys { moderatedPublicKeys = publicKeys }
    if moderatedEventIDs != eventIDs { moderatedEventIDs = eventIDs }
  }

  func shouldHide(
    eventID: String,
    authorPublicKey: String,
    actorPublicKey: String? = nil
  ) -> Bool {
    isEventHidden(eventID)
      || isBlocked(authorPublicKey)
      || actorPublicKey.map { isBlocked($0) } == true
  }

  func shouldHide(feedItem item: FeedItem) -> Bool {
    NIP40.hasExpired(item.expiresAt)
      || shouldHide(eventID: item.eventId, authorPublicKey: item.pubkey, actorPublicKey: item.repost?.publicKey)
      || item.repost.map { isEventHidden($0.eventId) } == true
  }

  @discardableResult
  func block(_ publicKey: String) -> Bool {
    guard let publicKey = Self.normalized(publicKey) else { return false }
    let inserted = blockedPublicKeys.insert(publicKey).inserted
    if inserted { persistCurrentSnapshot() }
    return inserted
  }

  @discardableResult
  func unblock(_ publicKey: String) -> Bool {
    guard let publicKey = Self.normalized(publicKey) else { return false }
    let removed = blockedPublicKeys.remove(publicKey) != nil
    if removed { persistCurrentSnapshot() }
    return removed
  }

  @discardableResult
  func hideEvent(_ eventID: String) -> Bool {
    guard let eventID = Self.normalized(eventID) else { return false }
    let inserted = hiddenEventIDs.insert(eventID).inserted
    if inserted { persistCurrentSnapshot() }
    return inserted
  }

  @discardableResult
  func unhideEvent(_ eventID: String) -> Bool {
    guard let eventID = Self.normalized(eventID) else { return false }
    let removed = hiddenEventIDs.remove(eventID) != nil
    if removed { persistCurrentSnapshot() }
    return removed
  }

  func removeLocalData(for ownerPublicKey: String?) {
    let scopeID = Self.normalized(ownerPublicKey) ?? Self.guestScopeID
    var scopes = loadScopes()
    scopes.removeValue(forKey: scopeID)
    persist(scopes)

    guard activeScopeID == scopeID else { return }
    blockedPublicKeys = []
    hiddenEventIDs = []
  }

  func mergeBlockedPublicKeys(_ publicKeys: Set<String>) {
    let normalizedKeys = Set(publicKeys.compactMap(Self.normalized))
    let previousCount = blockedPublicKeys.count
    blockedPublicKeys.formUnion(normalizedKeys)
    if blockedPublicKeys.count != previousCount {
      persistCurrentSnapshot()
    }
  }

  private func persistCurrentSnapshot() {
    var scopes = loadScopes()
    scopes[activeScopeID] = snapshot
    persist(scopes)
  }

  private func loadScopes() -> [String: ContentSafetySnapshot] {
    Self.loadScopes(from: defaults, storageKey: storageKey)
  }

  private func persist(_ scopes: [String: ContentSafetySnapshot]) {
    guard let data = try? JSONEncoder().encode(scopes) else { return }
    defaults.set(data, forKey: storageKey)
  }

  private static func loadScopes(
    from defaults: UserDefaults,
    storageKey: String
  ) -> [String: ContentSafetySnapshot] {
    guard let data = defaults.data(forKey: storageKey),
      let scopes = try? JSONDecoder().decode(
        [String: ContentSafetySnapshot].self,
        from: data
      )
    else {
      return [:]
    }

    return scopes
  }

  private static func normalized(_ value: String?) -> String? {
    guard let value else { return nil }
    let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return normalized.isEmpty ? nil : normalized
  }
}

enum ModerationReportTarget: Hashable, Sendable {
  case event(id: String, authorPublicKey: String)
  case profile(publicKey: String)
}

enum ModerationPublicationSkipReason: Equatable, Sendable {
  case missingSigningKey
  case noActiveRelays
}

enum ModerationPublicationResult: Equatable, Sendable {
  case notAttempted(ModerationPublicationSkipReason)
  case completed(acceptedRelayCount: Int, relayCount: Int)
  case couldNotCreateEvent
  case remoteMuteListUnavailable
}

enum SafetyReportPublicationResult {
  case network(ModerationPublicationResult)
  case operatorReceived
  case operatorFailed

  func message(localAction: String) -> String {
    switch self {
    case .operatorReceived: return "\(localAction). Safety team received the report"
    case .operatorFailed: return "\(localAction). Safety delivery failed; retry from Report to a or contact support"
    case .network(let result):
      switch result {
      case .completed(let accepted, _):
        return accepted > 0 ? "\(localAction) and reported" : "\(localAction). No relay accepted the report"
      case .notAttempted(.noActiveRelays): return "\(localAction). No active relay"
      case .couldNotCreateEvent: return "\(localAction). Report could not be signed"
      case .notAttempted(.missingSigningKey), .remoteMuteListUnavailable: return "\(localAction) on this device"
      }
    }
  }
}

enum MuteListMutation: Equatable, Sendable {
  case block(String)
  case unblock(String)
  case synchronize
}

struct MuteListEvent: Identifiable, Sendable {
  struct Tag: Sendable {
    let id: String
    let values: [String]
  }

  let id: String
  let publicKey: String
  let createdAtTimestamp: Int64
  let kind: Int
  let tags: [Tag]
  let content: String

  init(event: Event) {
    id = event.id
    publicKey = event.publicKey
    createdAtTimestamp = Int64(event.createdAt.timestamp)
    kind = event.kind.integerValue
    tags = event.tags.map { Tag(id: $0.id, values: $0.otherInformation) }
    content = event.content
  }
}

enum NostrMuteRepositoryError: Error {
  case incompleteRelayResponse
}

struct NostrMuteRepository {
  func snapshot(
    ownerPublicKey: String,
    privateKeyHex: String?,
    nostrData: NostrData
  ) async throws -> Set<String> {
    let page = await nostrData.fetchMuteListEvents(ownerPublicKey: ownerPublicKey)
    guard page.completedByEOSE else {
      throw NostrMuteRepositoryError.incompleteRelayResponse
    }
    guard let latestEvent = page.events.first else { return [] }
    return try NIP51.mutedPublicKeys(from: latestEvent, privateKeyHex: privateKeyHex)
  }
}

@MainActor
struct NostrModerationService {
  func publishReport(
    target: ModerationReportTarget,
    type: NIP56.ReportType,
    note: String = "",
    privateKeyHex: String?,
    relayURLs: [URL],
    completion: @escaping (SafetyReportPublicationResult) -> Void
  ) {
    let draft = NIP56.report(target: target, type: type, note: note)
    if ModerationConfiguration.current.isConfigured, let privateKeyHex {
      let signed: PostEventContent
      do { signed = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft) }
      catch { completion(.network(.couldNotCreateEvent)); return }
      Task { @MainActor in
        let result: SafetyReportPublicationResult
        do {
          struct Submission: Encodable { let report: Event }
          let body = try JSONEncoder().encode(Submission(report: signed.event))
          let _: ModerationAcknowledgement = try await ModerationClient().request(
            "reports", privateKey: privateKeyHex, method: "POST", body: body
          )
          result = .operatorReceived
        } catch { result = .operatorFailed }
        publish(draft: draft, privateKeyHex: privateKeyHex, relayURLs: relayURLs, signedEvent: signed) { _ in
          completion(result)
        }
      }
      return
    }
    publish(
      draft: draft,
      privateKeyHex: privateKeyHex,
      relayURLs: relayURLs,
      completion: { completion(.network($0)) }
    )
  }

  func publishMuteList(
    blockedPublicKeys: Set<String>,
    privateKeyHex: String?,
    relayURLs: [URL],
    completion: @escaping (ModerationPublicationResult) -> Void
  ) {
    guard let privateKeyHex else {
      completion(.notAttempted(.missingSigningKey))
      return
    }

    let draft: NostrWriteEventDraft
    do {
      draft = try NIP51.privateMuteList(
        blockedPublicKeys: blockedPublicKeys,
        privateKeyHex: privateKeyHex
      )
    } catch {
      completion(.couldNotCreateEvent)
      return
    }

    publish(
      draft: draft,
      privateKeyHex: privateKeyHex,
      relayURLs: relayURLs,
      completion: completion
    )
  }

  func reconcileAndPublishMuteList(
    mutation: MuteListMutation,
    localBlockedPublicKeys: Set<String>,
    privateKeyHex: String?,
    nostrData: NostrData,
    relayURLs: [URL],
    completion: @escaping (ModerationPublicationResult) -> Void
  ) {
    guard let privateKeyHex else {
      completion(.notAttempted(.missingSigningKey))
      return
    }
    guard let ownerPublicKey = privkey_to_pubkey(privkey: privateKeyHex) else {
      completion(.couldNotCreateEvent)
      return
    }
    guard !uniqueRelayURLs(relayURLs).isEmpty else {
      completion(.notAttempted(.noActiveRelays))
      return
    }

    Task { @MainActor in
      do {
        var mergedPublicKeys = try await NostrMuteRepository().snapshot(
          ownerPublicKey: ownerPublicKey,
          privateKeyHex: privateKeyHex,
          nostrData: nostrData
        )
        mergedPublicKeys.formUnion(localBlockedPublicKeys)

        switch mutation {
        case .block(let publicKey):
          mergedPublicKeys.insert(publicKey.lowercased())
        case .unblock(let publicKey):
          mergedPublicKeys.remove(publicKey.lowercased())
        case .synchronize:
          break
        }

        publishMuteList(
          blockedPublicKeys: mergedPublicKeys,
          privateKeyHex: privateKeyHex,
          relayURLs: relayURLs,
          completion: completion
        )
      } catch {
        completion(.remoteMuteListUnavailable)
      }
    }
  }

  private func publish(
    draft: NostrWriteEventDraft,
    privateKeyHex: String?,
    relayURLs: [URL],
    signedEvent: PostEventContent? = nil,
    completion: @escaping (ModerationPublicationResult) -> Void
  ) {
    guard let privateKeyHex else {
      completion(.notAttempted(.missingSigningKey))
      return
    }

    let relayURLs = uniqueRelayURLs(relayURLs)
    guard !relayURLs.isEmpty else {
      completion(.notAttempted(.noActiveRelays))
      return
    }

    let event: PostEventContent
    do {
      event = try signedEvent ?? PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
    } catch {
      completion(.couldNotCreateEvent)
      return
    }

    var completedCount = 0
    var acceptedCount = 0

    for relayURL in relayURLs {
      event.sendSafetyEventToNostr(relayUrl: relayURL) { result in
        Task { @MainActor in
          completedCount += 1
          if case .success = result {
            acceptedCount += 1
          }

          guard completedCount == relayURLs.count else { return }
          completion(
            .completed(
              acceptedRelayCount: acceptedCount,
              relayCount: relayURLs.count
            )
          )
        }
      }
    }
  }

  private func uniqueRelayURLs(_ relayURLs: [URL]) -> [URL] {
    var seen = Set<String>()
    return relayURLs.filter { seen.insert($0.absoluteString).inserted }
  }
}
