// a

import Foundation
import NostrKit

// MARK: - Relay WebSockets

/// A frame a relay sent on a socket.
enum RelaySocketFrame: Equatable, Sendable {
  case text(String)
  case binary(Data)
}

/// What happens on one relay socket, in the order URLSession reports it.
enum RelaySocketEvent: Sendable {
  /// The WebSocket handshake finished.
  case opened
  /// A frame arrived. The socket asks for the next frame only after the
  /// handler returns, so a busy caller slows the relay down instead of
  /// buffering frames in memory.
  case frame(RelaySocketFrame)
  /// Receiving failed. No more frames arrive on this socket.
  case receiveFailed(Error)
  /// The relay closed the socket.
  case closed(code: URLSessionWebSocketTask.CloseCode, reason: Data?)
  /// The connection ended with an error, for example a failed handshake.
  case failed(Error)
}

/// One socket to one relay, owned by the caller that opened it. `close()` is
/// final: after it, the caller receives no more events from this socket.
protocol RelayConnection: AnyObject {
  var url: URL { get }
  func send(_ text: String, completion: ((Error?) -> Void)?)
  func sendPing(_ completion: @escaping (Error?) -> Void)
  func close()
}

extension RelayConnection {
  func send(_ text: String) {
    send(text, completion: nil)
  }
}

/// The one place the app opens relay WebSockets.
///
/// Every socket shares one `URLSession`, so connections, their callbacks and
/// their lifetime are owned here instead of by a separate session per caller.
/// Each caller still gets its own socket, as before: sharing one socket
/// between callers needs per-relay subscription limits and AUTH per
/// connection, and belongs to the source router.
final class RelayTransport: @unchecked Sendable {
  static let shared = RelayTransport()

  /// Before the shared session, every caller had its own session and so its
  /// own connection limit. URLSession allows only a few connections per host
  /// by default, which would queue a feed, a lookup and a publish to the same
  /// relay behind each other.
  static let maximumSocketsPerRelay = 64

  private let router: RelaySocketRouter
  private let session: URLSession

  init() {
    let router = RelaySocketRouter()
    let delegateQueue = OperationQueue()
    delegateQueue.name = "relay.transport.delegate"
    delegateQueue.maxConcurrentOperationCount = 1
    self.router = router
    session = URLSession(
      configuration: Self.sessionConfiguration(),
      delegate: router,
      delegateQueue: delegateQueue
    )
  }

  deinit {
    session.invalidateAndCancel()
  }

  static func sessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.default
    configuration.httpMaximumConnectionsPerHost = maximumSocketsPerRelay
    return configuration
  }

  /// Opens a socket to `url` and reports its events on `queue`, one at a time
  /// and in order. The socket stays open until the caller closes it or the
  /// connection ends. Messages may be sent right away; URLSession holds them
  /// until the handshake finishes.
  func open(
    _ url: URL,
    on queue: DispatchQueue,
    handler: @escaping (RelaySocket, RelaySocketEvent) -> Void
  ) -> RelaySocket {
    let task = session.webSocketTask(with: .nostrRelayWebSocket(url))
    let socket = RelaySocket(url: url, task: task, queue: queue, router: router, handler: handler)
    // Registered before the task starts, so the handshake cannot finish
    // before the router knows where to report it.
    router.register(socket)
    socket.start()
    return socket
  }

  /// Sockets that are open or still connecting.
  var openSocketCount: Int {
    router.count
  }
}

final class RelaySocket: RelayConnection, @unchecked Sendable {
  let url: URL
  private let task: URLSessionWebSocketTask
  private let queue: DispatchQueue
  private weak var router: RelaySocketRouter?
  private let lock = NSLock()
  private var handler: ((RelaySocket, RelaySocketEvent) -> Void)?

  fileprivate init(
    url: URL,
    task: URLSessionWebSocketTask,
    queue: DispatchQueue,
    router: RelaySocketRouter,
    handler: @escaping (RelaySocket, RelaySocketEvent) -> Void
  ) {
    self.url = url
    self.task = task
    self.queue = queue
    self.router = router
    self.handler = handler
  }

  fileprivate var taskIdentifier: Int {
    task.taskIdentifier
  }

  private var isOpen: Bool {
    lock.lock()
    defer { lock.unlock() }
    return handler != nil
  }

  private var currentHandler: ((RelaySocket, RelaySocketEvent) -> Void)? {
    lock.lock()
    defer { lock.unlock() }
    return handler
  }

  fileprivate func start() {
    task.resume()
    receiveNext()
  }

  func send(_ text: String, completion: ((Error?) -> Void)?) {
    task.send(.string(text)) { error in
      completion?(error)
    }
  }

  func sendPing(_ completion: @escaping (Error?) -> Void) {
    task.sendPing { error in
      completion(error)
    }
  }

  func close() {
    lock.lock()
    // Dropping the handler also releases whatever the caller captured in it.
    handler = nil
    lock.unlock()
    task.cancel(with: .goingAway, reason: nil)
    router?.unregister(taskIdentifier: task.taskIdentifier)
  }

  /// Reports `event` on the caller's queue unless the socket was closed in the
  /// meantime.
  fileprivate func report(_ event: RelaySocketEvent, thenReceiveNext: Bool = false) {
    queue.async {
      guard let handler = self.currentHandler else { return }
      handler(self, event)
      if thenReceiveNext, self.isOpen {
        self.receiveNext()
      }
    }
  }

  private func receiveNext() {
    task.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let message):
        switch message {
        case .string(let text):
          self.report(.frame(.text(text)), thenReceiveNext: true)
        case .data(let data):
          self.report(.frame(.binary(data)), thenReceiveNext: true)
        @unknown default:
          if self.isOpen {
            self.receiveNext()
          }
        }
      case .failure(let error):
        self.report(.receiveFailed(error))
      }
    }
  }
}

/// Routes the shared session's delegate callbacks to the socket of each task.
private final class RelaySocketRouter: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private var sockets: [Int: RelaySocket] = [:]

  var count: Int {
    lock.lock()
    defer { lock.unlock() }
    return sockets.count
  }

  func register(_ socket: RelaySocket) {
    lock.lock()
    sockets[socket.taskIdentifier] = socket
    lock.unlock()
  }

  @discardableResult
  func unregister(taskIdentifier: Int) -> RelaySocket? {
    lock.lock()
    defer { lock.unlock() }
    return sockets.removeValue(forKey: taskIdentifier)
  }

  private func socket(for task: URLSessionTask) -> RelaySocket? {
    lock.lock()
    defer { lock.unlock() }
    return sockets[task.taskIdentifier]
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didOpenWithProtocol protocol: String?
  ) {
    socket(for: webSocketTask)?.report(.opened)
  }

  func urlSession(
    _ session: URLSession,
    webSocketTask: URLSessionWebSocketTask,
    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
    reason: Data?
  ) {
    socket(for: webSocketTask)?.report(.closed(code: closeCode, reason: reason))
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    // The task is over either way; the router stops holding its socket.
    let socket = unregister(taskIdentifier: task.taskIdentifier)
    if let error {
      socket?.report(.failed(error))
    }
  }
}

extension URLRequest {
  /// A relay WebSocket request without permessage-deflate. URLSession
  /// negotiates compression by default but fails with "Protocol error" on the
  /// second compressed frame from common relays (e.g. strfry), so a query
  /// would end after its first event. An empty extensions header opts out.
  /// Every relay socket uses it, because `RelayTransport` opens them all. A
  /// long-lived socket that kept compression delivered one live event, then
  /// failed and reconnected in a loop, so the feed stopped receiving posts on
  /// those relays.
  static func nostrRelayWebSocket(_ url: URL) -> URLRequest {
    var request = URLRequest(url: url)
    request.setValue("", forHTTPHeaderField: "Sec-WebSocket-Extensions")
    return request
  }
}

// MARK: - Identity event store over HTTP

/// HTTP adapter for Logic's identity event store: one POST per signed event
/// and one GET per public key. The durable queue, retries and validation stay
/// in `OwnedIdentityEventStore`; this type only moves events.
struct IdentityEventHTTPTransport: Sendable {
  private struct UploadBody: Encodable {
    let event: Event
  }

  private struct EventsResponse: Decodable {
    let events: [Event]
  }

  static let requestTimeout: TimeInterval = 10

  let endpoint: URL
  let session: URLSession

  init(endpoint: URL = OwnedIdentityEventPolicy.endpoint, session: URLSession = .shared) {
    self.endpoint = endpoint
    self.session = session
  }

  /// True only when the store answered with a 2xx status.
  func upload(_ event: Event) async -> Bool {
    do {
      var request = URLRequest(url: endpoint)
      request.httpMethod = "POST"
      request.timeoutInterval = Self.requestTimeout
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try NostrCanonicalJSON.encode(UploadBody(event: event))
      let (_, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { return false }
      return (200..<300).contains(http.statusCode)
    } catch {
      return false
    }
  }

  /// Every event the store returned for the key, unfiltered, or nil when the
  /// store could not be read.
  func events(publicKey: String) async -> [Event]? {
    let url = endpoint.appendingPathComponent(publicKey.lowercased())
    do {
      var request = URLRequest(url: url)
      request.timeoutInterval = Self.requestTimeout
      request.cachePolicy = .reloadIgnoringLocalCacheData
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        return nil
      }
      return try JSONDecoder().decode(EventsResponse.self, from: data).events
    } catch {
      return nil
    }
  }
}
