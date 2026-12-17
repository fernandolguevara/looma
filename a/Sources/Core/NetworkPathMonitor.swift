// a

import Combine
import Foundation
import Network

/// Whether the device has a network path it can use, from `NWPathMonitor`.
/// One monitor for the whole app; `isConnected` changes on the main thread.
///
/// This is the device's connection, not the app's network switch
/// (`NostrData.isNetworkEnabled`), which the person turns off on purpose.
@MainActor
final class NetworkPathMonitor: ObservableObject {
  static let shared = NetworkPathMonitor()

  /// Until the first path arrives (right after start) the device is assumed
  /// connected, so a launch with a working network never flashes a notice.
  @Published private(set) var isConnected = true

  private let monitor = NWPathMonitor()

  private init() {
    monitor.pathUpdateHandler = { [weak self] path in
      let isConnected = path.status == .satisfied
      Task { @MainActor in
        self?.update(isConnected: isConnected)
      }
    }
    monitor.start(queue: DispatchQueue(label: "a.network.path", qos: .utility))
  }

  private func update(isConnected: Bool) {
    guard self.isConnected != isConnected else { return }
    self.isConnected = isConnected
  }
}

/// What the connection strip at the top of the app says.
enum ConnectivityNotice: Equatable {
  /// The device has no network: shown for as long as that lasts.
  case offline
  /// The network came back: shown briefly, then the strip goes away.
  case backOnline

  /// How long "Back Online" stays.
  static let backOnlineDuration: Duration = .seconds(2)

  /// The notice after the connection changes. A launch that starts connected
  /// shows nothing; only a return after being offline says "Back Online".
  static func after(isConnected: Bool, previous: ConnectivityNotice?) -> ConnectivityNotice? {
    if !isConnected { return .offline }
    return previous == .offline ? .backOnline : nil
  }
}
