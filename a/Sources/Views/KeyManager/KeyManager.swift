// a

import Combine
import Foundation
import KeychainSwift
/// Keychain Swift Library for safe key storage
import Security
import SwiftUI

// MARK: - Key Manager Module

/// Account actions protected by the authentication settings. Most sign with
/// the selected private key; others unlock protected screens.
enum SigningAction: String, CaseIterable, Identifiable {
  case like
  case repost
  case newPost
  case deletePost
  case reply
  case openMessages
  case newMessage
  case follow
  case editProfile
  case pollVote
  case publicReport
  case bugReport
  case blockList
  case relayChanges
  case moderation

  var id: String { rawValue }

  var title: String {
    switch self {
    case .like: return "Like"
    case .repost: return "Repost"
    case .newPost: return "New Post"
    case .deletePost: return "Delete Post"
    case .reply: return "Reply"
    case .openMessages: return "Open Messages"
    case .newMessage: return "New Message"
    case .follow: return "Follow or Unfollow"
    case .editProfile: return "Edit Profile"
    case .pollVote: return "Poll Vote"
    case .publicReport: return "Public Report"
    case .bugReport: return "Report a Bug"
    case .blockList: return "Block or Unblock"
    case .relayChanges: return "Relay Changes"
    case .moderation: return "Moderation"
    }
  }

  var systemImage: String {
    switch self {
    case .like: return "heart"
    case .repost: return "arrow.2.squarepath"
    case .newPost: return "square.and.pencil"
    case .deletePost: return "trash"
    case .reply: return "bubble.left"
    case .openMessages: return "lock.shield"
    case .newMessage: return "message"
    case .follow: return "person.badge.plus"
    case .editProfile: return "person.crop.circle.badge.pencil"
    case .pollVote: return "checklist"
    case .publicReport: return "exclamationmark.bubble"
    case .bugReport: return "ladybug"
    case .blockList: return "person.crop.circle.badge.xmark"
    case .relayChanges: return "network"
    case .moderation: return "checkmark.shield"
    }
  }

  var authenticationReason: String {
    "Authenticate to \(title.lowercased()) with this account."
  }

  /// Existing installs did not authenticate routine signing actions. Keep that
  /// behavior until the owner enables protection for an action explicitly.
  var defaultRequiresAuthentication: Bool { false }
}

/// Per-account action policy. The public key is the durable identity of a
/// keypair; no private material is written to UserDefaults.
struct SigningActionPolicyStore {
  private static let keyPrefix = "signing-action-authentication.v1"
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  func requiresAuthentication(for action: SigningAction, publicKey: String) -> Bool {
    let key = storageKey(for: action, publicKey: publicKey)
    guard defaults.object(forKey: key) != nil else {
      return action.defaultRequiresAuthentication
    }
    return defaults.bool(forKey: key)
  }

  func setRequiresAuthentication(
    _ requiresAuthentication: Bool,
    for action: SigningAction,
    publicKey: String
  ) {
    defaults.set(
      requiresAuthentication,
      forKey: storageKey(for: action, publicKey: publicKey)
    )
  }

  private func storageKey(for action: SigningAction, publicKey: String) -> String {
    "\(Self.keyPrefix).\(publicKey.lowercased()).\(action.rawValue)"
  }
}

/// Per-account network privacy preferences. These authorize device access,
/// not a Nostr signature, so they remain separate from `SigningAction`.
struct RelayReadPrivacyPolicyStore {
  private static let keyPrefix = "relay-read-privacy.v1"
  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  func requiresAuthentication(publicKey: String) -> Bool {
    defaults.bool(forKey: storageKey(publicKey: publicKey))
  }

  func setRequiresAuthentication(_ value: Bool, publicKey: String) {
    defaults.set(value, forKey: storageKey(publicKey: publicKey))
  }

  private func storageKey(publicKey: String) -> String {
    "\(Self.keyPrefix).\(publicKey.lowercased()).external-relay-read"
  }
}

/// Persistent storage for stored keys. Every write reports whether it was
/// persisted: a build without a keychain entitlement (for example a Mac
/// Catalyst build signed without a provisioning profile) refuses every write,
/// and the key list must not pretend otherwise.
protocol SecureKeyStore: AnyObject {
  var allKeys: [String] { get }
  func get(_ key: String) -> String?
  func set(_ value: String, forKey key: String) -> Bool
  /// True when no item remains for `key`, including when none existed.
  func delete(_ key: String) -> Bool
}

/// The app's Keychain, through KeychainSwift.
final class KeychainSecureKeyStore: SecureKeyStore {
  private let keychain = KeychainSwift()

  var allKeys: [String] { keychain.allKeys }

  func get(_ key: String) -> String? {
    keychain.get(key)
  }

  func set(_ value: String, forKey key: String) -> Bool {
    let didSet = keychain.set(value, forKey: key)
    if !didSet { logFailure("set") }
    return didSet
  }

  func delete(_ key: String) -> Bool {
    if keychain.delete(key) || keychain.lastResultCode == errSecItemNotFound {
      return true
    }
    logFailure("delete")
    return false
  }

  private func logFailure(_ operation: String) {
    #if DEBUG
      print("[KeyManager] keychain-\(operation)-failed status=\(keychain.lastResultCode)")
    #endif
  }
}

class KeyManager: ObservableObject {

  private struct AuthorizedActionAccess: Hashable {
    let action: SigningAction
    let publicKey: String
    let scope: UUID?
  }

  private static let storedKeysIndexKey = "keys"
  private static let selectedKeychainKey = "selectedKey"

  /// Data structure for key in keychain
  let objectWillChange = ObservableObjectPublisher()

  private(set) var storedKeys: [String] = []
  private(set) var selectedKey: String = ""
  private(set) var pendingKeypair: Keypair = generate_new_keypair()
  private var cachedSelectedPrivateKeyHex: String?
  private(set) var selectedPublicKeyHex: String?

  private let keychain: SecureKeyStore
  private let signingActionPolicyStore: SigningActionPolicyStore
  private let relayReadPrivacyPolicyStore: RelayReadPrivacyPolicyStore
  private var authorizedActionAccesses: Set<AuthorizedActionAccess> = []
  private var pendingActionAccesses: [SigningAction: UUID] = [:]

  init(
    keychain: SecureKeyStore = KeychainSecureKeyStore(),
    signingActionPolicyStore: SigningActionPolicyStore = SigningActionPolicyStore(),
    relayReadPrivacyPolicyStore: RelayReadPrivacyPolicyStore = RelayReadPrivacyPolicyStore()
  ) {
    self.keychain = keychain
    self.signingActionPolicyStore = signingActionPolicyStore
    self.relayReadPrivacyPolicyStore = relayReadPrivacyPolicyStore
    loadKeys()
  }

  /// Check if a String is a valid bech 32 encoded key
  func isValidBech32EncodedKey(_ key: String) -> Bool {
    normalizedKey(key) != nil
  }

  /// Delete every stored key from the keychain and the list. Returns false
  /// when the keychain refuses any change: the keys it kept stay listed, and
  /// if the index cannot follow, nothing changes at all.
  @discardableResult
  func deleteAllKeys() -> Bool {
    let previousSelectedKey = selectedKey
    let keys = storedKeys
    let remainingKeys = keys.filter { !keychain.delete($0) }
    let deletedKeys = keys.filter { !remainingKeys.contains($0) }

    /// The index holds every stored key too, so it must drop the deleted ones.
    /// If it cannot, restore their items so the index and the items agree.
    let indexUpdated = remainingKeys.isEmpty
      ? keychain.delete(Self.storedKeysIndexKey)
      : persistStoredKeysIndex(remainingKeys)
    guard indexUpdated else {
      for key in deletedKeys {
        _ = keychain.set(key, forKey: key)
      }
      return false
    }

    let updatedSelectedKey = remainingKeys.contains(selectedKey) ? selectedKey : remainingKeys.first ?? ""
    /// The selection is a preference: `loadKeys` falls back to the first key.
    if updatedSelectedKey.isEmpty {
      _ = keychain.delete(Self.selectedKeychainKey)
    } else {
      _ = keychain.set(updatedSelectedKey, forKey: Self.selectedKeychainKey)
    }

    objectWillChange.send()
    storedKeys = remainingKeys
    if remainingKeys.isEmpty {
      pendingKeypair = generate_new_keypair()
    }
    setSelectedKey(updatedSelectedKey)
    logStateChange(action: "delete-all", previousSelectedKey: previousSelectedKey)
    return remainingKeys.isEmpty
  }

  /// Delete a key from the keychain and the storedKeys published object array.
  /// Returns false, and keeps the key listed, when the keychain refuses the
  /// change.
  @discardableResult
  func deleteKey(_ key: String) -> Bool {
    guard storedKeys.contains(key) else { return true }
    let previousSelectedKey = selectedKey
    let updatedKeys = storedKeys.filter { $0 != key }
    let updatedSelectedKey = selectedKey == key ? updatedKeys.first ?? "" : selectedKey

    /// Remove the key's own item first: while it fails, nothing has changed.
    guard keychain.delete(key) else { return false }
    /// The index holds every stored key, so it must drop this one too. If it
    /// cannot, restore the item so the index and the items stay consistent.
    guard persistStoredKeysIndex(updatedKeys) else {
      _ = keychain.set(key, forKey: key)
      return false
    }

    /// The selection is a preference: `loadKeys` falls back to the first key.
    if updatedSelectedKey.isEmpty {
      _ = keychain.delete(Self.selectedKeychainKey)
    } else {
      _ = keychain.set(updatedSelectedKey, forKey: Self.selectedKeychainKey)
    }

    objectWillChange.send()
    storedKeys = updatedKeys
    if updatedKeys.isEmpty {
      pendingKeypair = generate_new_keypair()
    }
    setSelectedKey(updatedSelectedKey)
    logStateChange(action: "delete", previousSelectedKey: previousSelectedKey)
    return true
  }

  /// Load stored keys
  func loadKeys() {
    let previousSelectedKey = selectedKey
    let loadedKeys: [String]
    if let serializedKeys = keychain.get(Self.storedKeysIndexKey), !serializedKeys.isEmpty {
      loadedKeys = serializedKeys
        .split(separator: ",")
        .map(String.init)
        .filter { normalizedKey($0) != nil }
    } else {
      loadedKeys = keychain.allKeys
        .filter { $0 != Self.storedKeysIndexKey && $0 != Self.selectedKeychainKey }
        .filter { normalizedKey($0) != nil }
    }

    _ = persistStoredKeysIndex(loadedKeys)

    let loadedSelectedKey: String
    if let selectedKey = keychain.get(Self.selectedKeychainKey),
      loadedKeys.contains(selectedKey)
    {
      loadedSelectedKey = selectedKey
    } else {
      loadedSelectedKey = loadedKeys.first ?? ""
      if loadedSelectedKey.isEmpty {
        _ = keychain.delete(Self.selectedKeychainKey)
      } else {
        _ = keychain.set(loadedSelectedKey, forKey: Self.selectedKeychainKey)
      }
    }

    guard storedKeys != loadedKeys || selectedKey != loadedSelectedKey else {
      logStateChange(action: "load-no-change", previousSelectedKey: previousSelectedKey)
      return
    }

    objectWillChange.send()
    storedKeys = loadedKeys
    setSelectedKey(loadedSelectedKey)
    logStateChange(action: "load", previousSelectedKey: previousSelectedKey)
  }

  /// Store a key in the keychain and select it. Returns false, and changes
  /// nothing, when the keychain refuses the key or the index; the key is never
  /// listed only in memory, where the next `loadKeys` would drop it.
  @discardableResult
  func saveKey(_ key: String) -> Bool {
    /// Delete empty spaces, and lowercase the string
    guard let newKey = normalizedKey(key) else {
      print("Invalid key")
      return false
    }

    let previousSelectedKey = selectedKey
    var updatedKeys = storedKeys
    let isNewKey = !updatedKeys.contains(newKey)

    if isNewKey {
      updatedKeys.append(newKey)
      /// Saves the new key as a value under its own keychain key
      guard keychain.set(newKey, forKey: newKey) else { return false }
    }

    guard persistStoredKeysIndex(updatedKeys) else {
      if isNewKey { _ = keychain.delete(newKey) }
      return false
    }
    /// The selection is a preference: `loadKeys` falls back to the first key.
    _ = keychain.set(newKey, forKey: Self.selectedKeychainKey)

    objectWillChange.send()
    storedKeys = updatedKeys
    setSelectedKey(newKey)
    logStateChange(action: "save", previousSelectedKey: previousSelectedKey)
    return true
  }

  func selectKey(_ key: String) {
    let previousSelectedKey = selectedKey
    guard !key.isEmpty else {
      _ = keychain.delete(Self.selectedKeychainKey)
      guard !selectedKey.isEmpty else {
        logStateChange(action: "select-empty-no-change", previousSelectedKey: previousSelectedKey)
        return
      }
      objectWillChange.send()
      setSelectedKey("")
      logStateChange(action: "select-empty", previousSelectedKey: previousSelectedKey)
      return
    }

    guard storedKeys.contains(key) else { return }
    guard selectedKey != key else {
      logStateChange(action: "select-no-change", previousSelectedKey: previousSelectedKey)
      return
    }
    _ = keychain.set(key, forKey: Self.selectedKeychainKey)
    objectWillChange.send()
    setSelectedKey(key)
    logStateChange(action: "select", previousSelectedKey: previousSelectedKey)
  }

  func normalizedKey(_ key: String) -> String? {
    let normalized = key
      .components(separatedBy: .whitespacesAndNewlines)
      .joined()
      .lowercased()
    guard normalized.count == 63, let decoded = decode_bech32_key(normalized) else {
      return nil
    }

    if case .sec(let privKeyHex) = decoded,
      privkey_to_pubkey(privkey: privKeyHex) == nil
    {
      return nil
    }

    return normalized
  }

  func isStored(_ key: String) -> Bool {
    guard let normalized = normalizedKey(key) else { return false }
    return storedKeys.contains(normalized)
  }

  func privateKeyHex(for key: String) -> String? {
    guard let normalized = normalizedKey(key),
      let decoded = decode_bech32_key(normalized)
    else {
      return nil
    }

    if case .sec(let privateKeyHex) = decoded {
      return privateKeyHex
    }

    return nil
  }

  var selectedPrivateKeyHex: String? {
    cachedSelectedPrivateKeyHex
  }

  var canSignWithSelectedIdentity: Bool {
    cachedSelectedPrivateKeyHex != nil && selectedPublicKeyHex != nil
  }

  func requiresAuthentication(for action: SigningAction) -> Bool {
    guard canSignWithSelectedIdentity, let selectedPublicKeyHex else { return false }
    return signingActionPolicyStore.requiresAuthentication(
      for: action,
      publicKey: selectedPublicKeyHex
    )
  }

  func setRequiresAuthentication(_ value: Bool, for action: SigningAction) {
    guard canSignWithSelectedIdentity, let selectedPublicKeyHex else { return }
    objectWillChange.send()
    pendingActionAccesses.removeValue(forKey: action)
    authorizedActionAccesses = Set(
      authorizedActionAccesses.filter { $0.action != action }
    )
    signingActionPolicyStore.setRequiresAuthentication(
      value,
      for: action,
      publicKey: selectedPublicKeyHex
    )
  }

  var requiresAuthenticationForExternalRelayReads: Bool {
    guard let selectedPublicKeyHex else { return false }
    return relayReadPrivacyPolicyStore.requiresAuthentication(publicKey: selectedPublicKeyHex)
  }

  func setRequiresAuthenticationForExternalRelayReads(_ value: Bool) {
    guard let selectedPublicKeyHex else { return }
    objectWillChange.send()
    relayReadPrivacyPolicyStore.setRequiresAuthentication(
      value,
      publicKey: selectedPublicKeyHex
    )
  }

  /// Authorizes one user-initiated lookup outside the selected account's
  /// configured relays. No private key is accessed or used.
  @MainActor
  func authorizeExternalRelayRead() async -> Bool {
    guard let publicKeyHex = selectedPublicKeyHex else { return false }
    guard requiresAuthenticationForExternalRelayReads else { return true }
    guard KeyAccessAuthenticator.isAvailable else {
      EfimerousManager.shared.showMessage("Set a device passcode to authenticate this relay lookup")
      return false
    }

    let didAuthenticate = await KeyAccessAuthenticator.authenticate(
      reason: "Contact a relay outside this account's configured relays."
    )
    guard didAuthenticate else {
      EfimerousManager.shared.showMessage("Authentication canceled")
      return false
    }
    guard selectedPublicKeyHex == publicKeyHex else {
      EfimerousManager.shared.showMessage("The selected account changed")
      return false
    }
    return true
  }

  func hasAuthorizedAccess(for action: SigningAction, scope: UUID? = nil) -> Bool {
    guard requiresAuthentication(for: action) else { return true }
    guard let selectedPublicKeyHex else { return false }
    return authorizedActionAccesses.contains(
      AuthorizedActionAccess(action: action, publicKey: selectedPublicKeyHex, scope: scope)
    )
  }

  /// Unlocks a protected editor for the selected account. The transient grant
  /// is invalidated when the account changes or the caller clears it after the
  /// app backgrounds. Signature boundaries may reuse the same grant so an
  /// editor does not prompt once on entry and again on save.
  @MainActor
  func authorizeAccess(for action: SigningAction, scope: UUID? = nil) async -> Bool {
    guard let privateKeyHex = selectedPrivateKeyHex,
      let publicKeyHex = selectedPublicKeyHex
    else {
      return false
    }

    guard requiresAuthentication(for: action) else { return true }

    let access = AuthorizedActionAccess(action: action, publicKey: publicKeyHex, scope: scope)
    guard !authorizedActionAccesses.contains(access) else { return true }
    let requestID = UUID()
    pendingActionAccesses[action] = requestID
    let authenticated = await authenticate(
      for: action,
      privateKeyHex: privateKeyHex,
      publicKeyHex: publicKeyHex
    )
    guard pendingActionAccesses[action] == requestID else { return false }
    pendingActionAccesses.removeValue(forKey: action)
    guard authenticated else { return false }

    authorizedActionAccesses = Set(authorizedActionAccesses.filter { $0.action != action })
    authorizedActionAccesses.insert(access)
    objectWillChange.send()
    return true
  }

  @MainActor
  func clearAuthorizedAccess(for action: SigningAction) {
    pendingActionAccesses.removeValue(forKey: action)
    let previousCount = authorizedActionAccesses.count
    authorizedActionAccesses = Set(
      authorizedActionAccesses.filter { $0.action != action }
    )
    if authorizedActionAccesses.count != previousCount {
      objectWillChange.send()
    }
  }

  /// Returns the selected private key only after the account's policy for this
  /// action has been satisfied. The identity is checked again after awaiting
  /// authentication so a key switch can never authorize the next account.
  @MainActor
  func authorizedPrivateKey(for action: SigningAction) async -> String? {
    guard let privateKeyHex = selectedPrivateKeyHex,
      let publicKeyHex = selectedPublicKeyHex
    else {
      return nil
    }

    guard requiresAuthentication(for: action) else { return privateKeyHex }
    if hasAuthorizedAccess(for: action) { return privateKeyHex }
    guard await authenticate(
      for: action,
      privateKeyHex: privateKeyHex,
      publicKeyHex: publicKeyHex
    ) else { return nil }
    return privateKeyHex
  }

  @MainActor
  private func authenticate(
    for action: SigningAction,
    privateKeyHex: String,
    publicKeyHex: String
  ) async -> Bool {
    guard KeyAccessAuthenticator.isAvailable else {
      EfimerousManager.shared.showMessage("Set a device passcode to authenticate this action")
      return false
    }

    let didAuthenticate = await KeyAccessAuthenticator.authenticate(
      reason: action.authenticationReason
    )
    guard didAuthenticate else {
      EfimerousManager.shared.showMessage("Authentication canceled")
      return false
    }

    guard selectedPublicKeyHex == publicKeyHex,
      selectedPrivateKeyHex == privateKeyHex
    else {
      EfimerousManager.shared.showMessage("The selected account changed")
      return false
    }
    return true
  }

  /// The active identity is known by its public key only: it can read, not sign.
  var isReadOnlyIdentity: Bool {
    selectedPublicKeyHex != nil && cachedSelectedPrivateKeyHex == nil
  }

  static let readOnlyMessage = "This account is read-only. To interact, add its private key in Keys."

  /// What the key sheet offers when the person opens it: a read-only identity
  /// adds its own private key; only a device without any identity creates a
  /// new key pair.
  var keyCreationModeForSigning: KeyCreationMode {
    isReadOnlyIdentity ? .importExisting : .generate
  }

  /// An action needs to sign and there is no private key. A read-only identity
  /// is told so in a passing message instead of being sent to create another
  /// key pair; without any identity, `presentKeySheet` offers to create one.
  /// Buttons that explicitly add a key open the sheet directly.
  func requestSigningKey(presentKeySheet: () -> Void) {
    if isReadOnlyIdentity {
      EfimerousManager.shared.showMessage(Self.readOnlyMessage)
    } else {
      presentKeySheet()
    }
  }

  /// The public key of every key stored on this device.
  var storedPublicKeyHexes: [String] {
    storedKeys.compactMap { publicKeyHex(for: $0) }
  }

  func publicKeyHex(for key: String) -> String? {
    if key == selectedKey {
      return selectedPublicKeyHex
    }
    return PublicKeyIdentity.publicKeyHex(from: key)
  }

  private func setSelectedKey(_ key: String) {
    authorizedActionAccesses.removeAll()
    pendingActionAccesses.removeAll()
    selectedKey = key

    guard let decoded = decode_bech32_key(key) else {
      cachedSelectedPrivateKeyHex = nil
      selectedPublicKeyHex = nil
      return
    }

    switch decoded {
    case .pub(let publicKeyHex):
      cachedSelectedPrivateKeyHex = nil
      selectedPublicKeyHex = publicKeyHex
    case .sec(let privateKeyHex):
      cachedSelectedPrivateKeyHex = privateKeyHex
      selectedPublicKeyHex = privkey_to_pubkey(privkey: privateKeyHex)
    }
  }

  func regeneratePendingKeypair() {
    objectWillChange.send()
    pendingKeypair = generate_new_keypair()
    #if DEBUG
      print("[KeyManager] action=rotate-pending-key")
    #endif
  }

  var pendingPublicKey: String {
    pendingKeypair.pubkey_bech32
  }

  func publicKey(for key: String) -> String? {
    guard let publicKeyHex = publicKeyHex(for: key) else { return nil }
    return bech32_pubkey(publicKeyHex) ?? publicKeyHex
  }

  func keyKindDescription(for key: String) -> String {
    guard let normalized = normalizedKey(key),
      let decoded = decode_bech32_key(normalized)
    else {
      return "Invalid key"
    }

    switch decoded {
    case .pub:
      return "Public Key"
    case .sec:
      return "Private Key"
    }
  }

  /// What a stored key lets the person do, for lists that already show a name
  /// next to it: a private key signs, a public key only reads.
  func keyAccessDescription(for key: String) -> String {
    guard let normalized = normalizedKey(key),
      let decoded = decode_bech32_key(normalized)
    else {
      return "Invalid key"
    }

    switch decoded {
    case .pub:
      return "Read-only"
    case .sec:
      return "Private Key"
    }
  }

  private func persistStoredKeysIndex(_ keys: [String]) -> Bool {
    keychain.set(keys.joined(separator: ","), forKey: Self.storedKeysIndexKey)
  }

  private func logStateChange(action: String, previousSelectedKey: String) {
    #if DEBUG
      print(
        "[KeyManager] action=\(action) stored=\(storedKeys.count) selection=\(selectionKind(selectedKey)) changed=\(previousSelectedKey != selectedKey)"
      )
    #endif
  }

  private func selectionKind(_ key: String) -> String {
    guard !key.isEmpty else { return "none" }
    guard let decoded = decode_bech32_key(key) else { return "invalid" }
    switch decoded {
    case .pub: return "public"
    case .sec: return "private"
    }
  }
}
