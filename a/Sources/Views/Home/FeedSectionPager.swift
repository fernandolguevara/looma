// a

import SwiftUI
import UIKit

/// How a horizontal swipe between feed sections behaves: when it commits,
/// how it resists past the first and last section, and how the selector's
/// labels fade with their distance from the selected one.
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

  /// Keeps the adjacent page exactly one viewport beside the selected page.
  /// At a full-width drag it lands at zero, with neither a gap nor overlap.
  static func incomingOffset(translation: CGFloat, width: CGFloat) -> CGFloat {
    translation > 0 ? translation - width : width + translation
  }

  /// How blurred the selected live feed is once it has left.
  static let maximumBlur: CGFloat = 6

  static func incomingBlur(progress: CGFloat) -> CGFloat {
    maximumBlur * (1 - min(max(progress, 0), 1))
  }

  /// The depth over moving pages: clear in the middle, the screen's edges
  /// fading into the background as the swipe goes (`strength` 0 at rest, 1 at
  /// a full page). It is drawn over the pages rather than masking them, so the
  /// pages keep one steady layer (`SteadyHostLayer`) for the whole swipe.
  static func depthShade(strength: CGFloat) -> LinearGradient {
    let background = Color(uiColor: .systemBackground)
    let edge = background.opacity(Double(min(max(strength * 2.5, 0), 1)))
    return LinearGradient(
      stops: [
        .init(color: edge, location: 0),
        .init(color: background.opacity(0), location: 0.18),
        .init(color: background.opacity(0), location: 0.82),
        .init(color: edge, location: 1),
      ],
      startPoint: .leading,
      endPoint: .trailing
    )
  }

  /// 1 for the selected label, dimmer with each step away.
  static func labelOpacity(distance: CGFloat) -> Double {
    Double(max(0.22, 1 - 0.55 * min(abs(distance), 2)))
  }

  /// The centers of labels of these widths laid out in a row from 0.
  static func centers(widths: [CGFloat], spacing: CGFloat) -> [CGFloat] {
    var x: CGFloat = 0
    return widths.map { width in
      defer { x += width + spacing }
      return x + width / 2
    }
  }

  static func rowWidth(widths: [CGFloat], spacing: CGFloat) -> CGFloat {
    widths.reduce(0, +) + spacing * CGFloat(max(0, widths.count - 1))
  }

  /// The point between two label centers at a fractional position.
  static func center(at position: CGFloat, in centers: [CGFloat]) -> CGFloat {
    guard let first = centers.first else { return 0 }
    let clamped = min(max(position, 0), CGFloat(centers.count - 1))
    let lower = Int(clamped.rounded(.down))
    let upper = min(lower + 1, centers.count - 1)
    let fraction = clamped - CGFloat(lower)
    let lowerCenter = centers.indices.contains(lower) ? centers[lower] : first
    return lowerCenter + (centers[upper] - lowerCenter) * fraction
  }
}

/// How far a sideways swipe between sections has gone: -1 at the previous
/// section, +1 at the next. Only the selector reads it, so the swipe redraws
/// the selector and the moving pages, never the screen around them.
@MainActor
@Observable
final class FeedSectionSwipe {
  var progress: CGFloat = 0
}

/// Centers the selected title and slides its neighbors under a fixed mask.
struct SlidingSectionSelector<Section: Hashable>: View {
  static var width: CGFloat { 150 }
  static var spacing: CGFloat { 20 }

  let sections: [Section]
  let title: (Section) -> String
  let accessibilityTitle: LocalizedStringKey
  let selection: Section
  let swipeProgress: () -> CGFloat
  var minimumLabelHeight: CGFloat? = nil
  var isSectionEnabled: (Section) -> Bool = { _ in true }
  let onSelect: (Section) -> Void

  private var position: CGFloat {
    CGFloat(sections.firstIndex(of: selection) ?? 0) + swipeProgress()
  }

  var body: some View {
    let position = position
    FeedSectionStripLayout(position: position, spacing: Self.spacing) {
      ForEach(Array(sections.enumerated()), id: \.element) { index, section in
        sectionButton(section)
          .opacity(FeedSectionPaging.labelOpacity(distance: CGFloat(index) - position))
      }
    }
    .frame(width: Self.width)
    // The toolbar owns this hit-testing rectangle. Keep every visible button
    // inside it instead of drawing beneath the trailing controls.
    .mask {
      LinearGradient(
        stops: [
          .init(color: .clear, location: 0),
          .init(color: .black, location: 0.24),
          .init(color: .black, location: 0.76),
          .init(color: .clear, location: 1),
        ],
        startPoint: .leading,
        endPoint: .trailing
      )
    }
    .accessibilityRepresentation {
      HStack {
        ForEach(sections, id: \.self) { section in
          sectionButton(section)
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityLabel(accessibilityTitle)
    }
  }

  private func sectionButton(_ section: Section) -> some View {
    Button {
      onSelect(section)
    } label: {
      Text(title(section))
        .font(.headline)
        .lineLimit(1)
        .fixedSize()
        .frame(minHeight: minimumLabelHeight)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(!isSectionEnabled(section))
    .foregroundStyle(.primary)
    .accessibilityAddTraits(section == selection ? .isSelected : [])
  }
}

/// Lays the section names out in a row and slides the row so the point at
/// `position` (a section's index, fractional during a swipe) sits at the
/// center. Sizes are read in the same pass, so there is no first frame out of
/// place, and `position` animates.
struct FeedSectionStripLayout: Layout {
  var position: CGFloat
  var spacing: CGFloat

  var animatableData: CGFloat {
    get { position }
    set { position = newValue }
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    let rowWidth = FeedSectionPaging.rowWidth(widths: sizes.map(\.width), spacing: spacing)
    return CGSize(
      width: proposal.width ?? rowWidth,
      height: sizes.map(\.height).max() ?? 0
    )
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    let centers = FeedSectionPaging.centers(widths: sizes.map(\.width), spacing: spacing)
    let anchor = FeedSectionPaging.center(at: position, in: centers)
    for (index, subview) in subviews.enumerated() {
      subview.place(
        at: CGPoint(x: bounds.midX + centers[index] - anchor, y: bounds.midY),
        anchor: .center,
        proposal: ProposedViewSize(sizes[index])
      )
    }
  }
}

/// Swiping the feed sideways moves to the neighboring section. At the swipe's
/// selected live feed itself moves and blurs with the finger; nothing is
/// rasterized. The incoming section is an inert preview and never opens relay
/// work. Outgoing blur grows and incoming blur clears with the finger. When the
/// swipe commits, `onCommit` switches to the cached presentation for the target.
struct FeedSectionPager<Section: Hashable, Content: View, Preview: View>: View {
  let sections: [Section]
  let selection: Section
  let swipe: FeedSectionSwipe
  let isEnabled: Bool
  let onCommit: (Section) -> Void
  private let content: Content
  private let preview: (Section) -> Preview

  @State private var translation: CGFloat = 0
  @State private var width: CGFloat = 1
  @State private var safeAreaInsets = EdgeInsets()
  /// A swipe is moving the selected live feed and an inert incoming preview.
  @State private var isTransitioning = false
  /// The animation that ends a swipe, if any. One at a time: while it runs,
  /// no new swipe starts, and only its own completion applies.
  @State private var pendingEnd: UUID?

  init(
    sections: [Section],
    selection: Section,
    swipe: FeedSectionSwipe,
    isEnabled: Bool,
    onCommit: @escaping (Section) -> Void,
    @ViewBuilder content: () -> Content,
    @ViewBuilder preview: @escaping (Section) -> Preview
  ) {
    self.sections = sections
    self.selection = selection
    self.swipe = swipe
    self.isEnabled = isEnabled
    self.onCommit = onCommit
    self.content = content()
    self.preview = preview
  }

  private var index: Int { sections.firstIndex(of: selection) ?? 0 }
  private var previous: Section? { index > 0 ? sections[index - 1] : nil }
  private var next: Section? { index + 1 < sections.count ? sections[index + 1] : nil }

  var body: some View {
    let progress = min(abs(translation) / width, 1)
    ZStack {
      content
        .offset(x: isTransitioning ? translation : 0)
        .blur(radius: isTransitioning ? FeedSectionPaging.maximumBlur * progress : 0)
        .modifier(SteadyHostLayer(extent: safeAreaInsets))

      if isTransitioning {
        transitionLayer
        fullScreenShade(strength: progress)
      }
    }
    .onGeometryChange(for: CGFloat.self) { proxy in
      proxy.size.width
    } action: { newWidth in
      width = max(1, newWidth)
    }
    .onGeometryChange(for: EdgeInsets.self) { proxy in
      proxy.safeAreaInsets
    } action: { insets in
      safeAreaInsets = insets
    }
    .onChange(of: selection) { oldValue, newValue in
      FeedSectionPaging.log(
        "selection \(oldValue) -> \(newValue) translation=\(Int(translation)) transitioning=\(isTransitioning)"
      )
    }
    .gesture(
      FeedSectionPanGesture(
        isEnabled: isEnabled && pendingEnd == nil,
        onChanged: update(translation:),
        onEnded: finish(translation:velocity:)
      )
    )
  }

  /// The inert incoming page. The selected live feed is moved directly above.
  private var transitionLayer: some View {
    let progress = min(abs(translation) / width, 1)
    return ZStack(alignment: .top) {
      if translation > 0, let previous {
        incomingPage(previous, progress: progress)
          .offset(x: FeedSectionPaging.incomingOffset(translation: translation, width: width))
      }
      if translation < 0, let next {
        incomingPage(next, progress: progress)
          .offset(x: FeedSectionPaging.incomingOffset(translation: translation, width: width))
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .modifier(SteadyHostLayer(extent: safeAreaInsets))
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  /// The depth shade, as tall as what the feed draws: the feed goes on under
  /// the bars, past this view's safe-area frame.
  private func fullScreenShade(strength: CGFloat) -> some View {
    FeedSectionPaging.depthShade(strength: strength)
      .padding(.top, -safeAreaInsets.top)
      .padding(.bottom, -safeAreaInsets.bottom)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }

  private func incomingPage(_ section: Section, progress: CGFloat) -> some View {
    preview(section)
      .blur(radius: FeedSectionPaging.incomingBlur(progress: progress))
  }

  private func update(translation newTranslation: CGFloat) {
    guard pendingEnd == nil else { return }
    if !isTransitioning {
      isTransitioning = true
      FeedSectionPaging.log("transition starts live-content")
    }
    translation = FeedSectionPaging.shownTranslation(
      newTranslation,
      hasPrevious: previous != nil,
      hasNext: next != nil
    )
    swipe.progress = -translation / width
  }

  private func finish(translation endTranslation: CGFloat, velocity: CGFloat) {
    guard pendingEnd == nil else {
      FeedSectionPaging.log("finish ignored: a swipe is still ending")
      return
    }
    guard isTransitioning else { return }
    let step = FeedSectionPaging.step(translation: endTranslation, velocity: velocity, width: width)
    let target: Section? = step > 0 ? next : (step < 0 ? previous : nil)
    FeedSectionPaging.log(
      "finish translation=\(Int(endTranslation)) velocity=\(Int(velocity)) step=\(step) commits=\(target != nil)"
    )

    let end = UUID()
    pendingEnd = end
    withAnimation(.smooth(duration: 0.25)) {
      if target == nil {
        translation = 0
        swipe.progress = 0
      } else {
        translation = step > 0 ? -width : width
        swipe.progress = CGFloat(step)
      }
    } completion: {
      guard pendingEnd == end else {
        FeedSectionPaging.log("stale swipe completion ignored")
        return
      }
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) {
        translation = 0
        swipe.progress = 0
        isTransitioning = false
        pendingEnd = nil
        if let target {
          onCommit(target)
        }
      }
      FeedSectionPaging.log("swipe ended target=\(target.map { "\($0)" } ?? "none")")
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
