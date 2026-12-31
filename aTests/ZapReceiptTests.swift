import Foundation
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
    at time: TimeInterval = 100
  ) -> ValidatedZapReceipt {
    ValidatedZapReceipt(
      eventID: id, targetEventID: event, targetPublicKey: target,
      senderPublicKey: String(repeating: "b", count: 64),
      providerPublicKey: String(repeating: "c", count: 64),
      amountMillisatoshis: 21_000, comment: "", isAnonymous: isAnonymous,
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
