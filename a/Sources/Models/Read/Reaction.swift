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

struct ActivityScope: Hashable, Sendable {
  let publicKey: String
  let kinds: Set<ActivityKind>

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
    guard includes(item.kind) else { return false }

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
    actorNameOverride: String? = nil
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
  }

  init(reaction: NostrReaction, actorProfile: RUserProfile? = nil, targetPublicKey: String? = nil) {
    self.init(
      id: "reaction:\(reaction.eventId)",
      kind: .reaction,
      actorPublicKey: reaction.reactorPublicKey,
      targetPublicKey: targetPublicKey ?? reaction.targetPublicKey,
      actorProfile: actorProfile,
      createdAt: reaction.createdAt,
      context: reaction.isLike ? "liked your post" : "reacted to your post",
      detail: reaction.isLike ? nil : reaction.content,
      relatedEventID: reaction.reactedEventId,
      relatedEventKind: nil,
      route: .event(reference: NostrEventReference(id: reaction.reactedEventId))
    )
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

  init(zapReceipt: RZapReceipt, actorProfile: RUserProfile? = nil) {
    self.init(
      zapReceipt: ValidatedZapReceipt(storedReceipt: zapReceipt),
      actorProfile: actorProfile
    )
  }

  init(zapReceipt: ValidatedZapReceipt, actorProfile: RUserProfile? = nil) {
    let amount = "\(zapReceipt.amountMillisatoshis / 1_000) sats"
    let detail = zapReceipt.comment.isEmpty ? amount : "\(amount) · \(zapReceipt.comment)"
    let relatedEventID = zapReceipt.targetEventID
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
      context: relatedEventID == nil ? "zapped you" : "zapped your post",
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

  init?(event: Event, targetPublicKey: String, actorProfile: RUserProfile? = nil) {
    switch event.kind {
    case .custom(let kind) where kind == 7:
      guard let reaction = NostrReaction(event: event) else { return nil }
      self.init(
        reaction: reaction,
        actorProfile: actorProfile,
        targetPublicKey: targetPublicKey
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
    self.createdAt = Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
  }

  var isLike: Bool {
    content == "+" || content == "\u{2764}" || content == "\u{2764}\u{FE0F}"
  }
}
