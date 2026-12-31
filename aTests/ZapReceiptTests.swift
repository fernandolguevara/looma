import Foundation
import GRDB
import NostrKit
import SwiftData
import XCTest

@testable import a

final class ZapReceiptTests: XCTestCase {
  private let senderPrivateKey = String(repeating: "01", count: 32)
  private let providerPrivateKey = String(repeating: "02", count: 32)
  private let otherProviderPrivateKey = String(repeating: "03", count: 32)
  private let targetPrivateKey = String(repeating: "04", count: 32)
  private let targetEventID = String(repeating: "a", count: 64)

  @MainActor
  func testAReadableReceiptStartsPendingAndIsServedFromTheSessionCache() throws {
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let zap = ReferencedZap(receipt: receipt, expiresAt: nil)

    XCTAssertEqual(zap.verification, .pending)
    XCTAssertEqual(zap.contents?.amountMillisatoshis, 1_000)
    XCTAssertEqual(zap.contents?.comment, "nice post")

    EmbeddedEventLookup.remember(zap)
    XCTAssertEqual(EmbeddedEventLookup.cachedZap(for: NostrEventReference(id: receipt.id)), zap)
    XCTAssertNil(EmbeddedEventLookup.cachedZap(for: NostrEventReference(id: receipt.id, kind: 1)))
  }

  func testAReceiptWhoseAmountsDisagreeIsInvalid() throws {
    let receipt = try makeReceipt(requestedAmount: "2000", invoicePrefix: "lnbc10n")
    let zap = ReferencedZap(receipt: receipt, expiresAt: nil)

    XCTAssertNil(zap.contents)
    XCTAssertEqual(zap.verification, .invalid)
  }

  func testValidationOutcomesMapToCardStates() {
    XCTAssertEqual(ZapVerification(.deferred), .unverified)
    XCTAssertEqual(ZapVerification(.rejected), .invalid)
  }

  @MainActor
  func testAReceiptWithoutAProviderIsUnverifiedAndNotCounted() async throws {
    let (data, container) = try makeOfflineData()
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")

    let checked = await data.verify(
      ReferencedZap(receipt: receipt, expiresAt: nil), allowsExternalRelayReads: false)

    XCTAssertEqual(checked.verification, .unverified)
    XCTAssertEqual(checked.contents?.amountMillisatoshis, 1_000)
    XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<RZapReceipt>()), 0)
  }

  @MainActor
  func testAStoredReceiptIsShownAsVerified() async throws {
    let (data, container) = try makeOfflineData()
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let validated = try XCTUnwrap(
      ZapReceiptParser.validatedReceipt(
        from: receipt, authorizedProviderPublicKey: try publicKey(for: providerPrivateKey)))
    let context = ModelContext(container)
    context.insert(RZapReceipt(validated))
    try context.save()

    let checked = await data.verify(
      ReferencedZap(receipt: receipt, expiresAt: nil), allowsExternalRelayReads: false)

    XCTAssertEqual(checked.verification, .verified)
  }

  @MainActor
  private func makeOfflineData() throws -> (NostrData, ModelContainer) {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: NostrData.networkEnabledDefaultsKey)
    let container = try ModelContainer(
      for: RelayItem.self, RPublishedRelayObservation.self, RUserProfile.self, RZapReceipt.self,
      configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    return (NostrData(modelContainer: container, defaults: defaults), container)
  }

  func testBolt11AmountParsesSupportedUnitsInMillisatoshis() throws {
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc1")), 100_000_000_000)
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lntb2m")), 200_000_000)
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc3u")), 300_000)
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc10n")), 1_000)
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc20p")), 2)
    XCTAssertNil(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc11p")))
    XCTAssertNil(Bolt11Amount.millisatoshis(from: try invoice(prefix: "lnbc")))
  }

  func testBolt11AmountReadsInvoicesWhoseDataDoesNotFillWholeBytes() {
    // 23 and 25 five-bit groups leave 3 and 5 bits over, as real invoices do.
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: "lnbc210n1r23clxd5mzfsh79vn6pg0kamp9klu"), 21_000)
    XCTAssertEqual(Bolt11Amount.millisatoshis(from: "lnbc210n1r23clxd5mzfsh79vn6pg0kaytfdmhtp"), 21_000)
    XCTAssertNil(Bolt11Amount.millisatoshis(from: "lnbc210n1r23clxd5mzfsh79vn6pg0kaytfdmhtq"), "A wrong checksum is still refused")
  }

  func testLightningAddressPrefersLud16AndDecodesLud06() throws {
    let lud06URL = "https://pay.example/lnurl"
    let lud06 = try Bech32Codec.encode(
      humanReadablePart: "lnurl",
      data: try XCTUnwrap(lud06URL.data(using: .utf8))
    )

    XCTAssertEqual(
      LightningAddress.endpointURL(lud16: "Alice@Example.com", lud06: lud06)?.absoluteString,
      "https://example.com/.well-known/lnurlp/alice"
    )
    XCTAssertEqual(
      LightningAddress.endpointURL(lud16: "", lud06: lud06)?.absoluteString,
      lud06URL
    )
    XCTAssertNil(LightningAddress.endpointURL(lud16: "not-an-address", lud06: "not-lnurl"))
    XCTAssertNil(LightningAddress.endpointURL(lud16: "alice@localhost", lud06: ""))

    let localLud06 = try Bech32Codec.encode(
      humanReadablePart: "lnurl",
      data: try XCTUnwrap("https://127.0.0.1/pay".data(using: .utf8))
    )
    XCTAssertNil(LightningAddress.endpointURL(lud16: "", lud06: localLud06))
  }

  func testValidatedReceiptAcceptsAuthorizedProviderAndMatchingAmount() throws {
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let providerPublicKey = try publicKey(for: providerPrivateKey)

    let result = try XCTUnwrap(
      ZapReceiptParser.validatedReceipt(
        from: receipt,
        authorizedProviderPublicKey: providerPublicKey
      )
    )

    XCTAssertEqual(result.eventID, receipt.id)
    XCTAssertEqual(result.targetEventID, targetEventID)
    XCTAssertEqual(result.targetPublicKey, try publicKey(for: targetPrivateKey))
    XCTAssertEqual(result.senderPublicKey, try publicKey(for: senderPrivateKey))
    XCTAssertEqual(result.providerPublicKey, providerPublicKey)
    XCTAssertEqual(result.amountMillisatoshis, 1_000)
    XCTAssertEqual(result.comment, "nice post")
    XCTAssertFalse(result.isAnonymous)
  }

  func testValidatedReceiptRejectsUnauthorizedProvider() throws {
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")

    XCTAssertNil(
      ZapReceiptParser.validatedReceipt(
        from: receipt,
        authorizedProviderPublicKey: try publicKey(for: otherProviderPrivateKey)
      )
    )
  }

  func testValidatedReceiptRejectsInvoiceAmountMismatch() throws {
    let receipt = try makeReceipt(requestedAmount: "2000", invoicePrefix: "lnbc10n")

    XCTAssertNil(
      ZapReceiptParser.validatedReceipt(
        from: receipt,
        authorizedProviderPublicKey: try publicKey(for: providerPrivateKey)
      )
    )
  }

  func testTargetLookupRejectsReceiptWithMismatchedTarget() throws {
    let receipt = try makeReceipt(
      requestedAmount: "1000",
      invoicePrefix: "lnbc10n",
      receiptTargetPublicKey: try publicKey(for: otherProviderPrivateKey)
    )

    XCTAssertNil(ZapReceiptParser.targetPublicKey(in: receipt))
  }

  func testTargetLookupRejectsReceiptWithInvalidSignature() throws {
    let receipt = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let encodedReceipt = try JSONEncoder().encode(receipt)
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encodedReceipt) as? [String: Any]
    )
    object["sig"] = String(repeating: "0", count: 128)
    let tamperedData = try JSONSerialization.data(withJSONObject: object)
    let tamperedReceipt = try JSONDecoder().decode(Event.self, from: tamperedData)

    XCTAssertNil(ZapReceiptParser.targetPublicKey(in: tamperedReceipt))
  }

  func testAnonymousReceiptDoesNotExposeRequestComment() throws {
    let receipt = try makeReceipt(
      requestedAmount: "1000",
      invoicePrefix: "lnbc10n",
      isAnonymous: true
    )
    let result = try XCTUnwrap(
      ZapReceiptParser.validatedReceipt(
        from: receipt,
        authorizedProviderPublicKey: try publicKey(for: providerPrivateKey)
      )
    )

    XCTAssertTrue(result.isAnonymous)
    XCTAssertEqual(result.comment, "")
  }

  private func validated(
    id: String,
    target: String,
    event: String? = nil,
    address: String? = nil,
    isAnonymous: Bool = false,
    comment: String = "",
    at time: TimeInterval = 100
  ) -> ValidatedZapReceipt {
    ValidatedZapReceipt(
      eventID: id, targetEventID: event, targetPublicKey: target,
      senderPublicKey: String(repeating: "b", count: 64),
      providerPublicKey: String(repeating: "c", count: 64),
      amountMillisatoshis: 21_000, comment: comment, isAnonymous: isAnonymous,
      createdAt: Date(timeIntervalSince1970: time), targetAddress: address
    )
  }

  func testZapsOnAProfileAreNamedAndOpenTheSender() {
    let owner = String(repeating: "d", count: 64)
    let profileID = String(repeating: "e", count: 64)
    let sender = String(repeating: "b", count: 64)

    let direct = ActivityItem(zapReceipt: validated(id: "1", target: owner))
    let onProfileEvent = ActivityItem(
      zapReceipt: validated(id: "2", target: owner, event: profileID), profileEventIDs: [profileID])
    for zap in [direct, onProfileEvent] {
      XCTAssertEqual(zap.context, "zapped your profile")
      XCTAssertEqual(zap.detail, "21 sats")
      XCTAssertEqual(zap.route, .profile(publicKey: sender))
    }

    let onLiveStream = ActivityItem(
      zapReceipt: RZapReceipt(validated(id: "5", target: owner, address: "30311:\(owner):stream")))
    XCTAssertEqual(onLiveStream.context, "zapped you", "An address that is not a profile")

    let anonymous = ActivityItem(zapReceipt: validated(id: "3", target: owner, isAnonymous: true))
    XCTAssertEqual(anonymous.route, .profile(publicKey: owner))

    let onPost = ActivityItem(
      zapReceipt: validated(id: "4", target: owner, event: targetEventID), profileEventIDs: [profileID])
    XCTAssertEqual(onPost.context, "zapped your post")
    XCTAssertEqual(onPost.route, .event(reference: NostrEventReference(id: targetEventID)))
  }

  func testNewerZapsOnOtherPeopleDoNotHideReceivedOnes() throws {
    let owner = String(repeating: "d", count: 64)
    let other = String(repeating: "e", count: 64)
    let container = try ModelContainer(
      for: RZapReceipt.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    let context = ModelContext(container)
    context.insert(RZapReceipt(validated(id: "mine", target: owner, at: 10)))
    for index in 0..<5 {
      context.insert(
        RZapReceipt(validated(id: "other-\(index)", target: other, at: 20 + Double(index))))
    }
    try context.save()

    let candidates = RZapReceipt.activityCandidates(
      for: owner, through: Date(timeIntervalSince1970: 100), limit: 3, in: context)
    XCTAssertEqual(candidates.map(\.eventId), ["other-4", "other-3", "other-2", "mine"])
  }

  @MainActor
  func testGivenActivityMergesRelaysAndTheDeviceAndSkipsUnpaidZaps() async throws {
    let me = try publicKey(for: senderPrivateKey)
    let target = try publicKey(for: targetPrivateKey)
    let provider = try publicKey(for: providerPrivateKey)
    let store = try NostrEventStore(writer: DatabaseQueue())
    let container = try ModelContainer(
      for: RZapReceipt.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    func like(_ key: String, _ content: String = "+", kind: String = "1", at time: Int) throws -> Event {
      try NostrEventFactory.signedEvent(
        privateKeyHex: key, kind: .custom(7),
        tags: [
          EventTag(id: "e", otherInformation: targetEventID),
          EventTag(id: "p", otherInformation: target), EventTag(id: "k", otherInformation: kind),
        ],
        content: content, createdAt: Timestamp(timestamp: time))
    }
    let base = 1_700_000_000
    let stored = try like(senderPrivateKey, at: base + 30)
    let onProfile = try like(senderPrivateKey, "🤙", kind: "0", at: base + 20)
    let withdrawn = try like(senderPrivateKey, at: base + 10)
    let foreign = try like(otherProviderPrivateKey, at: base + 5)
    let zap = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let deletion = try NostrEventFactory.signedEvent(
      privateKeyHex: senderPrivateKey, kind: .custom(5),
      tags: [EventTag(id: "e", otherInformation: withdrawn.id)], content: "",
      createdAt: Timestamp(timestamp: base + 40))
    try await store.insert([stored, deletion])

    let relays = try (0..<12).map { try XCTUnwrap(URL(string: "wss://relay\($0).example")) }
    var isPaid = false
    var reader = GivenActivityReader(publicKey: me, modelContainer: container, store: store)
    reader.fetchPage = { _, relay in
      // Each part is on one relay only, the last beyond the concurrency limit.
      let events = relay == relays[0] ? [onProfile, withdrawn, foreign] : relay == relays[11] ? [zap] : []
      return NostrOneShotResult(outcome: .answered, events: events)
    }
    reader.validate = { encoded in
      guard isPaid, let event = try? JSONDecoder().decode(Event.self, from: encoded),
        let receipt = ZapReceiptParser.validatedReceipt(from: event, authorizedProviderPublicKey: provider)
      else { return .deferred }
      return .accepted(receipt)
    }

    XCTAssertEqual(
      reader.cachedItems(through: nil, limit: 25).map(\.id), ["given-reaction:\(stored.id)"])

    let unpaid = await reader.page(through: nil, limit: 25, relays: relays)
    XCTAssertEqual(unpaid.items.map(\.context), ["You liked their post", "You reacted to their profile"])
    XCTAssertEqual(unpaid.cursor, ActivityCursor(until: Int64(base)), "It passes the receipt not shown")
    XCTAssertFalse(unpaid.exhausted)

    isPaid = true
    let paid = await reader.page(through: nil, limit: 25, relays: relays)
    XCTAssertEqual(paid.items.last?.context, "You zapped their post")
    XCTAssertEqual(paid.items.count, 3)
    XCTAssertTrue(paid.items.allSatisfy { $0.personPublicKey == target })
    XCTAssertEqual(paid.items[1].route, .profile(publicKey: target))
    XCTAssertEqual(try ModelContext(container).fetchCount(FetchDescriptor<RZapReceipt>()), 1)

    let first = await reader.page(through: nil, limit: 1, relays: relays)
    let second = await reader.page(through: first.cursor?.until, limit: 1, relays: relays)
    XCTAssertEqual((first.items + second.items).map(\.id), Array(paid.items.prefix(2)).map(\.id))
    let end = await reader.page(through: 1, limit: 25, relays: relays)
    XCTAssertTrue(end.exhausted)

    XCTAssertEqual(
      reader.withdrawnItemIDs(among: [
        ActivityItem(givenReaction: try XCTUnwrap(NostrReaction(event: withdrawn)))
      ]), ["given-reaction:\(withdrawn.id)"])
  }

  @MainActor
  func testProfileGivenSectionsPageAloneKeepTiesAndRetryWhenNoRelayAnswers() async throws {
    let me = try publicKey(for: senderPrivateKey)
    let relay = try XCTUnwrap(URL(string: "wss://relay.example"))
    let container = try ModelContainer(
      for: RZapReceipt.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    // 30 likes, 25 of them in one second, so the page edge falls inside it.
    let likes = try (0..<30).map { index in
      try NostrEventFactory.signedEvent(
        privateKeyHex: senderPrivateKey, kind: .custom(7),
        tags: [
          EventTag(id: "e", otherInformation: String(format: "%064x", index + 1)),
          EventTag(id: "p", otherInformation: try publicKey(for: targetPrivateKey)),
        ],
        content: "+", createdAt: Timestamp(timestamp: index < 25 ? 2_000 : 1_000 + index))
    }
    nonisolated(unsafe) var filters: [String] = []
    nonisolated(unsafe) var outcome = SourceOutcome.timedOut
    let scope = ProfileSectionScope(
      author: me, activeRelays: [relay], allowsExternalRelayReads: false, canUseNetwork: true,
      dataEpoch: 0, viewer: nil)
    let store = try NostrEventStore(writer: DatabaseQueue())
    let makeReader: ProfileGivenController.MakeReader = { key in
      var reader = GivenActivityReader(
        publicKey: key, modelContainer: container, kinds: [.reaction], store: store)
      reader.fetchPage = { filter, _ in
        filters.append(filter)
        let until = (try? JSONSerialization.jsonObject(with: Data(filter.utf8)) as? [String: Any])?["until"] as? Int
        return NostrOneShotResult(
          outcome: outcome,
          events: outcome == .answered
            ? likes.filter { Int($0.createdAt.timestamp) <= until ?? .max } : [])
      }
      return reader
    }

    let controller = ProfileGivenController()
    await controller.load(scope, makeReader: makeReader) { $0.activeRelays }
    XCTAssertTrue(controller.rows.isEmpty)
    XCTAssertTrue(controller.shouldRetry, "Silence is not an empty history")
    XCTAssertFalse(controller.isLoading)

    outcome = .answered
    await controller.loadOlder(makeReader: makeReader)
    XCTAssertFalse(controller.shouldRetry)
    XCTAssertEqual(controller.rows.count, 25)
    await controller.loadOlder(makeReader: makeReader)
    XCTAssertEqual(Set(controller.rows.map(\.id)).count, 30)
    await controller.loadOlder(makeReader: makeReader)
    XCTAssertFalse(controller.canLoadOlder)
    XCTAssertTrue(filters.allSatisfy { !$0.contains("9735") }, "Likes never ask for zaps")

    let row = try XCTUnwrap(controller.rows.first)
    let owner = ProfileGivenActor(
      publicKey: me, displayName: "Me", avatarURL: nil, isVerified: false)
    XCTAssertEqual(row.attribution(by: owner).action, "liked")
    XCTAssertEqual(row.attribution(by: owner).reaction, .symbol("heart.fill"))
    XCTAssertNil(row.attribution(by: owner).mark)
    for (content, reaction, action) in [
      ("🤙", PostAttribution.Mark.emoji("🤙"), "reacted"),
      (":custom:", .emoji(":custom:"), "reacted"),
      ("-", .symbol("hand.thumbsdown.fill"), "reacted"),
    ] {
      let expected = reaction
      let event = try NostrEventFactory.signedEvent(
        privateKeyHex: senderPrivateKey, kind: .custom(7),
        tags: [EventTag(id: "e", otherInformation: targetEventID)], content: content,
        createdAt: Timestamp(timestamp: 1))
      let reaction = try XCTUnwrap(NostrReaction(event: event))
      let attribution = try XCTUnwrap(ProfileGivenRow(item: ActivityItem(givenReaction: reaction)))
        .attribution(by: owner)
      XCTAssertEqual(attribution.reaction, expected, content)
      XCTAssertEqual(attribution.action, action, content)
    }
    guard case .post(let reference) = row.target else { return XCTFail("Expected a post") }
    XCTAssertEqual(reference.publicKey, try publicKey(for: targetPrivateKey))
    let onProfile = try XCTUnwrap(ProfileGivenRow(item: ActivityItem(
      givenZap: validated(id: "1", target: me, comment: "nice · one"))))
    XCTAssertEqual(onProfile.target, .person(publicKey: me))
    XCTAssertEqual(onProfile.attribution(by: owner).action, "zapped 21 sats")
    XCTAssertEqual(onProfile.comment, "nice · one")
  }

  @MainActor
  func testProfileZapTotalsCountBothWaysAndStayPartialUntilTheHistoryEnds() async throws {
    let recipient = try publicKey(for: targetPrivateKey)
    let sender = try publicKey(for: senderPrivateKey)
    let provider = try publicKey(for: providerPrivateKey)
    let zap = try makeReceipt(requestedAmount: "1000", invoicePrefix: "lnbc10n")
    let relay = try XCTUnwrap(URL(string: "wss://relay.example"))
    nonisolated(unsafe) var outcome = SourceOutcome.timedOut
    nonisolated(unsafe) var filters: [String] = []
    nonisolated(unsafe) var knowsProvider = true

    func totals(for author: String) async throws -> (ProfileZapTotalsController, () async -> Void) {
      let container = try ModelContainer(
        for: RZapReceipt.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
      let store = try NostrEventStore(writer: DatabaseQueue())
      let scope = ProfileSectionScope(
        author: author, activeRelays: [relay], allowsExternalRelayReads: false,
        canUseNetwork: true, dataEpoch: 0, viewer: nil)
      let controller = ProfileZapTotalsController()
      return (controller, {
        await controller.load(scope, makeReader: { key, direction in
          var reader = GivenActivityReader(
            publicKey: key, modelContainer: container, kinds: [.zap], zapDirection: direction,
            store: store)
          reader.fetchPage = { filter, _ in
            filters.append(filter)
            return NostrOneShotResult(outcome: outcome, events: outcome == .answered ? [zap] : [])
          }
          reader.validate = { encoded in
            guard knowsProvider else { return .deferred }
            guard let event = try? JSONDecoder().decode(Event.self, from: encoded),
              let receipt = ZapReceiptParser.validatedReceipt(
                from: event, authorizedProviderPublicKey: provider)
            else { return .rejected }
            return .accepted(receipt)
          }
          return reader
        }, relayPlan: { $0.activeRelays })
      })
    }

    let (received, loadReceived) = try await totals(for: recipient)
    await loadReceived()
    XCTAssertEqual(received.received.zapCount, 0)
    XCTAssertTrue(received.received.isPartial, "Silence is not a total")
    XCTAssertFalse(received.received.isCounting)

    outcome = .answered
    await loadReceived()
    XCTAssertEqual(
      received.received, ProfileZapTotal(
        amountSatoshis: 1, zapCount: 1, people: [sender], isPartial: false, isCounting: false))
    XCTAssertEqual(received.sent.zapCount, 0, "A zap paid to the key is not one it sent")
    XCTAssertTrue(filters.contains { $0.contains("\"#p\"") })
    let settled = filters.count
    await loadReceived()
    XCTAssertEqual(filters.count, settled, "A finished count is not read again")
    let (reopened, loadReopened) = try await totals(for: recipient)
    await loadReopened()
    XCTAssertEqual(filters.count, settled + 2, "Only the newest page, and the sent end, are read")
    XCTAssertEqual(reopened.received, received.received)

    let (sent, loadSent) = try await totals(for: sender)
    await loadSent()
    XCTAssertEqual(sent.sent.people, [recipient])
    XCTAssertEqual(sent.sent.amountSatoshis, 1)
    XCTAssertEqual(sent.received.zapCount, 0)

    // No Lightning address: the zap is there, but nothing vouches for it.
    knowsProvider = false
    let (unverifiable, loadUnverifiable) = try await totals(for: recipient)
    await loadUnverifiable()
    XCTAssertTrue(unverifiable.received.couldNotVerify)
    XCTAssertFalse(unverifiable.received.isCounting, "It does not load forever")
    XCTAssertEqual(unverifiable.received.zapCount, 0)
    XCTAssertFalse(unverifiable.sent.couldNotVerify)
    let stopped = filters.count
    await loadUnverifiable()
    XCTAssertEqual(filters.count, stopped, "It stays stopped until a refresh")
  }

  func testReceivedZapRowsNameTheSenderAndHideAnonymousOnes() throws {
    let me = String(repeating: "b", count: 64)
    let row = try XCTUnwrap(ProfileGivenRow(item: ActivityItem(zapReceipt: validated(id: "1", target: me))))
    let sender = ProfileGivenActor(
      publicKey: row.item.actorPublicKey, displayName: "Ana", avatarURL: nil, isVerified: false)
    XCTAssertEqual(row.target, .thisProfile)
    XCTAssertFalse(row.isAnonymous)
    XCTAssertEqual(row.attribution(by: sender).action, "zapped 21 sats")
    XCTAssertTrue(row.attribution(by: sender).opensProfile)
  }

  func testGivenItemsStayOutOfReceivedActivity() throws {
    let me = String(repeating: "b", count: 64)
    let given = ActivityItem(givenZap: validated(id: "1", target: me))
    XCTAssertEqual(given.context, "You zapped your profile")
    for filter in ActivityNotificationFilter.allCases {
      let scope = ActivityScope(publicKey: me, kinds: filter.activityKinds, direction: filter.direction)
      XCTAssertEqual(scope.matches(given), filter == .given)
      XCTAssertFalse(
        filter == .given && scope.matches(ActivityItem(zapReceipt: validated(id: "2", target: me))))
    }

    let filters = try XCTUnwrap(GivenActivityReader.filtersJSON(publicKey: me, until: 9, limit: 5))
    let parsed = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data("[\(filters)]".utf8)) as? [[String: Any]])
    XCTAssertEqual(parsed.map { $0["kinds"] as? [Int] }, [[7], [9735]])
    XCTAssertEqual(parsed[0]["authors"] as? [String], [me])
    XCTAssertEqual(parsed[1]["#P"] as? [String], [me])
    XCTAssertEqual(parsed.map { $0["until"] as? Int }, [9, 9])
  }

  private func makeReceipt(
    requestedAmount: String,
    invoicePrefix: String,
    receiptTargetPublicKey: String? = nil,
    isAnonymous: Bool = false
  ) throws -> Event {
    let targetPublicKey = try publicKey(for: targetPrivateKey)
    var requestTags = [
      EventTag(id: "p", otherInformation: targetPublicKey),
      EventTag(id: "e", otherInformation: targetEventID),
      EventTag(id: "amount", otherInformation: requestedAmount),
    ]
    if isAnonymous {
      requestTags.append(EventTag(id: "anon"))
    }

    let request = try NostrEventFactory.signedEvent(
      privateKeyHex: senderPrivateKey,
      kind: .custom(9734),
      tags: requestTags,
      content: "nice post",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 1_700_000_000))
    )
    let encodedRequest = try JSONEncoder().encode(request)
    let description = try XCTUnwrap(String(data: encodedRequest, encoding: .utf8))

    return try NostrEventFactory.signedEvent(
      privateKeyHex: providerPrivateKey,
      kind: .custom(9735),
      tags: [
        EventTag(
          id: "p",
          otherInformation: receiptTargetPublicKey ?? targetPublicKey
        ),
        EventTag(id: "e", otherInformation: targetEventID),
        EventTag(id: "bolt11", otherInformation: try invoice(prefix: invoicePrefix)),
        EventTag(id: "description", otherInformation: description),
      ],
      content: "",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 1_700_000_001))
    )
  }

  func testZapSendersAreGroupedByPersonSortedByAmountAndAnonymousReceiptsAreFolded() {
    let alice = String(repeating: "a", count: 64)
    let bob = String(repeating: "b", count: 64)
    let summaries = ZapSenderAggregation.grouped(
      senderPublicKeys: [alice, bob, alice, "anon-1", "anon-2"],
      amountsMillisatoshis: [2_000, 9_000, 1_000, 500, 500],
      anonymousFlags: [false, false, false, true, true]
    )

    XCTAssertEqual(summaries.map(\.publicKey), [bob, alice, ""])
    XCTAssertEqual(summaries.map(\.zapCount), [1, 2, 2])
    XCTAssertEqual(summaries.map(\.amountSatoshis), [9, 3, 1])
    XCTAssertEqual(summaries.map(\.isAnonymous), [false, false, true])
  }

  private func invoice(prefix: String) throws -> String {
    try Bech32Codec.encode(humanReadablePart: prefix, data: Data([1, 2, 3]))
  }

  private func publicKey(for privateKey: String) throws -> String {
    try XCTUnwrap(privkey_to_pubkey(privkey: privateKey))
  }
}
