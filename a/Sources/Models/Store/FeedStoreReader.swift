// a

import Foundation
import NostrKit

/// Feed rows read from the device's event store: verified notes and reposts,
/// with every tag they were published with.
///
/// The SQL narrows each scope by author, reposted author and hashtag; the
/// caller still applies the scope's own rules (`FeedScope.accepts`,
/// `TextNoteFeedScope.matches`) so a row from the store and a row from the
/// SwiftData cache are judged the same way.
enum FeedStoreReader {
  static func items(
    scope: FeedScope,
    through cutoff: Date,
    limit: Int,
    store: NostrEventStore = .shared
  ) -> [FeedItem] {
    guard scope.selectsNotes, limit > 0 else { return [] }
    var query = NostrEventStore.FeedEventQuery(
      includesReplies: scope.includesReplies,
      until: Int(cutoff.timeIntervalSince1970),
      limit: limit
    )
    switch scope {
    case .global:
      break
    case .profile(let publicKey, let repostsOnly):
      query.authors = [publicKey]
      query.repostsOnly = repostsOnly
    case .crew(let publicKeys):
      query.authors = Array(publicKeys)
      query.repostedAuthors = Array(publicKeys)
    case .verse(let authors, let hashtags):
      query.authors = Array(authors)
      query.repostedAuthors = Array(authors)
      query.hashtags = Array(hashtags)
    }
    return items(from: store.feedEventsNow(query), store: store)
  }

  /// The rows with these ids (a note's id, or a repost's own id).
  static func items(ids: Set<String>, store: NostrEventStore = .shared) -> [FeedItem] {
    guard !ids.isEmpty else { return [] }
    let events = store.eventsNow(matching: StoreFilter(ids: Array(ids), kinds: TextNoteFeedPolicy.rawEventKinds))
    return items(from: events, store: store)
  }

  /// Posts and replies use the same parser as relay results. Reposts resolve
  /// from verified embedded content or a batched read of the original events.
  static func items(from events: [Event], store: NostrEventStore) -> [FeedItem] {
    var embeddedByRepostID: [String: Event] = [:]
    var missingOriginalIDs: [String] = []
    for event in events where NIP18.repostKinds.contains(event.kind.integerValue) {
      if NIP18.repostedArticle(from: event) != nil {
        // Address-based article reposts resolve the current edition by coordinate.
        continue
      } else if let embedded = NIP18.embeddedRepostEvent(from: event) {
        embeddedByRepostID[event.id] = embedded
      } else if let target = NIP18.repostTargetEventID(from: event), target != event.id {
        missingOriginalIDs.append(target)
      }
    }
    let originalsByID: [String: Event] = missingOriginalIDs.isEmpty
      ? [:]
      : Dictionary(
        store.eventsNow(matching: StoreFilter(
          ids: missingOriginalIDs, kinds: TextNoteFeedPolicy.repostableKinds
        ))
          .map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )
    let deletions = store.deletedAuthorsNow(for: Set(embeddedByRepostID.values.map(\.id)))

    return events.compactMap { event in
      guard NIP18.repostKinds.contains(event.kind.integerValue) else {
        return FeedItem(networkEvent: event, includeReplies: true)
      }
      let original = embeddedByRepostID[event.id]
        ?? NIP18.repostTargetEventID(from: event).flatMap { originalsByID[$0] }
      if let original, deletions[original.id]?.contains(original.publicKey.lowercased()) == true {
        return nil
      }
      return FeedItem(repostEvent: event, originalEvent: original)
    }
  }
}
