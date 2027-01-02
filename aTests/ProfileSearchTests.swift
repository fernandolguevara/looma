import AVFoundation
import Foundation
import ImageIO
import Kingfisher
import NostrKit
import SDWebImage
import SDWebImageSwiftUI
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import a

final class ProfileSearchTests: XCTestCase {
  private let alicePublicKey = String(repeating: "a", count: 64)
  private let bobPublicKey = String(repeating: "b", count: 64)

  @MainActor
  func testPastedKeyIsReadFromNpubNostrLinkAndHexButNotFromNames() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alicePublicKey))
    XCTAssertEqual(ProfileSearchController.pastedPublicKey(in: npub), alicePublicKey)
    XCTAssertEqual(ProfileSearchController.pastedPublicKey(in: " nostr:\(npub) "), alicePublicKey)
    XCTAssertEqual(ProfileSearchController.pastedPublicKey(in: "@\(npub)"), alicePublicKey)
    XCTAssertEqual(ProfileSearchController.pastedPublicKey(in: alicePublicKey.uppercased()), alicePublicKey)
    XCTAssertNil(ProfileSearchController.pastedPublicKey(in: "alice"))
    XCTAssertNil(ProfileSearchController.pastedPublicKey(in: "alice@example.com"))
  }

  @MainActor
  func testMergedKeepsNewestMetadataPerKey() throws {
    let old = try XCTUnwrap(ProfileSearchProfile(
      publicKey: alicePublicKey, name: "old", about: "", picture: "", nip05: "",
      createdAt: Date(timeIntervalSince1970: 10)
    ))
    let new = try XCTUnwrap(ProfileSearchProfile(
      publicKey: alicePublicKey, name: "new", about: "", picture: "", nip05: "",
      createdAt: Date(timeIntervalSince1970: 20)
    ))
    XCTAssertEqual(ProfileSearchController.merged(cached: [new], remote: [old]).map(\.name), ["new"])
    XCTAssertEqual(ProfileSearchController.merged(cached: [old], remote: [new]).map(\.name), ["new"])
  }

  @MainActor
  func testSuggestedProfilesReadSavedMetadataForTheSelectedAccount() async throws {
    let schema = Schema([RUserProfile.self, VerseWatcher.self, RDirectMessage.self, RFollowNotification.self, RContactList.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    container.mainContext.insert(RUserProfile(publicKey: alicePublicKey, name: "Alice"))
    container.mainContext.insert(RUserProfile(publicKey: bobPublicKey, name: "Bob"))
    try container.mainContext.save()

    let suggestions = await ProfileSearchController.suggestedProfiles(
      in: container, activePublicKey: alicePublicKey
    )

    XCTAssertEqual(suggestions.map(\.publicKey), [bobPublicKey])
    XCTAssertEqual(suggestions.first?.profile?.name, "Bob")
  }

  func testRelayQueryUsesNIP50ForTextAndAuthorFilterForExactKey() {
    let textQuery = ProfileSearchRelayQuery(mode: .text("Alice"), limit: 20)
    XCTAssertEqual(textQuery.search, "alice")
    XCTAssertNil(textQuery.authors)
    XCTAssertEqual(textQuery.relayLimit, 20)

    let exactQuery = ProfileSearchRelayQuery(mode: .publicKey(alicePublicKey), limit: 20)
    XCTAssertNil(exactQuery.search)
    XCTAssertEqual(exactQuery.authors, [alicePublicKey])
    XCTAssertEqual(exactQuery.relayLimit, 1)
  }

  func testTextQueryNormalizesLeadingAtAndMatchesNIP05() throws {
    let profile = try XCTUnwrap(
      ProfileSearchProfile(
        publicKey: alicePublicKey,
        name: "Alice",
        about: "",
        picture: "",
        nip05: "alice@example.com",
        createdAt: .now
      )
    )

    XCTAssertEqual(ProfileSearchMode.text(" @Alice ").normalizedValue, "alice")
    XCTAssertTrue(profile.matches(text: "@alice@example.com"))
  }

  func testNewestMetadataWinsAndDuplicateRelayEventsAreRemoved() throws {
    let oldEvent = try metadataEvent(
      id: "1",
      publicKey: alicePublicKey,
      createdAt: 10,
      metadata: ["name": "Alice Old"]
    )
    let newEvent = try metadataEvent(
      id: "2",
      publicKey: alicePublicKey,
      createdAt: 20,
      metadata: ["name": "Alice New"]
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [oldEvent, newEvent, newEvent],
      mode: .text("alice"),
      limit: 20
    )

    XCTAssertEqual(profiles.count, 1)
    XCTAssertEqual(profiles.first?.name, "Alice New")
    XCTAssertEqual(profiles.first?.createdAt, Date(timeIntervalSince1970: 20))
  }

  func testMetadataBatchSelectionKeepsNewestValidEventPerRequestedIdentity() throws {
    let oldAlice = try metadataEvent(
      id: "1",
      publicKey: alicePublicKey,
      createdAt: 10,
      metadata: ["name": "Alice Old"]
    )
    let newAlice = try metadataEvent(
      id: "2",
      publicKey: alicePublicKey,
      createdAt: 20,
      metadata: ["name": "Alice New"]
    )
    let bob = try metadataEvent(
      id: "3",
      publicKey: bobPublicKey,
      createdAt: 30,
      metadata: ["name": "Bob"]
    )
    let malformedAlice = try rawEvent(
      id: "4",
      publicKey: alicePublicKey,
      createdAt: 40,
      kind: 0,
      content: "not-json"
    )

    let selected = ProfileMetadataBatchFetcher.newestEvents(
      in: [oldAlice, bob, malformedAlice, newAlice],
      publicKeys: [alicePublicKey]
    )

    XCTAssertEqual(selected.count, 1)
    XCTAssertEqual(selected[alicePublicKey]?.id, newAlice.id)
  }

  func testMetadataBatchMergingEmitsOnlyNewOrNewerProfilesPerRelayPage() throws {
    let oldAlice = try metadataEvent(
      id: "1",
      publicKey: alicePublicKey,
      createdAt: 10,
      metadata: ["name": "Alice Old"]
    )
    let newerAlice = try metadataEvent(
      id: "2",
      publicKey: alicePublicKey,
      createdAt: 20,
      metadata: ["name": "Alice New"]
    )
    let bob = try metadataEvent(
      id: "3",
      publicKey: bobPublicKey,
      createdAt: 15,
      metadata: ["name": "Bob"]
    )
    var newest: [String: Event] = [:]
    let keys: Set<String> = [alicePublicKey, bobPublicKey]

    let firstDelta = ProfileMetadataBatchFetcher.merging([oldAlice], into: &newest, publicKeys: keys)
    XCTAssertEqual(firstDelta.mapValues(\.id), [alicePublicKey: oldAlice.id])

    let secondDelta = ProfileMetadataBatchFetcher.merging([oldAlice, bob], into: &newest, publicKeys: keys)
    XCTAssertEqual(secondDelta.mapValues(\.id), [bobPublicKey: bob.id])

    let thirdDelta = ProfileMetadataBatchFetcher.merging([newerAlice], into: &newest, publicKeys: keys)
    XCTAssertEqual(thirdDelta.mapValues(\.id), [alicePublicKey: newerAlice.id])
    XCTAssertEqual(newest.mapValues(\.id), [alicePublicKey: newerAlice.id, bobPublicKey: bob.id])
  }

  func testMetadataHydrationPlanCoversEveryKeyInBoundedBatches() {
    let publicKeys = (1...165).map { String(format: "%064x", $0) }
    let batches = ProfileMetadataHydrationPlan.batches(
      for: publicKeys + [publicKeys[0].uppercased(), "invalid"]
    )

    XCTAssertEqual(batches.count, 5)
    XCTAssertTrue(batches.allSatisfy { $0.count <= ProfileMetadataHydrationPlan.batchSize })
    XCTAssertEqual(batches.flatMap { $0 }, publicKeys)
  }

  func testMetadataRelaysAskAnAuthorsOwnRelaysBeforeSharedOnes() {
    let own = (1...4).compactMap { URL(string: "wss://own\($0).example.com") }
    let shared =
      [URL(string: "wss://own2.example.com")!]
      + (1...5).compactMap { URL(string: "wss://shared\($0).example.com") }

    let relays = ProfileMetadataHydrationPlan.relayURLs(authorWriteRelays: own, shared: shared)

    XCTAssertEqual(Array(relays.prefix(4)), own)
    XCTAssertEqual(relays.count, 9)
    XCTAssertEqual(
      ProfileMetadataHydrationPlan.relayURLs(authorWriteRelays: [], shared: shared), shared)
  }

  func testMetadataBatchesAlwaysAskIndexersBeforeActiveRelays() {
    let indexers = [
      URL(string: "wss://purplepag.es")!,
      URL(string: "wss://user.kindpag.es")!,
    ]
    let active =
      (1...6).compactMap { URL(string: "wss://active\($0).example.com") }
      + [URL(string: "wss://purplepag.es")!]

    let relays = ProfileMetadataHydrationPlan.sharedRelayURLs(
      active: active,
      indexers: indexers,
      limit: 6
    )

    XCTAssertEqual(relays.count, 6)
    XCTAssertEqual(Array(relays.prefix(2)), indexers)
    XCTAssertEqual(Array(relays.dropFirst(2)), Array(active.prefix(4)))
    XCTAssertEqual(
      ProfileMetadataHydrationPlan.sharedRelayURLs(active: [], indexers: indexers, limit: 6),
      indexers
    )
  }

  @MainActor
  func testDisplayedProfilesAskOnlyForKeysWithoutDisplayMetadata() throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let described = String(repeating: "a", count: 64)
    let blank = String(repeating: "b", count: 64)
    let uncached = String(repeating: "c", count: 64)
    let context = ModelContext(container)
    context.insert(RUserProfile(publicKey: described, name: "Alice"))
    context.insert(RUserProfile(publicKey: blank, name: "  "))
    try context.save()

    let missing = ProfileMetadataHydrator.publicKeysMissingDisplayMetadata(
      [uncached.uppercased(), described, blank, "invalid", uncached],
      modelContainer: container
    )

    XCTAssertEqual(missing, [uncached, blank])
  }

  func testFollowedByReturnsNilForSelfProfileOrNoMutualFollowers() {
    let viewerKey = String(repeating: "1", count: 64)
    let targetKey = String(repeating: "2", count: 64)
    let strangerKey = String(repeating: "e", count: 64)

    let selfResult = ProfileFollowedByPolicy.makeSummary(
      targetPublicKey: targetKey,
      viewerPublicKey: targetKey,
      viewerFollowingKeys: [alicePublicKey],
      profileFollowerKeys: [alicePublicKey],
      storedFollowingMutualKeys: [],
      blockedKeys: [],
      profilesByPublicKey: [:]
    )
    XCTAssertNil(selfResult.summary)
    XCTAssertTrue(selfResult.allKeys.isEmpty)

    let noMutualResult = ProfileFollowedByPolicy.makeSummary(
      targetPublicKey: targetKey,
      viewerPublicKey: viewerKey,
      viewerFollowingKeys: [alicePublicKey],
      profileFollowerKeys: [strangerKey],
      storedFollowingMutualKeys: [],
      blockedKeys: [],
      profilesByPublicKey: [:]
    )
    XCTAssertNil(noMutualResult.summary)
  }

  func testFollowedByPrioritizesProfilesWithAvatarAndFormatsOneTwoAndManyMutuals() {
    let viewerKey = String(repeating: "1", count: 64)
    let targetKey = String(repeating: "2", count: 64)
    let carolKey = String(repeating: "c", count: 64)
    let daveKey = String(repeating: "d", count: 64)
    let strangerKey = String(repeating: "e", count: 64)
    let blockedKey = String(repeating: "f", count: 64)
    let avatarURL = URL(string: "https://example.com/avatar.png")!
    let snapshots: [String: ProfileFollowedByPolicy.Snapshot] = [
      alicePublicKey: .init(name: "Alice", avatarURL: avatarURL, hasDisplayMetadata: true),
      bobPublicKey: .init(name: "Bob", avatarURL: nil, hasDisplayMetadata: true),
      carolKey: .init(name: "Carol", avatarURL: avatarURL, hasDisplayMetadata: true),
    ]

    let one = ProfileFollowedByPolicy.makeSummary(
      targetPublicKey: targetKey,
      viewerPublicKey: viewerKey,
      viewerFollowingKeys: [alicePublicKey],
      profileFollowerKeys: [alicePublicKey, strangerKey],
      storedFollowingMutualKeys: [],
      blockedKeys: [],
      profilesByPublicKey: snapshots
    )
    XCTAssertEqual(one.summary?.accessibilityText, "Followed by Alice")
    XCTAssertEqual(one.summary?.people.count, 1)

    let two = ProfileFollowedByPolicy.makeSummary(
      targetPublicKey: targetKey,
      viewerPublicKey: viewerKey,
      viewerFollowingKeys: [alicePublicKey, carolKey],
      profileFollowerKeys: [carolKey],
      storedFollowingMutualKeys: [alicePublicKey],
      blockedKeys: [],
      profilesByPublicKey: snapshots
    )
    XCTAssertEqual(two.summary?.accessibilityText, "Followed by Alice and Carol")
    XCTAssertEqual(two.summary?.people.map(\.publicKey), [alicePublicKey, carolKey])

    let four = ProfileFollowedByPolicy.makeSummary(
      targetPublicKey: targetKey,
      viewerPublicKey: viewerKey,
      viewerFollowingKeys: [alicePublicKey, bobPublicKey, carolKey, daveKey, blockedKey],
      profileFollowerKeys: [bobPublicKey, daveKey, blockedKey, strangerKey],
      storedFollowingMutualKeys: [alicePublicKey, carolKey],
      blockedKeys: [blockedKey],
      profilesByPublicKey: snapshots
    )
    XCTAssertEqual(four.summary?.totalCount, 4)
    XCTAssertEqual(four.summary?.people.count, 3)
    // Avatar+name (Alice, Carol) rank ahead of name-only (Bob) and unhydrated (Dave).
    XCTAssertEqual(four.allKeys, [alicePublicKey, carolKey, bobPublicKey, daveKey])
    XCTAssertEqual(four.summary?.accessibilityText, "Followed by Alice, Carol and 2 others")
    XCTAssertEqual(four.missingMetadataKeys, [daveKey])
  }

  func testTextSearchDropsResultsThatDoNotMatchMetadata() throws {
    let unrelatedEvent = try metadataEvent(
      id: "3",
      publicKey: bobPublicKey,
      createdAt: 30,
      metadata: ["name": "Bob", "about": "Photography"]
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [unrelatedEvent],
      mode: .text("alice"),
      limit: 20
    )

    XCTAssertTrue(profiles.isEmpty)
  }

  func testTextSearchMatchesMultipleTermsAcrossMetadataFields() throws {
    let event = try metadataEvent(
      id: "4",
      publicKey: alicePublicKey,
      createdAt: 40,
      metadata: [
        "display_name": "Alice",
        "about": "Protocol engineer",
        "nip05": "alice@example.com",
      ]
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [event],
      mode: .text("alice engineer"),
      limit: 20
    )

    XCTAssertEqual(profiles.first?.name, "Alice")
    XCTAssertEqual(profiles.first?.nip05, "alice@example.com")
  }

  func testTextSearchKeepsDistinctProfilesThatShareAName() throws {
    let first = try metadataEvent(
      id: "a",
      publicKey: alicePublicKey,
      createdAt: 40,
      metadata: ["name": "shared"]
    )
    let second = try metadataEvent(
      id: "b",
      publicKey: bobPublicKey,
      createdAt: 41,
      metadata: ["name": "shared"]
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [first, second],
      mode: .text("shared"),
      limit: 20
    )

    XCTAssertEqual(
      Set(profiles.map { $0.publicKey }),
      Set([alicePublicKey, bobPublicKey])
    )
  }

  func testComposerDetectsAndReplacesActiveMentionWithNIP27Reference() throws {
    let text = "Hello @ali"
    let selection = NSRange(location: (text as NSString).length, length: 0)
    let query = try XCTUnwrap(
      ComposerMentionEditing.activeQuery(in: text, selection: selection)
    )

    XCTAssertEqual(query.query, "ali")

    let replacement = try XCTUnwrap(
      ComposerMentionEditing.replacing(query, in: text, publicKey: alicePublicKey)
    )
    let npub = try XCTUnwrap(bech32_pubkey(alicePublicKey))

    XCTAssertEqual(replacement.text, "Hello @\(npub) ")
    XCTAssertEqual(
      NostrInlineText.profileMentionPublicKeys(in: replacement.text),
      [alicePublicKey]
    )
  }

  func testComposerDetectsAndCompletesAHashtag() throws {
    let text = "Listening to #mus"
    let selection = NSRange(location: (text as NSString).length, length: 0)
    let query = try XCTUnwrap(ComposerMentionEditing.activeQuery(in: text, selection: selection))
    XCTAssertEqual(query.kind, .hashtag)
    XCTAssertEqual(query.query, "mus")

    let replacement = try XCTUnwrap(ComposerMentionEditing.replacing(query, in: text, hashtag: "music"))
    XCTAssertEqual(replacement.text, "Listening to #music ")
    XCTAssertEqual(replacement.selection.location, (replacement.text as NSString).length)
    XCTAssertNil(ComposerMentionEditing.replacing(query, in: text, publicKey: alicePublicKey))

    let bare = "New #"
    let bareQuery = try XCTUnwrap(
      ComposerMentionEditing.activeQuery(in: bare, selection: NSRange(location: 5, length: 0))
    )
    XCTAssertEqual(bareQuery.kind, .hashtag)
    XCTAssertEqual(bareQuery.query, "")
  }

  func testComposerDrawsQuotedReferencesAsPillsAndMapsPositions() throws {
    let link = NostrEventReference(id: String(repeating: "e", count: 64)).canonicalLink
    let text = "Hi \(link) ok"
    let pills = ComposerReferencePills.ranges(in: text)
    XCTAssertEqual(pills, [NSRange(location: 3, length: (link as NSString).length)])

    let label = ComposerReferencePills.label(for: link)
    XCTAssertTrue(label.hasPrefix("note1"))
    XCTAssertTrue(label.contains("…"))

    // "Hi " + one pill character + " ok"
    let afterPill = 3 + (link as NSString).length
    XCTAssertEqual(ComposerReferencePills.displayLocation(forTextLocation: 3, pills: pills), 3)
    XCTAssertEqual(ComposerReferencePills.displayLocation(forTextLocation: afterPill, pills: pills), 4)
    XCTAssertEqual(ComposerReferencePills.displayLocation(forTextLocation: 10, pills: pills), 4, "Inside a pill is after it")
    XCTAssertEqual(ComposerReferencePills.textLocation(forDisplayLocation: 3, pills: pills), 3)
    XCTAssertEqual(ComposerReferencePills.textLocation(forDisplayLocation: 4, pills: pills), afterPill)
    XCTAssertEqual(ComposerReferencePills.textLocation(forDisplayLocation: 7, pills: pills), afterPill + 3)

    XCTAssertTrue(ComposerReferencePills.ranges(in: "Hi \(link.dropLast())").isEmpty, "An edited link is plain text")
  }

  func testTheSameReferencePastedThreeTimesIsThreePills() {
    let link = NostrEventReference(id: String(repeating: "e", count: 64)).canonicalLink
    let text = "\(link) \(link) \(link)"
    let pills = ComposerReferencePills.ranges(in: text)
    let length = (link as NSString).length
    XCTAssertEqual(pills, [
      NSRange(location: 0, length: length),
      NSRange(location: length + 1, length: length),
      NSRange(location: 2 * (length + 1), length: length),
    ])
    XCTAssertEqual(ComposerReferencePills.displayLocation(forTextLocation: (text as NSString).length, pills: pills), 5)
    XCTAssertEqual(ComposerReferencePills.textLocation(forDisplayLocation: 5, pills: pills), (text as NSString).length)
  }

  func testComposerDrawsProfileMentionsAsUsernamePillsWhileKeepingUnderlyingNpub() throws {
    let npub = try XCTUnwrap(bech32_pubkey(alicePublicKey))
    let atToken = "@\(npub)"
    let nostrToken = "nostr:\(npub)"
    let text = "Hi \(atToken) and \(nostrToken)"

    let pills = ComposerReferencePills.ranges(in: text)
    let firstStart = 3
    let firstLength = (atToken as NSString).length
    let secondStart = firstStart + firstLength + 5
    let secondLength = (nostrToken as NSString).length
    XCTAssertEqual(pills, [
      NSRange(location: firstStart, length: firstLength),
      NSRange(location: secondStart, length: secondLength),
    ])

    let matchedLabel = ComposerReferencePills.label(for: atToken) { key in
      key == alicePublicKey ? "Alice" : nil
    }
    let matchedNostrLabel = ComposerReferencePills.label(for: nostrToken) { key in
      key == alicePublicKey ? "Alice" : nil
    }
    XCTAssertEqual(matchedLabel, "@Alice")
    XCTAssertEqual(matchedNostrLabel, "@Alice")
    XCTAssertEqual(ComposerReferencePills.appearance(for: atToken), .inlineTint)
    XCTAssertEqual(ComposerReferencePills.appearance(for: nostrToken), .inlineTint)
    let eventLink = NostrEventReference(id: String(repeating: "e", count: 64)).canonicalLink
    XCTAssertEqual(ComposerReferencePills.appearance(for: eventLink), .pill)

    let fallbackLabel = ComposerReferencePills.label(for: atToken) { _ in nil }
    XCTAssertEqual(fallbackLabel, npub.accordionString(index: 8))

    let afterFirstPill = firstStart + firstLength
    XCTAssertEqual(ComposerReferencePills.displayLocation(forTextLocation: afterFirstPill, pills: pills), 4)
    XCTAssertEqual(ComposerReferencePills.textLocation(forDisplayLocation: 4, pills: pills), afterFirstPill)

    let editedText = "Hi \(atToken.dropLast())"
    XCTAssertTrue(
      ComposerReferencePills.ranges(in: editedText).isEmpty,
      "Deleting a character from the mention restores plain npub text"
    )
    XCTAssertNil(
      ComposerMentionEditing.activeQuery(
        in: "Hi \(atToken)",
        selection: NSRange(location: 3 + firstLength, length: 0)
      ),
      "Completed @npub pill does not reopen mention search"
    )
    XCTAssertNil(
      ComposerMentionEditing.activeQuery(
        in: editedText,
        selection: NSRange(location: (editedText as NSString).length, length: 0)
      ),
      "Deleting backward over a mention pill does not trigger mention search"
    )

    XCTAssertEqual(NIP27.normalizedContent(text), "Hi \(nostrToken) and \(nostrToken)")
    XCTAssertEqual(NIP27.profileMentionPublicKeys(in: text), [alicePublicKey])
  }

  func testComposerIgnoresHashInsideAWord() {
    let text = "I write C#"
    let selection = NSRange(location: (text as NSString).length, length: 0)
    XCTAssertNil(ComposerMentionEditing.activeQuery(in: text, selection: selection))
  }

  @MainActor
  func testNameMatchRanksExactThenPrefixThenContains() {
    XCTAssertEqual(ProfileSearchController.matchScore(of: "Fer", query: "fer", exact: 3, prefix: 2, contains: 1), 3)
    XCTAssertEqual(ProfileSearchController.matchScore(of: "Fernando", query: "fer", exact: 3, prefix: 2, contains: 1), 2)
    XCTAssertEqual(ProfileSearchController.matchScore(of: "Lucifer", query: "fer", exact: 3, prefix: 2, contains: 1), 1)
    XCTAssertEqual(ProfileSearchController.matchScore(of: "Alice", query: "fer", exact: 3, prefix: 2, contains: 1), 0)
  }

  func testComposerDoesNotTreatEmailAddressAsMentionQuery() {
    let text = "mail alice@example.com"
    let selection = NSRange(location: (text as NSString).length, length: 0)

    XCTAssertNil(ComposerMentionEditing.activeQuery(in: text, selection: selection))
  }

  func testComposerTreatsExplicitNIP05AsOneMentionQuery() throws {
    let text = "Hello @alice@example.com"
    let selection = NSRange(location: (text as NSString).length, length: 0)
    let query = try XCTUnwrap(
      ComposerMentionEditing.activeQuery(in: text, selection: selection)
    )

    XCTAssertEqual(query.query, "alice@example.com")
    XCTAssertEqual(
      (text as NSString).substring(with: query.replacementRange),
      "@alice@example.com"
    )
  }

  func testExactPublicKeyExcludesOtherAuthorsWithoutRequiringMetadataMatch() throws {
    let aliceEvent = try metadataEvent(
      id: "5",
      publicKey: alicePublicKey,
      createdAt: 50,
      metadata: ["name": "A"]
    )
    let bobEvent = try metadataEvent(
      id: "6",
      publicKey: bobPublicKey,
      createdAt: 60,
      metadata: ["name": "B"]
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [bobEvent, aliceEvent],
      mode: .publicKey(alicePublicKey),
      limit: 20
    )

    XCTAssertEqual(profiles.map(\.publicKey), [alicePublicKey])
  }

  func testMalformedMetadataAndNonProfileEventsAreIgnored() throws {
    let malformed = try rawEvent(
      id: "7",
      publicKey: alicePublicKey,
      createdAt: 70,
      kind: 0,
      content: "not-json"
    )
    let textNote = try rawEvent(
      id: "8",
      publicKey: alicePublicKey,
      createdAt: 80,
      kind: 1,
      content: "alice"
    )

    let profiles = NostrProfileSearchRepository.process(
      events: [malformed, textNote],
      mode: .text("alice"),
      limit: 20
    )

    XCTAssertTrue(profiles.isEmpty)
  }

  func testRequestCancellationIsIdempotent() {
    var cancellationCount = 0
    let request = ProfileSearchRequest {
      cancellationCount += 1
    }

    request.cancel()
    request.cancel()

    XCTAssertEqual(cancellationCount, 1)
  }

  func testMetadataCreatesTheProfileItNames() async throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)

    let metadata = try metadataEvent(
      id: "a",
      publicKey: alicePublicKey,
      createdAt: 91,
      metadata: ["name": "Alice"]
    )
    let metadataBatch = RelayPersistenceBatch(
      profileEvents: [try JSONEncoder().encode(metadata)],
      reactionEvents: [],
      zapReceipts: [],
      followEvents: [],
      threadActivityEvents: []
    )

    let metadataResult = await persistence.ingest(metadataBatch)
    XCTAssertNil(metadataResult.errorDescription)

    let profiles = try ModelContext(container).fetch(FetchDescriptor<RUserProfile>())
    XCTAssertEqual(profiles.count, 1)
    XCTAssertEqual(profiles.first?.name, "Alice")
  }

  func testStoredProfileEventsUpdateTheCacheOnlyWhenNewerOrDifferent() throws {
    let schema = Schema([RUserProfile.self])
    let container = try ModelContainer(
      for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)]
    )
    let context = ModelContext(container)
    let first = try metadataEvent(
      id: "1", publicKey: alicePublicKey, createdAt: 100,
      metadata: ["name": "Alice", "nip05": "alice@example.com"]
    )
    XCTAssertEqual(RUserProfile.apply([first], in: context), 1, "A missing profile is inserted")
    XCTAssertEqual(RUserProfile.apply([first], in: context), 0, "The same event writes nothing")

    let cached = try XCTUnwrap(context.fetch(FetchDescriptor<RUserProfile>()).first)
    cached.nip05VerificationStatusRaw = NIP05VerificationStatus.verified.rawValue

    let older = try metadataEvent(
      id: "2", publicKey: alicePublicKey, createdAt: 90, metadata: ["name": "Old Alice"]
    )
    XCTAssertEqual(RUserProfile.apply([older], in: context), 0, "An older event changes nothing")
    XCTAssertEqual(cached.name, "Alice")
    XCTAssertEqual(cached.nip05VerificationStatus, .verified)

    let newer = try metadataEvent(
      id: "3", publicKey: alicePublicKey, createdAt: 110,
      metadata: ["name": "Alice B", "nip05": "alice@other.example"]
    )
    XCTAssertEqual(RUserProfile.apply([newer], in: context), 1)
    XCTAssertEqual(cached.name, "Alice B")
    XCTAssertNotEqual(cached.nip05VerificationStatus, .verified, "A new identifier is verified again")
  }

  func testBannerIsReadFromProfileMetadataAndTrimmed() throws {
    let withBanner = try JSONDecoder().decode(
      NostrProfileMetadata.self,
      from: Data(#"{"name":"Alice","banner":"  https://cdn.example.com/banner.jpg  "}"#.utf8)
    )
    let withoutBanner = try JSONDecoder().decode(
      NostrProfileMetadata.self,
      from: Data(#"{"name":"Alice"}"#.utf8)
    )

    XCTAssertEqual(withBanner.normalizedBanner, "https://cdn.example.com/banner.jpg")
    XCTAssertEqual(withoutBanner.normalizedBanner, "")
  }

  func testSearchResultCarriesTheBannerOfTheProfileEvent() throws {
    let event = try metadataEvent(
      id: "3",
      publicKey: alicePublicKey,
      createdAt: 30,
      metadata: ["name": "Alice", "banner": "https://cdn.example.com/banner.jpg"]
    )

    XCTAssertEqual(
      ProfileSearchProfile(event: event)?.banner,
      "https://cdn.example.com/banner.jpg"
    )
  }

  func testRelayIngestStoresTheBannerAndFillsItInForAnAlreadyCachedProfile() async throws {
    let schema = Schema([RUserProfile.self])
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelContainer(for: schema, configurations: [configuration])
    let persistence = RelayPersistenceActor(modelContainer: container)

    func ingest(_ event: Event) async throws {
      let batch = RelayPersistenceBatch(
        profileEvents: [try JSONEncoder().encode(event)],
        reactionEvents: [],
        zapReceipts: [],
        followEvents: [],
        threadActivityEvents: []
      )
      let result = await persistence.ingest(batch)
      XCTAssertNil(result.errorDescription)
    }

    // A profile cached before banners were stored has none.
    try await ingest(
      metadataEvent(id: "4", publicKey: alicePublicKey, createdAt: 100, metadata: ["name": "Alice"])
    )
    XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<RUserProfile>()).first?.banner, "")

    // The same metadata date, now with the banner, still updates it.
    try await ingest(
      metadataEvent(
        id: "5",
        publicKey: alicePublicKey,
        createdAt: 100,
        metadata: ["name": "Alice", "banner": "https://cdn.example.com/one.jpg"]
      )
    )
    XCTAssertEqual(
      try ModelContext(container).fetch(FetchDescriptor<RUserProfile>()).first?.banner,
      "https://cdn.example.com/one.jpg"
    )

    // A newer profile that dropped the banner removes it.
    try await ingest(
      metadataEvent(id: "6", publicKey: alicePublicKey, createdAt: 200, metadata: ["name": "Alice"])
    )
    XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<RUserProfile>()).first?.banner, "")
  }

  private func metadataEvent(
    id: Character,
    publicKey: String,
    createdAt: Int,
    metadata: [String: String]
  ) throws -> Event {
    let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
    let content = try XCTUnwrap(String(data: data, encoding: .utf8))
    return try rawEvent(
      id: id,
      publicKey: publicKey,
      createdAt: createdAt,
      kind: 0,
      content: content
    )
  }

  private func rawEvent(
    id: Character,
    publicKey: String,
    createdAt: Int,
    kind: Int,
    content: String
  ) throws -> Event {
    let object: [String: Any] = [
      "id": String(repeating: id, count: 64),
      "pubkey": publicKey,
      "created_at": createdAt,
      "kind": kind,
      "tags": [],
      "content": content,
      "sig": String(repeating: "0", count: 128),
    ]
    let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    return try JSONDecoder().decode(Event.self, from: data)
  }
}

final class AvatarImageTierTests: XCTestCase {
  @MainActor
  func testTransparentGIFHidesTheAvatarPlaceholderAfterLoading() async throws {
    let size: CGFloat = 88
    let frame = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 8, height: 16))
    }
    let bytes = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, UTType.gif.identifier as CFString, 2, nil))
    let frameImage = try XCTUnwrap(frame.cgImage)
    CGImageDestinationAddImage(destination, frameImage, nil)
    CGImageDestinationAddImage(destination, frameImage, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    let gif = try XCTUnwrap(SDAnimatedImage(data: bytes as Data))

    let url = URL(string: "https://avatar.test/\(UUID().uuidString).gif")!
    let pixelSize = AvatarImageTier(pointSize: size).pixelSize
    let key = try XCTUnwrap(SDWebImageManager.shared.cacheKey(for: url, context: [
      .imageThumbnailPixelSize: CGSize(width: pixelSize, height: pixelSize),
    ]))
    SDImageCache.shared.storeImage(toMemory: gif, forKey: key)
    defer { SDImageCache.shared.removeImage(forKey: key) }

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    defer { window.isHidden = true }
    let host = UIHostingController(rootView: AvatarView(publicKey: String(repeating: "a", count: 64), url: url, size: size)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(.white)
      .ignoresSafeArea())
    window.rootViewController = host
    window.makeKeyAndVisible()
    try await Task.sleep(for: .milliseconds(300))

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let snapshot = UIGraphicsImageRenderer(size: host.view.bounds.size, format: format).image { _ in
      host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
    }
    let image = try XCTUnwrap(snapshot.cgImage)
    func pixel(offset: Int) throws -> [UInt8] {
      let crop = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2 + offset, y: image.height / 2, width: 1, height: 1)))
      var rgba = [UInt8](repeating: 0, count: 4)
      try rgba.withUnsafeMutableBytes { buffer in
        let context = try XCTUnwrap(CGContext(
          data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      }
      return rgba
    }

    let opaque = try pixel(offset: -16)
    XCTAssertEqual(Array(opaque.prefix(3)), [255, 0, 0], "The GIF is visible")
    let transparent = try pixel(offset: 16)
    XCTAssertEqual(Array(transparent.prefix(3)), [255, 255, 255], "Only the background shows through the GIF")
  }

  func testAvatarSizesShareDecodedImagesAndProfileHeadersReuseTheFeedCopy() {
    let feedRow = AvatarImageTier(pointSize: 42)
    let toolbar = AvatarImageTier(pointSize: 38)
    let profileHeader = AvatarImageTier(pointSize: 90)
    XCTAssertEqual(feedRow.processor.identifier, toolbar.processor.identifier)
    XCTAssertNotEqual(feedRow.processor.identifier, profileHeader.processor.identifier)

    let url = URL(string: "https://example.com/avatar-\(UUID().uuidString).png")!
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }
    XCTAssertNil(profileHeader.smallerMemoryCachedImage(for: url))

    ImageCache.default.store(
      image,
      forKey: url.cacheKey,
      processorIdentifier: feedRow.processor.identifier,
      toDisk: false
    )
    defer { ImageCache.default.removeImage(forKey: url.cacheKey, processorIdentifier: feedRow.processor.identifier) }

    XCTAssertNotNil(toolbar.memoryCachedImage(for: url))
    XCTAssertNil(profileHeader.memoryCachedImage(for: url))
    XCTAssertNotNil(profileHeader.smallerMemoryCachedImage(for: url))
  }
}

final class EventStillImageLoaderTests: XCTestCase {
  func testFindsAPostImageDecodedInMemoryUnderTheSharedProcessor() {
    let url = URL(string: "https://example.com/post-\(UUID().uuidString).jpg")!
    let identifier = EventStillImageLoader.processor.identifier
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
      UIColor.blue.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }
    XCTAssertNil(EventStillImageLoader.memoryCachedImage(for: url))

    ImageCache.default.store(image, forKey: url.cacheKey, processorIdentifier: identifier, toDisk: false)
    defer { ImageCache.default.removeImage(forKey: url.cacheKey, processorIdentifier: identifier) }

    XCTAssertNotNil(EventStillImageLoader.memoryCachedImage(for: url))
  }

  func testIgnoresACopyDecodedForADifferentProcessor() {
    let url = URL(string: "https://example.com/post-\(UUID().uuidString).jpg")!
    let otherIdentifier = DownsamplingImageProcessor(size: CGSize(width: 64, height: 64)).identifier
    let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { context in
      UIColor.green.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
    }

    ImageCache.default.store(image, forKey: url.cacheKey, processorIdentifier: otherIdentifier, toDisk: false)
    defer { ImageCache.default.removeImage(forKey: url.cacheKey, processorIdentifier: otherIdentifier) }

    XCTAssertNil(EventStillImageLoader.memoryCachedImage(for: url))
  }
}

final class ProfileBannerTests: XCTestCase {
  private func bannerURL(_ value: String) -> URL? {
    RUserProfile(publicKey: String(repeating: "a", count: 64), banner: value).bannerUrl
  }

  func testOnlyWebAddressesBecomeABanner() {
    XCTAssertEqual(
      bannerURL(" https://cdn.example.com/banner.jpg "),
      URL(string: "https://cdn.example.com/banner.jpg")
    )
    XCTAssertNotNil(bannerURL("http://cdn.example.com/banner.jpg"))

    for rejected in [
      "", "   ", "javascript:alert(1)", "file:///etc/passwd",
      "data:image/png;base64,AAAA", "https://", "cdn.example.com/banner.jpg", "not a url",
    ] {
      XCTAssertNil(bannerURL(rejected), rejected)
    }
  }

  func testFindsABannerDecodedInMemoryUnderItsOwnProcessor() {
    let url = URL(string: "https://example.com/banner-\(UUID().uuidString).jpg")!
    let identifier = ProfileBannerImage.processor.identifier
    let image = UIGraphicsImageRenderer(size: CGSize(width: 6, height: 2)).image { context in
      UIColor.red.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 6, height: 2))
    }
    XCTAssertNil(ProfileBannerImage.memoryCachedImage(for: url))

    ImageCache.default.store(image, forKey: url.cacheKey, processorIdentifier: identifier, toDisk: false)
    defer { ImageCache.default.removeImage(forKey: url.cacheKey, processorIdentifier: identifier) }

    XCTAssertNotNil(ProfileBannerImage.memoryCachedImage(for: url))
  }

  func testIgnoresACopyDecodedForAnotherProcessor() {
    let url = URL(string: "https://example.com/banner-\(UUID().uuidString).jpg")!
    let otherIdentifier = EventStillImageLoader.processor.identifier
    let image = UIGraphicsImageRenderer(size: CGSize(width: 6, height: 2)).image { context in
      UIColor.green.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 6, height: 2))
    }

    ImageCache.default.store(image, forKey: url.cacheKey, processorIdentifier: otherIdentifier, toDisk: false)
    defer { ImageCache.default.removeImage(forKey: url.cacheKey, processorIdentifier: otherIdentifier) }

    XCTAssertNil(ProfileBannerImage.memoryCachedImage(for: url))
  }

  func testBannerFrameFollowsTheGoldenRatio() {
    let ratio = ProfileBannerImage.aspectRatio
    XCTAssertEqual(ratio, 1.618, accuracy: 0.001)
    XCTAssertEqual(ratio, 1 + 1 / ratio, accuracy: 0.000_1)
  }

  @MainActor
  func testAMovingBannerKeepsItsFrames() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("banner-\(UUID().uuidString).gif")
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 2, nil)
    )
    for color in [UIColor.red, .blue] {
      let frame = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
      }
      CGImageDestinationAddImage(destination, try XCTUnwrap(frame.cgImage), nil)
    }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    defer {
      try? FileManager.default.removeItem(at: url)
      let key = SDWebImageManager.shared.cacheKey(
        for: url, context: ProfileBannerImage.animatedContext)
      SDImageCache.shared.removeImage(forKey: key, withCompletion: nil)
    }

    XCTAssertTrue(ProfileBannerImage.isAnimated(url))
    let image = await ProfileBannerImage.load(for: url)
    XCTAssertEqual((image as? SDAnimatedImage)?.animatedImageFrameCount, 2)
    XCTAssertNotNil(ProfileBannerImage.memoryCachedImage(for: url))
  }

  func testTracksFailedBannerURLsUntilCleared() {
    let failedURL = URL(string: "https://example.com/missing-\(UUID().uuidString).jpg")!
    let otherURL = URL(string: "https://example.com/ok-\(UUID().uuidString).jpg")!

    XCTAssertFalse(ProfileBannerImage.hasFailedLoading(for: failedURL))
    ProfileBannerImage.markFailed(failedURL)
    XCTAssertTrue(ProfileBannerImage.hasFailedLoading(for: failedURL))
    XCTAssertFalse(ProfileBannerImage.hasFailedLoading(for: otherURL))

    ProfileBannerImage.clearFailure(for: failedURL)
    XCTAssertFalse(ProfileBannerImage.hasFailedLoading(for: failedURL))
  }

  @MainActor
  func testBannerLoaderReturnsAnImageOnlyWhenItDecodes() async throws {
    let downloader = ImageDownloader(name: UUID().uuidString)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [BannerResponseProtocol.self]
    downloader.sessionConfiguration = configuration
    let cache = ImageCache(name: UUID().uuidString)
    let manager = KingfisherManager(downloader: downloader, cache: cache)
    manager.defaultOptions = [.cacheMemoryOnly]
    let baseURL = try XCTUnwrap(URL(string: "https://banner.test/\(UUID().uuidString)"))
    let bannerURL = baseURL.appendingPathComponent("banner.png")
    let image = await ProfileBannerImage.load(for: bannerURL, using: manager)
    XCTAssertNotNil(image)
    XCTAssertFalse(ProfileBannerImage.hasFailedLoading(for: bannerURL))

    for filename in ["missing.png", "invalid.png"] {
      let url = baseURL.appendingPathComponent(filename)
      defer { ProfileBannerImage.clearFailure(for: url) }
      let image = await ProfileBannerImage.load(for: url, using: manager)
      XCTAssertNil(image, filename)
      XCTAssertTrue(ProfileBannerImage.hasFailedLoading(for: url), filename)
    }
  }
}

private final class BannerResponseProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "banner.test"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: url.lastPathComponent == "missing.png" ? 404 : 200,
        httpVersion: nil, headerFields: ["Content-Type": "image/png"]
      )
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if url.lastPathComponent == "banner.png",
      let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aPlsAAAAASUVORK5CYII=")
    {
      client?.urlProtocol(self, didLoad: png)
    } else {
      client?.urlProtocol(self, didLoad: Data("No image".utf8))
    }
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

final class ByteRangeSetTests: XCTestCase {
  func testInsertMergesOverlappingAndTouchingRanges() {
    var set = ByteRangeSet()
    set.insert(0..<10)
    set.insert(20..<30)
    set.insert(10..<15)
    XCTAssertEqual(set.ranges, [0..<15, 20..<30])

    set.insert(14..<21)
    XCTAssertEqual(set.ranges, [0..<30])
    XCTAssertEqual(set.byteCount, 30)
  }

  func testInsertKeepsRangesSortedAndIgnoresEmptyOnes() {
    var set = ByteRangeSet()
    set.insert(50..<60)
    set.insert(0..<5)
    set.insert(5..<5)
    XCTAssertEqual(set.ranges, [0..<5, 50..<60])
  }

  func testCoveredRangeStartsAtTheOffsetAndNextStartFindsTheFollowingRange() {
    var set = ByteRangeSet()
    set.insert(10..<20)
    set.insert(40..<50)

    XCTAssertEqual(set.coveredRange(startingAt: 12), 12..<20)
    XCTAssertNil(set.coveredRange(startingAt: 20))
    XCTAssertNil(set.coveredRange(startingAt: 9))
    XCTAssertEqual(set.nextStart(after: 20), 40)
    XCTAssertNil(set.nextStart(after: 40))
  }

  func testClampForgetsEverythingBeyondTheLength() {
    var set = ByteRangeSet()
    set.insert(0..<10)
    set.insert(20..<30)

    var clamped = set
    clamped.clamp(to: 25)
    XCTAssertEqual(clamped.ranges, [0..<10, 20..<25])

    set.clamp(to: 5)
    XCTAssertEqual(set.ranges, [0..<5])
  }

  func testSurvivesAJSONRoundTrip() throws {
    var set = ByteRangeSet()
    set.insert(0..<10)
    set.insert(100..<200)

    let decoded = try JSONDecoder().decode(ByteRangeSet.self, from: JSONEncoder().encode(set))
    XCTAssertEqual(decoded, set)
  }
}

final class ContentRangeHeaderTests: XCTestCase {
  func testParsesAKnownTotal() {
    let header = ContentRangeHeader("bytes 0-1023/4096")
    XCTAssertEqual(header?.range, 0..<1_024)
    XCTAssertEqual(header?.total, 4_096)
  }

  func testParsesAnUnknownTotal() {
    let header = ContentRangeHeader("bytes 10-19/*")
    XCTAssertEqual(header?.range, 10..<20)
    XCTAssertNil(header?.total)
  }

  func testRejectsMalformedValues() {
    XCTAssertNil(ContentRangeHeader("bytes */4096"))
    XCTAssertNil(ContentRangeHeader("items 0-1/2"))
    XCTAssertNil(ContentRangeHeader("bytes 5-1/10"))
    XCTAssertNil(ContentRangeHeader("bytes 0-10/5"))
    XCTAssertNil(ContentRangeHeader("bytes 0-1"))
    XCTAssertNil(ContentRangeHeader("garbage"))
  }
}

final class RemoteVideoServingPlanTests: XCTestCase {
  private func stored(_ ranges: Range<Int64>...) -> ByteRangeSet {
    var set = ByteRangeSet()
    for range in ranges { set.insert(range) }
    return set
  }

  func testServesStoredBytesOneChunkAtATime() {
    let plan = RemoteVideoServingPlan.next(
      offset: 100,
      limit: 10_000_000,
      contentLength: 10_000_000,
      stored: stored(0..<5_000_000),
      inFlight: []
    )
    XCTAssertEqual(plan, .serve(100..<(100 + RemoteVideoServingPlan.chunkByteCount)))
  }

  func testServingStopsAtTheEndOfTheRequestOrOfTheStoredRange() {
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 100, limit: 150, contentLength: 1_000, stored: stored(0..<1_000), inFlight: []),
      .serve(100..<150)
    )
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 100, limit: 1_000, contentLength: 1_000, stored: stored(0..<120), inFlight: []),
      .serve(100..<120)
    )
  }

  func testWaitsForADownloadThatIsAboutToDeliverTheOffset() {
    let plan = RemoteVideoServingPlan.next(
      offset: 100,
      limit: 1_000,
      contentLength: 1_000_000,
      stored: ByteRangeSet(),
      inFlight: [90..<1_000_000]
    )
    XCTAssertEqual(plan, .wait)
  }

  func testStartsADownloadWhenTheRunningOneIsFarBehind() {
    let plan = RemoteVideoServingPlan.next(
      offset: 7_000_000,
      limit: 10_000_000,
      contentLength: 10_000_000,
      stored: ByteRangeSet(),
      inFlight: [0..<8_000_000]
    )
    XCTAssertEqual(plan, .fetch(7_000_000..<10_000_000))
  }

  func testASmallRequestStillFetchesTheMinimumAndNeverPastTheFile() {
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 0, limit: 2, contentLength: 10_000_000, stored: ByteRangeSet(), inFlight: []),
      .fetch(0..<RemoteVideoServingPlan.minimumFetchByteCount)
    )
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 0, limit: 2, contentLength: 100, stored: ByteRangeSet(), inFlight: []),
      .fetch(0..<100)
    )
  }

  func testAFetchNeverOverlapsStoredBytesOrARunningDownload() {
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 0, limit: 5_000, contentLength: 10_000, stored: stored(1_000..<2_000), inFlight: []),
      .fetch(0..<1_000)
    )
    XCTAssertEqual(
      RemoteVideoServingPlan.next(offset: 0, limit: 5_000, contentLength: 10_000, stored: ByteRangeSet(), inFlight: [3_000..<6_000]),
      .fetch(0..<3_000)
    )
  }

  func testAFetchIsCappedSoOneDownloadStaysSmall() {
    let plan = RemoteVideoServingPlan.next(
      offset: 0,
      limit: 100_000_000,
      contentLength: 100_000_000,
      stored: ByteRangeSet(),
      inFlight: []
    )
    XCTAssertEqual(plan, .fetch(0..<RemoteVideoServingPlan.maximumFetchByteCount))
  }
}

final class RemoteVideoCacheTests: XCTestCase {
  private func makeDirectory() -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("a-remote-video-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory
  }

  private func writeEntry(_ key: String, in cache: RemoteVideoCache, byteCount: Int64, usedAt: TimeInterval) throws {
    var metadata = RemoteVideoMetadata(
      sourceURL: key,
      contentLength: 1_000,
      contentTypeIdentifier: UTType.mpeg4Movie.identifier,
      validator: nil,
      ranges: ByteRangeSet()
    )
    metadata.ranges.insert(0..<byteCount)
    try Data(count: Int(byteCount)).write(to: cache.dataURL(forKey: key))
    try JSONEncoder().encode(metadata).write(to: cache.metadataURL(forKey: key))
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSince1970: usedAt)],
      ofItemAtPath: cache.dataURL(forKey: key).path
    )
  }

  func testProxyURLRoundTripsAndKeepsTheFileExtension() {
    let url = URL(string: "https://media.example.com/clips/a.mp4?x=1")!
    let proxy = RemoteVideoCache.proxyURL(for: url)

    XCTAssertEqual(proxy?.scheme, "a-video-cache-https")
    XCTAssertEqual(proxy?.pathExtension, "mp4")
    XCTAssertEqual(proxy.flatMap(RemoteVideoCache.originalURL(from:)), url)
  }

  func testOnlyPlainHTTPFilesAreCacheable() {
    XCTAssertTrue(RemoteVideoCache.isCacheable(URL(string: "https://example.com/a.mp4")!))
    XCTAssertTrue(RemoteVideoCache.isCacheable(URL(string: "http://example.com/a.mov")!))
    XCTAssertFalse(RemoteVideoCache.isCacheable(URL(string: "https://example.com/live.m3u8")!))
    XCTAssertFalse(RemoteVideoCache.isCacheable(URL(fileURLWithPath: "/tmp/a.mp4")))
    XCTAssertNil(RemoteVideoCache.proxyURL(for: URL(string: "https://example.com/live.m3u8")!))
  }

  func testAssetsForUncacheableURLsAreStreamedDirectly() {
    let cache = RemoteVideoCache(directory: makeDirectory())
    let playlist = URL(string: "https://example.com/live.m3u8")!

    XCTAssertEqual(cache.asset(for: playlist).url, playlist)
    XCTAssertTrue(cache.asset(for: URL(string: "https://example.com/a.mp4")!) is CachedVideoAsset)
  }

  func testEntryKeysAreStablePerURL() {
    let first = URL(string: "https://example.com/a.mp4")!
    let second = URL(string: "https://example.com/b.mp4")!

    XCTAssertEqual(RemoteVideoCache.entryKey(for: first), RemoteVideoCache.entryKey(for: first))
    XCTAssertNotEqual(RemoteVideoCache.entryKey(for: first), RemoteVideoCache.entryKey(for: second))
  }

  func testContentTypeIsAUniformTypeIdentifierNotAMIMEType() {
    func type(_ mimeType: String?, _ pathExtension: String) -> UTType? {
      UTType(RemoteVideoMetadata.typeIdentifier(mimeType: mimeType, pathExtension: pathExtension))
    }

    XCTAssertEqual(type("video/mp4", "mp4")?.conforms(to: .mpeg4Movie), true)
    XCTAssertEqual(type("video/quicktime", "mov")?.conforms(to: .quickTimeMovie), true)
    // Hosts often send a generic type for video, so the extension decides.
    XCTAssertEqual(type("application/octet-stream", "mov")?.conforms(to: .quickTimeMovie), true)
    XCTAssertEqual(type(nil, "")?.conforms(to: .mpeg4Movie), true)
  }

  func testPruneEvictsTheLeastRecentlyUsedEntriesFirst() throws {
    let cache = RemoteVideoCache(directory: makeDirectory(), maximumTotalByteCount: 10)
    try writeEntry("old", in: cache, byteCount: 6, usedAt: 1_000)
    try writeEntry("middle", in: cache, byteCount: 6, usedAt: 1_001)
    try writeEntry("new", in: cache, byteCount: 6, usedAt: 1_002)

    cache.prune()

    let fileManager = FileManager.default
    XCTAssertFalse(fileManager.fileExists(atPath: cache.dataURL(forKey: "old").path))
    XCTAssertFalse(fileManager.fileExists(atPath: cache.metadataURL(forKey: "old").path))
    XCTAssertFalse(fileManager.fileExists(atPath: cache.dataURL(forKey: "middle").path))
    XCTAssertTrue(fileManager.fileExists(atPath: cache.dataURL(forKey: "new").path))
  }

  func testPruneNeverEvictsAnEntryThatIsInUse() throws {
    let cache = RemoteVideoCache(directory: makeDirectory(), maximumTotalByteCount: 10)
    try writeEntry("playing", in: cache, byteCount: 6, usedAt: 1_000)
    try writeEntry("other", in: cache, byteCount: 6, usedAt: 1_001)
    try writeEntry("newest", in: cache, byteCount: 6, usedAt: 1_002)
    cache.markActive("playing")

    cache.prune()

    let fileManager = FileManager.default
    XCTAssertTrue(fileManager.fileExists(atPath: cache.dataURL(forKey: "playing").path))
    XCTAssertFalse(fileManager.fileExists(atPath: cache.dataURL(forKey: "other").path))
    XCTAssertFalse(fileManager.fileExists(atPath: cache.dataURL(forKey: "newest").path))

    cache.markInactive("playing")
  }

  func testRemoveAllDeletesEveryEntry() throws {
    let directory = makeDirectory()
    let cache = RemoteVideoCache(directory: directory)
    try writeEntry("entry", in: cache, byteCount: 4, usedAt: 1_000)

    cache.removeAll()

    XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
  }
}

@MainActor
final class EventVideoSessionStoreTests: XCTestCase {
  private let url = URL(string: "https://example.com/a.mp4")!

  func testRemembersAPositionUntilItIsForgotten() {
    let store = EventVideoSessionStore()
    XCTAssertNil(store.position(for: url))

    store.setPosition(12.5, for: url)
    XCTAssertEqual(store.position(for: url), 12.5)

    store.setPosition(nil, for: url)
    XCTAssertNil(store.position(for: url))
  }

  func testKeepsOnlyTheMostRecentPositions() {
    let store = EventVideoSessionStore()
    let urls = (0..<(EventVideoSessionStore.snapshotLimit + 5)).map {
      URL(string: "https://example.com/\($0).mp4")!
    }
    for (index, url) in urls.enumerated() {
      store.setPosition(Double(index + 1), for: url)
    }

    XCTAssertNil(store.position(for: urls[0]))
    XCTAssertEqual(store.position(for: urls[urls.count - 1]), Double(urls.count))
  }

  func testParkedPlayersAreHandedBackOnceAndTheOldestIsReleased() {
    let store = EventVideoSessionStore()
    let urls = (0..<3).map { URL(string: "https://example.com/\($0).mp4")! }
    let players = urls.map { _ in AVPlayer() }
    for (url, player) in zip(urls, players) {
      store.park(player, position: 3, for: url)
    }

    XCTAssertNil(store.takeParkedPlayer(for: urls[0]))
    XCTAssertTrue(store.takeParkedPlayer(for: urls[1]) === players[1])
    XCTAssertNil(store.takeParkedPlayer(for: urls[1]))
    XCTAssertEqual(store.position(for: urls[0]), 3)
  }

  func testSoundPreferenceStartsMutedAndIsSharedByEveryVideo() {
    let store = EventVideoSessionStore()
    XCTAssertFalse(store.prefersSound)

    store.prefersSound = true
    XCTAssertTrue(store.prefersSound)
  }

  func testAPlayerAtTheStartHasNothingToResume() {
    XCTAssertNil(EventVideoSessionStore.resumablePosition(of: AVPlayer()))
  }
}

final class ProfileCachePolicyTests: XCTestCase {
  func testDoesNotPruneBelowHighWaterMarks() {
    XCTAssertEqual(
      ProfileCachePolicy.pruningPlan(totalCount: 9_000, emptyCount: 4_000),
      ProfileCachePruningPlan(emptyProfileCount: 0, hydratedProfileCount: 0)
    )
  }

  func testPrunesEmptyProfilesBeforeHydratedProfiles() {
    XCTAssertEqual(
      ProfileCachePolicy.pruningPlan(totalCount: 20_000, emptyCount: 15_000),
      ProfileCachePruningPlan(emptyProfileCount: 2_000, hydratedProfileCount: 0)
    )
  }

  func testUsesRemainingBudgetForHydratedProfiles() {
    XCTAssertEqual(
      ProfileCachePolicy.pruningPlan(totalCount: 13_500, emptyCount: 5_500),
      ProfileCachePruningPlan(emptyProfileCount: 2_000, hydratedProfileCount: 0)
    )

    XCTAssertEqual(
      ProfileCachePolicy.pruningPlan(totalCount: 13_500, emptyCount: 1_000),
      ProfileCachePruningPlan(emptyProfileCount: 0, hydratedProfileCount: 2_000)
    )
  }

  func testNeverPlansMoreThanTheAvailableRows() {
    XCTAssertEqual(
      ProfileCachePolicy.pruningPlan(
        totalCount: 7,
        emptyCount: 20,
        emptyHighWaterMark: 1,
        emptyTarget: 0,
        totalHighWaterMark: 1,
        totalTarget: 0,
        maximumDeletionCount: 20
      ),
      ProfileCachePruningPlan(emptyProfileCount: 7, hydratedProfileCount: 0)
    )
  }
}

final class NIP05VerificationTests: XCTestCase {
  func testIdentifierParsingNormalizesAndBuildsCanonicalURL() throws {
    let identifier = try XCTUnwrap(NIP05.parse(" Alice@Example.COM "))

    XCTAssertEqual(identifier.name, "alice")
    XCTAssertEqual(identifier.domain, "example.com")
    XCTAssertEqual(
      identifier.url?.absoluteString,
      "https://example.com/.well-known/nostr.json?name=alice"
    )
  }

  func testVerifiedResultUsesDailyRefreshWindow() {
    let now = Date(timeIntervalSince1970: 1_000_000)

    XCTAssertFalse(
      NIP05VerificationPolicy.shouldRefresh(
        status: .verified,
        lastCheckedAt: now.addingTimeInterval(-60),
        now: now
      )
    )
    XCTAssertTrue(
      NIP05VerificationPolicy.shouldRefresh(
        status: .verified,
        lastCheckedAt: now.addingTimeInterval(-NIP05VerificationPolicy.verifiedRefreshInterval),
        now: now
      )
    )
  }

  func testInvalidResultRetriesSoonerThanVerifiedResult() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let lastCheckedAt = now.addingTimeInterval(-NIP05VerificationPolicy.invalidRefreshInterval)

    XCTAssertTrue(
      NIP05VerificationPolicy.shouldRefresh(
        status: .invalid,
        lastCheckedAt: lastCheckedAt,
        now: now
      )
    )
    XCTAssertFalse(
      NIP05VerificationPolicy.shouldRefresh(
        status: .verified,
        lastCheckedAt: lastCheckedAt,
        now: now
      )
    )
  }

  func testUncheckedAndMissingDatesAlwaysRefresh() {
    let now = Date(timeIntervalSince1970: 1_000_000)

    XCTAssertTrue(
      NIP05VerificationPolicy.shouldRefresh(
        status: .unchecked,
        lastCheckedAt: now,
        now: now
      )
    )
    XCTAssertTrue(
      NIP05VerificationPolicy.shouldRefresh(
        status: .verified,
        lastCheckedAt: nil,
        now: now
      )
    )
  }
}
