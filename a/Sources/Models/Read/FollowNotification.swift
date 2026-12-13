// a

import Foundation
import NostrKit
import SwiftData

@Model
class RFollowNotification {
  /// Stable storage identity for one follower-target relationship. A kind 3
  /// can contain several stored accounts, so its event ID cannot identify the
  /// relationship row by itself.
  @Attribute(.unique) var eventId: String
  /// The newest complete kind-3 list that confirmed this relationship.
  var sourceEventId: String = ""
  var followerPublicKey: String
  var targetPublicKey: String
  var createdAt: Date
  var followerProfile: RUserProfile?

  init(
    eventId: String,
    sourceEventId: String = "",
    followerPublicKey: String,
    targetPublicKey: String,
    createdAt: Date,
    followerProfile: RUserProfile? = nil
  ) {
    self.eventId = eventId
    self.sourceEventId = sourceEventId
    self.followerPublicKey = followerPublicKey
    self.targetPublicKey = targetPublicKey
    self.createdAt = createdAt
    self.followerProfile = followerProfile
  }
}

extension RFollowNotification {
  static func create(with event: Event, targetPublicKey: String) -> RFollowNotification {
    RFollowNotification(
      eventId: ActivityItem.followRelationshipID(
        followerPublicKey: event.publicKey,
        targetPublicKey: targetPublicKey
      ),
      sourceEventId: event.id,
      followerPublicKey: event.publicKey,
      targetPublicKey: targetPublicKey,
      createdAt: Date(timeIntervalSince1970: Double(event.createdAt.timestamp))
    )
  }
}
