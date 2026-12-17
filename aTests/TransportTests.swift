import Foundation
import NostrKit
import XCTest

@testable import a

/// Stands in for a relay socket where a test drives events by hand.
final class RecordingRelayConnection: RelayConnection {
  let url: URL
  private(set) var sentMessages: [String] = []
  private(set) var isClosed = false

  init(url: URL) {
    self.url = url
  }

  func send(_ text: String, completion: ((Error?) -> Void)?) {
    sentMessages.append(text)
    completion?(nil)
  }

  func sendPing(_ completion: @escaping (Error?) -> Void) {
    completion(nil)
  }

  func close() {
    isClosed = true
  }
}

final class TransportTests: XCTestCase {
  /// Nothing listens on this port, so the connection is refused at once and
  /// the test never leaves the device.
  private let refusedRelayURL = URL(string: "wss://127.0.0.1:1")!

  func testTheConnectionStripSaysOfflineThenBackOnlineOnlyAfterBeingOffline() {
    XCTAssertNil(ConnectivityNotice.after(isConnected: true, previous: nil), "A connected launch shows nothing")
    XCTAssertEqual(ConnectivityNotice.after(isConnected: false, previous: nil), .offline)
    XCTAssertEqual(ConnectivityNotice.after(isConnected: true, previous: .offline), .backOnline)
    XCTAssertEqual(ConnectivityNotice.after(isConnected: false, previous: .backOnline), .offline)
    XCTAssertNil(ConnectivityNotice.after(isConnected: true, previous: .backOnline))
  }

  func testEveryCallerKeepsItsOwnSocketToTheSameRelay() {
    let configuration = RelayTransport.sessionConfiguration()

    XCTAssertGreaterThanOrEqual(
      configuration.httpMaximumConnectionsPerHost,
      RelayTransport.maximumSocketsPerRelay
    )
  }

  func testSocketReportsItsFailureOnTheCallersQueueAndIsReleased() {
    let transport = RelayTransport()
    let queueKey = DispatchSpecificKey<String>()
    let queue = DispatchQueue(label: "transport.tests.caller")
    queue.setSpecific(key: queueKey, value: "caller")
    let reported = expectation(description: "The failure is reported")
    reported.assertForOverFulfill = false
    var socket: RelaySocket?

    queue.sync {
      socket = transport.open(refusedRelayURL, on: queue) { _, event in
        XCTAssertEqual(DispatchQueue.getSpecific(key: queueKey), "caller")
        switch event {
        case .receiveFailed, .failed:
          reported.fulfill()
        case .opened, .frame, .closed:
          XCTFail("A refused connection cannot open or deliver frames: \(event)")
        }
      }
    }

    wait(for: [reported], timeout: 10)
    let released = XCTNSPredicateExpectation(
      predicate: NSPredicate { _, _ in transport.openSocketCount == 0 },
      object: nil
    )
    wait(for: [released], timeout: 10)
    queue.sync { socket?.close() }
  }

  func testClosedSocketReportsNothingMore() {
    let transport = RelayTransport()
    let queue = DispatchQueue(label: "transport.tests.closed")
    let reported = expectation(description: "No event after close")
    reported.isInverted = true

    queue.sync {
      let socket = transport.open(refusedRelayURL, on: queue) { _, _ in
        reported.fulfill()
      }
      socket.close()
    }

    wait(for: [reported], timeout: 1)
    XCTAssertEqual(transport.openSocketCount, 0)
  }

  func testIdentityTransportUploadsSucceedOnlyWithASuccessStatus() async throws {
    let event = try signedProfileEvent()
    let transport = IdentityEventHTTPTransport(
      endpoint: URL(string: "https://identity.example.com/api/identity-events")!,
      session: StubURLProtocol.session
    )

    StubURLProtocol.respond { request in
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.url?.path, "/api/identity-events")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
      return (201, Data())
    }
    let accepted = await transport.upload(event)
    XCTAssertTrue(accepted)

    StubURLProtocol.respond { _ in (500, Data()) }
    let rejected = await transport.upload(event)
    XCTAssertFalse(rejected)
  }

  func testIdentityTransportReadsTheEventsOfALowercasedKey() async throws {
    let event = try signedProfileEvent()
    let body = try JSONEncoder().encode(["events": [event]])
    let transport = IdentityEventHTTPTransport(
      endpoint: URL(string: "https://identity.example.com/api/identity-events")!,
      session: StubURLProtocol.session
    )

    StubURLProtocol.respond { request in
      XCTAssertEqual(request.httpMethod, "GET")
      XCTAssertEqual(request.url?.lastPathComponent, event.publicKey.lowercased())
      return (200, body)
    }
    let events = await transport.events(publicKey: event.publicKey.uppercased())
    XCTAssertEqual(events?.map(\.id), [event.id])

    StubURLProtocol.respond { _ in (404, Data()) }
    let missing = await transport.events(publicKey: event.publicKey)
    XCTAssertNil(missing)
  }

  private func signedProfileEvent() throws -> Event {
    try NostrEventFactory.signedEvent(
      privateKeyHex: String(repeating: "1", count: 64),
      kind: .setMetadata,
      tags: [],
      content: "{\"name\":\"a\"}",
      createdAt: Timestamp(date: Date(timeIntervalSince1970: 1_700_000_000))
    )
  }
}

/// Answers every request of `session` with the current handler.
private final class StubURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static var handler: ((URLRequest) -> (Int, Data))?

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  static func respond(with handler: @escaping (URLRequest) -> (Int, Data)) {
    lock.lock()
    self.handler = handler
    lock.unlock()
  }

  override class func canInit(with request: URLRequest) -> Bool { true }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.lock.lock()
    let handler = Self.handler
    Self.lock.unlock()

    guard let handler, let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let (status, data) = handler(request)
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
