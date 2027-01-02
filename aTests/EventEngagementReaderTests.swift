import Foundation
import GRDB
import NostrKit
import SwiftData
import XCTest

@testable import a

final class EventEngagementReaderTests: XCTestCase {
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

  private func eTag(_ id: String, marker: String? = nil) -> EventTag {
    marker.map { EventTag(id: "e", otherInformation: id, "", $0) }
      ?? EventTag(id: "e", otherInformation: id)
  }

  func testRepostsAndDirectRepliesCountForTheNoteTheyPointAt() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let root = try event(alice, kind: 1, content: "root", at: 100)
    let reply = try event(bob, kind: 1, tags: [eTag(root.id, marker: "root")], content: "reply", at: 110)
    let nested = try event(carol, kind: 1, tags: [
      eTag(root.id, marker: "root"), eTag(reply.id, marker: "reply"),
    ], content: "nested", at: 120)
    let mention = try event(carol, kind: 1, tags: [eTag(root.id, marker: "mention")], content: "quote", at: 130)
    let repost = try event(bob, kind: 6, tags: [
      eTag(root.id), EventTag(id: "p", otherInformation: root.publicKey),
    ], at: 140)
    try await store.insert([root, reply, nested, mention, repost])

    let engagement = await EventEngagementReader.engagement(for: [root.id, reply.id], store: store)

    XCTAssertEqual(engagement.replyIDs(to: root.id), [reply.id], "Only the direct reply, not the nested one or the mention")
    XCTAssertEqual(engagement.replyIDs(to: reply.id), [nested.id])
    XCTAssertEqual(engagement.reposterPublicKeys(of: root.id), [repost.publicKey.lowercased()])
    XCTAssertTrue(engagement.hasReply(to: root.id, by: reply.publicKey.uppercased()))
    XCTAssertFalse(engagement.hasReply(to: root.id, by: nested.publicKey))
  }

  func testNIP22CommentsCountForTheEventOrCommentTheyAnswer() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let picture = try event(alice, kind: 20, content: "picture", at: 100)
    let pictureReference = ThreadReference.event(
      id: picture.id, kind: 20, publicKey: picture.publicKey, relayHints: []
    )
    let comment = try PostEventContent(
      privateKeyHex: bob,
      draft: NIP22ThreadStrategy().makeReplyDraft(
        content: "comment",
        target: ThreadTarget(
          focused: pictureReference, root: pictureReference,
          commentProtocol: .nip22, participantPublicKeys: [picture.publicKey]
        ),
        parseProfileMentions: false
      )
    ).event
    let commentReference = ThreadReference.event(
      id: comment.id, kind: 1111, publicKey: comment.publicKey, relayHints: []
    )
    let nested = try PostEventContent(
      privateKeyHex: carol,
      draft: NIP22ThreadStrategy().makeReplyDraft(
        content: "nested",
        target: ThreadTarget(
          focused: commentReference, root: pictureReference,
          commentProtocol: .nip22, participantPublicKeys: [picture.publicKey, comment.publicKey]
        ),
        parseProfileMentions: false
      )
    ).event
    try await store.insert([picture, comment, nested])

    let engagement = await EventEngagementReader.engagement(for: [picture.id, comment.id], store: store)

    XCTAssertEqual(engagement.replyIDs(to: picture.id), [comment.id], "Not the nested comment")
    XCTAssertEqual(engagement.replyIDs(to: comment.id), [nested.id])
    XCTAssertTrue(EventEngagementReader.touches([nested], eventIDs: [comment.id]))
  }

  func testLikesCountForTheNoteTheirLastETagNames() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let other = try event(alice, kind: 1, content: "other", at: 101)
    let like = try event(bob, kind: 7, tags: [
      eTag(other.id), eTag(note.id), EventTag(id: "p", otherInformation: note.publicKey),
    ], content: "+", at: 110)
    let heart = try event(carol, kind: 7, tags: [eTag(note.id)], content: "\u{2764}\u{FE0F}", at: 120)
    let emoji = try event(carol, kind: 7, tags: [eTag(other.id)], content: "🤙", at: 130)
    try await store.insert([note, other, like, heart, emoji])

    let engagement = await EventEngagementReader.engagement(for: [note.id, other.id], store: store)

    XCTAssertEqual(
      engagement.likerPublicKeys(of: note.id),
      [like.publicKey.lowercased(), heart.publicKey.lowercased()]
    )
    XCTAssertTrue(engagement.likerPublicKeys(of: other.id).isEmpty, "An unrelated emoji does not count as a like")
    XCTAssertEqual(NostrReaction(event: like)?.reactedEventId, note.id)
    XCTAssertEqual(NostrReaction(event: like)?.targetPublicKey, note.publicKey)
    XCTAssertTrue(EventEngagementReader.touches([heart], eventIDs: [note.id]))
  }

  func testEmptyReactionCountsAsALikeEverywhere() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let like = try event(bob, kind: 7, tags: [eTag(note.id)], content: "", at: 110)
    try await store.insert([note, like])
    let result = await EventEngagementReader.engagement(for: [note.id], store: store)
    XCTAssertEqual(result.likerPublicKeys(of: note.id), [like.publicKey])
    XCTAssertEqual(result.reactors(to: note.id).first?.reaction, "")
    let refs = await EventEngagementReader.likeReferences(for: note.id, by: like.publicKey, store: store)
    XCTAssertEqual(refs.map(\.id), [like.id])
    var tally = VideoLikeTally()
    tally.record(like, among: [note.id])
    XCTAssertEqual(tally.count(for: note.id), 1)
    XCTAssertEqual(PostAttribution.Mark(reaction: ""), .symbol(PostAttribution.likeSymbol))
    XCTAssertFalse(NostrReaction.isLike("-"))
    XCTAssertFalse(NostrReaction.isLike("🤙"))
  }

  func testParticipantStatusRequiresEveryRelayAndAnUncappedPage() {
    let limit = VideoLikeCounter.reactionLimitPerQuery
    XCTAssertEqual(ParticipantStatus.relayResult([], largestPage: 0), .unavailable)
    for outcome in [SourceOutcome.failed, .cancelled, .timedOut, .deferred, .refused] {
      XCTAssertEqual(ParticipantStatus.relayResult([.answered, outcome], largestPage: 0), .unavailable)
    }
    XCTAssertEqual(ParticipantStatus.relayResult([.answered], largestPage: 0), .complete)
    XCTAssertEqual(ParticipantStatus.relayResult([.answered, .answered], largestPage: limit), .limited)
    XCTAssertEqual(ParticipantStatus.relayResult([.answered], largestPage: limit - 1), .complete)
    for status in [ParticipantStatus.loading, .limited, .unavailable] {
      XCTAssertEqual(EventParticipantKind.reactions.countLabel(0, status: status), "Reactions")
    }
    XCTAssertEqual(EventParticipantKind.reactions.countLabel(0, status: .complete), "0 Reactions")
    XCTAssertEqual(EventParticipantKind.reposts.countLabel(2, status: .limited), "2+ Reposts")
  }

  func testParticipantStoreBoundsAreIndependent() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let first = try event(bob, kind: 7, tags: [eTag(note.id)], at: 110)
    let second = try event(carol, kind: 7, tags: [eTag(note.id)], at: 120)
    let repost = try event(carol, kind: 6, tags: [eTag(note.id)], at: 130)
    try await store.insert([note, first, second, repost])
    let page = await EventEngagementReader.engagement(for: [note.id], store: store, limit: 1)
    XCTAssertEqual(page.localStatus[.reactions], .limited)
    XCTAssertEqual(page.reactors(to: note.id).map(\.publicKey), [second.publicKey])
    XCTAssertEqual(page.localStatus[.reposts], .complete)
    let another = try event(bob, kind: 6, tags: [eTag(note.id)], at: 140)
    try await store.insert([another])
    let next = await EventEngagementReader.engagement(for: [note.id], store: store, limit: 1)
    XCTAssertEqual(next.localStatus[.reposts], .limited)
  }

  @MainActor
  func testOfflineParticipantsKeepCachedPeopleWithoutReportingAnEmptySuccess() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let model = StoredEngagementModel(store: store, ingester: RelayEventIngester(store: store))
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let like = try event(bob, kind: 7, tags: [eTag(note.id)], at: 110)
    try await store.insert([note, like])
    XCTAssertEqual(model.status(for: .reposts), .loading)
    await model.loadParticipants(for: note.id, relays: [])
    XCTAssertEqual(model.status(for: .reposts), .unavailable)
    XCTAssertTrue(model.people(for: .reposts).isEmpty)
    XCTAssertEqual(model.status(for: .reactions), .unavailable)
    XCTAssertEqual(model.people(for: .reactions).map(\.publicKey), [like.publicKey])
  }

  func testReactionsToAProfileAreNamedAndOpenTheReactor() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let profile = try event(alice, kind: 0, content: "{}", at: 100)
    let note = try event(alice, kind: 1, content: "note", at: 101)
    try await store.insert([profile, note])
    let owner = profile.publicKey
    let profileEventIDs = store.profileEventIDsNow(publicKeys: [owner])
    XCTAssertEqual(profileEventIDs, [profile.id])

    let pTag = EventTag(id: "p", otherInformation: owner)
    let oldProfileID = String(repeating: "f", count: 64)
    func item(_ tags: [EventTag], _ content: String = "+") throws -> ActivityItem {
      try XCTUnwrap(ActivityItem(
        event: try event(bob, kind: 7, tags: tags + [pTag], content: content, at: 110),
        targetPublicKey: owner,
        profileEventIDs: profileEventIDs
      ))
    }

    let marked = try item([eTag(oldProfileID), EventTag(id: "k", otherInformation: "0")])
    let addressed = try item([eTag(oldProfileID), EventTag(id: "a", otherInformation: "0:\(owner):")])
    let unmarked = try item([eTag(profile.id)])
    for like in [marked, addressed, unmarked] {
      XCTAssertEqual(like.kind, .reaction)
      XCTAssertEqual(like.context, "liked your profile")
      XCTAssertEqual(like.relatedEventKind, 0)
      XCTAssertEqual(like.route, .profile(publicKey: like.actorPublicKey))
      XCTAssertTrue(ActivityScope(publicKey: owner, kinds: [.reaction]).matches(like))
    }

    let emoji = try item([eTag(profile.id), EventTag(id: "k", otherInformation: "0")], "🤙")
    XCTAssertEqual(emoji.context, "reacted to your profile")
    XCTAssertEqual(emoji.detail, "🤙")

    let onNote = try item([eTag(note.id), EventTag(id: "k", otherInformation: "1")])
    XCTAssertEqual(onNote.context, "liked your post")
    XCTAssertEqual(onNote.route, .event(reference: NostrEventReference(id: note.id)))
  }

  @MainActor
  func testOwnReactionPagesUseAnInclusiveBoundForOneAuthor() throws {
    let json = try XCTUnwrap(OwnReactionBackfill.filterJSON(publicKey: alice, until: 90, limit: 20))
    let filter = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
    )
    XCTAssertEqual(filter["kinds"] as? [Int], [7])
    XCTAssertEqual(filter["authors"] as? [String], [alice])
    XCTAssertEqual(filter["limit"] as? Int, 20)
    XCTAssertEqual(filter["until"] as? Int, 90)
  }

  @MainActor
  func testMigratesTwoAccountsAndResumesOnlyTheFailedReactionSource() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let notes = try (0..<6).map { index in
      try event(carol, kind: 1, content: "note \(index)", at: 100 + index)
    }
    let timestamps = [210, 209, 209, 209, 200, 190]
    let likes = try notes.enumerated().map { index, note in
      try event(
        index == 5 ? bob : alice, kind: 7, tags: [eTag(note.id)],
        content: "+", at: timestamps[index]
      )
    }
    let aliceKey = likes[0].publicKey
    let bobKey = likes[5].publicKey
    let swiftDataURL = directory.appendingPathComponent("legacy.store")
    let currentSchema = Schema([RUserProfile.self, RDirectMessage.self, RelayItem.self])
    try writeLegacyReactionStore(at: swiftDataURL, notes: notes, likes: likes)
    let migrated = try ModelContainer(
      for: currentSchema,
      configurations: [ModelConfiguration(schema: currentSchema, url: swiftDataURL)]
    )
    let context = ModelContext(migrated)
    XCTAssertEqual(Set(try context.fetch(FetchDescriptor<RUserProfile>()).map(\.publicKey)), [aliceKey, bobKey])
    XCTAssertEqual(try context.fetch(FetchDescriptor<RDirectMessage>()).map(\.content), ["Existing conversation"])

    let aliceRelay = try XCTUnwrap(URL(string: "wss://alice.example"))
    let flakyRelay = try XCTUnwrap(URL(string: "wss://flaky.example"))
    let bobRelay = try XCTUnwrap(URL(string: "wss://bob.example"))
    let aliceStable = OwnReactionBackfill.Source(publicKey: aliceKey, relayURL: aliceRelay)
    let aliceFlaky = OwnReactionBackfill.Source(publicKey: aliceKey, relayURL: flakyRelay)
    let bobStable = OwnReactionBackfill.Source(publicKey: bobKey, relayURL: bobRelay)
    let sources = try configuredReactionSources(
      alice: aliceStable, flaky: aliceFlaky, bob: bobStable, container: migrated
    )
    let fixture = ReactionRelayFixture(events: [
      aliceStable: [likes[4]], aliceFlaky: Array(likes[0...3]), bobStable: [likes[5]],
    ], failingSource: aliceFlaky)
    let eventStorePath = directory.appendingPathComponent("events.sqlite").path
    let targets = Set(notes.map(\.id))

    do {
      let store = try NostrEventStore(writer: DatabaseQueue(path: eventStorePath))
      let backfill = OwnReactionBackfill(
        store: store, ingester: RelayEventIngester(store: store), pageSize: 2, fetchPage: fixture.fetch
      )
      await backfill.run(sources: sources)
      let aliceProgress = try await store.ownReactionBackfillProgress(for: aliceStable)
      let flakyProgress = try await store.ownReactionBackfillProgress(for: aliceFlaky)
      let bobProgress = try await store.ownReactionBackfillProgress(for: bobStable)
      XCTAssertEqual(aliceProgress, .finished)
      XCTAssertEqual(flakyProgress, .through(209), "A disconnect after a partial page must not move its cursor")
      XCTAssertEqual(bobProgress, .finished)
      let engagement = await EventEngagementReader.engagement(for: targets, store: store)
      XCTAssertEqual(engagement.likerPublicKeys(of: notes[4].id), [aliceKey])
      XCTAssertEqual(engagement.likerPublicKeys(of: notes[5].id), [bobKey])
      XCTAssertEqual(notes[0...3].filter { engagement.likerPublicKeys(of: $0.id).isEmpty }.count, 1)
    }

    // Reopen the on-disk event store as an app restart would.
    let reopened = try NostrEventStore(writer: DatabaseQueue(path: eventStorePath))
    fixture.requests.removeAll()
    fixture.isFailing = false
    let backfill = OwnReactionBackfill(
      store: reopened, ingester: RelayEventIngester(store: reopened), pageSize: 2, fetchPage: fixture.fetch
    )
    await backfill.run(sources: sources)
    XCTAssertEqual(Set(fixture.requests.map(\.source)), [aliceFlaky])
    XCTAssertEqual(fixture.requests.first?.until, 209)
    XCTAssertTrue(fixture.requests.contains { $0.until == 209 && $0.limit > 2 }, "A full boundary second needs another page")
    let engagement = await EventEngagementReader.engagement(for: targets, store: reopened)
    for (note, like) in zip(notes, likes) {
      XCTAssertEqual(engagement.likerPublicKeys(of: note.id), [like.publicKey])
    }
    let finalProgress = try await reopened.ownReactionBackfillProgress(for: aliceFlaky)
    let storedCount = try await reopened.count(matching: StoreFilter(kinds: [7]))
    XCTAssertEqual(finalProgress, .finished)
    XCTAssertEqual(storedCount, likes.count, "Overlapping pages must not duplicate reactions")

    fixture.requests.removeAll()
    await backfill.run(sources: sources)
    XCTAssertTrue(fixture.requests.isEmpty)
    try await reopened.removeAll()
    let cleared = try await reopened.ownReactionBackfillProgress(for: aliceFlaky)
    XCTAssertEqual(cleared, .start)
  }

  @MainActor
  private func writeLegacyReactionStore(at url: URL, notes: [Event], likes: [Event]) throws {
    let schema = Schema([RUserProfile.self, RDirectMessage.self, RelayItem.self, RReaction.self])
    let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url)])
    let context = ModelContext(container)
    for (note, like) in zip(notes, likes) {
      context.insert(RReaction(note: note, like: like))
    }
    let aliceKey = likes[0].publicKey
    let bobKey = likes[5].publicKey
    context.insert(RUserProfile(publicKey: aliceKey, name: "Alice"))
    context.insert(RUserProfile(publicKey: bobKey, name: "Bob"))
    context.insert(RDirectMessage(
      id: "legacy-message",
      conversationID: "legacy-conversation",
      senderPublicKey: aliceKey,
      recipientPublicKey: bobKey,
      content: "Existing conversation",
      createdAt: Date(timeIntervalSince1970: 120)
    ))
    try context.save()
  }

  @MainActor
  private func configuredReactionSources(
    alice: OwnReactionBackfill.Source,
    flaky: OwnReactionBackfill.Source,
    bob: OwnReactionBackfill.Source,
    container: ModelContainer
  ) throws -> [OwnReactionBackfill.Source] {
    let defaults = UserDefaults.standard
    let keys = [
      "storedRelays.items.v1.owner",
      "storedRelays.activeOwner.v2",
      "storedRelays.adoptedPublishedRelayOwners.v1",
      "storedRelays.items.v2.\(alice.publicKey)",
      "storedRelays.items.v2.\(bob.publicKey)",
    ]
    let original = keys.map { (key: $0, value: defaults.object(forKey: $0)) }
    keys.forEach(defaults.removeObject(forKey:))
    defaults.set(alice.publicKey, forKey: keys[0])
    defer {
      for entry in original { defaults.set(entry.value, forKey: entry.key) }
    }
    let relays = StoredRelays(modelContainer: container)
    relays.activate(ownerPublicKey: alice.publicKey)
    XCTAssertTrue(relays.activateOrAdd(address: alice.relayURL.absoluteString))
    XCTAssertTrue(relays.activateOrAdd(address: flaky.relayURL.absoluteString))
    relays.activate(ownerPublicKey: bob.publicKey)
    XCTAssertTrue(relays.activateOrAdd(address: bob.relayURL.absoluteString))

    let sources = try [alice.publicKey, bob.publicKey].flatMap { key in
      try relays.activeRelayAddresses(for: key).map { address in
        let url = try XCTUnwrap(URL(string: address))
        return OwnReactionBackfill.Source(publicKey: key, relayURL: url)
      }
    }
    XCTAssertEqual(Set(sources), [alice, flaky, bob])
    XCTAssertEqual(relays.activeOwnerPublicKey, bob.publicKey)
    return sources
  }

  func testOnlyRepostsRepliesAndReactionsOfShownNotesTouchThem() throws {
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let reply = try event(bob, kind: 1, tags: [eTag(note.id)], content: "reply", at: 110)
    let reaction = try event(bob, kind: 7, tags: [eTag(note.id)], content: "+", at: 120)
    let report = try event(bob, kind: 1984, tags: [eTag(note.id)], content: "", at: 130)

    XCTAssertTrue(EventEngagementReader.touches([reply], eventIDs: [note.id]))
    XCTAssertTrue(EventEngagementReader.touches([reaction], eventIDs: [note.id]))
    XCTAssertFalse(EventEngagementReader.touches([report], eventIDs: [note.id]))
    XCTAssertFalse(EventEngagementReader.touches([reply], eventIDs: ["other"]))
  }

  func testThePostScreenDateHasTheTimeAndTheWholeDate() throws {
    let date = Date(timeIntervalSince1970: 1_798_759_920)
    let zone = try XCTUnwrap(TimeZone(identifier: "America/Argentina/Buenos_Aires"))
    func label(_ locale: String) -> String {
      EventDateFormatting.detailLabel(for: date, locale: Locale(identifier: locale), timeZone: zone)
        .replacingOccurrences(of: "\u{202F}", with: " ")
        .replacingOccurrences(of: "\u{A0}", with: " ")
    }
    XCTAssertEqual(label("en_US"), "8:32 PM · Dec 31, 2026")
    XCTAssertEqual(label("es_ES"), "20:32 · 31 dic 2026")
  }

  func testClientNameComesFromTheFirstClientTag() {
    func name(_ values: [String]...) -> String? {
      NIP89.clientName(
        in: [NostrTag(id: "t", values: ["client"])] + values.map { NostrTag(id: "client", values: $0) })
    }
    XCTAssertEqual(name(["Amethyst", "31990:abc:1", "wss://relay.example"], ["Other"]), "Amethyst")
    XCTAssertEqual(name(["  My\n app "]), "My app")
    XCTAssertEqual(name([String(repeating: "a", count: 90)])?.count, NIP89.maximumClientNameLength)
    XCTAssertNil(name())
    XCTAssertNil(name([]))
    XCTAssertNil(name([" "]))
    XCTAssertNil(name(["31990:abc:1"]))
  }

  func testPeopleAreListedOnceNewestFirstWithTheirNewestReaction() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let note = try event(alice, kind: 1, content: "note", at: 100)
    let like = try event(bob, kind: 7, tags: [eTag(note.id)], content: "+", at: 110)
    let emoji = try event(bob, kind: 7, tags: [eTag(note.id)], content: "🤙", at: 130)
    let dislike = try event(carol, kind: 7, tags: [eTag(note.id)], content: "-", at: 120)
    let repost = try event(carol, kind: 6, tags: [eTag(note.id)], at: 140)
    let genericRepost = try event(carol, kind: 16, tags: [eTag(note.id)], at: 150)
    let olderRepost = try event(bob, kind: 6, tags: [eTag(note.id)], at: 145)
    try await store.insert([note, like, emoji, dislike, repost, genericRepost, olderRepost])

    let engagement = await EventEngagementReader.engagement(for: [note.id], store: store)

    let reactors = engagement.reactors(to: note.id)
    XCTAssertEqual(reactors.map(\.publicKey), [emoji.publicKey, dislike.publicKey])
    XCTAssertEqual(reactors.map(\.reaction), ["🤙", "-"])
    XCTAssertEqual(
      engagement.likerPublicKeys(of: note.id), [like.publicKey], "An emoji does not take the like back")
    let reposters = engagement.reposters(of: note.id)
    XCTAssertEqual(reposters.map(\.publicKey), [genericRepost.publicKey, olderRepost.publicKey])
    XCTAssertEqual(reposters.first?.date, Date(timeIntervalSince1970: 150))
    XCTAssertTrue(engagement.reactors(to: "other").isEmpty)
  }

  @MainActor
  func testACardReadsAgainWhenTheStoreAddsAReplyToItsNote() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let note = try event(alice, kind: 1, content: "note", at: 100)
    try await store.insert([note])
    let model = StoredEngagementModel(store: store, ingester: ingester)
    model.track(note.id)
    await model.pendingRead?.value
    XCTAssertEqual(model.engagement, EventEngagementReader.Engagement())

    let reply = try event(bob, kind: 1, tags: [eTag(note.id)], content: "reply", at: 110)
    ingester.submit(reply)
    await ingester.flushNow()
    await model.pendingRead?.value

    XCTAssertEqual(model.engagement.replyIDs(to: note.id), [reply.id])
  }

  @MainActor
  func testRemovingConfirmedLikesUpdatesEngagementAndFindsAllDuplicates() async throws {
    let store = try NostrEventStore(writer: DatabaseQueue())
    let ingester = RelayEventIngester(store: store)
    let note = try event(bob, kind: 1, content: "note", at: 100)
    let likeOne = try event(alice, kind: 7, tags: [eTag(note.id)], content: "+", at: 110)
    let likeTwo = try event(alice, kind: 7, tags: [eTag(note.id)], content: "\u{2764}\u{FE0F}", at: 111)
    let relayURL = try XCTUnwrap(URL(string: "wss://relay.example"))
    try await store.insert([note, likeOne, likeTwo])

    let model = StoredEngagementModel(store: store, ingester: ingester)
    model.track(note.id)
    await model.pendingRead?.value
    XCTAssertEqual(model.engagement.likerPublicKeys(of: note.id), [likeOne.publicKey.lowercased()])

    XCTAssertEqual(model.people(for: .reactions).count, 1)
    let references = await EventEngagementReader.likeReferences(
      for: note.id,
      by: likeOne.publicKey,
      store: store
    )
    XCTAssertEqual(Set(references.map(\.id)), [likeOne.id, likeTwo.id])

    for reference in references {
      let draft = try NIP09.deletion(of: reference)
      let deletion = try event(alice, kind: 5, tags: draft.tags, at: 120)
      _ = try await store.queuePostDeletion(deletion, target: reference, legacyRelayURLs: [relayURL])
      await ingester.announceStoredEvents([deletion])
    }
    await model.pendingRead?.value

    XCTAssertEqual(model.engagement.likerPublicKeys(of: note.id), [])
    XCTAssertTrue(model.people(for: .reactions).isEmpty)
  }
}

/// The removed SwiftData entity, with the pre-PR's persisted fields.
@Model
private final class RReaction {
  @Attribute(.unique) var eventId: String
  var reactedEventId: String
  var reactorPublicKey: String
  var targetPublicKey: String
  var content: String
  var createdAt: Date

  init(note: Event, like: Event) {
    eventId = like.id
    reactedEventId = note.id
    reactorPublicKey = like.publicKey
    targetPublicKey = note.publicKey
    content = like.content
    createdAt = Date(timeIntervalSince1970: Double(like.createdAt.timestamp))
  }
}

@MainActor
private final class ReactionRelayFixture {
  struct Request {
    let source: OwnReactionBackfill.Source
    let until: Int?
    let limit: Int
  }

  private let events: [OwnReactionBackfill.Source: [Event]]
  private let failingSource: OwnReactionBackfill.Source
  var isFailing = true
  var requests: [Request] = []

  init(events: [OwnReactionBackfill.Source: [Event]], failingSource: OwnReactionBackfill.Source) {
    self.events = events
    self.failingSource = failingSource
  }

  func fetch(_ json: String, _ relay: URL) async -> NostrOneShotResult {
    guard let filter = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
      let authors = filter["authors"] as? [String], authors.count == 1,
      let author = authors.first,
      let limit = filter["limit"] as? Int,
      (filter["kinds"] as? [Int]) == [7]
    else {
      XCTFail("Unexpected reaction request")
      return NostrOneShotResult(outcome: .failed, events: [])
    }
    let source = OwnReactionBackfill.Source(publicKey: author, relayURL: relay)
    let until = filter["until"] as? Int
    requests.append(Request(source: source, until: until, limit: limit))
    let page = (events[source] ?? [])
      .filter { event in until.map { event.createdAt.timestamp <= $0 } ?? true }
      .sorted { lhs, rhs in
        lhs.createdAt.timestamp == rhs.createdAt.timestamp
          ? lhs.id < rhs.id : lhs.createdAt.timestamp > rhs.createdAt.timestamp
      }
      .prefix(limit)
    if isFailing, source == failingSource, until != nil {
      return NostrOneShotResult(outcome: .failed, events: Array(page.suffix(1)))
    }
    return NostrOneShotResult(outcome: .answered, events: Array(page))
  }
}
