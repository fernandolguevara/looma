import Foundation
import XCTest

@testable import a

final class IdentityCodecTests: XCTestCase {
  func testSecp256k1PrivateScalarOneMatchesGeneratorPublicKey() throws {
    let scalar = String(repeating: "0", count: 63) + "1"
    XCTAssertEqual(
      privkey_to_pubkey(privkey: scalar),
      "79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"
    )
    XCTAssertNil(privkey_to_pubkey(privkey: String(repeating: "0", count: 64)))
    XCTAssertNil(privkey_to_pubkey(privkey: String(repeating: "f", count: 64)))
  }

  func testHexCodecHandlesCompleteBytesAndRejectsMalformedInput() {
    let bytes = Data([0x00, 0x01, 0x0f, 0x10, 0x7f, 0x80, 0xfe, 0xff])
    XCTAssertEqual(hex_encode(bytes), "00010f107f80feff")
    XCTAssertEqual(hex_decode("00010F107F80FeFf"), Array(bytes))
    for invalid in ["", "0", "abc", "00f", "gg", "0x01", " 01", "01\n", "１２"] {
      XCTAssertNil(hex_decode(invalid), "Accepted malformed hexadecimal input")
    }
  }

  func testGeneratedIdentitiesAreDistinctAndRecoverTheirPublicKeys() throws {
    var publicKeys = Set<String>()
    for _ in 0..<128 {
      let pair = generate_new_keypair()
      let privateKey = try XCTUnwrap(pair.privkey)
      let encodedPrivateKey = try XCTUnwrap(pair.privkey_bech32)
      XCTAssertEqual(privateKey.count, 64)
      XCTAssertEqual(pair.pubkey.count, 64)
      XCTAssertEqual(privkey_to_pubkey(privkey: privateKey), pair.pubkey)
      XCTAssertEqual(PublicKeyIdentity.publicKeyHex(from: encodedPrivateKey), pair.pubkey)
      XCTAssertEqual(PublicKeyIdentity.publicKeyHex(from: pair.pubkey_bech32), pair.pubkey)
      XCTAssertTrue(publicKeys.insert(pair.pubkey).inserted, "Generated duplicate identity")
    }
  }

  private let publicKeyHex = "7e7e9c42a91bfef19fa929e5fda1b72e0ebc1a4c1141673e2794234d86addf4e"
  private let publicKeyNpub = "npub10elfcs4fr0l0r8af98jlmgdh9c8tcxjvz9qkw038js35mp4dma8qzvjptg"
  private let privateKeyHex = "67dea2ed018072d675f5415ecfaed7d2597555e202d85b3d65ea4e58d2d92ffa"
  private let privateKeyNsec = "nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5"

  func testExternalNostrPublicKeyLinksOpenProfile() throws {
    for value in ["nostr:\(publicKeyNpub)", "nostr://\(publicKeyNpub)", "NOSTR:\(publicKeyNpub.uppercased())"] {
      let url = try XCTUnwrap(URL(string: value))
      XCTAssertEqual(NostrDeepLink.route(for: url), .profile(publicKey: publicKeyHex))
    }
  }

  func testExternalNProfileOpensItsPublicKey() throws {
    let bytes = try XCTUnwrap(hex_decode(publicKeyHex))
    let profile = try NIP19Codec.encode(.profile, bytes: [0, 32] + bytes)
    XCTAssertEqual(NostrDeepLink.route(for: try XCTUnwrap(URL(string: "nostr:\(profile)"))), .profile(publicKey: publicKeyHex))
    let duplicate = try NIP19Codec.encode(.profile, bytes: [0, 32] + bytes + [0, 32] + bytes)
    XCTAssertNil(NostrDeepLink.route(for: try XCTUnwrap(URL(string: "nostr:\(duplicate)"))))
    let noPublicKey = try NIP19Codec.encode(.profile, bytes: [1, 1, 97])
    XCTAssertNil(NostrDeepLink.route(for: try XCTUnwrap(URL(string: "nostr:\(noPublicKey)"))))
  }

  func testExternalLinksRejectSecretsUnknownSchemesAndMalformedPayloads() throws {
    for value in ["nostr:\(privateKeyNsec)", "https://example.com/\(publicKeyNpub)", "nostr:invalid", "nostr:\(publicKeyNpub)?extra=1"] {
      XCTAssertNil(NostrDeepLink.route(for: try XCTUnwrap(URL(string: value))))
    }
  }

  func testExternalNostrEventLinksUseExistingEventRoute() throws {
    let reference = NostrEventReference(id: String(repeating: "a", count: 64))
    let url = try XCTUnwrap(URL(string: reference.canonicalLink))
    XCTAssertEqual(NostrDeepLink.route(for: url), .event(reference: reference))
  }

  func testOfficialNIP19PublicKeyVectorRoundTrips() throws {
    let decoded = try NIP19Codec.decode(publicKeyNpub)

    XCTAssertEqual(decoded.entity, .publicKey)
    XCTAssertEqual(hex_encode(decoded.data), publicKeyHex)
    XCTAssertEqual(
      try NIP19Codec.encode(.publicKey, data: decoded.data),
      publicKeyNpub
    )
  }

  func testOfficialNIP19PrivateKeyVectorRoundTrips() throws {
    let decoded = try NIP19Codec.decode(privateKeyNsec)

    XCTAssertEqual(decoded.entity, .privateKey)
    XCTAssertEqual(hex_encode(decoded.data), privateKeyHex)
    XCTAssertEqual(
      try NIP19Codec.encode(.privateKey, data: decoded.data),
      privateKeyNsec
    )
  }

  func testOfficialNProfileVectorRoundTrips() throws {
    let encoded =
      "nprofile1qqsrhuxx8l9ex335q7he0f09aej04zpazpl0ne2cgukyawd24mayt8gpp4mhxue69uhhytnc9e3k7mgpz4mhxue69uhkg6nzv9ejuumpv34kytnrdaksjlyr9p"

    let decoded = try NIP19Codec.decode(encoded)

    XCTAssertEqual(decoded.entity, .profile)
    XCTAssertEqual(try NIP19Codec.encode(.profile, data: decoded.data), encoded)
  }

  func testBech32AcceptsUniformCaseAndRejectsMixedCase() throws {
    XCTAssertEqual(
      try Bech32Codec.decode("A12UEL5L"),
      Bech32Payload(humanReadablePart: "a", data: Data())
    )
    XCTAssertThrowsError(try Bech32Codec.decode("a12UEL5L")) { error in
      XCTAssertEqual(error as? Bech32Error, .mixedCase)
    }
  }

  func testAdditionalOfficialBech32VectorsDecode() throws {
    let validValues = [
      "a12uel5l",
      "an83characterlonghumanreadablepartthatcontainsthenumber1andtheexcludedcharactersbio1tt5tgs",
      "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw",
      "split1checkupstagehandshakeupstreamerranterredcaperred2y9e3w",
    ]

    for value in validValues {
      XCTAssertNoThrow(try Bech32Codec.decode(value), value)
    }
  }

  func testMalformedBech32ValuesAreRejected() {
    let invalidValues = [
      "pzry9x0s0muk",
      "1pzry9x0s0muk",
      "x1b4n0q5v",
      "A1G7SGD8",
      "10a06t8",
      "1qzzfhee",
    ]

    for value in invalidValues {
      XCTAssertThrowsError(try Bech32Codec.decode(value), value)
    }
  }

  func testNIP19RejectsInvalidChecksumAndBarePayloadLength() throws {
    let invalidChecksum = String(publicKeyNpub.dropLast()) + "q"
    XCTAssertThrowsError(try NIP19Codec.decode(invalidChecksum))
    XCTAssertThrowsError(try NIP19Codec.encode(.publicKey, data: Data(repeating: 0, count: 31))) {
      error in
      XCTAssertEqual(error as? NIP19Error, .invalidPayload(.publicKey))
    }
  }

  func testPublicAndPrivateFormsProduceTheSameAvatarIdentity() throws {
    let publicKey = try XCTUnwrap(privkey_to_pubkey(privkey: privateKeyHex))
    let npub = try XCTUnwrap(bech32_pubkey(publicKey))

    XCTAssertEqual(
      PublicKeyIdentity.avatarKey(from: privateKeyNsec),
      PublicKeyIdentity.avatarKey(from: npub)
    )
    XCTAssertEqual(
      IdentityFaceDescriptor(identity: privateKeyNsec, version: .v1),
      IdentityFaceDescriptor(identity: npub, version: .v1)
    )

    let avatar = AvatarView(publicKey: privateKeyNsec, size: 40)
    XCTAssertEqual(avatar.publicKey, publicKey)
    XCTAssertNotEqual(avatar.publicKey, privateKeyHex)
  }

  func testHexAndNpubProduceTheSameStableAvatar() {
    let catalog = IdentityFaceMotionCatalog.v1
    let descriptor = IdentityFaceDescriptor(identity: publicKeyHex, version: .v1)

    XCTAssertEqual(
      descriptor,
      IdentityFaceDescriptor(identity: publicKeyNpub, version: .v1)
    )
    XCTAssertEqual(descriptor, IdentityFaceDescriptor(identity: publicKeyHex))
    XCTAssertEqual(descriptor.version, .v1)
    XCTAssertTrue(descriptor.color.hex.hasPrefix("#"))
    XCTAssertEqual(descriptor.color.hex.count, 7)
    XCTAssertGreaterThanOrEqual(descriptor.color.contrastRatio(with: .black), 4.5)
    XCTAssertEqual(descriptor.eyeDiameterRatio, catalog.eyeDiameterRatio)
    XCTAssertTrue((0.34...0.47).contains(descriptor.eyeCenterSpacingRatio))
    XCTAssertTrue((-0.12...0.04).contains(descriptor.eyeVerticalOffsetRatio))
    XCTAssertTrue((0.042...0.078).contains(descriptor.motionAmplitudeRatio))
    XCTAssertNotEqual(
      descriptor,
      IdentityFaceDescriptor(identity: String(repeating: "1", count: 64), version: .v1)
    )
  }

  func testIdentityFacesProduceAVisiblyVariedPopulation() {
    let descriptors = (0..<64).map { index in
      let identity = String(repeating: "0", count: 62) + String(format: "%02x", index)
      return IdentityFaceDescriptor(identity: identity)
    }

    XCTAssertGreaterThanOrEqual(Set(descriptors.map(\.color)).count, 60)
    XCTAssertGreaterThanOrEqual(Set(descriptors.map(\.emotionID)).count, 8)
    XCTAssertEqual(
      Set(descriptors.map(\.eyeDiameterRatio)),
      [IdentityFaceMotionCatalog.v1.eyeDiameterRatio]
    )
    XCTAssertGreaterThanOrEqual(Set(descriptors.map(\.eyeCenterSpacingRatio)).count, 40)
    XCTAssertGreaterThanOrEqual(Set(descriptors.map(\.eyeVerticalOffsetRatio)).count, 40)
    let weakest = descriptors.min {
      $0.color.contrastRatio(with: .black) < $1.color.contrastRatio(with: .black)
    }
    XCTAssertGreaterThanOrEqual(
      weakest?.color.contrastRatio(with: .black) ?? 0,
      4.5,
      weakest?.color.hex ?? ""
    )
  }

  func testBundledIdentityFaceV1CatalogIsValidAndBalanced() throws {
    let catalog = try IdentityFaceMotionCatalog.loadBundledV1()

    XCTAssertEqual(catalog.schemaVersion, 1)
    XCTAssertEqual(catalog.identityVersion, 1)
    XCTAssertEqual(catalog.emotions.count, 12)
    XCTAssertNoThrow(try catalog.validate())

    let totalWeight = catalog.emotions.reduce(0) { $0 + $1.weight }
    func weight(for category: IdentityFaceMotionCatalog.Category) -> Double {
      catalog.emotions
        .filter { $0.category == category }
        .reduce(0) { $0 + $1.weight }
    }

    XCTAssertEqual(totalWeight, 100)
    XCTAssertEqual(weight(for: .lateral), 70)
    XCTAssertEqual(weight(for: .mixed), 20)
    XCTAssertEqual(weight(for: .vertical), 10)
  }

  func testIdentityFaceV1SelectionIsDeterministicAndFrozen() throws {
    let catalog = try IdentityFaceMotionCatalog.loadBundledV1()
    let descriptor = IdentityFaceDescriptor(
      identity: publicKeyHex,
      version: .v1,
      catalog: catalog
    )
    let sameDescriptor = IdentityFaceDescriptor(
      identity: publicKeyNpub,
      version: .v1,
      catalog: catalog
    )
    let emotion = try XCTUnwrap(catalog.emotion(id: descriptor.emotionID))
    let gesture = catalog.gesture(
      in: emotion,
      selector: descriptor.gestureSelector,
      cycle: 0
    )

    XCTAssertEqual(descriptor, sameDescriptor)
    XCTAssertEqual(descriptor.emotionID, "curious")
    XCTAssertEqual(gesture.id, "side-up")
    XCTAssertEqual(
      gesture,
      catalog.gesture(in: emotion, selector: descriptor.gestureSelector, cycle: 0)
    )
  }

  func testIdentityFaceCatalogRejectsAnUnsupportedSchema() throws {
    let encoded = try JSONEncoder().encode(IdentityFaceMotionCatalog.v1)
    var object = try XCTUnwrap(
      JSONSerialization.jsonObject(with: encoded) as? [String: Any]
    )
    object["schemaVersion"] = 99
    let malformed = try JSONSerialization.data(withJSONObject: object)

    XCTAssertThrowsError(try IdentityFaceMotionCatalog(data: malformed)) { error in
      XCTAssertEqual(
        error as? IdentityFaceMotionCatalog.CatalogError,
        .unsupportedSchema(99)
      )
    }
  }

  func testNoteAndNEventProductReferencesRoundTrip() throws {
    let eventID = String(repeating: "a", count: 64)
    let author = String(repeating: "b", count: 64)

    let noteReference = NostrEventReference(id: eventID)
    let decodedNote = try XCTUnwrap(NostrEventReference(rawValue: noteReference.canonicalLink))
    XCTAssertEqual(decodedNote, noteReference)
    XCTAssertTrue(noteReference.canonicalLink.hasPrefix("nostr:note1"))

    let eventReference = NostrEventReference(
      id: eventID,
      relayHints: ["wss://relay.example"],
      kind: 1,
      publicKey: author
    )
    let decodedEvent = try XCTUnwrap(NostrEventReference(rawValue: eventReference.canonicalLink))
    XCTAssertEqual(decodedEvent, eventReference)
    XCTAssertTrue(eventReference.canonicalLink.hasPrefix("nostr:nevent1"))
  }

  func testDisplayNamesAllowSpacesPunctuationAndEmoji() {
    for name in ["Leo Wandersleb", "Jack 🌱", "fiatjaf", "Dr. Nostr", "日本語"] {
      XCTAssertTrue(name.isValidName(), name)
    }
    for name in ["", "   ", "\u{200B}\u{200D}", "\n\t"] {
      XCTAssertFalse(name.isValidName(), name.debugDescription)
    }
  }

  func testTypedUsernamesStayWordCharactersWithoutSpaces() {
    for username in ["leo_w", "leo-w", "leo+w", "LeoW42"] {
      XCTAssertTrue(username.isValidUsername(), username)
    }
    for username in ["", "Leo Wandersleb", "leo.w", "leo🌱"] {
      XCTAssertFalse(username.isValidUsername(), username.debugDescription)
    }
  }

  func testKeyInputAcceptsUppercaseButNotMixedCaseNIP19() {
    XCTAssertEqual(
      PublicKeyIdentity.publicKeyHex(from: publicKeyNpub.uppercased()),
      publicKeyHex
    )

    let mixedCase = "N" + String(publicKeyNpub.dropFirst())
    XCTAssertNil(PublicKeyIdentity.publicKeyHex(from: mixedCase))
  }

  func testReferenceParserExtractsDistinctReferencesButNotTokensInsideWebURLs() throws {
    let first = NostrEventReference(id: String(repeating: "a", count: 64))
    let second = NostrEventReference(id: String(repeating: "c", count: 64))
    let firstToken = first.canonicalLink
    let secondToken = second.canonicalLink
    let content = "One \(firstToken) two \(secondToken) again \(firstToken) https://example.com/?next=\(secondToken)"

    let parsed = EventContentParser.references(in: content)
    let extracted = parsed.embeds.compactMap { embed -> NostrEventReference? in
      guard case .event(let reference) = embed else { return nil }
      return reference
    }

    XCTAssertEqual(extracted, [first, second])
    XCTAssertFalse(parsed.displayContent.contains(firstToken))
    XCTAssertTrue(
      parsed.displayContent.contains("https://example.com/?next=\(secondToken)")
    )
  }
}

/// A keychain stand-in that can refuse writes the way a build without a
/// keychain entitlement does (errSecMissingEntitlement on Mac Catalyst).
private final class InMemorySecureKeyStore: SecureKeyStore {
  var items: [String: String] = [:]
  var refusedSetKeys: Set<String> = []
  var refusesAllSets = false
  var refusesDeletes = false
  var refusedDeleteKeys: Set<String> = []

  var allKeys: [String] { Array(items.keys) }

  func get(_ key: String) -> String? { items[key] }

  func set(_ value: String, forKey key: String) -> Bool {
    guard !refusesAllSets, !refusedSetKeys.contains(key) else { return false }
    items[key] = value
    return true
  }

  func delete(_ key: String) -> Bool {
    guard !refusesDeletes, !refusedDeleteKeys.contains(key) else { return false }
    items[key] = nil
    return true
  }
}

final class KeyManagerPersistenceTests: XCTestCase {
  private func makeKey() throws -> String {
    try XCTUnwrap(generate_new_keypair().privkey_bech32)
  }

  func testSeveralSavedKeysSurviveReload() throws {
    let store = InMemorySecureKeyStore()
    let first = try makeKey()
    let second = try makeKey()
    let manager = KeyManager(keychain: store)

    XCTAssertTrue(manager.saveKey(first))
    XCTAssertTrue(manager.saveKey(second))
    manager.loadKeys()
    XCTAssertEqual(manager.storedKeys, [first, second])

    let reloaded = KeyManager(keychain: store)
    XCTAssertEqual(reloaded.storedKeys, [first, second])
    XCTAssertEqual(reloaded.selectedKey, second)
  }

  func testSaveFailsAndListsNothingWhenKeychainRefusesWrites() throws {
    let store = InMemorySecureKeyStore()
    store.refusesAllSets = true
    let manager = KeyManager(keychain: store)

    XCTAssertFalse(manager.saveKey(try makeKey()))
    XCTAssertEqual(manager.storedKeys, [])
    XCTAssertEqual(manager.selectedKey, "")
  }

  func testIndexWriteFailureRemovesTheNewKeyItem() throws {
    let store = InMemorySecureKeyStore()
    let existing = try makeKey()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(existing))

    store.refusedSetKeys = ["keys"]
    let rejected = try makeKey()
    XCTAssertFalse(manager.saveKey(rejected))
    XCTAssertNil(store.items[rejected])
    XCTAssertEqual(manager.storedKeys, [existing])
    XCTAssertEqual(manager.selectedKey, existing)
  }

  func testDeleteFailureKeepsTheKeyListed() throws {
    let store = InMemorySecureKeyStore()
    let key = try makeKey()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(key))

    store.refusesDeletes = true
    XCTAssertFalse(manager.deleteKey(key))
    XCTAssertEqual(manager.storedKeys, [key])
    XCTAssertEqual(KeyManager(keychain: store).storedKeys, [key])

    store.refusesDeletes = false
    XCTAssertTrue(manager.deleteKey(key))
    XCTAssertEqual(manager.storedKeys, [])
    XCTAssertEqual(KeyManager(keychain: store).storedKeys, [])
  }

  func testIndexFailureDuringDeleteRestoresTheKeyItem() throws {
    let store = InMemorySecureKeyStore()
    let key = try makeKey()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(key))

    store.refusedSetKeys = ["keys"]
    XCTAssertFalse(manager.deleteKey(key))
    XCTAssertEqual(store.items[key], key)
    XCTAssertEqual(manager.storedKeys, [key])
  }

  func testDeleteAllRemovesEveryKeyAndTheIndex() throws {
    let store = InMemorySecureKeyStore()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(try makeKey()))
    XCTAssertTrue(manager.saveKey(try makeKey()))

    XCTAssertTrue(manager.deleteAllKeys())
    XCTAssertEqual(manager.storedKeys, [])
    XCTAssertEqual(manager.selectedKey, "")
    XCTAssertTrue(store.items.isEmpty)
    XCTAssertEqual(KeyManager(keychain: store).storedKeys, [])
  }

  func testDeleteAllKeepsTheKeysTheKeychainRefusedToDelete() throws {
    let store = InMemorySecureKeyStore()
    let first = try makeKey()
    let second = try makeKey()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(first))
    XCTAssertTrue(manager.saveKey(second))

    store.refusedDeleteKeys = [first]
    XCTAssertFalse(manager.deleteAllKeys())
    XCTAssertEqual(manager.storedKeys, [first])
    XCTAssertEqual(manager.selectedKey, first)
    XCTAssertNil(store.items[second])
    XCTAssertEqual(KeyManager(keychain: store).storedKeys, [first])
  }

  func testIndexFailureDuringDeleteAllChangesNothing() throws {
    let store = InMemorySecureKeyStore()
    let first = try makeKey()
    let second = try makeKey()
    let manager = KeyManager(keychain: store)
    XCTAssertTrue(manager.saveKey(first))
    XCTAssertTrue(manager.saveKey(second))

    store.refusedDeleteKeys = ["keys"]
    XCTAssertFalse(manager.deleteAllKeys())
    XCTAssertEqual(manager.storedKeys, [first, second])
    XCTAssertEqual(manager.selectedKey, second)
    XCTAssertEqual(store.items[first], first)
    XCTAssertEqual(store.items[second], second)
    XCTAssertEqual(KeyManager(keychain: store).storedKeys, [first, second])
  }
}
