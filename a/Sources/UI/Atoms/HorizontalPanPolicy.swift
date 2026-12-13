// a

import UIKit

/// When a pan counts as a sideways gesture, decided before it begins: the
/// horizontal movement must clearly dominate, so the vertical scroll around it
/// is never held up by a gesture that turns out to be vertical. SwiftUI's
/// `DragGesture` cannot fail after looking at the direction, so sideways
/// gestures use a `UIPanGestureRecognizer` with one of these policies. Each
/// kind of gesture has its preset here, so they all decide the same way and
/// their parameters live in one place.
struct HorizontalPanPolicy: Equatable, Sendable {
  enum Direction: Equatable, Sendable {
    case horizontal
    case vertical
  }

  /// How many times the horizontal movement must exceed the vertical one.
  let horizontalDominance: CGFloat
  /// Whether recognizing the pan cancels the touches of the views under it,
  /// so a swipe across the feed never also taps the post under the finger. A
  /// control the finger is already on keeps them.
  let cancelsTouchesInView: Bool

  /// Seeking a voice message: a small control the finger is already on.
  static let seek = HorizontalPanPolicy(horizontalDominance: 1.25, cancelsTouchesInView: false)
  /// Moving between the feed's sections: the whole screen also scrolls
  /// vertically, so a swipe must be more clearly sideways.
  static let pageSwipe = HorizontalPanPolicy(horizontalDominance: 1.5, cancelsTouchesInView: true)

  func direction(for movement: CGSize) -> Direction {
    abs(movement.width) > abs(movement.height) * horizontalDominance ? .horizontal : .vertical
  }

  /// Whether a pan about to begin is sideways, from its velocity.
  func begins(_ pan: UIPanGestureRecognizer) -> Bool {
    guard let view = pan.view, view.bounds.width > 0 else { return false }
    let velocity = pan.velocity(in: view)
    return direction(for: CGSize(width: velocity.x, height: velocity.y)) == .horizontal
  }

  func configure(_ pan: UIPanGestureRecognizer) {
    pan.cancelsTouchesInView = cancelsTouchesInView
    pan.delaysTouchesBegan = false
  }
}
