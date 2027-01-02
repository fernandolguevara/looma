// a

import Foundation
import NostrKit
import SwiftData

/// Recovers signed reactions from each stored identity's configured relays.
/// Each source resumes from its own durable checkpoint.
@MainActor
final class OwnReactionBackfill {
  struct Source: Hashable, Sendable {
    let publicKey: String
    let relayURL: URL
  }

  enum Progress: Equatable, Sendable {
    case start
    case through(Int)
    case finished

    var until: Int? {
      if case .through(let timestamp) = self { return timestamp }
      return nil
    }
  }

  enum PageError: Error {
    case unverifiedReaction
  }

  typealias FetchPage = (String, URL) async -> NostrOneShotResult

  nonisolated static let defaultPageSize = 500
  private static let pagesPerPass = 20

  private let store: NostrEventStore
  private let ingester: RelayEventIngester
  private let pageSize: Int
  private let fetchPage: FetchPage
  private var running: Task<Void, Never>?
  private var isSuspended = false

  init(
    store: NostrEventStore = .shared,
    ingester: RelayEventIngester = .shared,
    pageSize: Int = OwnReactionBackfill.defaultPageSize,
    fetchPage: @escaping FetchPage = { filter, relay in
      await NostrOneShotQuery.events(
        matchingFilterJSON: filter,
        from: relay,
        timeout: EmbeddedEventLookup.requestTimeout,
        ingestReceivedEvents: false
      )
    }
  ) {
    self.store = store
    self.ingester = ingester
    self.pageSize = pageSize
    self.fetchPage = fetchPage
  }

  func run(sources: [Source]) async {
    while let running, !Task.isCancelled, !isSuspended {
      await running.value
    }
    guard !Task.isCancelled, !isSuspended, !sources.isEmpty else { return }

    let task = Task {
      defer { running = nil }
      var seen = Set<Source>()
      for source in sources where seen.insert(source).inserted {
        guard !Task.isCancelled else { return }
        await scan(source)
      }
    }
    running = task
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }

  func suspend() {
    isSuspended = true
    running?.cancel()
  }

  func waitUntilStopped() async {
    await running?.value
  }

  func resume() {
    isSuspended = false
  }

  private func scan(_ source: Source) async {
    do {
      var progress = try await store.ownReactionBackfillProgress(for: source)
      var limit = pageSize
      for _ in 0..<Self.pagesPerPass {
        guard !Task.isCancelled, progress != .finished,
          let filter = Self.filterJSON(publicKey: source.publicKey, until: progress.until, limit: limit)
        else { return }

        let page = await fetchPage(filter, source.relayURL)
        guard !Task.isCancelled else { return }

        let reactions = page.events.filter { event in
          event.kind.integerValue == 7
            && event.publicKey == source.publicKey
            && event.createdAt.timestamp >= 0
            && (progress.until.map { event.createdAt.timestamp <= $0 } ?? true)
        }
        let answered = page.didComplete && reactions.count == page.events.count
        let next = answered ? nextProgress(after: reactions, current: progress, limit: limit) : nil
        try await ingester.storeOwnReactionPage(reactions, from: source, advancingTo: next)
        guard let next else {
          // A burst in the same second can fill a page without advancing the
          // timestamp. Try a larger bounded page before leaving it pending.
          guard answered, limit < 4 * pageSize else { return }
          limit *= 2
          continue
        }
        progress = next
        limit = pageSize
      }
    } catch {
      print("[ReactionBackfill] Page not committed: \(error)")
    }
  }

  private func nextProgress(after events: [Event], current: Progress, limit: Int) -> Progress? {
    guard let oldest = events.map(\.createdAt.timestamp).min() else { return .finished }

    // NIP-01 bounds are inclusive. Re-read the boundary second, as a page
    // may end in the middle of its events. A full page stuck at that second
    // is ambiguous and must stay pending rather than skip unseen reactions.
    if oldest == current.until {
      guard events.count < limit else { return nil }
      return oldest == 0 ? .finished : .through(oldest - 1)
    }
    return .through(oldest)
  }

  static func filterJSON(publicKey: String, until: Int?, limit: Int) -> String? {
    var filter: [String: Any] = ["kinds": [7], "authors": [publicKey], "limit": limit]
    if let until { filter["until"] = until }
    guard let data = try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys])
    else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

enum ActivityKind: String, Hashable, Sendable {
  case reaction
  case zap
  case follow
  case reply
  case mention

  /// Updates with a time of occurrence. Follows records a relationship.
  static let notificationKinds: Set<Self> = [.reaction, .zap, .reply, .mention]
}

enum ActivityRoute: Hashable, Sendable {
  case profile(publicKey: String)
  case event(reference: NostrEventReference)
}

/// Whether activity is what others did to the key or what the key did.
enum ActivityDirection: Hashable, Sendable {
  case received
  case given
}

struct ActivityScope: Hashable, Sendable {
  let publicKey: String
  let kinds: Set<ActivityKind>
  var direction: ActivityDirection = .received

  var includesReactions: Bool {
    kinds.contains(.reaction)
  }

  var includesFollows: Bool {
    kinds.contains(.follow)
  }

  var includesZaps: Bool {
    kinds.contains(.zap)
  }

  var includesReplies: Bool {
    kinds.contains(.reply)
  }

  var includesMentions: Bool {
    kinds.contains(.mention)
  }

  var includesThreadActivity: Bool {
    includesReplies || includesMentions
  }

  func includes(_ kind: ActivityKind) -> Bool {
    kinds.contains(kind)
  }

  func matches(_ item: ActivityItem, ownEventIDs: Set<String> = []) -> Bool {
    guard includes(item.kind), item.direction == direction else { return false }
    if direction == .given { return item.actorPublicKey == publicKey }

    switch item.kind {
    case .reaction:
      return item.targetPublicKey == publicKey
        || ownEventIDs.contains(item.relatedEventID ?? "")
    case .zap:
      return item.targetPublicKey == publicKey
        || ownEventIDs.contains(item.relatedEventID ?? "")
    case .follow:
      return item.targetPublicKey == publicKey
    case .reply, .mention:
      return item.targetPublicKey == publicKey
    }
  }
}

struct ActivityCursor: Hashable, Sendable {
  let until: Int64

  init(until: Int64) {
    self.until = until
  }

  init(date: Date) {
    self.until = Int64(date.timeIntervalSince1970)
  }

  var date: Date {
    Date(timeIntervalSince1970: Double(until))
  }
}

struct ActivityPage<Item: Sendable>: Sendable {
  let items: [Item]
  let cursor: ActivityCursor?
  let exhausted: Bool
  /// Relays were asked and none finished its answer, so an empty page does
  /// not say that nothing exists.
  var couldNotRead = false
  /// Zaps were found, but the Lightning provider that vouches for them is
  /// unknown: the recipient names none, or it did not answer. Older ones would
  /// fail the same way.
  var couldNotVerify = false
}

struct ActivityItem: Identifiable, Hashable, Sendable {
  let id: String
  let kind: ActivityKind
  let actorPublicKey: String
  let targetPublicKey: String
  let actorName: String
  let actorPicture: String
  let createdAt: Date
  let context: String
  let detail: String?
  let relatedEventID: String?
  let relatedEventKind: Int?
  let route: ActivityRoute
  var direction: ActivityDirection = .received

  /// Whom the row is about: who acted, or whom the key acted on.
  var personPublicKey: String {
    direction == .given && !targetPublicKey.isEmpty ? targetPublicKey : actorPublicKey
  }

  /// Whether `createdAt` says when this happened. A follow is read from the
  /// follower's contact list (kind 3), whose time is when they last published
  /// the whole list, not when they followed: it orders the list but is not
  /// shown as the follow's time.
  var showsTime: Bool {
    kind != .follow
  }

  var createdAtTimestamp: Int64 {
    Int64(createdAt.timeIntervalSince1970)
  }

  static func followRelationshipID(
    followerPublicKey: String,
    targetPublicKey: String
  ) -> String {
    "follow:\(followerPublicKey.lowercased()):\(targetPublicKey.lowercased())"
  }

  /// A kind 3 timestamps a complete contact-list version, not an individual
  /// follow edge. Keep only the newest observation for each relationship.
  static func coalescingFollowRelationships(_ items: [ActivityItem]) -> [ActivityItem] {
    var otherItems: [ActivityItem] = []
    var newestFollowByID: [String: ActivityItem] = [:]

    for item in items {
      guard item.kind == .follow else {
        otherItems.append(item)
        continue
      }

      if let existing = newestFollowByID[item.id],
        existing.createdAtTimestamp >= item.createdAtTimestamp
      {
        continue
      }
      newestFollowByID[item.id] = item
    }

    return otherItems + newestFollowByID.values
  }

  init(
    id: String,
    kind: ActivityKind,
    actorPublicKey: String,
    targetPublicKey: String,
    actorProfile: RUserProfile?,
    createdAt: Date,
    context: String,
    detail: String?,
    relatedEventID: String?,
    relatedEventKind: Int?,
    route: ActivityRoute,
    actorNameOverride: String? = nil,
    direction: ActivityDirection = .received
  ) {
    self.id = id
    self.kind = kind
    self.actorPublicKey = actorPublicKey
    self.targetPublicKey = targetPublicKey
    self.actorName = actorNameOverride ?? actorProfile?.name ?? ""
    self.actorPicture = actorProfile?.picture ?? ""
    self.createdAt = createdAt
    self.context = context
    self.detail = detail
    self.relatedEventID = relatedEventID
    self.relatedEventKind = relatedEventKind
    self.route = route
    self.direction = direction
  }

  /// `profileEventIDs` are the known profile events (kind 0) of the target. A
  /// reaction that does not say what kind it targets is matched against them.
  init(
    reaction: NostrReaction,
    actorProfile: RUserProfile? = nil,
    targetPublicKey: String? = nil,
    profileEventIDs: Set<String> = []
  ) {
    let isOnProfile = reaction.targetsProfile || profileEventIDs.contains(reaction.reactedEventId)
    let subject = isOnProfile ? "profile" : "post"
    self.init(
      id: "reaction:\(reaction.eventId)",
      kind: .reaction,
      actorPublicKey: reaction.reactorPublicKey,
      targetPublicKey: targetPublicKey ?? reaction.targetPublicKey,
      actorProfile: actorProfile,
      createdAt: reaction.createdAt,
      context: reaction.isLike ? "liked your \(subject)" : "reacted to your \(subject)",
      detail: reaction.isLike ? nil : reaction.content,
      relatedEventID: reaction.reactedEventId,
      relatedEventKind: isOnProfile ? 0 : nil,
      // A profile is not a post to open, so its reaction leads to the person.
      route: isOnProfile
        ? .profile(publicKey: reaction.reactorPublicKey)
        : .event(reference: NostrEventReference(id: reaction.reactedEventId))
    )
  }

  /// A like or reaction the key itself gave.
  init(givenReaction reaction: NostrReaction, profileEventIDs: Set<String> = []) {
    let isOnProfile = reaction.targetsProfile || profileEventIDs.contains(reaction.reactedEventId)
    let verb = reaction.isLike ? "liked" : "reacted to"
    let owner = Self.possessive(for: reaction.targetPublicKey, actor: reaction.reactorPublicKey)
    self.init(
      id: "given-reaction:\(reaction.eventId)",
      kind: .reaction,
      actorPublicKey: reaction.reactorPublicKey,
      targetPublicKey: reaction.targetPublicKey,
      actorProfile: nil,
      createdAt: reaction.createdAt,
      context: "You \(verb) \(owner) \(isOnProfile ? "profile" : "post")",
      detail: reaction.isLike ? nil : reaction.content,
      relatedEventID: reaction.reactedEventId,
      relatedEventKind: isOnProfile ? 0 : nil,
      route: isOnProfile && !reaction.targetPublicKey.isEmpty
        ? .profile(publicKey: reaction.targetPublicKey)
        : .event(reference: NostrEventReference(id: reaction.reactedEventId)),
      direction: .given
    )
  }

  /// A zap the key itself sent.
  init(givenZap receipt: ValidatedZapReceipt, profileEventIDs: Set<String> = []) {
    let received = ActivityItem(zapReceipt: receipt, profileEventIDs: profileEventIDs)
    let owner = Self.possessive(for: receipt.targetPublicKey, actor: receipt.senderPublicKey)
    let context: String
    if received.relatedEventID != nil {
      context = "You zapped \(owner) post"
    } else if receipt.targetAddress.map({ !$0.hasPrefix("0:") }) ?? false {
      context = "You zapped them"
    } else {
      context = "You zapped \(owner) profile"
    }
    self.init(
      id: "given-zap:\(receipt.eventID)",
      kind: .zap,
      actorPublicKey: receipt.senderPublicKey,
      targetPublicKey: receipt.targetPublicKey,
      actorProfile: nil,
      createdAt: receipt.createdAt,
      context: context,
      detail: received.detail,
      relatedEventID: received.relatedEventID,
      relatedEventKind: received.relatedEventKind,
      route: received.relatedEventID == nil
        ? .profile(publicKey: receipt.targetPublicKey) : received.route,
      direction: .given
    )
  }

  private static func possessive(for target: String, actor: String) -> String {
    if target.isEmpty { return "a" }
    return target == actor ? "your" : "their"
  }

  init(
    followNotification: RFollowNotification,
    actorProfile: RUserProfile? = nil
  ) {
    self.init(
      id: Self.followRelationshipID(
        followerPublicKey: followNotification.followerPublicKey,
        targetPublicKey: followNotification.targetPublicKey
      ),
      kind: .follow,
      actorPublicKey: followNotification.followerPublicKey,
      targetPublicKey: followNotification.targetPublicKey,
      actorProfile: actorProfile ?? followNotification.followerProfile,
      createdAt: followNotification.createdAt,
      context: "Follows you",
      detail: nil,
      relatedEventID: nil,
      relatedEventKind: nil,
      route: .profile(publicKey: followNotification.followerPublicKey)
    )
  }

  init(
    followEventID _: String,
    followerPublicKey: String,
    targetPublicKey: String,
    createdAt: Date,
    actorProfile: RUserProfile? = nil
  ) {
    self.init(
      id: Self.followRelationshipID(
        followerPublicKey: followerPublicKey,
        targetPublicKey: targetPublicKey
      ),
      kind: .follow,
      actorPublicKey: followerPublicKey,
      targetPublicKey: targetPublicKey,
      actorProfile: actorProfile,
      createdAt: createdAt,
      context: "Follows you",
      detail: nil,
      relatedEventID: nil,
      relatedEventKind: nil,
      route: .profile(publicKey: followerPublicKey)
    )
  }

  init(
    zapReceipt: RZapReceipt,
    actorProfile: RUserProfile? = nil,
    profileEventIDs: Set<String> = []
  ) {
    self.init(
      zapReceipt: ValidatedZapReceipt(storedReceipt: zapReceipt),
      actorProfile: actorProfile,
      profileEventIDs: profileEventIDs
    )
  }

  /// A zap that names no event and no address, or names the target's profile
  /// (kind 0), is a zap on the profile.
  init(
    zapReceipt: ValidatedZapReceipt,
    actorProfile: RUserProfile? = nil,
    profileEventIDs: Set<String> = []
  ) {
    let amount = "\(zapReceipt.amountMillisatoshis / 1_000) sats"
    let detail = zapReceipt.comment.isEmpty ? amount : "\(amount) · \(zapReceipt.comment)"
    let relatedEventID = zapReceipt.targetEventID.flatMap {
      profileEventIDs.contains($0) ? nil : $0
    }
    let isOnOtherAddress = zapReceipt.targetAddress.map { !$0.hasPrefix("0:") } ?? false
    let context: String
    if relatedEventID != nil {
      context = "zapped your post"
    } else {
      context = isOnOtherAddress ? "zapped you" : "zapped your profile"
    }
    let route: ActivityRoute = relatedEventID.map {
      .event(reference: NostrEventReference(id: $0))
    } ?? .profile(
      publicKey: zapReceipt.isAnonymous
        ? zapReceipt.targetPublicKey
        : zapReceipt.senderPublicKey
    )

    self.init(
      id: "zap:\(zapReceipt.eventID)",
      kind: .zap,
      actorPublicKey: zapReceipt.senderPublicKey,
      targetPublicKey: zapReceipt.targetPublicKey,
      actorProfile: actorProfile,
      createdAt: zapReceipt.createdAt,
      context: context,
      detail: detail,
      relatedEventID: relatedEventID,
      relatedEventKind: relatedEventID == nil ? nil : 1,
      route: route,
      actorNameOverride: zapReceipt.isAnonymous ? "Anonymous" : nil
    )
  }

  init?(
    threadItem: ThreadItem,
    targetPublicKey: String,
    actorProfile: RUserProfile? = nil
  ) {
    guard threadItem.publicKey != targetPublicKey,
      let activityKind = Self.threadActivityKind(
        for: threadItem,
        targetPublicKey: targetPublicKey
      )
    else {
      return nil
    }

    self.init(
      id: "\(activityKind.rawValue):\(threadItem.id)",
      kind: activityKind,
      actorPublicKey: threadItem.publicKey,
      targetPublicKey: targetPublicKey,
      actorProfile: actorProfile,
      createdAt: threadItem.createdAt,
      context: activityKind == .mention ? "mentioned you" : "replied to you",
      detail: threadItem.content,
      relatedEventID: threadItem.id,
      relatedEventKind: threadItem.kind,
      route: .event(
        reference: NostrEventReference(
          id: threadItem.id,
          relayHints: threadItem.reference.relayHints,
          kind: threadItem.kind,
          publicKey: threadItem.publicKey
        )
      )
    )
  }

  init?(
    event: Event,
    targetPublicKey: String,
    actorProfile: RUserProfile? = nil,
    profileEventIDs: Set<String> = []
  ) {
    switch event.kind {
    case .custom(let kind) where kind == 7:
      guard let reaction = NostrReaction(event: event) else { return nil }
      self.init(
        reaction: reaction,
        actorProfile: actorProfile,
        targetPublicKey: targetPublicKey,
        profileEventIDs: profileEventIDs
      )
    case .custom(let kind) where kind == 3:
      guard event.tags.contains(where: {
        $0.id == "p" && $0.otherInformation.first == targetPublicKey
      }) else {
        return nil
      }

      self.init(
        followEventID: event.id,
        followerPublicKey: event.publicKey,
        targetPublicKey: targetPublicKey,
        createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp)),
        actorProfile: actorProfile
      )
    case .textNote, .custom(1111):
      guard let threadItem = ThreadItem(event: event) else { return nil }
      self.init(
        threadItem: threadItem,
        targetPublicKey: targetPublicKey,
        actorProfile: actorProfile
      )
    default:
      return nil
    }
  }

  func enriched(with profile: RUserProfile?) -> ActivityItem {
    ActivityItem(
      id: id,
      kind: kind,
      actorPublicKey: actorPublicKey,
      targetPublicKey: targetPublicKey,
      actorProfile: profile,
      createdAt: createdAt,
      context: context,
      detail: detail,
      relatedEventID: relatedEventID,
      relatedEventKind: relatedEventKind,
      route: route
    )
  }

  private static func threadActivityKind(
    for item: ThreadItem,
    targetPublicKey: String
  ) -> ActivityKind? {
    if NIP27.profileMentionPublicKeys(in: item.content).contains(targetPublicKey) {
      return .mention
    }

    guard item.parent != nil else { return nil }

    if item.parent?.publicKey == targetPublicKey {
      return .reply
    }

    let directlyTaggedPublicKeys = Set(
      item.tags
        .filter { $0.id == "p" }
        .compactMap { $0.values.first }
        .filter { !$0.isEmpty }
    )
    return directlyTaggedPublicKeys == [targetPublicKey] ? .reply : nil
  }
}

/// The likes, reactions and zaps a key gave, newest first. They are not
/// notifications: nothing here reaches banners or the live subscription.
///
/// A reaction is signed by the key. A zap receipt is signed by the recipient's
/// Lightning provider, so relays find it by its `P` tag (NIP-57) and it counts
/// only once validated, like a received one.
@MainActor
struct GivenActivityReader {
  typealias FetchPage = @Sendable (String, URL) async -> NostrOneShotResult

  nonisolated static let kinds: Set<ActivityKind> = [.reaction, .zap]
  /// How many relays are asked at once. Every relay is asked.
  nonisolated private static let maximumConcurrentRelays = 8
  nonisolated static let relayPageSize = 80

  private enum Candidate {
    case reaction(NostrReaction)
    case stored(ValidatedZapReceipt)
    case unverified(ZapReceiptContents, Data)

    var eventID: String {
      switch self {
      case .reaction(let reaction): return reaction.eventId
      case .stored(let receipt): return receipt.eventID
      case .unverified(let contents, _): return contents.eventID
      }
    }

    var timestamp: Int64 {
      let date: Date
      switch self {
      case .reaction(let reaction): date = reaction.createdAt
      case .stored(let receipt): date = receipt.createdAt
      case .unverified(let contents, _): date = contents.createdAt
      }
      return Int64(date.timeIntervalSince1970)
    }

    var targetPublicKey: String {
      switch self {
      case .reaction(let reaction): return reaction.targetPublicKey
      case .stored(let receipt): return receipt.targetPublicKey
      case .unverified(let contents, _): return contents.targetPublicKey
      }
    }
  }

  let publicKey: String
  let modelContainer: ModelContainer
  /// Which of `Self.kinds` to read.
  var kinds: Set<ActivityKind> = Self.kinds
  /// Zaps the key sent, or the ones paid to it. Likes are always the given ones.
  var zapDirection: ActivityDirection = .given
  var store: NostrEventStore = .shared
  /// Loads the profiles a receipt's provider is looked up through.
  var hydrateProfiles: ([String]) async -> Void = { _ in }
  var validate: (Data) async -> ZapReceiptValidationOutcome = { _ in .deferred }
  var fetchPage: FetchPage = { filters, relay in
    await NostrOneShotQuery.events(
      matchingFilterJSON: filters, from: relay, timeout: EmbeddedEventLookup.requestTimeout
    )
  }

  /// One filter for each kind, comma separated as in a `REQ`.
  nonisolated static func filtersJSON(
    publicKey: String, kinds: Set<ActivityKind> = Self.kinds,
    zapDirection: ActivityDirection = .given, until: Int64?, limit: Int
  ) -> String? {
    var reactions: [String: Any] = ["kinds": [7], "authors": [publicKey], "limit": limit]
    var receipts: [String: Any] = [
      "kinds": [ZapReceiptParser.kind], zapDirection == .given ? "#P" : "#p": [publicKey],
      "limit": limit,
    ]
    if let until {
      reactions["until"] = until
      receipts["until"] = until
    }
    let requested = (kinds.contains(.reaction) ? [reactions] : [])
      + (kinds.contains(.zap) ? [receipts] : [])
    let filters = requested.compactMap { filter in
      (try? JSONSerialization.data(withJSONObject: filter, options: [.sortedKeys]))
        .flatMap { String(data: $0, encoding: .utf8) }
    }
    return filters.isEmpty || filters.count != requested.count
      ? nil : filters.joined(separator: ",")
  }

  /// What the device already holds.
  func cachedItems(through until: Int64?, limit: Int) -> [ActivityItem] {
    let candidates = Array(storedCandidates(through: until, limit: limit).prefix(limit))
    return items(for: candidates, validated: [:])
  }

  /// One page merged from the device and every relay. The cursor follows the
  /// oldest event considered, shown or not, so a receipt that fails validation
  /// never holds the list in place.
  func page(
    through until: Int64?,
    limit: Int,
    relays: [URL]
  ) async -> ActivityPage<ActivityItem> {
    let (events, answered) = await relayEvents(through: until, relays: relays)
    let deletedAuthors = store.deletedAuthorsNow(for: Set(events.map(\.id)))
    // Stored receipts are already validated, so fetched copies are not read.
    let stored = Dictionary(
      storedCandidates(through: until, limit: limit).map { ($0.eventID, $0) },
      uniquingKeysWith: { first, _ in first })
    let candidatesByID = await Self.candidates(
      in: events, adding: stored, deletedAuthors: deletedAuthors, publicKey: publicKey,
      kinds: kinds, zapDirection: zapDirection, until: until)

    let sorted = candidatesByID.values.sorted(by: Self.newestFirst)
    guard let oldest = sorted.prefix(limit).last else {
      return ActivityPage(
        items: [], cursor: nil, exhausted: true, couldNotRead: !relays.isEmpty && !answered
      )
    }
    // The cursor passes the oldest second, so all of that second is included.
    let selected = sorted.filter { $0.timestamp >= oldest.timestamp }

    await hydrateProfiles(Array(Set(selected.map(\.targetPublicKey)).subtracting([""])))
    let (validated, couldNotVerify) = await validatedReceipts(in: selected)
    save(Array(validated.values))
    return ActivityPage(
      items: items(for: selected, validated: validated),
      cursor: ActivityCursor(until: max(0, oldest.timestamp - 1)),
      exhausted: false,
      // Received zaps share one provider; each sent one has its own.
      couldNotVerify: zapDirection == .received && couldNotVerify
    )
  }

  /// Which of these reactions the key has since deleted.
  func withdrawnItemIDs(among items: [ActivityItem]) -> Set<String> {
    let prefix = "given-reaction:"
    let eventIDs = Set(items.map(\.id).filter { $0.hasPrefix(prefix) }.map {
      String($0.dropFirst(prefix.count))
    })
    let deleted = store.deletedAuthorsNow(for: eventIDs).filter { $0.value.contains(publicKey) }
    return Set(deleted.keys.map { prefix + $0 })
  }

  /// Checks what the relays sent away from the main thread: a receipt takes two
  /// signatures and an invoice, and every relay may send the same one.
  nonisolated private static func candidates(
    in events: [Event], adding stored: [String: Candidate], deletedAuthors: [String: Set<String>],
    publicKey: String, kinds: Set<ActivityKind>, zapDirection: ActivityDirection, until: Int64?
  ) async -> [String: Candidate] {
    await Task.detached(priority: .userInitiated) {
      var candidates = stored
      // An invalid copy never stands in for a valid one with the same id.
      for event in events
      where candidates[event.id] == nil
        && !(deletedAuthors[event.id]?.contains(event.publicKey) ?? false)
        && (until.map { event.createdAt.timestamp <= $0 } ?? true)
      {
        candidates[event.id] = candidate(
          for: event, publicKey: publicKey, kinds: kinds, zapDirection: zapDirection)
      }
      return candidates
    }.value
  }

  nonisolated private static func candidate(
    for event: Event, publicKey: String, kinds: Set<ActivityKind>, zapDirection: ActivityDirection
  ) -> Candidate? {
    switch event.kind.integerValue {
    case 7 where kinds.contains(.reaction):
      guard event.publicKey == publicKey, NostrEventVerifier.shared.isValid(event) else { return nil }
      return NostrReaction(event: event).map(Candidate.reaction)
    case ZapReceiptParser.kind where kinds.contains(.zap):
      guard let contents = ZapReceiptParser.contents(of: event),
        (zapDirection == .given ? contents.senderPublicKey : contents.targetPublicKey) == publicKey,
        let encoded = try? JSONEncoder().encode(event)
      else {
        return nil
      }
      return .unverified(contents, encoded)
    default:
      return nil
    }
  }

  private func storedCandidates(through until: Int64?, limit: Int) -> [Candidate] {
    let reactions = kinds.contains(.reaction)
      ? store.eventsNow(matching: StoreFilter(
        authors: [publicKey], kinds: [7], until: until.map(Int.init), limit: limit
      )).compactMap(NostrReaction.init(event:)).map(Candidate.reaction)
      : []
    guard kinds.contains(.zap) else { return reactions.sorted(by: Self.newestFirst) }

    let key = publicKey
    let cutoff = until.map { Date(timeIntervalSince1970: Double($0)) } ?? .distantFuture
    var descriptor = FetchDescriptor<RZapReceipt>(
      predicate: zapDirection == .given
        ? #Predicate { $0.senderPublicKey == key && $0.createdAt <= cutoff }
        : #Predicate { $0.targetPublicKey == key && $0.createdAt <= cutoff },
      sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    let receipts = ((try? ModelContext(modelContainer).fetch(descriptor)) ?? [])
      .map { Candidate.stored(ValidatedZapReceipt(storedReceipt: $0)) }
    return (reactions + receipts).sorted(by: Self.newestFirst)
  }

  /// What the relays sent, and whether any of them finished its answer.
  private func relayEvents(
    through until: Int64?, relays: [URL]
  ) async -> (events: [Event], answered: Bool) {
    guard
      let filters = Self.filtersJSON(
        publicKey: publicKey, kinds: kinds, zapDirection: zapDirection, until: until,
        limit: Self.relayPageSize)
    else {
      return ([], false)
    }
    let fetchPage = fetchPage
    return await withTaskGroup(of: NostrOneShotResult.self) { group in
      var waiting = relays.makeIterator()
      for _ in 0..<Self.maximumConcurrentRelays {
        guard let relay = waiting.next() else { break }
        group.addTask { await fetchPage(filters, relay) }
      }
      var events: [Event] = []
      var answered = false
      while let result = await group.next() {
        events += result.events
        answered = answered || result.didComplete
        if let relay = waiting.next(), !Task.isCancelled {
          group.addTask { await fetchPage(filters, relay) }
        }
      }
      return (events, answered)
    }
  }

  /// The receipts that passed, and whether none could be judged at all.
  private func validatedReceipts(
    in candidates: [Candidate]
  ) async -> (receipts: [String: ValidatedZapReceipt], couldNotVerify: Bool) {
    let unverified = candidates.compactMap { candidate -> Data? in
      if case .unverified(_, let encoded) = candidate { return encoded }
      return nil
    }
    let validate = validate
    return await withTaskGroup(of: ZapReceiptValidationOutcome.self) { group in
      for encoded in unverified {
        group.addTask { await validate(encoded) }
      }
      var receipts: [String: ValidatedZapReceipt] = [:]
      var deferred = 0
      for await outcome in group {
        switch outcome {
        case .accepted(let receipt): receipts[receipt.eventID] = receipt
        case .deferred: deferred += 1
        case .rejected: break
        }
      }
      return (receipts, !unverified.isEmpty && deferred == unverified.count)
    }
  }

  private func save(_ receipts: [ValidatedZapReceipt]) {
    guard !receipts.isEmpty else { return }
    let context = ModelContext(modelContainer)
    receipts.forEach { context.insert(RZapReceipt($0)) }
    do {
      try context.save()
    } catch {
      print("[GivenActivity] Receipts not saved: \(error)")
    }
  }

  private func items(
    for candidates: [Candidate],
    validated: [String: ValidatedZapReceipt]
  ) -> [ActivityItem] {
    let profileEventIDs = store.profileEventIDsNow(
      publicKeys: Set(candidates.map(\.targetPublicKey)).subtracting([""])
    )
    return candidates.compactMap { candidate in
      switch candidate {
      case .reaction(let reaction):
        return ActivityItem(givenReaction: reaction, profileEventIDs: profileEventIDs)
      case .stored(let receipt):
        return zapItem(for: receipt, profileEventIDs: profileEventIDs)
      case .unverified(let contents, _):
        return validated[contents.eventID].map {
          zapItem(for: $0, profileEventIDs: profileEventIDs)
        }
      }
    }
  }

  private func zapItem(
    for receipt: ValidatedZapReceipt, profileEventIDs: Set<String>
  ) -> ActivityItem {
    zapDirection == .given
      ? ActivityItem(givenZap: receipt, profileEventIDs: profileEventIDs)
      : ActivityItem(zapReceipt: receipt, profileEventIDs: profileEventIDs)
  }

  private static func newestFirst(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
    lhs.timestamp == rhs.timestamp ? lhs.eventID < rhs.eventID : lhs.timestamp > rhs.timestamp
  }
}

/// A reaction (NIP-25) read from its event in the event store: the note it
/// reacts to (its last `e` tag), that note's author (its last `p` tag), who
/// reacted and with what.
struct NostrReaction: Hashable, Sendable {
  let eventId: String
  let reactedEventId: String
  let reactorPublicKey: String
  let targetPublicKey: String
  let content: String
  let createdAt: Date
  /// Whether the event says it reacts to a profile (kind 0): by its `k` tag,
  /// or by an `a` tag with a profile's address.
  let targetsProfile: Bool

  init?(event: Event) {
    guard event.kind.integerValue == 7,
      let reactedEventId = event.tags.last(where: { $0.id == "e" })?.otherInformation.first
    else {
      return nil
    }
    self.eventId = event.id
    self.reactedEventId = reactedEventId
    self.reactorPublicKey = event.publicKey
    self.targetPublicKey = event.tags.last(where: { $0.id == "p" })?.otherInformation.first ?? ""
    self.content = event.content
    if let kind = event.tags.last(where: { $0.id == "k" })?.otherInformation.first {
      self.targetsProfile = kind == "0"
    } else {
      self.targetsProfile = event.tags.contains {
        $0.id == "a" && $0.otherInformation.first?.hasPrefix("0:") == true
      }
    }
    self.createdAt = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
  }

  var isLike: Bool { Self.isLike(content) }

  static func isLike(_ content: String) -> Bool {
    content.isEmpty || content == "+" || content == "\u{2764}" || content == "\u{2764}\u{FE0F}"
  }
}
