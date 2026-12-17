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
      until: Int(cutoff.timeIntervalSince1970),
      limit: limit
    )
    switch scope {
    case .global:
      break
    case .profile(let publicKey):
      query.authors = [publicKey]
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
    let events = store.eventsNow(matching: StoreFilter(ids: Array(ids), kinds: [1, 6]))
    return items(from: events, store: store)
  }

  /// Notes become rows as they are, replies included (the scope decides).
  /// A repost carries its note when it embeds one whose signature verifies;
  /// otherwise the note is read from the store, and only a note the store
  /// does not hold stays an unresolved reference, as it would from a relay.
  static func items(from events: [Event], store: NostrEventStore) -> [FeedItem] {
    var embeddedByRepostID: [String: Event] = [:]
    var missingOriginalIDs: [String] = []
    for event in events where event.kind.integerValue == 6 {
      if let embedded = NIP18.embeddedTextNoteEvent(from: event) {
        embeddedByRepostID[event.id] = embedded
      } else if let reference = NIP18.repostOriginalReference(from: event) {
        missingOriginalIDs.append(reference.id)
      }
    }
    let originalsByID: [String: Event] = missingOriginalIDs.isEmpty
      ? [:]
      : Dictionary(
        store.eventsNow(matching: StoreFilter(ids: missingOriginalIDs, kinds: [1]))
          .map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
      )

    return events.compactMap { event in
      guard event.kind.integerValue == 6 else {
        return FeedItem(networkEvent: event, includeReplies: true)
      }
      let reference = NIP18.repostOriginalReference(from: event)
      if let original = embeddedByRepostID[event.id] ?? reference.flatMap({ originalsByID[$0.id] }) {
        guard TextNoteFeedPolicy.accepts(content: original.content) else { return nil }
        return FeedItem(repostEvent: event, originalEvent: original)
      }
      guard let reference else { return nil }
      return unresolvedRepost(event, reference: reference)
    }
  }

  /// A repost whose note is not on the device yet: the row shows the
  /// reference until the note is looked up.
  private static func unresolvedRepost(_ event: Event, reference: NostrEventReference) -> FeedItem {
    let timestamp = Int64(event.createdAt.timestamp)
    let date = Date(timeIntervalSince1970: TimeInterval(timestamp))
    return FeedItem(
      id: event.id,
      eventId: reference.id,
      pubkey: reference.publicKey ?? "",
      createdAt: date,
      eventCreatedAt: date,
      createdAtTimestamp: timestamp,
      content: "",
      tags: [],
      replyTo: nil,
      rootEventId: nil,
      hashtags: [],
      isSensitiveContent: false,
      sensitiveContentReason: "",
      repost: FeedRepost(repostEvent: event),
      unresolvedRepostReference: reference
    )
  }
}
