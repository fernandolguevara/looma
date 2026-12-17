import Foundation
import NostrKit
import XCTest

@testable import a

final class AppDataTests: XCTestCase {
  private struct Settings: AppDataDocument {
    static let namespace = "test-settings"
    static var empty: Settings { Settings() }

    var values = LWWMap<String, String>()

    func merged(with other: Settings) -> Settings {
      Settings(values: values.merged(with: other.values))
    }
  }

  private func stamp(_ milliseconds: Int64, _ counter: Int = 0, _ device: String) -> AppDataStamp {
    AppDataStamp(milliseconds: milliseconds, counter: counter, device: device)
  }

  func testClockNeverGoesBackwards() {
    var clock = AppDataClock(device: "phone")
    let first = clock.tick(now: Date(timeIntervalSince1970: 10))
    let earlierWall = clock.tick(now: Date(timeIntervalSince1970: 5))
    XCTAssertGreaterThan(earlierWall, first, "A wall clock that moved back still yields a later stamp")

    clock.observe(stamp(99_000, 3, "mac"))
    let afterRemote = clock.tick(now: Date(timeIntervalSince1970: 6))
    XCTAssertGreaterThan(afterRemote, stamp(99_000, 3, "mac"))
    XCTAssertEqual(afterRemote.device, "phone")
  }

  func testLatestWriteWinsAndDevicesBreakTies() {
    let older = LWWRegister("light", stamp: stamp(1, 0, "phone"))
    let newer = LWWRegister("dark", stamp: stamp(2, 0, "mac"))
    XCTAssertEqual(older.merged(with: newer).value, "dark")
    XCTAssertEqual(newer.merged(with: older).value, "dark")

    let phone = LWWRegister("a", stamp: stamp(5, 0, "phone"))
    let mac = LWWRegister("b", stamp: stamp(5, 0, "mac"))
    XCTAssertEqual(phone.merged(with: mac), mac.merged(with: phone))
  }

  func testRemovalIsNotUndoneByAnOlderWrite() {
    var phone = LWWMap<String, String>()
    phone.set("on", for: "crew", stamp: stamp(1, 0, "phone"))
    var mac = phone
    mac.remove("crew", stamp: stamp(3, 0, "mac"))
    phone.set("off", for: "crew", stamp: stamp(2, 0, "phone"))

    let merged = phone.merged(with: mac)
    XCTAssertNil(merged["crew"])
    XCTAssertEqual(merged.keys, [])
    XCTAssertEqual(merged.latestStamp, stamp(3, 0, "mac"))
  }

  func testMergingConvergesInAnyOrder() {
    var a = Settings()
    a.values.set("1", for: "x", stamp: stamp(1, 0, "a"))
    var b = Settings()
    b.values.set("2", for: "x", stamp: stamp(2, 0, "b"))
    b.values.set("y", for: "y", stamp: stamp(1, 0, "b"))
    var c = Settings()
    c.values.remove("y", stamp: stamp(4, 0, "c"))
    c.values.set("z", for: "z", stamp: stamp(3, 0, "c"))

    XCTAssertEqual(a.merged(with: b), b.merged(with: a), "Commutative")
    XCTAssertEqual(a.merged(with: b).merged(with: c), a.merged(with: b.merged(with: c)), "Associative")
    XCTAssertEqual(a.merged(with: a), a, "Idempotent")

    let all = a.merged(with: b).merged(with: c)
    XCTAssertEqual(all.values["x"], "2")
    XCTAssertNil(all.values["y"])
    XCTAssertEqual(all.values["z"], "z")
  }

  func testEnvelopeIsReadableOnlyByItsAuthor() throws {
    let privateKey = String(repeating: "1", count: 64)
    let publicKey = try XCTUnwrap(privkey_to_pubkey(privkey: privateKey))
    var settings = Settings()
    settings.values.set("dark", for: "appearance", stamp: stamp(1, 0, "phone"))

    let event = try AppDataEnvelope.seal(settings, privateKeyHex: privateKey, publicKeyHex: publicKey)

    XCTAssertEqual(event.kind.integerValue, 30_078)
    XCTAssertEqual(
      event.tags.first(where: { $0.id == "d" })?.otherInformation.first,
      "logicomnipresence.a/test-settings"
    )
    XCTAssertFalse(event.content.contains("dark"), "The content is encrypted")
    let opened = try AppDataEnvelope.open(
      event, as: Settings.self, privateKeyHex: privateKey, publicKeyHex: publicKey
    )
    XCTAssertEqual(opened, settings)

    let otherPrivateKey = String(repeating: "2", count: 64)
    let otherPublicKey = try XCTUnwrap(privkey_to_pubkey(privkey: otherPrivateKey))
    XCTAssertThrowsError(try AppDataEnvelope.open(
      event, as: Settings.self, privateKeyHex: otherPrivateKey, publicKeyHex: otherPublicKey
    ))
  }

  func testSyncPublishesOnlyWhatTheRelaysDoNotHave() {
    var local = Settings()
    local.values.set("dark", for: "appearance", stamp: stamp(2, 0, "phone"))
    var remote = Settings()
    remote.values.set("light", for: "appearance", stamp: stamp(1, 0, "mac"))

    let newerHere = AppDataSync.reconcile(local: local, remote: remote)
    XCTAssertEqual(newerHere.merged.values["appearance"], "dark")
    XCTAssertTrue(newerHere.needsPublish)

    let alreadyThere = AppDataSync.reconcile(local: remote, remote: local)
    XCTAssertEqual(alreadyThere.merged.values["appearance"], "dark")
    XCTAssertFalse(alreadyThere.needsPublish)

    let nothingYet = AppDataSync.reconcile(local: nil as Settings?, remote: nil)
    XCTAssertFalse(nothingYet.needsPublish)
  }
}
