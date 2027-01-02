import Combine
import Foundation
import GRDB
import NostrKit
import SwiftData
import XCTest

@testable import a

final class FeedStoreReaderTests: XCTestCase {
  private let alice = String(repeating: "1", count: 64)
  private let bob = String(repeating: "2", count: 64)
  private let carol = String(repeating: "3", count: 64)

  private func event(
    _ privateKey: String,
    kind: Int,
    tags: [EventTag] = [],
    content: String = "",
    at timestamp: Int
  ) throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: privateKey,
      kind: kind == 1 ? .textNote : .custom(kind),
      tags: tags,
      content: content,
      createdAt: Timestamp(timestamp: timestamp)
    )
  }

  private func publicKey(_ privateKey: String) throws -> String {
    try XCTUnwrap(privkey_to_pubkey(privkey: privateKey))
  }

  // The tags of a kind 16 article repost seen on relays (nevent for
  // 170a9243…1b49): `e` with relay and author, `p`, `k` 30023, `a` with relay.
  private let articleAuthor = "75d737c3472471029c44876b330d2284288a42779b591a2ed4daa1c6c07efaf7"
  private let articleVersionID = "8a00fab8c48dcad4ad5d915dd9b22efae55ec9912728913fa66bfd0f797d3b79"
  private let articleIdentifier = "white-noise-is-on-your-desktop-and-every-chat-is-going-quantum-safe"
  private var articleCoordinate: String { "30023:\(articleAuthor):\(articleIdentifier)" }

  func testAnArticleRepostShowsTheArticleUnderTheReposter() throws {
    let repost = try event(bob, kind: 16, tags: [
      EventTag(id: "e", otherInformation: articleVersionID, "wss://nos.lol/", articleAuthor),
      EventTag(id: "p", otherInformation: articleAuthor),
      EventTag(id: "k", otherInformation: "30023"),
      EventTag(id: "a", otherInformation: articleCoordinate, "wss://nos.lol/"),
    ], at: 120)

    let row = try XCTUnwrap(FeedItem(networkEvent: repost))
    guard case .address(let article)? = row.repostedArticle else {
      return XCTFail("Expected an article address")
    }
    XCTAssertEqual(article.coordinate, articleCoordinate)
    XCTAssertEqual(article.relayHints, ["wss://nos.lol/"])
    XCTAssertTrue(article.isArticle)
    XCTAssertEqual(NostrAddressReference(rawValue: article.encoded), article, "The naddr round-trips")
    XCTAssertEqual(row.id, repost.id)
    XCTAssertEqual(row.eventId, articleVersionID)
    XCTAssertEqual(row.pubkey, articleAuthor)
    XCTAssertEqual(row.kind, 30023)
    XCTAssertEqual(row.repost?.publicKey, repost.publicKey)
    XCTAssertEqual(row.repost?.kind, 16)
    XCTAssertEqual(row.actorPublicKey, repost.publicKey)
    XCTAssertNil(row.unresolvedRepostReference, "The row does not wait for a note lookup")
    XCTAssertNil(row.standaloneNoteItem)
    XCTAssertNil(ThreadReplyContext(feedItem: row))
    XCTAssertTrue(row.isEligibleForFeed)
    XCTAssertEqual(EventViewModel(feedItem: row).repostedArticle, .address(article))
  }

  func testSearchReadsItsStoredVideosNewestFirst() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let older = try event(alice, kind: 1, content: "https://cdn.example.com/older.mp4", at: 100)
    let words = try event(bob, kind: 1, content: "just words", at: 110)
    let newer = try event(bob, kind: 1, content: "https://cdn.example.com/newer.mp4", at: 120)
    try await store.insert([older, words, newer])

    let unchecked = await VideoFeedController.storedVideos(scope: .global, checksPosters: false, store: store)
    XCTAssertEqual(unchecked.map(\.video.id), [newer.id, older.id])
    XCTAssertTrue(unchecked.allSatisfy(\.isReady))

    let checked = await VideoFeedController.storedVideos(scope: .global, checksPosters: true, store: store)
    XCTAssertEqual(checked.map(\.video.id), [newer.id, older.id], "Videos without a poster still wait to be checked")
    XCTAssertFalse(checked.contains(where: \.isReady), "Neither has a poster on disk")
  }

  func testAnArticleRepostWithOnlyAnAddressIsReadFromTheStore() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let repost = try event(bob, kind: 16, tags: [
      EventTag(id: "a", otherInformation: articleCoordinate),
      EventTag(id: "p", otherInformation: articleAuthor),
    ], at: 120)
    try await store.insert([repost])

    let row = try XCTUnwrap(FeedStoreReader.items(ids: [repost.id], store: store).first)
    guard case .address(let article)? = row.repostedArticle else {
      return XCTFail("Expected an article address")
    }
    XCTAssertEqual(article.coordinate, articleCoordinate)
    XCTAssertEqual(article.relayHints, [])
    XCTAssertEqual(row.eventId, articleCoordinate)
    XCTAssertEqual(row.pubkey, articleAuthor)
    XCTAssertEqual(row.repost?.publicKey, repost.publicKey)

    let crew = FeedStoreReader.items(
      scope: .crew(pubkeys: [articleAuthor]), through: Date(timeIntervalSince1970: 1_000),
      limit: 10, store: store
    )
    XCTAssertEqual(crew.map(\.id), [repost.id])
  }

  func testSignedArticleRepostKeepsTheExactEditionAfterAnEditAndHonorsDeletion() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let identifier = EventTag(id: "d", otherInformation: "first-edition")
    let article = try event(alice, kind: 30023, tags: [
      identifier,
      EventTag(id: "title", otherInformation: "First title"),
      EventTag(id: "summary", otherInformation: "First summary"),
    ], content: "The original article", at: 100)
    let edited = try event(alice, kind: 30023, tags: [
      identifier, EventTag(id: "title", otherInformation: "Edited title"),
    ], content: "The updated article", at: 130)
    let tag = EventTag(id: "e", otherInformation: article.id, "wss://relay.example")
    let signedCopy = String(decoding: try JSONEncoder().encode(article), as: UTF8.self)
    let repost = try event(bob, kind: 16, tags: [tag], content: signedCopy, at: 120)

    try await store.insert([article, repost, edited])
    let superseded = try await store.event(id: article.id)
    XCTAssertNil(superseded)
    let liveRow = try XCTUnwrap(FeedItem(networkEvent: repost))
    let row = try XCTUnwrap(FeedStoreReader.items(ids: [repost.id], store: store).first)
    guard case .version(let reference, let original)? = row.repostedArticle else {
      return XCTFail("Expected the exact signed edition")
    }
    XCTAssertEqual(liveRow.repostedArticle, row.repostedArticle)
    XCTAssertEqual(original.title, "First title")
    XCTAssertEqual(original.summary, "First summary")
    XCTAssertEqual(reference.id, article.id)
    XCTAssertEqual(reference.publicKey, article.publicKey)
    XCTAssertEqual(reference.kind, 30023)
    XCTAssertEqual(reference.relayHints, ["wss://relay.example"])
    XCTAssertEqual(row.eventId, article.id)
    XCTAssertEqual(row.repost?.reference.id, repost.id)
    XCTAssertEqual(row.repost?.originalReference, reference)
    XCTAssertNil(row.unresolvedRepostReference)
    XCTAssertNil(row.standaloneNoteItem)
    XCTAssertNil(ThreadReplyContext(feedItem: row))
    let link = try XCTUnwrap(row.repostedArticle?.encodedIdentifier)
    XCTAssertTrue(link.hasPrefix("nevent1"))
    XCTAssertEqual(NostrPastedIdentifier("nostr:\(link)"), .event(reference))
    XCTAssertNil(FeedItem(networkEvent: article))

    try await store.insert([event(alice, kind: 5, tags: [tag], at: 140)])
    XCTAssertTrue(FeedStoreReader.items(ids: [repost.id], store: store).isEmpty)
  }

  func testFixedArticleRequiresMatchingValidSignedContent() throws {
    let article = try event(alice, kind: 30023, tags: [
      EventTag(id: "d", otherInformation: "article"),
    ], content: "Original", at: 100)
    let target = EventTag(id: "e", otherInformation: article.id)
    let data = try JSONEncoder().encode(article)
    let signedCopy = String(decoding: data, as: UTF8.self)
    var forged = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    forged["content"] = "Tampered"
    let forgedCopy = String(decoding: try JSONSerialization.data(withJSONObject: forged), as: UTF8.self)
    let wrongID = EventTag(id: "e", otherInformation: String(repeating: "c", count: 64))
    let wrongAuthor = EventTag(id: "p", otherInformation: try publicKey(carol))
    let wrongKind = EventTag(id: "k", otherInformation: "20")
    let cases = [
      (16, [target], forgedCopy), (16, [target], ""), (16, [wrongID], signedCopy),
      (16, [target, wrongAuthor], signedCopy), (16, [target, wrongKind], signedCopy),
      (6, [target], signedCopy),
    ]
    for (kind, tags, copy) in cases {
      let repost = try event(bob, kind: kind, tags: tags, content: copy, at: 120)
      XCTAssertNil(NIP18.embeddedRepostEvent(from: repost))
      XCTAssertNil(FeedItem(networkEvent: repost)?.repostedArticle)
    }

    let expired = try event(alice, kind: 30023, tags: [
      EventTag(id: "d", otherInformation: "expired"),
      EventTag(id: "expiration", otherInformation: "110"),
    ], at: 100)
    let repost = try event(bob, kind: 16, tags: [EventTag(id: "e", otherInformation: expired.id)],
      content: String(decoding: try JSONEncoder().encode(expired), as: UTF8.self), at: 120
    )
    XCTAssertNil(FeedItem(networkEvent: repost))
  }

  func testOnlyAWellFormedArticleAddressMakesAnArticleRepost() throws {
    let noteID = String(repeating: "c", count: 64)
    func repost(kind: Int = 16, _ tags: [EventTag]) throws -> FeedItem? {
      FeedItem(networkEvent: try event(bob, kind: kind, tags: tags, at: 120))
    }

    XCTAssertNil(try repost([EventTag(id: "a", otherInformation: "30023:not-a-key:\(articleIdentifier)")]))
    XCTAssertNil(try repost([EventTag(id: "a", otherInformation: "30023:\(articleAuthor)")]))
    XCTAssertNil(try repost([EventTag(id: "a", otherInformation: "1:\(articleAuthor):not-addressable")]))
    XCTAssertNil(try repost(kind: 6, [EventTag(id: "a", otherInformation: articleCoordinate)]))

    let liveCoordinate = "30311:\(articleAuthor):live"
    let liveAddressOnly = try XCTUnwrap(try repost([
      EventTag(id: "a", otherInformation: liveCoordinate, "wss://live.example"),
    ]))
    XCTAssertNil(liveAddressOnly.repostedArticle)
    guard case .address(let liveAddress)? = liveAddressOnly.repostedAddress else {
      return XCTFail("Expected a generic addressable repost")
    }
    XCTAssertEqual(liveAddress.coordinate, liveCoordinate)
    XCTAssertEqual(liveAddress.relayHints, ["wss://live.example"])
    XCTAssertEqual(liveAddressOnly.kind, 30311)

    let liveEvent = try XCTUnwrap(try repost([
      EventTag(id: "e", otherInformation: noteID),
      EventTag(id: "k", otherInformation: "30311"),
      EventTag(id: "a", otherInformation: liveCoordinate),
    ]))
    XCTAssertNil(liveEvent.repostedArticle)
    XCTAssertEqual(liveEvent.repostedAddress, .address(NostrAddressReference(coordinate: liveCoordinate)!))
    XCTAssertNil(liveEvent.unresolvedRepostReference)

    let mismatchedKind = try XCTUnwrap(try repost([
      EventTag(id: "e", otherInformation: noteID),
      EventTag(id: "k", otherInformation: "1"),
      EventTag(id: "a", otherInformation: articleCoordinate),
    ]))
    XCTAssertNil(mismatchedKind.repostedArticle)
    XCTAssertNil(mismatchedKind.repostedAddress)
    XCTAssertEqual(mismatchedKind.unresolvedRepostReference?.kind, 1)

    let mismatchedLiveKind = try XCTUnwrap(try repost([
      EventTag(id: "e", otherInformation: noteID),
      EventTag(id: "k", otherInformation: "1"),
      EventTag(id: "a", otherInformation: liveCoordinate),
    ]))
    XCTAssertNil(mismatchedLiveKind.repostedAddress)
    XCTAssertEqual(mismatchedLiveKind.unresolvedRepostReference?.kind, 1)
  }

  private func video(kind: Int = 34236, clip: String = "clip", at timestamp: Int) throws -> Event {
    try event(alice, kind: kind, tags: [
      EventTag(id: "d", otherInformation: "Clip:one"),
      EventTag(id: "imeta", otherInformation: "url https://cdn.example/\(clip).mp4", "m video/mp4"),
    ], content: "Caption", at: timestamp)
  }

  func testAddressableVideoRepostsPlayTheSignedOrNewestEdition() throws {
    for kind in [34235, 34236] {
      let original = try video(kind: kind, at: 100)
      let coordinate = "\(kind):\(original.publicKey):Clip:one"
      let payload = try XCTUnwrap(String(data: JSONEncoder().encode(original), encoding: .utf8))
      let tags = [
        EventTag(id: "e", otherInformation: original.id),
        EventTag(id: "p", otherInformation: original.publicKey),
        EventTag(id: "k", otherInformation: String(kind)),
      ]

      let signed = try XCTUnwrap(
        FeedItem(networkEvent: event(bob, kind: 16, tags: tags, content: payload, at: 120)))
      XCTAssertNil(signed.repostedAddress)
      XCTAssertNil(signed.unresolvedRepostReference)
      XCTAssertEqual(signed.eventId, original.id)
      XCTAssertEqual(signed.kind, kind)
      guard case .video? = signed.typedContent else { return XCTFail("Expected the video post") }

      let byID = try XCTUnwrap(FeedItem(networkEvent: event(bob, kind: 16, tags: tags, at: 120)))
      XCTAssertEqual(byID.unresolvedRepostReference?.kind, kind)

      let byAddress = try XCTUnwrap(FeedItem(networkEvent: event(
        bob, kind: 16, tags: tags + [EventTag(id: "a", otherInformation: coordinate)], at: 120)))
      guard case .address(let address)? = byAddress.repostedAddress else {
        return XCTFail("Expected the video's address")
      }
      XCTAssertEqual(address.coordinate, coordinate)
      XCTAssertTrue(address.isVideo)
      XCTAssertEqual(byAddress.kind, kind)
    }
    XCTAssertFalse(try XCTUnwrap(NostrAddressReference(coordinate: articleCoordinate)).isVideo)
  }

  @MainActor
  func testVideoAddressOpensItsNewestStoredEditionUntilDeleted() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let old = try video(clip: "old", at: 100)
    let new = try video(clip: "new", at: 200)
    let address = try XCTUnwrap(NostrAddressReference.videoAddress(of: old))
    XCTAssertEqual(address.identifier, "Clip:one")
    XCTAssertNil(NostrAddressReference.videoAddress(of: try event(alice, kind: 22, at: 100)))

    let missing = await EmbeddedEventLookup.storedVideo(for: address, store: store)
    XCTAssertNil(missing)
    try await store.insert([old])
    let first = await EmbeddedEventLookup.storedVideo(for: address, store: store)
    XCTAssertEqual(first?.id, old.id)
    try await store.insert([new])
    try await store.insert([old])
    let edition = await EmbeddedEventLookup.storedVideo(for: address, store: store)
    let latest = try XCTUnwrap(edition)
    XCTAssertEqual(latest.id, new.id)
    XCTAssertEqual(latest.kind, 34236)
    guard case .video(let post)? = EmbeddedEventLookup.cachedLookupOnlyEvent(for: latest)?.content else {
      return XCTFail("Expected the edition ready to draw")
    }
    XCTAssertEqual(post.url.lastPathComponent, "new.mp4")
    // Only an answer from relays settles the address for the session.
    XCTAssertNil(EmbeddedEventLookup.cachedVideo(for: address))

    try await store.insert([try event(alice, kind: 5, tags: [
      EventTag(id: "a", otherInformation: address.coordinate),
      EventTag(id: "e", otherInformation: new.id),
    ], at: 300)])
    let deleted = await EmbeddedEventLookup.storedVideo(for: address, store: store)
    XCTAssertNil(deleted)
  }

  func testEditionsOfAVideoShareTheThreadOfItsAddress() throws {
    let old = try XCTUnwrap(ThreadItem(event: video(at: 100)))
    let new = try XCTUnwrap(ThreadItem(event: video(clip: "new", at: 200)))
    XCTAssertEqual(old.reference.canonicalKey, "a:34236:\(old.publicKey):Clip:one")
    XCTAssertEqual(new.reference.canonicalKey, old.reference.canonicalKey)
    XCTAssertEqual(new.reference.eventID, new.id)
    XCTAssertEqual(new.target.commentProtocol, .nip22)
  }

  func testNoteRepostsDoNotBecomeArticleRows() throws {
    let note = try event(alice, kind: 1, content: "alice", at: 100)
    let kind6 = try event(carol, kind: 6, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "p", otherInformation: note.publicKey),
    ], at: 120)
    let kind16 = try event(carol, kind: 16, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "p", otherInformation: note.publicKey),
      EventTag(id: "k", otherInformation: "1"),
    ], at: 130)

    for wrapper in [kind6, kind16] {
      let row = try XCTUnwrap(FeedItem(repostEvent: wrapper, originalEvent: note))
      XCTAssertNil(row.repostedArticle)
      XCTAssertNil(row.unresolvedRepostReference)
      XCTAssertEqual(row.content, "alice")
      XCTAssertEqual(row.kind, 1)
      XCTAssertEqual(row.eventId, note.id)
      XCTAssertNil(try XCTUnwrap(FeedItem(networkEvent: wrapper)).repostedArticle)
    }
  }

  func testCrewPagesHoldItsAuthorsAndRepostsOfThem() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let aliceNote = try event(alice, kind: 1, content: "alice", at: 100)
    let carolNote = try event(carol, kind: 1, content: "carol", at: 110)
    let repostOfAlice = try event(carol, kind: 6, tags: [
      EventTag(id: "e", otherInformation: aliceNote.id),
      EventTag(id: "p", otherInformation: aliceNote.publicKey),
    ], at: 120)
    try await store.insert([aliceNote, carolNote, repostOfAlice])

    let items = FeedStoreReader.items(
      scope: .crew(pubkeys: [try publicKey(alice)]),
      through: Date(timeIntervalSince1970: 1_000),
      limit: 10,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [repostOfAlice.id, aliceNote.id])
    let repost = try XCTUnwrap(items.first)
    XCTAssertNil(repost.unresolvedRepostReference, "The reposted note is read from the store")
    XCTAssertEqual(repost.content, "alice")
  }

  func testEmbeddedRepostDoesNotResurfaceAnOriginalDeletedByItsAuthor() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "deleted original", at: 100)
    let draft = NIP18.repost(
      eventID: note.id, publicKey: note.publicKey, eventKind: 1,
      originalEventJSON: String(decoding: try JSONEncoder().encode(note), as: UTF8.self)
    )
    let repost = try event(bob, kind: 6, tags: draft.tags, content: draft.content, at: 120)
    let tags = [EventTag(id: "e", otherInformation: note.id)]
    try await store.insert([note, repost, event(carol, kind: 5, tags: tags, at: 130)])
    XCTAssertEqual(FeedStoreReader.items(ids: [repost.id], store: store).first?.content, note.content)

    try await store.insert([event(alice, kind: 5, tags: tags, at: 140)])
    XCTAssertTrue(FeedStoreReader.items(ids: [repost.id], store: store).isEmpty)
  }

  func testVoiceAndPicturePostsKeepTheSameContentInDirectRowsAndReposts() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let audio = "https://media.example/voice.ogg"
    let voice = try event(alice, kind: 1222, tags: [
      EventTag(id: "imeta", otherInformation: "url \(audio)", "duration 10", "waveform 0 20 10"),
    ], content: audio, at: 100)
    let picture = try event(alice, kind: 20, tags: [
      EventTag(id: "title", otherInformation: "The coast"),
      EventTag(id: "imeta", otherInformation: "url https://media.example/coast.jpg", "dim 1200x800"),
    ], content: "A morning walk", at: 110)
    let bareDraft = NIP18.repost(eventID: voice.id, publicKey: voice.publicKey, eventKind: 1222)
    let bare = try event(bob, kind: 16, tags: bareDraft.tags, at: 120)
    let pictureJSON = String(decoding: try JSONEncoder().encode(picture), as: UTF8.self)
    let embeddedDraft = NIP18.repost(
      eventID: picture.id, publicKey: picture.publicKey, eventKind: 20, originalEventJSON: pictureJSON
    )
    let embedded = try event(carol, kind: 16, tags: embeddedDraft.tags, content: embeddedDraft.content, at: 130)
    let unresolved = try XCTUnwrap(FeedItem(networkEvent: bare))
    XCTAssertEqual(unresolved.unresolvedRepostReference?.kind, 1222)
    let quotedVoice = try XCTUnwrap(LookupOnlyEvent(event: voice)?.post)
    let hydrated = try XCTUnwrap(unresolved.resolvingRepost(with: quotedVoice))
    XCTAssertEqual(hydrated.id, bare.id)

    try await store.insert([voice, picture, bare, embedded])
    let rows = FeedStoreReader.items(
      scope: .crew(pubkeys: [voice.publicKey]), through: Date(timeIntervalSince1970: 1_000),
      limit: 10, store: store
    )
    XCTAssertEqual(rows.map(\.id), [embedded.id, bare.id, picture.id, voice.id])
    XCTAssertEqual(rows.map(\.kind), [20, 1222, 20, 1222])
    let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
    XCTAssertEqual(byID[embedded.id]?.typedContent, byID[picture.id]?.typedContent)
    XCTAssertEqual(byID[bare.id], hydrated)
    XCTAssertEqual(byID[voice.id], quotedVoice)
    XCTAssertEqual(rows.first?.tags, picture.tags.map(NostrTag.init(eventTag:)))
    XCTAssertEqual(rows.first?.eventId, picture.id)
    XCTAssertEqual(rows.first?.repost?.publicKey, embedded.publicKey)
    XCTAssertEqual(byID[embedded.id]?.nativeThreadTarget, byID[picture.id]?.nativeThreadTarget)
    let engagement = await EventEngagementReader.engagement(for: [voice.id, picture.id], store: store)
    XCTAssertEqual(engagement.reposterPublicKeys(of: voice.id), [bare.publicKey])
    XCTAssertEqual(engagement.reposterPublicKeys(of: picture.id), [embedded.publicKey])
  }

  func testRepostCompatibilityUsesTheSignedOriginalKindInCacheAndLiveRows() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let rootID = String(repeating: "b", count: 64)
    let parentAuthor = try publicKey(carol)
    let original = try event(alice, kind: 1111, tags: [
      EventTag(id: "E", otherInformation: rootID, "", parentAuthor),
      EventTag(id: "K", otherInformation: "1068"),
      EventTag(id: "P", otherInformation: parentAuthor),
      EventTag(id: "e", otherInformation: rootID, "", parentAuthor),
      EventTag(id: "k", otherInformation: "1068"),
      EventTag(id: "p", otherInformation: parentAuthor),
    ], content: "A poll comment", at: 100)
    let signedCopy = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
    let target = EventTag(id: "e", otherInformation: original.id, "wss://original.example")
    let actor = EventTag(id: "p", otherInformation: original.publicKey)
    let legacy = try event(bob, kind: 6, tags: [target], content: signedCopy, at: 110)
    let wrongHint = try event(bob, kind: 16, tags: [target, actor, EventTag(id: "k", otherInformation: "20")], at: 120)
    let noHints = try event(bob, kind: 16, tags: [target], at: 130)

    let item = try XCTUnwrap(FeedItem(networkEvent: legacy))
    XCTAssertNil(item.unresolvedRepostReference)
    XCTAssertEqual(item.repost?.kind, 6)
    XCTAssertEqual(item.standaloneNoteItem?.kind, 1111)
    XCTAssertNil(FeedItem(networkEvent: original, includeReplies: true))
    XCTAssertNil(FeedItem(networkEvent: noHints)?.unresolvedRepostReference?.kind)
    XCTAssertEqual(FeedItem(networkEvent: wrongHint)?.unresolvedRepostReference?.kind, 20)

    try await store.insert([original, legacy, wrongHint, noHints])
    let rows = FeedStoreReader.items(ids: [legacy.id, wrongHint.id, noHints.id], store: store)
    XCTAssertEqual(Set(rows.map(\.id)), Set([legacy.id, wrongHint.id, noHints.id]))
    for row in rows {
      XCTAssertEqual(row.eventId, original.id)
      XCTAssertEqual(row.pubkey, original.publicKey)
      XCTAssertEqual(row.kind, 1111)
      XCTAssertEqual(row.repost?.originalReference?.kind, 1111)
      XCTAssertEqual(row.nativeThreadTarget?.root.eventID, rootID)
      XCTAssertNil(row.unresolvedRepostReference)
    }
    let mismatchedAuthor = EventTag(id: "p", otherInformation: parentAuthor)
    let wrongAuthor = try event(bob, kind: 6, tags: [target, mismatchedAuthor], content: signedCopy, at: 140)
    XCTAssertNil(NIP18.embeddedRepostEvent(from: wrongAuthor))
    let unresolved = try XCTUnwrap(FeedItem(networkEvent: wrongAuthor))
    XCTAssertNil(unresolved.resolvingRepost(with: try XCTUnwrap(item.standaloneNoteItem)))
  }

  func testHashtagsMatchWithoutCaseAndTimeBoundsApply() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let tagged = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "Nostr")], content: "#Nostr", at: 100)
    let later = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "nostr")], content: "#nostr", at: 300)
    try await store.insert([tagged, later])

    let items = FeedStoreReader.items(
      scope: .verse(authors: [], hashtags: ["NOSTR"]),
      through: Date(timeIntervalSince1970: 200),
      limit: 10,
      store: store
    )

    XCTAssertEqual(items.map(\.id), [tagged.id])
  }

  func testScopedPageLimitCountsUniqueEventsAndBreaksTimestampTiesByID() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let tag = EventTag(id: "t", otherInformation: "nostr")
    let first = try event(alice, kind: 1, tags: [tag, tag], content: "first", at: 200)
    let second = try event(bob, kind: 1, tags: [tag], content: "second", at: 200)
    let third = try event(carol, kind: 1, tags: [tag], content: "third", at: 200)
    let older = try event(alice, kind: 1, tags: [tag], content: "older", at: 100)
    try await store.insert([third, second, first, older])
    let expectedIDs: [String] = Array([first.id, second.id, third.id].sorted().prefix(2))

    for authors in [Set<String>(), [try publicKey(alice)]] {
      let items = FeedStoreReader.items(
        scope: .verse(authors: authors, hashtags: ["nostr"]),
        through: Date(timeIntervalSince1970: 200),
        limit: 2,
        store: store
      )
      XCTAssertEqual(items.map(\.id), expectedIDs)
    }
  }

  func testARepostWithAForgedEmbeddedNoteFallsBackToItsReference() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let original = try event(alice, kind: 1, content: "real", at: 100)
    var json = try XCTUnwrap(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any]
    )
    json["content"] = "forged"
    let forgedJSON = String(decoding: try JSONSerialization.data(withJSONObject: json), as: UTF8.self)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: original.id),
      EventTag(id: "p", otherInformation: original.publicKey),
    ], content: forgedJSON, at: 120)

    XCTAssertNil(NIP18.embeddedRepostEvent(from: repost), "A forged embedded note is never used")
    XCTAssertEqual(
      FeedItem(networkEvent: repost)?.unresolvedRepostReference?.id, original.id,
      "A repost from a relay shows the reference, not the forged note"
    )
    let unresolved = FeedStoreReader.items(from: [repost], store: store)
    XCTAssertEqual(unresolved.first?.unresolvedRepostReference?.id, original.id)
    XCTAssertEqual(unresolved.first?.content, "")

    try await store.insert([original])
    let resolved = FeedStoreReader.items(from: [repost], store: store)
    XCTAssertEqual(resolved.first?.content, "real")
  }

  func testRepostsWithMultipleParticipantTagsResolveTheActualReplyAuthor() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let parent = try event(carol, kind: 1, content: "Parent", at: 100)
    let original = try event(alice, kind: 1, tags: [
      EventTag(id: "e", otherInformation: parent.id, "", "root", parent.publicKey),
      EventTag(id: "p", otherInformation: parent.publicKey),
    ], content: "A reply that was reposted", at: 110)
    let originalItem = try XCTUnwrap(FeedItem(networkEvent: original, includeReplies: true))
    let json = String(decoding: try JSONEncoder().encode(original), as: UTF8.self)
    let relay = "wss://source.example"
    let participant = EventTag(id: "p", otherInformation: parent.publicKey)
    let author = EventTag(id: "p", otherInformation: original.publicKey, relay)
    let targets = [
      EventTag(id: "e", otherInformation: original.id, relay, "root", original.publicKey),
      EventTag(id: "e", otherInformation: original.id, relay, original.publicKey),
      EventTag(id: "e", otherInformation: original.id, relay),
    ]
    try await store.insert([original])

    for (index, target) in targets.enumerated() {
      let tags = [participant, target, author]
      let embedded = try event(bob, kind: 6, tags: tags, content: json, at: 120 + index)
      let bare = try event(bob, kind: 6, tags: tags, at: 130 + index)
      XCTAssertEqual(NIP18.embeddedRepostEvent(from: embedded)?.id, original.id)
      let pending = try XCTUnwrap(FeedItem(networkEvent: bare))
      XCTAssertEqual(pending.unresolvedRepostReference?.publicKey, index == 2 ? nil : original.publicKey)
      XCTAssertEqual(pending.unresolvedRepostReference?.relayHints, [relay])
      let resolved = try XCTUnwrap(pending.resolvingRepost(with: originalItem))
      let live = try XCTUnwrap(FeedItem(networkEvent: embedded))
      try await store.insert([embedded, bare])
      let cached = FeedStoreReader.items(ids: [embedded.id, bare.id], store: store)
      XCTAssertEqual(Set(cached.map(\.id)), [embedded.id, bare.id])
      XCTAssertEqual(Set(cached), [resolved, live])
      for row in cached + [resolved, live] {
        XCTAssertNil(row.unresolvedRepostReference)
        XCTAssertEqual(row.pubkey, original.publicKey)
        XCTAssertEqual(row.eventId, original.id)
        XCTAssertEqual(row.kind, 1)
        XCTAssertEqual(row.content, original.content)
        XCTAssertEqual(row.tags, originalItem.tags)
        XCTAssertEqual(row.replyTo, parent.id)
        XCTAssertEqual(row.repost?.publicKey, embedded.publicKey)
        XCTAssertEqual(row.repost?.originalReference?.publicKey, original.publicKey)
      }
      let reference = NostrEventReference(id: original.id, kind: 1, publicKey: original.publicKey)
      XCTAssertEqual(NIP18.recoveredOriginal(from: embedded, matching: reference)?.id, original.id)
    }

    let wrongAuthor = try event(bob, kind: 6, tags: [targets[2], participant], content: json, at: 140)
    XCTAssertNil(NIP18.embeddedRepostEvent(from: wrongAuthor))
    XCTAssertNil(FeedItem(networkEvent: wrongAuthor)?.resolvingRepost(with: originalItem))
  }

  @MainActor
  func testCachedPagesComeFromTheStore() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let notes = try (0..<3).map { try event(alice, kind: 1, content: "note \($0)", at: 100 + $0) }
    try await store.insert(notes)

    let limited = HomeFeedController.cachedItems(
      scope: .global, through: Date(timeIntervalSince1970: 1_000),
      limit: 2, fetchLimit: 24, store: store
    )
    XCTAssertEqual(limited.map(\.id), notes.reversed().prefix(2).map(\.id))

    let all = HomeFeedController.cachedItems(
      scope: .global, through: Date(timeIntervalSince1970: 1_000),
      limit: 5, fetchLimit: 40, store: store
    )
    XCTAssertEqual(all.map(\.id), notes.reversed().map(\.id), "Nothing is added from elsewhere")
  }

  @MainActor
  func testAnEmptyFeedLoadsOnceTheStoreAddsARowItShows() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    let restoredCount = await controller.restoreCachedPage()
    XCTAssertEqual(restoredCount, 0)

    let note = try event(alice, kind: 1, content: "first", at: Int(Date().timeIntervalSince1970) - 60)
    try await store.insert([note])
    controller.receiveStoredEvents([note])

    XCTAssertEqual(controller.visibleItems.map(\.id), [note.id])
  }

  @MainActor
  func testAFoundNoteCompletesItsRepostRowInPlace() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let now = Int(Date().timeIntervalSince1970)
    let note = try event(alice, kind: 1, content: "the note", at: now - 120)
    let repost = try event(bob, kind: 6, tags: [
      EventTag(id: "e", otherInformation: note.id),
      EventTag(id: "p", otherInformation: note.publicKey),
    ], at: now - 60)
    try await store.insert([repost])
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    await controller.restoreCachedPage()
    XCTAssertEqual(controller.visibleItems.first?.unresolvedRepostReference?.id, note.id)

    controller.completeRepost(repost.id, with: try XCTUnwrap(FeedItem(networkEvent: note)))

    let row = try XCTUnwrap(controller.visibleItems.first)
    XCTAssertEqual(controller.visibleItems.count, 1)
    XCTAssertEqual(row.id, repost.id)
    XCTAssertNil(row.unresolvedRepostReference)
    XCTAssertEqual(row.content, "the note")
    XCTAssertEqual(row.repost?.publicKey, repost.publicKey)
  }

  @MainActor
  func testOlderHomePagesUseTheLocalStoreAndKeepTheirScope() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let now = Int(Date().timeIntervalSince1970)
    let author = try publicKey(alice)
    let older = try event(alice, kind: 1, tags: [EventTag(id: "t", otherInformation: "swift")],
      content: "Earlier", at: now - 120)
    let other = try event(bob, kind: 1, content: "Other author", at: now - 130)
    let newest = try (0..<12).map { index in
      try event(alice, kind: 1, tags: [EventTag(id: "t", otherInformation: "swift")],
        content: "Fresh \(index)", at: now - index)
    }
    try await store.insert(newest + [older, other])

    let scopes: [FeedScope] = [
      .global, .crew(pubkeys: [author]), .verse(authors: [], hashtags: ["swift"])
    ]
    for scope in scopes {
      let controller = HomeFeedController(
        store: store, ingester: RelayEventIngester(store: store),
        loadOlderPage: { _, _, _, _, _, _ in
          XCTFail("The older posts are already on the device")
          return FeedPage(items: [], cursor: nil, exhausted: true)
        }
      )
      controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
      controller.setScope(scope, bootstrapImmediately: false)
      await controller.restoreCachedPage()
      XCTAssertEqual(controller.visibleItems.map(\.id), newest.map(\.id))

      let pageAppended = expectation(description: "Older rows for \(scope.debugDescription)")
      let observer = controller.$isLoadingOlder.dropFirst().filter { !$0 }.first()
        .sink { _ in pageAppended.fulfill() }
      controller.loadOlder(automatically: true)
      XCTAssertTrue(controller.isLoadingOlder, "The caller returns while the store prepares the page")
      await fulfillment(of: [pageAppended], timeout: 3)
      withExtendedLifetime(observer) {}

      let expected: [String] = scope == .global ? [older.id, other.id] : [older.id]
      let olderIDs = controller.visibleItems.dropFirst(newest.count).map(\.id)
      XCTAssertEqual(olderIDs, expected)
      XCTAssertFalse(controller.isLoadingOlder)
    }
  }

  @MainActor
  func testNewPostsCounterInsertsOnlyTheEligibleBatchItDisplayed() throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let now = Int(Date().timeIntervalSince1970)
    let tag = EventTag(id: "t", otherInformation: "swift")
    let first = try event(alice, kind: 1, tags: [tag], content: "First", at: now - 4)
    let second = try event(bob, kind: 1, tags: [tag], content: "Second", at: now - 3)
    let later = try event(bob, kind: 1, tags: [tag], content: "Later", at: now)
    let reply = try event(
      alice, kind: 1, tags: [tag, EventTag(id: "e", otherInformation: first.id, "", "reply")],
      content: "A reply", at: now - 2
    )
    let outside = try event(alice, kind: 1, content: "Outside My Verse", at: now - 1)
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store))
    controller.setScope(.verse(authors: [], hashtags: ["swift"]), bootstrapImmediately: false)

    controller.stagePendingNewerItems(
      [first, second, second, reply, outside].compactMap { FeedItem(networkEvent: $0, includeReplies: true) }
    )
    let displayedItems = controller.pendingNewerItems
    XCTAssertEqual(displayedItems.map(\.id), [second.id, first.id])

    controller.stagePendingNewerItems([try XCTUnwrap(FeedItem(networkEvent: later))])
    XCTAssertEqual(controller.presentPendingNewerItems(displayedItems), 2)
    XCTAssertEqual(controller.visibleItems.map(\.id), [second.id, first.id])
    XCTAssertEqual(controller.pendingNewerItems.map(\.id), [later.id])
  }

  @MainActor
  func testMyVerseCounterDropsPostsAlreadyShownDuringCacheRestore() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let now = Int(Date().timeIntervalSince1970)
    let tag = EventTag(id: "t", otherInformation: "swift")
    let notes = try (0..<4).map { index in
      try event(alice, kind: 1, tags: [tag], content: "Post \(index)", at: now - 10 + index)
    }
    let controller = HomeFeedController(store: store, ingester: RelayEventIngester(store: store),
      loadLatestPage: { _, _, _, _, _, _ in
        XCTFail("A promised post can be revealed from the queue without relays")
        return FeedPage(items: [], cursor: nil, exhausted: false, hasUnansweredSources: true)
      }
    )
    controller.configure(nostrData: .shared, allowsExternalRelayReads: false)
    controller.setScope(.verse(authors: [], hashtags: ["swift"]), bootstrapImmediately: false)
    controller.stagePendingNewerItems(notes.compactMap { FeedItem(networkEvent: $0) })

    try await store.insert(Array(notes.prefix(3)))
    await controller.restoreCachedPage()

    XCTAssertEqual(controller.visibleItems.count, 3)
    XCTAssertEqual(controller.pendingNewerItems.map(\.id), [notes[3].id])
    let result = await controller.loadNextPost { _ in true }
    XCTAssertEqual(result, .updated(newerCount: 1))
    XCTAssertEqual(controller.visibleItems.first?.id, notes[3].id)
    XCTAssertTrue(controller.pendingNewerItems.isEmpty)
  }

  func testHashtagSuggestionsCountEachStoredNoteOnce() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let first = try event(alice, kind: 1, tags: [
      EventTag(id: "t", otherInformation: "#Nostr"),
      EventTag(id: "t", otherInformation: "nostr"),
    ], content: "first", at: 200)
    let second = try event(bob, kind: 1, tags: [EventTag(id: "t", otherInformation: "nostr")], content: "second", at: 210)
    let third = try event(carol, kind: 1, tags: [EventTag(id: "t", otherInformation: "swiftui")], content: "third", at: 190)
    try await store.insert([first, second, third])

    let counts = HashtagCompletion.cachedCounts(noteLimit: 10, store: store)
    XCTAssertEqual(counts["nostr"], 2, "Once per note")
    XCTAssertEqual(counts["swiftui"], 1)

    let newest = HashtagCompletion.cachedCounts(noteLimit: 2, store: store)
    XCTAssertEqual(newest["nostr"], 2, "Only the newest notes count")
    XCTAssertNil(newest["swiftui"])
  }
}
