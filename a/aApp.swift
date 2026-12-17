// a

import Kingfisher
import SDWebImageSwiftUI
import SwiftData
import SwiftUI
import UIKit

/// The limits of the image caches. Images are files fetched by URL, kept by
/// Kingfisher (still images) and SDWebImage (animated ones), never in the
/// event store: the store keeps the signed events that name them. Memory
/// holds what screens show now; disk keeps downloaded images between
/// launches, bounded in size and age so it never grows without end. Both
/// libraries drop expired and excess files when the app goes to the
/// background. Videos have their own limit (`RemoteVideoCache`, 400 MB).
enum ImageCachePolicy {
  static let memoryCostLimit = 32 * 1_024 * 1_024
  static let memoryCountLimit = 100
  static let memoryExpiration: TimeInterval = 5 * 60
  static let diskSizeLimit: UInt = 300 * 1_024 * 1_024
  static let animatedDiskSizeLimit: UInt = 150 * 1_024 * 1_024
  static let diskExpiration: TimeInterval = 7 * 24 * 60 * 60

  static func apply() {
    let kingfisher = ImageCache.default
    kingfisher.memoryStorage.config.totalCostLimit = memoryCostLimit
    kingfisher.memoryStorage.config.countLimit = memoryCountLimit
    kingfisher.memoryStorage.config.expiration = .seconds(memoryExpiration)
    kingfisher.diskStorage.config.sizeLimit = diskSizeLimit
    kingfisher.diskStorage.config.expiration = .seconds(diskExpiration)

    let animated = SDImageCache.shared.config
    animated.maxMemoryCost = UInt(memoryCostLimit)
    animated.maxMemoryCount = UInt(memoryCountLimit)
    animated.maxDiskSize = animatedDiskSizeLimit
    animated.maxDiskAge = diskExpiration
  }
}

@main

// MARK: - "a" Main App

struct aApp: App {

  // MARK: - Properties

  @Environment(\.scenePhase) var scenePhase
  /// Get state of the scene app
  @StateObject var nostrData: NostrData = NostrData.shared
  /// Nostr Data Initialization

  init() {
    PerformanceDiagnostics.shared.start()
    ImageCachePolicy.apply()
  }

  var body: some Scene {

    WindowGroup {
      RootView()
        .environmentObject(nostrData)
        .modelContainer(nostrData.modelContainer)
        .onReceive(
          NotificationCenter.default.publisher(
            for: UIApplication.didReceiveMemoryWarningNotification
          )
        ) { _ in
          releaseEvictableMemory()
        }
    }

    // MARK: - Actions to retrieve on app scene change

    .onChange(of: scenePhase) { _, phase in
      switch phase {

      case .background:
        /// The scene is in the background. (Ex: The user switches to another application or when the application is running in the background.)
        print("'a' => Background Phase")
        LinkPreviewMetadataRepository.shared.cancelInFlightRequests()
        nostrData.disconnect()

      case .active:
        /// The scene is active and visible to the user. (Ex: The user is interacting with the application in the foreground.)
        print("'a' => Active Phase")
        nostrData.reconnect()
      /// Call the reconnect() method of the nostrData object.

      case .inactive:
        /// The scene is inactive but still visible to the user. (Ex: There is another window or overlaying dialog partially hiding the current scene.)
        print("'a' => Inactive Phase")

      default:
        /// The scene has been terminated and is no longer available.
        print("'a' => Entered Unknown Phase")

      }
    }
  }

  private func releaseEvictableMemory() {
    #if DEBUG
      print("[Memory] warning received; releasing volatile caches and pruning Home")
    #endif

    EventRenderCache.shared.removeAll()
    LinkPreviewMetadataRepository.shared.removeAll()
    removeCachedPublicKeyEncodings()
    ImageCache.default.clearMemoryCache()
    SDImageCache.shared.clearMemory()
    Task { @MainActor in
      EventVideoSessionStore.shared.releaseParkedPlayers()
    }
    nostrData.handleMemoryWarning()
  }
}
