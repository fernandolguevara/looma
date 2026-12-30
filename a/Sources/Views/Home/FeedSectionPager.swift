// a

import SwiftUI
import UIKit

/// How a horizontal swipe between feed sections behaves: when it commits,
/// and how it resists past the first and last section.
enum FeedSectionPaging {
  static func log(_ message: @autoclosure () -> String) {
    #if DEBUG
      print("[FeedSwipe] \(message())")
    #endif
  }

  /// The share of the width, or the speed, that commits a swipe.
  static let commitFraction: CGFloat = 0.3
  static let commitVelocity: CGFloat = 700
  /// How much of the finger's movement shows past the first or last section.
  static let edgeResistance: CGFloat = 0.25

  /// +1 to go to the next section (swiping left), -1 to the previous one,
  /// 0 to stay. A fast flick back cancels a swipe that went far enough.
  static func step(translation: CGFloat, velocity: CGFloat, width: CGFloat) -> Int {
    let distance = -translation
    let speed = -velocity
    let threshold = max(1, width) * commitFraction
    if distance > 0, (distance > threshold && speed > -commitVelocity) || speed > commitVelocity {
      return 1
    }
    if distance < 0, (-distance > threshold && speed < commitVelocity) || speed < -commitVelocity {
      return -1
    }
    return 0
  }

  /// The movement shown for a finger at `translation`, resisting toward a
  /// side with no section.
  static func shownTranslation(_ translation: CGFloat, hasPrevious: Bool, hasNext: Bool) -> CGFloat {
    if translation > 0, !hasPrevious { return translation * edgeResistance }
    if translation < 0, !hasNext { return translation * edgeResistance }
    return translation
  }

  enum Side {
    case previous, next

    init?(translation: CGFloat) {
      guard translation != 0 else { return nil }
      self = translation > 0 ? .previous : .next
    }

    /// At a full-width drag the adjacent page lands flush with the viewport.
    func incomingOffset(translation: CGFloat, width: CGFloat) -> CGFloat {
      translation + (self == .previous ? -width : width)
    }
  }

  static let maximumBlur: CGFloat = 6

  static func blur(offset: CGFloat, width: CGFloat) -> CGFloat {
    maximumBlur * min(abs(offset) / max(width, 1), 1)
  }
}

/// A dropdown's label in a header: the selected name and its chevron. It
/// animates from its own state, because a feed swipe commits with animations
/// disabled and the change has to start its own transaction.
struct MenuTitle: View {
  let title: String
  /// Every name the menu offers, in order.
  let titles: [String]

  @State private var shownTitle: String?

  var body: some View {
    ZStack {
      // Room for the longest name, so the button never changes size.
      ForEach(titles, id: \.self) { title in
        label(title).hidden()
      }
      label(shownTitle ?? title)
        .contentTransition(
          .numericText(value: Double(titles.firstIndex(of: shownTitle ?? title) ?? 0)))
    }
    .onAppear { shownTitle = title }
    .onChange(of: title) { _, title in
      withAnimation(.smooth(duration: 0.3)) {
        shownTitle = title
      }
    }
  }

  /// The name and its chevron are one text, so they always show, hide and
  /// change together.
  private func label(_ title: String) -> Text {
    let name = Text(title).font(.headline)
    let chevron = Text(Image(systemName: "chevron.down"))
      .font(.caption.weight(.semibold))
      .foregroundStyle(.secondary)
    return Text("\(name) \(chevron)")
  }
}

/// The selected section and its one adjacent page are keyed by section. A
/// commit promotes the incoming page in place, including its collection view.
struct FeedSectionPager<Section: Hashable, Page: View>: View {
  let sections: [Section]
  let selection: Section
  let isEnabled: Bool
  var showsHeaderBackdrop = false
  let onCommit: (Section, ContinuousClock.Instant) -> Void
  @ViewBuilder let page: (Section, Bool, ContinuousClock.Instant) -> Page

  @State private var width: CGFloat = 1
  @State private var safeAreaInsets = EdgeInsets()
  @State private var swipe: Swipe?

  private struct Swipe {
    let origin: Section
    let startedAt = ContinuousClock().now
    var translation: CGFloat = 0
    var settlement: Settlement?
  }

  private struct Settlement {
    let id = UUID()
    let side: FeedSectionPaging.Side?
  }

  private var index: Int { sections.firstIndex(of: selection) ?? 0 }
  private var previous: Section? { index > 0 ? sections[index - 1] : nil }
  private var next: Section? { index + 1 < sections.count ? sections[index + 1] : nil }

  var body: some View {
    let currentSwipe = swipe?.origin == selection ? swipe : nil
    let translation = currentSwipe?.translation ?? 0
    let side = currentSwipe?.settlement?.side ?? FeedSectionPaging.Side(translation: translation)
    let incoming = side == .previous ? previous : (side == .next ? next : nil)
    let now = currentSwipe?.startedAt ?? ContinuousClock().now
    FeedSectionPages(
      selection: selection,
      incoming: incoming,
      translation: translation,
      incomingOffset: side?.incomingOffset(translation: translation, width: width) ?? 0,
      width: width,
      safeAreaInsets: safeAreaInsets
    ) { section, isActive in
      page(section, isActive, now)
    }
    .feedUsesSharedTopEdge(showsHeaderBackdrop)
    .overlay(alignment: .top) {
      if showsHeaderBackdrop, safeAreaInsets.top > 0 {
        headerBackdrop
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
    .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safeAreaInsets = $0 }
    .onChange(of: selection) { swipe = nil }
    .gesture(
      FeedSectionPanGesture(
        isEnabled: isEnabled && currentSwipe?.settlement == nil,
        onChanged: update(translation:),
        onEnded: finish(translation:velocity:)
      )
    )
  }

  /// The navigation controls stay put while both pages slide under them.
  /// Fade one material over their shared viewport so the edge stays put too.
  private var headerBackdrop: some View {
    Rectangle()
      .fill(.regularMaterial)
      .overlay(Color(uiColor: .systemBackground).opacity(0.65))
      .mask {
        LinearGradient(
          stops: [
            .init(color: .black, location: 0),
            .init(color: .black, location: 0.42),
            .init(color: .clear, location: 1),
          ],
          startPoint: .top,
          endPoint: .bottom
        )
      }
      .frame(height: safeAreaInsets.top)
      .padding(.top, -safeAreaInsets.top)
      // As wide as the bar, past the margins of a reading column.
      .ignoresSafeArea(.container, edges: .horizontal)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  private func update(translation newTranslation: CGFloat) {
    var current = swipe ?? Swipe(origin: selection)
    guard current.origin == selection, current.settlement == nil else { return }
    current.translation = FeedSectionPaging.shownTranslation(
      newTranslation,
      hasPrevious: previous != nil,
      hasNext: next != nil
    )
    swipe = current
  }

  private func finish(translation endTranslation: CGFloat, velocity: CGFloat) {
    guard var current = swipe, current.origin == selection, current.settlement == nil else { return }
    let step = FeedSectionPaging.step(translation: endTranslation, velocity: velocity, width: width)
    let target = step > 0 ? next : (step < 0 ? previous : nil)
    let destination: CGFloat = target == nil ? 0 : (step > 0 ? -width : width)
    let end = Settlement(side: FeedSectionPaging.Side(translation: target == nil ? current.translation : destination))
    current.settlement = end
    swipe = current
    let startedAt = current.startedAt

    withAnimation(.easeOut(duration: 0.25), completionCriteria: .removed) {
      swipe?.translation = destination
    } completion: {
      guard swipe?.settlement?.id == end.id else { return }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        swipe = nil
        if let target { onCommit(target, startedAt) }
      }
    }
  }

}

/// Each section keeps its view identity as it moves from adjacent to selected.
struct FeedSectionPages<Section: Hashable, Page: View>: View {
  let selection: Section
  let incoming: Section?
  let translation: CGFloat
  let incomingOffset: CGFloat
  let width: CGFloat
  let safeAreaInsets: EdgeInsets
  @ViewBuilder let page: (Section, Bool) -> Page

  var body: some View {
    let mounted = [selection] + (incoming.map { [$0] } ?? [])
    ZStack {
      ForEach(mounted, id: \.self) { section in
        let isActive = section == selection
        let offset = isActive ? translation : incomingOffset
        page(section, isActive)
          .background {
            Color(uiColor: .systemBackground).ignoresSafeArea(.container, edges: .vertical)
          }
          .offset(x: offset)
          .blur(radius: FeedSectionPaging.blur(offset: offset, width: width))
          .modifier(SteadyHostLayer(extent: safeAreaInsets))
          .allowsHitTesting(isActive)
          .accessibilityHidden(!isActive)
      }
    }
  }
}

/// An opaque mask as tall as what a feed draws (it goes on under the bars,
/// past the safe-area frame `extent` describes). It changes nothing on screen;
/// it keeps a hosted UIKit list in one layer for a whole swipe. Without it, the
/// blur's start and end move the list into and out of a layer of its own;
/// UIKit gives a list there no safe area for the bars, and the list's layout
/// answers that change by moving its scroll position, so the rows slid on
/// their own as a swipe began and ended.
private struct SteadyHostLayer: ViewModifier {
  let extent: EdgeInsets

  func body(content: Content) -> some View {
    content.mask {
      Rectangle()
        .padding(.top, -extent.top)
        .padding(.bottom, -extent.bottom)
    }
  }
}

/// A sideways pan for the feed, with the app's page-swipe policy
/// (`HorizontalPanPolicy.pageSwipe`). It begins only for a clearly horizontal
/// movement that does not start in the screen's edge strips (those belong to
/// the system), and never over something that scrolls sideways itself, such
/// as a gallery in a post. It never waits on the system's edge gesture: that
/// would hold a swipe until the finger lifts. The feed's vertical scroll waits
/// for it to fail, which it does at the first vertical movement.
struct FeedSectionPanGesture: UIGestureRecognizerRepresentable {
  static let policy = HorizontalPanPolicy.pageSwipe
  /// The strips along the left and right edges left to the system.
  static let systemEdgeWidth: CGFloat = 24

  let isEnabled: Bool
  let onChanged: (CGFloat) -> Void
  let onEnded: (CGFloat, CGFloat) -> Void

  func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
    Coordinator()
  }

  func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
    let recognizer = UIPanGestureRecognizer()
    recognizer.delegate = context.coordinator
    Self.policy.configure(recognizer)
    recognizer.isEnabled = isEnabled
    return recognizer
  }

  func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
    if recognizer.isEnabled != isEnabled {
      FeedSectionPaging.log("enabled=\(isEnabled) state=\(recognizer.state.rawValue)")
    }
    recognizer.isEnabled = isEnabled
  }

  func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
    guard let view = recognizer.view else { return }
    if recognizer.state != .changed {
      FeedSectionPaging.log(
        "pan state=\(recognizer.state.rawValue) x=\(Int(recognizer.translation(in: view).x)) view=\(type(of: view))"
      )
    }
    switch recognizer.state {
    case .began:
      // The pan begins only once the finger has moved far enough to tell it
      // is sideways. Counting from here, the feed starts where it rests
      // instead of jumping by that distance on the first frame.
      recognizer.setTranslation(.zero, in: view)
      onChanged(0)
    case .changed:
      onChanged(recognizer.translation(in: view).x)
    case .ended:
      onEnded(recognizer.translation(in: view).x, recognizer.velocity(in: view).x)
    case .cancelled, .failed:
      onEnded(0, 0)
    default:
      break
    }
  }

  final class Coordinator: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer, let view = pan.view else { return false }
      let startX = pan.location(in: view).x - pan.translation(in: view).x
      let edge = FeedSectionPanGesture.systemEdgeWidth
      let begins = FeedSectionPanGesture.policy.begins(pan)
        && startX > edge
        && startX < view.bounds.width - edge
      let velocity = pan.velocity(in: view)
      FeedSectionPaging.log(
        "shouldBegin=\(begins) vx=\(Int(velocity.x)) vy=\(Int(velocity.y)) startX=\(Int(startX)) width=\(Int(view.bounds.width))"
      )
      return begins
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      var current = touch.view
      while let view = current, view !== recognizer.view {
        if let scrollView = view as? UIScrollView,
          scrollView.isScrollEnabled,
          scrollView.contentSize.width > scrollView.bounds.width + 1
        {
          return false
        }
        current = view.superview
      }
      return true
    }

    func gestureRecognizer(
      _ recognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
      // Only the feed's vertical scroll waits for this swipe.
      guard let scrollView = other.view as? UIScrollView else { return false }
      let waits = other === scrollView.panGestureRecognizer
        && scrollView.contentSize.width <= scrollView.bounds.width + 1
      if waits {
        FeedSectionPaging.log(
          "\(type(of: scrollView)) waits; this pan state=\(recognizer.state.rawValue) enabled=\(recognizer.isEnabled)"
        )
      }
      return waits
    }
  }
}
