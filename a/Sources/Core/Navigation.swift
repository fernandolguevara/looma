// a

import SwiftUI

enum NostrDeepLink {
  static func route(for url: URL) -> AppNavigation.Route? {
    guard url.scheme?.lowercased() == "nostr", url.absoluteString.utf8.count <= 8192,
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.query == nil, components.fragment == nil,
      let separator = url.absoluteString.firstIndex(of: ":")
    else { return nil }

    var token = String(url.absoluteString[url.absoluteString.index(after: separator)...])
    if token.hasPrefix("//") { token = String(token.dropFirst(2)) }
    guard let decoded = try? NIP19Codec.decode(token) else { return nil }

    switch decoded.entity {
    case .publicKey:
      return .profile(publicKey: hex_encode(decoded.data))
    case .profile:
      let bytes = Array(decoded.data)
      var index = 0
      var publicKey: String?
      while index < bytes.count {
        guard index + 2 <= bytes.count else { return nil }
        let type = bytes[index]
        let length = Int(bytes[index + 1])
        let start = index + 2
        guard start + length <= bytes.count else { return nil }
        if type == 0 {
          guard length == 32, publicKey == nil else { return nil }
          publicKey = hex_encode(Data(bytes[start..<(start + length)]))
        }
        index = start + length
      }
      return publicKey.map { .profile(publicKey: $0) }
    case .note, .event:
      return NostrEventReference(rawValue: "nostr:\(token)").map { .event(reference: $0) }
    default:
      return nil
    }
  }
}

enum PrimaryTab: String, CaseIterable, Hashable {
  case home
  case notifications
  case messages
  case profile
  case search
}

final class AppNavigation: ObservableObject {

  enum Route: Hashable {
    case profile(publicKey: String)
    case following(publicKey: String)
    case followers(publicKey: String)
    /// The Circle of Trust ranking saved for one account.
    case trustedAccounts(owner: String)
    case qr(publicKey: String)
    case editProfile(publicKey: String)
    case chat(publicKey: String)
    case event(reference: NostrEventReference)
    case thread(target: ThreadTarget)
    /// The reader of a NIP-23 article: its newest edition or one fixed edition.
    case article(ArticleReaderTarget)
    /// Every post an account has pinned (kind 10001).
    case pinnedPosts(publicKey: String)
    /// The feed of posts carrying one hashtag, like My Verse but for the tag.
    case hashtag(hashtag: String)
    case messages
    case newChat
    case notifications
    case keyManager
    case addKey(mode: KeyCreationMode)
    case keyDetail(key: String)
    case relays
    case relayDetail(relayID: String)
    case settings
    case accountSettings
    case signingActionSettings
    case mediaUpload
    case diagnostics
    case search
    /// The Search reel of `source`, starting at one video note.
    case videoReel(source: VideoFeedSource, startEventID: String)
    case safety
    case moderation
    case moderationCase(id: String)
    case bugReport(postID: String?)
    case bugReports
    case bugReportDetail(id: String)
    case officialRecommendedRelays
    case moderationTeam
    case moderationAppeals
    case moderationAccount
    case moderationAppeal(reportID: String)
    case safetyReport(target: ModerationReportTarget, threadTarget: ThreadTarget? = nil)
    case aboutAndLegal
    case legal(document: AppLegalDocument)

    var isMessagingDestination: Bool {
      switch self {
      case .messages, .newChat, .chat: return true
      default: return false
      }
    }
  }

  private(set) var messagingAccessScope = UUID()
  /// Set when this stack hosts a profile view at its root (the Profile tab) so
  /// tapping the same person inside their own posts stays a no-op.
  var rootProfilePublicKey: String?

  @Published var path: [Route] = [] {
    didSet {
      if oldValue.contains(where: \.isMessagingDestination), !path.contains(where: \.isMessagingDestination) {
        messagingAccessScope = UUID()
      }
      #if DEBUG
        print(
          "[Navigation] path \(Self.debugPath(oldValue)) -> \(Self.debugPath(path))"
        )
      #endif
    }
  }

  var isAtRoot: Bool {
    path.isEmpty
  }

  /// True when the screen on top is this person's profile, where a link to
  /// that same profile would lead nowhere.
  func isShowingProfile(_ publicKey: String) -> Bool {
    if path.isEmpty, let rootProfilePublicKey {
      return rootProfilePublicKey.caseInsensitiveCompare(publicKey) == .orderedSame
    }
    guard case .profile(let visiblePublicKey) = path.last else { return false }
    return visiblePublicKey.caseInsensitiveCompare(publicKey) == .orderedSame
  }

  func resetMessagingAccessScope() {
    messagingAccessScope = UUID()
  }

  func push(
    _ route: Route,
    file: StaticString = #fileID,
    line: UInt = #line
  ) {
    #if DEBUG
      print(
        "[Navigation] push route=\(route.debugName) source=\(file):\(line)"
      )
    #endif
    path.append(route)
  }

  func popToRoot(
    reason: String = "unspecified",
    file: StaticString = #fileID,
    line: UInt = #line
  ) {
    guard !path.isEmpty else { return }

    #if DEBUG
      print(
        "[Navigation] pop-to-root reason=\(reason) source=\(file):\(line) path=\(Self.debugPath(path))"
      )
    #endif
    path.removeAll()
  }

  #if DEBUG
    private static func debugPath(_ path: [Route]) -> String {
      guard !path.isEmpty else { return "root" }
      return path.map(\.debugName).joined(separator: " > ")
    }
  #endif
}

#if DEBUG
  private extension AppNavigation.Route {
    var debugName: String {
      switch self {
      case .profile: return "profile"
      case .following: return "following"
      case .followers: return "followers"
      case .trustedAccounts: return "trusted-accounts"
      case .qr: return "qr"
      case .editProfile: return "edit-profile"
      case .chat: return "chat"
      case .event: return "event"
      case .thread: return "thread"
      case .article: return "article"
      case .messages: return "messages"
      case .newChat: return "new-chat"
      case .notifications: return "notifications"
      case .keyManager: return "key-manager"
      case .addKey(let mode): return "add-key-\(mode.rawValue)"
      case .keyDetail: return "key-detail"
      case .relays: return "relays"
      case .relayDetail: return "relay-detail"
      case .settings: return "settings"
      case .accountSettings: return "account-settings"
      case .signingActionSettings: return "signing-action-settings"
      case .mediaUpload: return "media-upload"
      case .diagnostics: return "diagnostics"
      case .search: return "search"
      case .videoReel: return "video-reel"
      case .hashtag: return "hashtag"
      case .pinnedPosts: return "pinned-posts"
      case .safety: return "safety"
      case .moderation: return "moderation"
      case .moderationCase: return "moderation-case"
      case .bugReport: return "bug-report"
      case .bugReports: return "bug-reports"
      case .bugReportDetail: return "bug-report-detail"
      case .officialRecommendedRelays: return "official-recommended-relays"
      case .moderationTeam: return "moderation-team"
      case .moderationAppeals: return "moderation-appeals"
      case .moderationAccount: return "moderation-account"
      case .moderationAppeal: return "moderation-appeal"
      case .safetyReport: return "safety-report"
      case .aboutAndLegal: return "about-and-legal"
      case .legal: return "legal"
      }
    }
  }
#endif
