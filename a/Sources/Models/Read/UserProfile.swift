// a

import Foundation
import NostrKit
import SwiftData

struct NostrProfileMetadata: Codable, Sendable {
  let name: String?
  let displayName: String?
  let about: String?
  let picture: String?
  /// NIP-24 extra metadata: a wide picture shown at the top of the profile.
  let banner: String?
  let nip05: String?
  let lud06: String?
  let lud16: String?

  enum CodingKeys: String, CodingKey {
    case name
    case displayName = "display_name"
    case about
    case picture
    case banner
    case nip05
    case lud06
    case lud16
  }

  var preferredName: String {
    let trimmedDisplayName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if !trimmedDisplayName.isEmpty { return trimmedDisplayName }
    return name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  var normalizedBanner: String {
    banner?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  var normalizedNIP05: String {
    nip05?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
  }

  var normalizedLUD06: String {
    lud06?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  }

  var normalizedLUD16: String {
    lud16?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
  }
}

@Model
class RUserProfile {
  @Attribute(.unique) var publicKey: String
  var name: String
  var about: String
  var picture: String
  /// Added after the first release, so it carries an inline default for
  /// SwiftData's lightweight migration. Empty until the next kind 0 arrives.
  var banner: String = ""
  var createdAt: Date
  var nip05: String
  var nip05VerificationStatusRaw: String
  var nip05LastCheckedAt: Date?
  var nip05VerificationURLString: String
  var lud06: String
  var lud16: String
  
  init(
    publicKey: String,
    name: String = "",
    about: String = "",
    picture: String = "",
    banner: String = "",
    createdAt: Date = Date(),
    nip05: String = "",
    nip05VerificationStatusRaw: String = NIP05VerificationStatus.unchecked.rawValue,
    nip05LastCheckedAt: Date? = nil,
    nip05VerificationURLString: String = "",
    lud06: String = "",
    lud16: String = ""
  ) {
    self.publicKey = publicKey
    self.name = name
    self.about = about
    self.picture = picture
    self.banner = banner
    self.createdAt = createdAt
    self.nip05 = nip05
    self.nip05VerificationStatusRaw = nip05VerificationStatusRaw
    self.nip05LastCheckedAt = nip05LastCheckedAt
    self.nip05VerificationURLString = nip05VerificationURLString
    self.lud06 = lud06
    self.lud16 = lud16
  }

  var hasFeedDisplayMetadata: Bool {
    name.isValidName()
      || !about.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !picture.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !nip05.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  var avatarUrl: URL? {
    let trimmedPicture = picture.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPicture.isEmpty, let url = URL(string: trimmedPicture) else {
      return nil
    }

    if url.scheme == nil && !trimmedPicture.hasPrefix("data:") {
      return nil
    }

    return url
  }

  /// The profile's banner when it is a web address. Anything else, including
  /// `data:` and file URLs, is ignored: a banner is fetched from the network.
  var bannerUrl: URL? {
    let trimmedBanner = banner.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmedBanner),
      let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http",
      url.host?.isEmpty == false
    else {
      return nil
    }
    return url
  }

  var nip05VerificationStatus: NIP05VerificationStatus {
    get {
      NIP05VerificationStatus(rawValue: nip05VerificationStatusRaw) ?? .unchecked
    }
    set {
      nip05VerificationStatusRaw = newValue.rawValue
    }
  }

  var parsedNIP05: NIP05? {
    NIP05.parse(nip05)
  }

  var verifiedNIP05: NIP05? {
    guard nip05VerificationStatus == .verified else { return nil }
    return parsedNIP05
  }

  var nip05VerificationURL: URL? {
    URL(string: nip05VerificationURLString)
  }

  var nip05DisplayIdentifier: String? {
    parsedNIP05?.displayIdentifier
  }

  func resetNIP05Verification() {
    nip05VerificationStatus = .unchecked
    nip05LastCheckedAt = nil
    nip05VerificationURLString = ""
  }

  var aboutFormatted: AttributedString? {
    if !about.isEmpty {
      return try? AttributedString(
        markdown: about,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    }
    return nil
  }
}

extension RUserProfile {

  static func create(with event: Event) -> RUserProfile? {
    do {
      let decoder = JSONDecoder()
      let eventData = try decoder.decode(
        NostrProfileMetadata.self, from: Data(event.content.utf8))
      return RUserProfile(
        publicKey: event.publicKey,
        name: eventData.preferredName,
        about: eventData.about ?? "",
        picture: eventData.picture ?? "",
        banner: eventData.normalizedBanner,
        createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
        nip05: eventData.normalizedNIP05,
        lud06: eventData.normalizedLUD06,
        lud16: eventData.normalizedLUD16
      )
    } catch {
      print(error)
      return nil
    }
  }

  /// Writes kind 0 events into the profile cache in `context`: a newer event
  /// replaces the cached metadata, the same metadata is not written again, an
  /// older event changes nothing, and a changed NIP-05 identifier is verified
  /// again. Returns how many profiles changed; the caller saves.
  static func apply(_ events: [Event], in context: ModelContext) -> Int {
    let profiles = events.compactMap(RUserProfile.create(with:))
    guard !profiles.isEmpty else { return 0 }

    let publicKeys = Set(profiles.map(\.publicKey))
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { publicKeys.contains($0.publicKey) }
    )
    var cached = Dictionary(
      ((try? context.fetch(descriptor)) ?? []).map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )
    var changedCount = 0

    for profile in profiles {
      guard let existing = cached[profile.publicKey] else {
        context.insert(profile)
        cached[profile.publicKey] = profile
        changedCount += 1
        continue
      }
      guard profile.createdAt >= existing.createdAt else { continue }
      let isSameMetadata = profile.createdAt == existing.createdAt
        && existing.name == profile.name
        && existing.about == profile.about
        && existing.picture == profile.picture
        && existing.banner == profile.banner
        && existing.lud06 == profile.lud06
        && existing.lud16 == profile.lud16
        && existing.nip05 == profile.nip05
      guard !isSameMetadata else { continue }

      existing.name = profile.name
      existing.about = profile.about
      existing.picture = profile.picture
      existing.banner = profile.banner
      existing.lud06 = profile.lud06
      existing.lud16 = profile.lud16
      if existing.nip05 != profile.nip05 {
        existing.nip05 = profile.nip05
        existing.resetNIP05Verification()
      }
      existing.createdAt = profile.createdAt
      changedCount += 1
    }
    return changedCount
  }

  static func createEmpty(withPublicKey publicKey: String) -> RUserProfile {
    return RUserProfile(publicKey: publicKey, createdAt: .distantPast)
  }

  static let preview = RUserProfile(
    publicKey: "2a765be8bf9f74e1e642856cf08370871070ae228fb14fc640990a8bf22ba8c4",
    name: "Fer",
    about: "Flawless 🥷",
    picture: "",
    createdAt: Date()
  )
}

struct UserProfileSnapshot: Hashable, Sendable {
  let publicKey: String
  let name: String
  let picture: String

  init(_ profile: RUserProfile) {
    publicKey = profile.publicKey
    name = profile.name
    picture = profile.picture
  }

  var avatarURL: URL? {
    let trimmedPicture = picture.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPicture.isEmpty, let url = URL(string: trimmedPicture) else {
      return nil
    }

    if url.scheme == nil && !trimmedPicture.hasPrefix("data:") {
      return nil
    }

    return url
  }
}

enum UserProfileSnapshotRepository {
  static func fetchAsync(
    publicKeys: Set<String>,
    modelContainer: ModelContainer
  ) async -> [String: UserProfileSnapshot] {
    await Task.detached(priority: .userInitiated) {
      fetch(publicKeys: publicKeys, modelContainer: modelContainer)
    }.value
  }

  static func fetch(
    publicKeys: Set<String>,
    modelContainer: ModelContainer
  ) -> [String: UserProfileSnapshot] {
    guard !publicKeys.isEmpty else { return [:] }

    let context = ModelContext(modelContainer)
    let descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate { publicKeys.contains($0.publicKey) }
    )
    let profiles = (try? context.fetch(descriptor)) ?? []

    return Dictionary(
      profiles.map { ($0.publicKey, UserProfileSnapshot($0)) },
      uniquingKeysWith: { first, _ in first }
    )
  }
}

struct ProfileCachePruningPlan: Equatable, Sendable {
  let emptyProfileCount: Int
  let hydratedProfileCount: Int

  var totalCount: Int {
    emptyProfileCount + hydratedProfileCount
  }
}

enum ProfileCachePolicy {
  static let emptyProfileHighWaterMark = 5_000
  static let emptyProfileTarget = 3_000
  static let totalProfileHighWaterMark = 12_000
  static let totalProfileTarget = 10_000
  static let maximumDeletionCount = 2_000

  static func pruningPlan(
    totalCount: Int,
    emptyCount: Int,
    emptyHighWaterMark: Int = emptyProfileHighWaterMark,
    emptyTarget: Int = emptyProfileTarget,
    totalHighWaterMark: Int = totalProfileHighWaterMark,
    totalTarget: Int = totalProfileTarget,
    maximumDeletionCount: Int = maximumDeletionCount
  ) -> ProfileCachePruningPlan {
    let safeTotalCount = max(0, totalCount)
    let safeEmptyCount = min(max(0, emptyCount), safeTotalCount)
    var remainingBudget = max(0, maximumDeletionCount)

    let emptyDeletionCount: Int
    if safeEmptyCount > max(0, emptyHighWaterMark) {
      emptyDeletionCount = min(
        remainingBudget,
        max(0, safeEmptyCount - max(0, emptyTarget))
      )
      remainingBudget -= emptyDeletionCount
    } else {
      emptyDeletionCount = 0
    }

    let projectedTotalCount = safeTotalCount - emptyDeletionCount
    let hydratedDeletionCount: Int
    if projectedTotalCount > max(0, totalHighWaterMark) {
      hydratedDeletionCount = min(
        remainingBudget,
        max(0, projectedTotalCount - max(0, totalTarget))
      )
    } else {
      hydratedDeletionCount = 0
    }

    return ProfileCachePruningPlan(
      emptyProfileCount: emptyDeletionCount,
      hydratedProfileCount: hydratedDeletionCount
    )
  }
}

@MainActor
final class ProfileAccessTracker {
  static let shared = ProfileAccessTracker()

  private static let defaultsKey = "profile-cache.recent-public-keys.v1"
  private static let capacity = 1_024

  private var publicKeys: [String]
  private var membership: Set<String>

  private init(defaults: UserDefaults = .standard) {
    let storedKeys = defaults.stringArray(forKey: Self.defaultsKey) ?? []
    let normalizedKeys = storedKeys.compactMap(PublicKeyIdentity.publicKeyHex(from:))
    publicKeys = Array(normalizedKeys.suffix(Self.capacity))
    membership = Set(publicKeys)
  }

  func record(_ publicKey: String) {
    guard let normalizedKey = PublicKeyIdentity.publicKeyHex(from: publicKey),
      membership.insert(normalizedKey).inserted
    else {
      return
    }

    publicKeys.append(normalizedKey)
    if publicKeys.count > Self.capacity {
      let overflowCount = publicKeys.count - Self.capacity
      let removedKeys = publicKeys.prefix(overflowCount)
      membership.subtract(removedKeys)
      publicKeys.removeFirst(overflowCount)
    }
  }

  func snapshot() -> Set<String> {
    membership
  }

  func persist(defaults: UserDefaults = .standard) {
    defaults.set(publicKeys, forKey: Self.defaultsKey)
  }
}

struct ProfileCacheMaintenanceResult: Sendable {
  let profilesBefore: Int
  let emptyProfilesBefore: Int
  let protectedProfiles: Int
  let deletedEmptyProfiles: Int
  let deletedHydratedProfiles: Int
  let errorDescription: String?

  var profilesAfter: Int {
    profilesBefore - deletedEmptyProfiles - deletedHydratedProfiles
  }
}

@ModelActor
actor ProfileCacheMaintenance {
  func prune(protecting seedPublicKeys: Set<String>) -> ProfileCacheMaintenanceResult {
    do {
      let emptyPredicate = #Predicate<RUserProfile> {
        $0.name == "" && $0.about == "" && $0.picture == "" && $0.nip05 == ""
      }
      let profilesBefore = try modelContext.fetchCount(FetchDescriptor<RUserProfile>())
      let emptyProfilesBefore = try modelContext.fetchCount(
        FetchDescriptor<RUserProfile>(predicate: emptyPredicate)
      )
      let protectedPublicKeys = try protectedPublicKeys(including: seedPublicKeys)
      let plan = ProfileCachePolicy.pruningPlan(
        totalCount: profilesBefore,
        emptyCount: emptyProfilesBefore
      )

      let deletedEmptyProfiles = try deleteEmptyProfiles(
        count: plan.emptyProfileCount,
        protecting: protectedPublicKeys
      )
      let deletedHydratedProfiles = try deleteHydratedProfiles(
        count: plan.hydratedProfileCount,
        protecting: protectedPublicKeys
      )

      if deletedEmptyProfiles > 0 || deletedHydratedProfiles > 0 {
        try modelContext.save()
      }

      return ProfileCacheMaintenanceResult(
        profilesBefore: profilesBefore,
        emptyProfilesBefore: emptyProfilesBefore,
        protectedProfiles: protectedPublicKeys.count,
        deletedEmptyProfiles: deletedEmptyProfiles,
        deletedHydratedProfiles: deletedHydratedProfiles,
        errorDescription: nil
      )
    } catch {
      modelContext.rollback()
      return ProfileCacheMaintenanceResult(
        profilesBefore: 0,
        emptyProfilesBefore: 0,
        protectedProfiles: seedPublicKeys.count,
        deletedEmptyProfiles: 0,
        deletedHydratedProfiles: 0,
        errorDescription: error.localizedDescription
      )
    }
  }

  private func protectedPublicKeys(including seedPublicKeys: Set<String>) throws -> Set<String> {
    var protectedKeys = Set(seedPublicKeys.compactMap(PublicKeyIdentity.publicKeyHex(from:)))

    let contactLists = try modelContext.fetch(FetchDescriptor<RContactList>())
    for contactList in contactLists {
      protectedKeys.insert(contactList.publicKey)
      protectedKeys.formUnion(contactList.effectiveFollowingPublicKeys)
      protectedKeys.formUnion(contactList.followedBy.map(\.publicKey))
    }

    var messageDescriptor = FetchDescriptor<RDirectMessage>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    messageDescriptor.fetchLimit = 2_000
    for message in try modelContext.fetch(messageDescriptor) {
      protectedKeys.insert(message.senderPublicKey)
      protectedKeys.insert(message.recipientPublicKey)
    }

    var noteDescriptor = FetchDescriptor<RTextNote>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    noteDescriptor.fetchLimit = 2_000
    protectedKeys.formUnion(
      try modelContext.fetch(noteDescriptor)
        .filter { TextNoteFeedPolicy.accepts(content: $0.content) }
        .map(\.publicKey)
    )

    var repostDescriptor = FetchDescriptor<RRepost>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    repostDescriptor.fetchLimit = 1_000
    for repost in try modelContext.fetch(repostDescriptor) {
      protectedKeys.insert(repost.publicKey)
      protectedKeys.insert(repost.targetPublicKey)
    }

    // The same from the event store: authors of its newest notes and reposts,
    // and the authors those reposts point at.
    let store = NostrEventStore.shared
    protectedKeys.formUnion(store.recentEventSummariesNow(kinds: [1], limit: 2_000).map(\.pubkey))
    protectedKeys.formUnion(store.recentEventSummariesNow(kinds: [6], limit: 1_000).map(\.pubkey))
    protectedKeys.formUnion(store.recentTagValuesNow(name: "p", kinds: [6], limit: 1_000).map(\.value))

    var reactionDescriptor = FetchDescriptor<RReaction>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    reactionDescriptor.fetchLimit = 1_000
    for reaction in try modelContext.fetch(reactionDescriptor) {
      protectedKeys.insert(reaction.reactorPublicKey)
      protectedKeys.insert(reaction.targetPublicKey)
    }

    var zapDescriptor = FetchDescriptor<RZapReceipt>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    zapDescriptor.fetchLimit = 1_000
    for receipt in try modelContext.fetch(zapDescriptor) {
      protectedKeys.insert(receipt.senderPublicKey)
      protectedKeys.insert(receipt.targetPublicKey)
    }

    var followDescriptor = FetchDescriptor<RFollowNotification>(
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    followDescriptor.fetchLimit = 1_000
    for follow in try modelContext.fetch(followDescriptor) {
      protectedKeys.insert(follow.followerPublicKey)
      protectedKeys.insert(follow.targetPublicKey)
    }

    for watcher in try modelContext.fetch(FetchDescriptor<VerseWatcher>()) {
      protectedKeys.insert(watcher.ownerPublicKey)
      protectedKeys.formUnion(watcher.publicKeys)
    }

    return Set(protectedKeys.compactMap(PublicKeyIdentity.publicKeyHex(from:)))
  }

  private func deleteEmptyProfiles(
    count: Int,
    protecting protectedPublicKeys: Set<String>
  ) throws -> Int {
    guard count > 0 else { return 0 }

    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate {
        $0.name == "" && $0.about == "" && $0.picture == "" && $0.nip05 == ""
          && !protectedPublicKeys.contains($0.publicKey)
      },
      sortBy: [SortDescriptor(\.createdAt)]
    )
    descriptor.fetchLimit = count
    let profiles = try modelContext.fetch(descriptor)
    for profile in profiles {
      modelContext.delete(profile)
    }
    return profiles.count
  }

  private func deleteHydratedProfiles(
    count: Int,
    protecting protectedPublicKeys: Set<String>
  ) throws -> Int {
    guard count > 0 else { return 0 }

    var descriptor = FetchDescriptor<RUserProfile>(
      predicate: #Predicate {
        ($0.name != "" || $0.about != "" || $0.picture != "" || $0.nip05 != "")
          && !protectedPublicKeys.contains($0.publicKey)
      },
      sortBy: [SortDescriptor(\.createdAt)]
    )
    descriptor.fetchLimit = count
    let profiles = try modelContext.fetch(descriptor)
    for profile in profiles {
      modelContext.delete(profile)
    }
    return profiles.count
  }
}
