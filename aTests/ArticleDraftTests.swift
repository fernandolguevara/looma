import Foundation
import Network
import NostrKit
import XCTest

@testable import a

final class ArticleDraftTests: XCTestCase {
  private let key = String(repeating: "1", count: 64)
  private let otherKey = String(repeating: "2", count: 64)

  func testArticlePublicationRetainsAddressAndRendersAsNIP23() throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let draft = ArticleDraft(title: "A test article", summary: "A summary", markdown: "# Chapter\n\nA paragraph.")
    let cover = try XCTUnwrap(URL(string: "https://example.test/cover.jpg"))
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    let post = try PostEventContent(privateKeyHex: key, draft: draft.publication(coverURL: cover, now: timestamp),
      timestamp: timestamp)
    let document = try XCTUnwrap(NostrArticleDocument(event: post.event))
    XCTAssertEqual(document.kind, 30023)
    XCTAssertEqual(document.address?.coordinate, "30023:\(owner):\(draft.id)")
    XCTAssertEqual(document.publishedAt, timestamp)
    XCTAssertEqual(document.imageURL, cover)
    XCTAssertEqual(document.blocks, draft.preview(owner: owner)?.blocks)
  }

  func testPrivateRelayListAndDraftUseEncryptedPayloads() throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let url = try XCTUnwrap(URL(string: "wss://private.example.test"))
    let list = try ArticleDraftSync.relayList([url], owner: owner, key: key, after: nil)
    XCTAssertEqual(list.kind.integerValue, 10013)
    XCTAssertTrue(list.tags.isEmpty)
    XCTAssertFalse(list.content.contains(url.absoluteString))
    XCTAssertEqual(try ArticleDraftSync.relayURLs(from: list, owner: owner, key: key), [url])

    let draft = ArticleDraft(title: "Local title", markdown: "Private text")
    let record = ArticleDraftRecord(draft: draft, needsSync: true)
    let wrap = try ArticleDraftSync.wrap(record, id: draft.id, owner: owner, key: key)
    XCTAssertEqual(wrap.kind.integerValue, 31234)
    XCTAssertEqual(wrap.tags.map { [$0.id] + $0.otherInformation }, [["d", draft.id], ["k", "30023"]])
    XCTAssertFalse(wrap.content.contains(draft.markdown))
    XCTAssertEqual(try ArticleDraftSync.unwrap(wrap, owner: owner, key: key).draft, draft)
    XCTAssertThrowsError(try ArticleDraftSync.unwrap(wrap, owner: owner, key: otherKey))
  }

  func testDraftFromAnotherClientKeepsSeparateArticleAndWrapIdentifiers() throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let event = UnsignedArticleDraft(pubkey: owner, kind: 30023,
      tags: [["d", "article-identifier"], ["title", "Two identifiers"], ["t", "swift"]], content: "Article")
    let draft = try ArticleDraft.from(event, id: "wrap-identifier", owner: owner)
    XCTAssertEqual(draft.id, "wrap-identifier")
    XCTAssertEqual(draft.publication(coverURL: nil).tags.first?.otherInformation, ["article-identifier"])
    XCTAssertEqual(draft.publication(coverURL: nil).tags.first { $0.id == "t" }?.otherInformation, ["swift"])
  }

  func testOfflineEditsKeepBothCopiesAndDeletionCannotResurrectFromOlderSnapshot() throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    var original = ArticleDraft(title: "Original", markdown: "Paragraph")
    let first = try ArticleDraftSync.wrap(ArticleDraftRecord(draft: original, needsSync: true),
      id: original.id, owner: owner, key: key)
    let base = ArticleDraftVersion(first)
    var phone = ArticleDraftCatalog()
    phone.accept(id: original.id, draft: original, version: base)
    var tablet = phone

    var phoneEdit = original
    phoneEdit.markdown = "Offline iPhone edit"
    phone.edit(phoneEdit)
    original.markdown = "Offline iPad edit"
    tablet.edit(original)
    let tabletRecord = try XCTUnwrap(tablet.records[original.id])
    let tabletWrap = try ArticleDraftSync.wrap(tabletRecord, id: original.id, owner: owner, key: key)
    let tabletRevision = ArticleDraftVersion(tabletWrap)
    let incoming = try ArticleDraftSync.unwrap(tabletWrap, owner: owner, key: key).draft

    let fork = try XCTUnwrap(phone.accept(id: original.id, draft: incoming, version: tabletRevision))
    XCTAssertEqual(phone.records[fork]?.draft?.markdown, "Offline iPhone edit")
    XCTAssertEqual(phone.records[original.id]?.draft?.markdown, "Offline iPad edit")

    phone.remove(original.id)
    let deleted = try XCTUnwrap(phone.records[original.id])
    let tombstone = try ArticleDraftSync.wrap(deleted, id: original.id, owner: owner, key: key)
    XCTAssertTrue(tombstone.content.isEmpty)
    XCTAssertGreaterThan(ArticleDraftVersion(tombstone), tabletRevision)
    XCTAssertNil(try ArticleDraftSync.unwrap(tombstone, owner: owner, key: key).draft)

    var secondDevice = ArticleDraftCatalog()
    secondDevice.accept(id: original.id, draft: nil, version: ArticleDraftVersion(tombstone))
    secondDevice.accept(id: original.id, draft: incoming, version: tabletRevision)
    XCTAssertTrue(secondDevice.drafts.isEmpty)
  }

  func testDraftAndPhotoPersistOnlyForTheirAccount() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let disk = ArticleDraftDisk(root: root)
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let other = try XCTUnwrap(privkey_to_pubkey(privkey: otherKey))
    let contents = Data([1, 2, 3])
    let photo = try disk.storePhoto(contents, owner: owner)
    let draft = ArticleDraft(title: "Offline draft", markdown: "![Image](\(photo))", cover: photo)
    var catalog = ArticleDraftCatalog()
    catalog.edit(draft)
    try disk.save(catalog, owner: owner)
    XCTAssertEqual(try disk.load(owner: owner).drafts, [draft])
    XCTAssertEqual(try disk.load(owner: other).drafts, [])
    XCTAssertEqual(try Data(contentsOf: XCTUnwrap(disk.photoURL(photo, owner: owner))), contents)
    XCTAssertNil(disk.photoURL(photo, owner: other))
    XCTAssertNil(disk.photoURL("a-draft-image:../drafts.json", owner: owner))
    XCTAssertEqual(draft.inlinePhotos, [photo])
    let localImage = try XCTUnwrap(disk.photoURL(photo, owner: owner))
    XCTAssertEqual(draft.preview(owner: owner, localImage: { _ in localImage })?.blocks, [.image(url: localImage, alt: "Image")])
    XCTAssertNotEqual(draft.preview(owner: owner)?.blocks, [.image(url: localImage, alt: "Image")])
  }

  func testConcurrentAcknowledgedEditsStillKeepBothCopies() throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    var original = ArticleDraft(title: "Base", markdown: "An original draft")
    let first = try ArticleDraftSync.wrap(ArticleDraftRecord(draft: original, needsSync: true),
      id: original.id, owner: owner, key: key)
    let base = ArticleDraftVersion(first)

    original.markdown = "First edit"
    let editA = try ArticleDraftSync.wrap(ArticleDraftRecord(draft: original, base: base, needsSync: true),
      id: original.id, owner: owner, key: key)
    original.markdown = "Second edit"
    let editB = try ArticleDraftSync.wrap(ArticleDraftRecord(draft: original, base: base, needsSync: true),
      id: original.id, owner: owner, key: key)
    let newer = try XCTUnwrap(ArticleDraftSync.newest([editA, editB]))
    let older = newer.id == editA.id ? editB : editA
    let oldDraft = try ArticleDraftSync.unwrap(older, owner: owner, key: key)
    let newDraft = try ArticleDraftSync.unwrap(newer, owner: owner, key: key)

    var catalog = ArticleDraftCatalog()
    catalog.accept(id: original.id, draft: oldDraft.draft, version: ArticleDraftVersion(older), parentWrapID: oldDraft.parentWrapID)
    let forkID = try XCTUnwrap(catalog.accept(id: original.id, draft: newDraft.draft,
      version: ArticleDraftVersion(newer), parentWrapID: newDraft.parentWrapID))
    XCTAssertEqual(catalog.records[forkID]?.draft?.markdown, oldDraft.draft?.markdown)
    XCTAssertEqual(catalog.records[original.id]?.draft?.markdown, newDraft.draft?.markdown)
  }

  func testPrivateRelaySyncAuthenticatesBothDevicesAndReceivesEOSE() async throws {
    let owner = try XCTUnwrap(privkey_to_pubkey(privkey: key))
    let relay = try AuthenticatedRelayFixture(owner: owner)
    defer { relay.stop() }
    let endpoint = try await relay.start()
    let draft = ArticleDraft(title: "From iPhone", markdown: "A locally written draft.")
    let wrap = try ArticleDraftSync.wrap(ArticleDraftRecord(draft: draft, needsSync: true),
      id: draft.id, owner: owner, key: key)
    let accepted = await ArticleDraftSync.publish(wrap, to: [endpoint], key: key)
    XCTAssertEqual(accepted, 1)

    let received = await ArticleDraftSync.fetch(owner: owner, kind: ArticleDraftSync.wrapKind,
      relays: [endpoint], authentication: key)
    XCTAssertTrue(received.complete)
    let copy = try XCTUnwrap(received.events.first)
    XCTAssertEqual(copy.id, wrap.id)
    XCTAssertEqual(try ArticleDraftSync.unwrap(copy, owner: owner, key: key).draft, draft)
  }
}

final class AuthenticatedRelayFixture {
  enum Access {
    case open
    case challengeOnConnect
    case challengeAfterRefusal
    case restricted
  }

  private let listener: NWListener
  private let queue = DispatchQueue(label: "authenticated-relay-fixture")
  private let owner: String
  private let access: Access
  private var stored: [String: Event]
  private var connections: [NWConnection] = []

  init(owner: String, events: [Event] = [], access: Access = .challengeOnConnect) throws {
    self.owner = owner
    self.access = access
    stored = Dictionary(uniqueKeysWithValues: events.map { ($0.id, $0) })
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
    listener = try NWListener(using: parameters)
  }

  func start() async throws -> URL {
    try await withCheckedThrowingContinuation { continuation in
      listener.stateUpdateHandler = { [listener] state in
        switch state {
        case .ready:
          listener.stateUpdateHandler = nil
          guard let port = listener.port, let url = URL(string: "ws://127.0.0.1:\(port.rawValue)") else {
            continuation.resume(throwing: URLError(.badURL))
            return
          }
          continuation.resume(returning: url)
        case .failed(let error):
          listener.stateUpdateHandler = nil
          continuation.resume(throwing: error)
        default: break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
      listener.start(queue: queue)
    }
  }

  func stop() {
    queue.async { [self] in
      listener.cancel()
      connections.forEach { $0.cancel() }
    }
  }

  private func accept(_ connection: NWConnection) {
    connections.append(connection)
    let challenge = UUID().uuidString
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard case .ready = state, let self, let connection else { return }
      if self.access == .challengeOnConnect { self.send(["AUTH", challenge], on: connection) }
      self.receive(connection, challenge: challenge, authenticated: self.access == .open)
    }
    connection.start(queue: queue)
  }

  private func receive(_ connection: NWConnection, challenge: String, authenticated: Bool) {
    connection.receiveMessage { [weak self] data, _, _, error in
      guard let self, error == nil, let data,
        let message = try? JSONSerialization.jsonObject(with: data) as? [Any],
        message.count >= 2, let verb = message[0] as? String else { return }
      var authorized = authenticated
      if let rawEvent = message[1] as? [String: Any],
        let encoded = try? JSONSerialization.data(withJSONObject: rawEvent),
        let event = try? JSONDecoder().decode(Event.self, from: encoded) {
        if verb == "AUTH" {
          authorized = event.kind.integerValue == 22242 && event.publicKey == owner
            && event.tags.contains { $0.id == "challenge" && $0.otherInformation == [challenge] }
            && (try? NostrEventFactory.validateEventSignature(event)) != nil
          send(["OK", event.id, authorized, ""], on: connection)
        } else if verb == "EVENT" {
          if authorized { stored[event.id] = event }
          send(["OK", event.id, authorized, authorized ? "" : "auth-required: sign in"], on: connection)
        }
      }
      if verb == "REQ", let subscription = message[1] as? String {
        let filter = message.count > 2 ? message[2] as? [String: Any] : nil
        let since = filter?["since"] as? Int ?? Int.min
        let until = filter?["until"] as? Int ?? Int.max
        if authorized {
          for event in stored.values where event.createdAt.timestamp >= since && event.createdAt.timestamp <= until {
            if let data = try? JSONEncoder().encode(event), let object = try? JSONSerialization.jsonObject(with: data) {
              send(["EVENT", subscription, object], on: connection)
            }
          }
          send(["EOSE", subscription], on: connection)
        } else if access == .restricted {
          send(["CLOSED", subscription, "restricted: inbox unavailable"], on: connection)
        } else {
          send(["CLOSED", subscription, "auth-required: sign in"], on: connection)
          if access == .challengeAfterRefusal { send(["AUTH", challenge], on: connection) }
        }
      }
      if verb != "CLOSE" { receive(connection, challenge: challenge, authenticated: authorized) }
    }
  }

  private func send(_ message: [Any], on connection: NWConnection) {
    guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
    let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
    connection.send(content: data, contentContext: .init(identifier: "frame", metadata: [metadata]),
      isComplete: true, completion: .contentProcessed { _ in })
  }
}
