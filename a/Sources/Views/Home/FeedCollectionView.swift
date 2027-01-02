// a

import CoreHaptics
import SwiftData
import SwiftUI
import UIKit

private extension EnvironmentValues {
  @Entry var feedIsShowingPullStatus = false
  @Entry var feedUsesSharedTopEdge = false
}

extension EnvironmentValues {
  @Entry var feedLinkPreviewResize: FeedLinkPreviewResize?
}

/// A link card or the profile's pin pager is already moving its height in
/// SwiftUI. The hosting collection lays out those heights without starting a second resize
/// animation or changing how other rows size outside that transition.
@MainActor
final class FeedLinkPreviewResize {
  private var active = Set<UUID>()
  private let onActivityChange: (Bool) -> Void
  var isActive: Bool { !active.isEmpty }

  init(onActivityChange: @escaping (Bool) -> Void) {
    self.onActivityChange = onActivityChange
  }

  func begin() -> @MainActor () -> Void {
    let token = UUID()
    if active.isEmpty { onActivityChange(true) }
    active.insert(token)
    return {
      if self.active.remove(token) != nil, self.active.isEmpty {
        self.onActivityChange(false)
      }
    }
  }

  func reset() {
    guard isActive else { return }
    active.removeAll()
    onActivityChange(false)
  }
}

/// The first row intersecting the reading area and its position relative to
/// the viewport, independent of estimated heights of the rows above it.
struct FeedReadingPosition: Equatable {
  let rowID: String
  let offsetFromViewportTop: CGFloat
}

/// Puts a point of the header at the top of the reading area, so the rows below
/// it start in view. A short list keeps that place instead of falling back to
/// the start of the header. A new offset under the same `id` means the header
/// changed height: it moves a list still at the old place and no other.
struct FeedHeaderScrollRequest: Equatable {
  let id: Int
  let headerOffset: CGFloat
}

enum FeedScrollDirection {
  case towardStart
  case towardEnd
}

/// Which way a finger is moving the list. It follows the drag and not the
/// scroll offset, which also moves when rows above the viewport are measured.
struct FeedDragDirection {
  static let threshold: CGFloat = 12
  private var turningPoint: CGFloat = 0
  private(set) var direction: FeedScrollDirection?

  mutating func begin() {
    turningPoint = 0
    direction = nil
  }

  /// Returns the direction when it changes. Small movements do not count.
  mutating func update(translation: CGFloat) -> FeedScrollDirection? {
    switch direction {
    case .towardStart: turningPoint = max(turningPoint, translation)
    case .towardEnd: turningPoint = min(turningPoint, translation)
    case nil: break
    }
    let distance = translation - turningPoint
    guard abs(distance) >= Self.threshold else { return nil }
    let newDirection: FeedScrollDirection = distance > 0 ? .towardStart : .towardEnd
    guard newDirection != direction else { return nil }
    direction = newDirection
    turningPoint = translation
    return newDirection
  }
}

/// The feed is a collection view because its rows are tall, self-sizing and
/// keep arriving at both ends. `LazyVStack` places rows from estimated heights
/// and corrects them after drawing, so appending a page while the list is
/// moving shifts what is being read; that forced pages to wait until scrolling
/// stopped. A collection view absorbs each size correction through layout
/// invalidation and inserts rows below the viewport without touching the
/// offset, so pages load ahead of the reader. Rows remain SwiftUI views.
struct FeedCollectionView<
  Header: Equatable,
  Row: Identifiable & Equatable,
  Footer: Equatable,
  HeaderContent: View,
  RowContent: View,
  FooterContent: View
>: UIViewRepresentable where Row.ID == String {
  @Environment(\.feedIsShowingPullStatus) private var isShowingPullStatus
  @Environment(\.feedUsesSharedTopEdge) private var usesSharedTopEdge
  /// Cells are reconfigured only when these values change, so they must carry
  /// everything their content reads.
  let header: Header?
  let rows: [Row]
  let footer: Footer
  /// Each new value scrolls the feed back to its first row.
  let scrollToTopRequest: Int
  /// Each new value scrolls to a point of the header.
  let headerScrollRequest: FeedHeaderScrollRequest?
  /// Which list the rows belong to. Rows under a new identity are another
  /// list, not an update of this one.
  let contentIdentity: AnyHashable?
  /// Where to place a newly opened list, including an inert swipe preview.
  let initialReadingPosition: FeedReadingPosition?
  let animatedInsertionID: String?
  let rowSpacing: CGFloat
  let contentInsets: NSDirectionalEdgeInsets
  let isInteractive: Bool
  let registersAsContentScrollView: Bool
  let headerContent: ((Header) -> HeaderContent)?
  let rowContent: (Row) -> RowContent
  let footerContent: (Footer) -> FooterContent
  let onNearEnd: () -> Void
  let onScrollOffsetChange: (CGFloat) -> Void
  let onScrollDirectionChange: (FeedScrollDirection) -> Void
  let onReadingPositionChange: ((FeedReadingPosition?) -> Void)?
  /// How far the list is pulled past its top, and whether a finger is on it.
  let onPull: (_ distance: CGFloat, _ isTracking: Bool) -> Void
  let onDragEnded: () -> Void
  /// Rows the collection view expects to show soon, so their content can be
  /// prepared off the main thread before their cells are configured.
  let onPrefetchRows: ([Row]) -> Void

  init(
    header: Header?,
    rows: [Row],
    footer: Footer,
    scrollToTopRequest: Int = 0,
    headerScrollRequest: FeedHeaderScrollRequest? = nil,
    contentIdentity: AnyHashable? = nil,
    initialReadingPosition: FeedReadingPosition? = nil,
    animatedInsertionID: String? = nil,
    rowSpacing: CGFloat,
    contentInsets: NSDirectionalEdgeInsets,
    isInteractive: Bool = true,
    registersAsContentScrollView: Bool = true,
    @ViewBuilder headerContent: @escaping (Header) -> HeaderContent,
    @ViewBuilder rowContent: @escaping (Row) -> RowContent,
    @ViewBuilder footerContent: @escaping (Footer) -> FooterContent,
    onNearEnd: @escaping () -> Void,
    onScrollOffsetChange: @escaping (CGFloat) -> Void = { _ in },
    onScrollDirectionChange: @escaping (FeedScrollDirection) -> Void = { _ in },
    onReadingPositionChange: ((FeedReadingPosition?) -> Void)? = nil,
    onPull: @escaping (_ distance: CGFloat, _ isTracking: Bool) -> Void = { _, _ in },
    onDragEnded: @escaping () -> Void = {},
    onPrefetchRows: @escaping ([Row]) -> Void = { _ in }
  ) {
    self.header = header
    self.rows = rows
    self.footer = footer
    self.scrollToTopRequest = scrollToTopRequest
    self.headerScrollRequest = headerScrollRequest
    self.contentIdentity = contentIdentity
    self.initialReadingPosition = initialReadingPosition
    self.animatedInsertionID = animatedInsertionID
    self.rowSpacing = rowSpacing
    self.contentInsets = contentInsets
    self.isInteractive = isInteractive
    self.registersAsContentScrollView = registersAsContentScrollView
    self.headerContent = headerContent
    self.rowContent = rowContent
    self.footerContent = footerContent
    self.onNearEnd = onNearEnd
    self.onScrollOffsetChange = onScrollOffsetChange
    self.onScrollDirectionChange = onScrollDirectionChange
    self.onReadingPositionChange = onReadingPositionChange
    self.onPull = onPull
    self.onDragEnded = onDragEnded
    self.onPrefetchRows = onPrefetchRows
  }

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> UICollectionView {
    let coordinator = context.coordinator
    let layout = ReadingPositionListLayout(
      estimatedRowHeight: 320,
      spacing: rowSpacing,
      contentInsets: contentInsets
    )
    let collectionView = FeedHostingCollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.registersAsContentScrollView = registersAsContentScrollView
    collectionView.topEdgeEffect.isHidden = usesSharedTopEdge
    collectionView.isScrollEnabled = isInteractive
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    // `.scrollDismissesKeyboard(.immediately)`: the first drag puts it away.
    collectionView.keyboardDismissMode = context.environment.scrollDismissesKeyboardMode == .immediately
      ? .onDrag : .interactive
    collectionView.contentInsetAdjustmentBehavior = .always
    collectionView.selfSizingInvalidation = .enabledIncludingConstraints
    collectionView.delegate = coordinator
    collectionView.prefetchDataSource = coordinator
    coordinator.attach(to: collectionView)
    layout.isHoldingOffset = { [weak coordinator] in coordinator?.isAtHeldHeaderOffset ?? false }
    collectionView.onLayout = { [weak coordinator] in
      coordinator?.placeOpeningReadingPosition()
      coordinator?.updateHeldHeaderOffset()
    }
    return collectionView
  }

  func updateUIView(_ collectionView: UICollectionView, context: Context) {
    context.coordinator.performUIViewUpdate {
      context.coordinator.parent = self
      collectionView.topEdgeEffect.isHidden = usesSharedTopEdge
      if collectionView.isScrollEnabled != isInteractive {
        collectionView.isScrollEnabled = isInteractive
      }
      if let hostingCollectionView = collectionView as? FeedHostingCollectionView {
        hostingCollectionView.registersAsContentScrollView = registersAsContentScrollView
        hostingCollectionView.syncContentScrollViewRegistration()
      }
      context.coordinator.apply(
        header: header,
        rows: rows,
        footer: footer,
        scrollToTopRequest: scrollToTopRequest,
        contentIdentity: contentIdentity
      )
    }
  }

  static func dismantleUIView(_ collectionView: UICollectionView, coordinator: Coordinator) {
    if let hostingCollectionView = collectionView as? FeedHostingCollectionView {
      hostingCollectionView.unregisterFromContentScrollView()
    }
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    enum Item: Hashable {
      case header
      case row(String)
      case footer
    }

    private static var nearEndScreens: CGFloat { 2 }

    var parent: FeedCollectionView {
      didSet {
        // A drag can outlast the visible refresh. Release its top limit as
        // soon as the status is gone, even if UIKit has not ended the drag.
        if !parent.isShowingPullStatus { minimumOffsetWhileShowingPullStatus = nil }
      }
    }

    private weak var collectionView: UICollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>?
    private var header: Header?
    private var rowsByID: [String: Row] = [:]
    private var orderedIDs: [String] = []
    private var footer: Footer?
    private var hasApplied = false
    private var scrollToTopRequest: Int?
    private var contentIdentity: AnyHashable?
    private var headerScrollRequest: FeedHeaderScrollRequest?
    /// The point of the header a short list is kept at, with bottom inset
    /// standing in for the rows it does not have.
    private var heldHeaderOffset: CGFloat?
    private var dragDirection = FeedDragDirection()
    private var isScrollingToTop = false
    private var reportedScrollOffset: CGFloat?
    private var nearEndReportedRowCount: Int?
    private var reportedPull: (distance: CGFloat, isTracking: Bool)?
    private var minimumOffsetWhileShowingPullStatus: CGFloat?
    private var isApplyingUpdate = false
    private var isUpdatingUIView = false
    private var hasDeferredReport = false
    private var pendingApply: PendingApply?
    private var openingReadingPosition: FeedReadingPosition?

    private struct PendingApply {
      let header: Header?
      let rows: [Row]
      let footer: Footer
      let scrollToTopRequest: Int
      let contentIdentity: AnyHashable?
    }

    func performUIViewUpdate(_ updates: () -> Void) {
      isUpdatingUIView = true
      defer { isUpdatingUIView = false }
      updates()
    }

    init(parent: FeedCollectionView) {
      self.parent = parent
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
      guard parent.isInteractive else { return }
      let rows = indexPaths.compactMap { indexPath -> Row? in
        guard case .row(let id) = dataSource?.itemIdentifier(for: indexPath) else { return nil }
        return rowsByID[id]
      }
      guard !rows.isEmpty else { return }
      parent.onPrefetchRows(rows)
    }

    func attach(to collectionView: UICollectionView) {
      self.collectionView = collectionView

      let headerRegistration = UICollectionView.CellRegistration<FeedCell, Header?> {
        [unowned self] cell, _, header in
        cell.contentConfiguration = UIHostingConfiguration {
          if let header, let headerContent = parent.headerContent {
            headerContent(header)
          }
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      let rowRegistration = UICollectionView.CellRegistration<FeedCell, Row?> {
        [unowned self] cell, _, row in
        cell.representedRowID = row?.id
        let linkPreviewResize = cell.linkPreviewResize
        // Cells are reused across posts; the identity keeps per-post state
        // (expansion, blur, pending reactions) from leaking into the next row.
        cell.contentConfiguration = UIHostingConfiguration {
          if let row {
            // A row changing height grows or shrinks at the bottom; centred,
            // the default, its content would drift while the cell catches up.
            // The zero minimum lets it accept a cell that is still too short.
            parent.rowContent(row).id(row.id)
              .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
              .environment(\.feedLinkPreviewResize, linkPreviewResize)
          }
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      let footerRegistration = UICollectionView.CellRegistration<FeedCell, Footer?> {
        [unowned self] cell, _, footer in
        cell.contentConfiguration = UIHostingConfiguration {
          if let footer {
            parent.footerContent(footer)
          }
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) {
        [unowned self] collectionView, indexPath, item in
        switch item {
        case .header:
          return collectionView.dequeueConfiguredReusableCell(
            using: headerRegistration,
            for: indexPath,
            item: header
          )
        case .row(let id):
          return collectionView.dequeueConfiguredReusableCell(
            using: rowRegistration,
            for: indexPath,
            item: rowsByID[id]
          )
        case .footer:
          return collectionView.dequeueConfiguredReusableCell(
            using: footerRegistration,
            for: indexPath,
            item: footer
          )
        }
      }
    }

    func apply(
      header: Header?,
      rows: [Row],
      footer: Footer,
      scrollToTopRequest: Int,
      contentIdentity: AnyHashable?
    ) {
      guard let collectionView, let dataSource else { return }

      let isNewList = hasApplied && contentIdentity != self.contentIdentity
      let isOpeningList = !hasApplied || isNewList
      let isScrollToTop = parent.isInteractive && hasApplied && self.scrollToTopRequest != scrollToTopRequest
      if hasApplied,
        !isNewList,
        !isScrollToTop,
        collectionView.window != nil,
        isOverscrollMoving(in: collectionView)
      {
        pendingApply = PendingApply(
          header: header,
          rows: rows,
          footer: footer,
          scrollToTopRequest: scrollToTopRequest,
          contentIdentity: contentIdentity
        )
        return
      }
      pendingApply = nil

      isApplyingUpdate = true
      defer { isApplyingUpdate = false }

      self.contentIdentity = contentIdentity

      let newIDs = rows.map(\.id)
      let newRowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
      let positionToOpen = parent.initialReadingPosition.flatMap {
        !isScrollToTop && newRowsByID[$0.rowID] != nil ? $0 : nil
      }
      if isOpeningList {
        openingReadingPosition = nil
        nearEndReportedRowCount = nil
        reportedScrollOffset = nil
      } else if isScrollToTop {
        openingReadingPosition = nil
      }
      let reconfiguredIDs = newIDs.filter { id in
        guard let previous = rowsByID[id] else { return false }
        return previous != newRowsByID[id]
      }
      let headerChanged = self.header != header
      let footerChanged = self.footer != footer
      let structureChanged = !hasApplied || newIDs != orderedIDs
        || (self.header == nil) != (header == nil)

      if structureChanged || !reconfiguredIDs.isEmpty || headerChanged || footerChanged {
        // Rows inserted above the reading position (a refresh while scrolled
        // down) leave the rows being read where they are.
        // Another list's rows have no place in this one's reading position.
        // A section still at its start shows the newer rows instead.
        let heldOffset = !isNewList && isAtHeldHeaderOffset ? heldHeaderOffset : nil
        let anchor = structureChanged && !isNewList && !isAtTop && heldOffset == nil
          ? visibleAnchor(surviving: newRowsByID) : nil
        let animateInsertion = !isNewList && isAtTop && !UIAccessibility.isReduceMotionEnabled
          && parent.animatedInsertionID.map { id in
            rowsByID[id] == nil && newRowsByID[id] != nil && newIDs.filter { $0 != id } == orderedIDs
          } == true
        hasApplied = true
        self.header = header
        rowsByID = newRowsByID
        orderedIDs = newIDs
        self.footer = footer
        if footerChanged {
          nearEndReportedRowCount = nil
        }

        if isNewList, positionToOpen == nil {
          showFirstRow()
        }

        var snapshot: NSDiffableDataSourceSnapshot<Int, Item>
        if structureChanged {
          snapshot = NSDiffableDataSourceSnapshot()
          snapshot.appendSections([0])
          snapshot.appendItems((header == nil ? [] : [.header]) + newIDs.map(Item.row) + [.footer])
        } else {
          snapshot = dataSource.snapshot()
        }
        let reconfigured = reconfiguredIDs.map(Item.row)
          + (headerChanged ? [.header] : [])
          + (footerChanged ? [.footer] : [])
        let existing = reconfigured.filter { snapshot.indexOfItem($0) != nil }
        if !existing.isEmpty {
          snapshot.reconfigureItems(existing)
        }
        dataSource.apply(snapshot, animatingDifferences: animateInsertion)

        if let anchor {
          restore(anchor)
        } else if let heldOffset, !isAt(headerOffset: heldOffset) {
          // The list got shorter than its place, before the inset made up for it.
          scroll(toHeaderOffset: heldOffset)
        }
      }

      if isOpeningList {
        // Install after the snapshot so a layout pass inside apply cannot
        // consume the anchor against the outgoing section's rows.
        openingReadingPosition = positionToOpen
        if openingReadingPosition != nil {
          isScrollingToTop = false
          placeOpeningReadingPosition()
        } else if isNewList {
          showFirstRow()
        }
        if collectionView.window != nil, collectionView.bounds.width > 0 {
          collectionView.setNeedsLayout()
        }
      }

      if isScrollToTop {
        isScrollingToTop = true
        scrollTowardTop()
      }
      self.scrollToTopRequest = scrollToTopRequest

      if let request = parent.headerScrollRequest, request != headerScrollRequest {
        let isNewRequest = request.id != headerScrollRequest?.id
        headerScrollRequest = request
        // The layout may already have moved the offset by the header's growth.
        if isNewRequest || isAtHeldHeaderOffset || isAt(headerOffset: request.headerOffset) {
          scroll(toHeaderOffset: request.headerOffset)
        }
      }

      reportScrollState()
    }

    // MARK: Anchoring

    func placeOpeningReadingPosition() {
      guard let position = openingReadingPosition, let collectionView,
        collectionView.window != nil,
        collectionView.bounds.width > 0, collectionView.bounds.height > 0
      else { return }
      // Clear first because forcing layout may call this hook again.
      openingReadingPosition = nil
      UIView.performWithoutAnimation {
        restore(position, stopsScrolling: true)
        collectionView.layoutIfNeeded()
        // The first placement materializes the saved row. Use its measured
        // geometry before UIKit draws, since the rows above may be estimates.
        restore(position)
      }
      scheduleScrollStateReport()
    }

    private func scroll(toHeaderOffset headerOffset: CGFloat) {
      guard let collectionView else { return }
      isScrollingToTop = false
      nearEndReportedRowCount = nil
      heldHeaderOffset = headerOffset
      UIView.performWithoutAnimation {
        collectionView.layoutIfNeeded()
        updateHeldHeaderOffset()
        collectionView.setContentOffset(
          CGPoint(
            x: collectionView.contentOffset.x,
            y: headerOffset - collectionView.adjustedContentInset.top
          ),
          animated: false
        )
      }
    }

    /// Sizes the inset as rows arrive or leave, and drops it once the reader
    /// scrolls back to where the list reaches without it.
    func updateHeldHeaderOffset() {
      guard let headerOffset = heldHeaderOffset, let collectionView,
        collectionView.bounds.height > 0
      else { return }
      let top = -collectionView.adjustedContentInset.top
      let ownBottomInset = collectionView.adjustedContentInset.bottom - collectionView.contentInset.bottom
      let naturalMaximumY = max(
        top, collectionView.contentSize.height + ownBottomInset - collectionView.bounds.height
      )
      let heldY = headerOffset + top
      let isMoving = collectionView.isDragging || collectionView.isDecelerating
      if isMoving, collectionView.contentOffset.y <= min(naturalMaximumY, heldY - 1) {
        heldHeaderOffset = nil
        collectionView.contentInset.bottom = 0
        return
      }
      let inset = max(
        0, heldY + collectionView.bounds.height - collectionView.contentSize.height - ownBottomInset
      )
      if abs(collectionView.contentInset.bottom - inset) > 0.5 {
        collectionView.contentInset.bottom = inset
      }
    }

    var isAtHeldHeaderOffset: Bool {
      heldHeaderOffset.map(isAt(headerOffset:)) ?? false
    }

    private func isAt(headerOffset: CGFloat) -> Bool {
      guard let collectionView else { return false }
      let offset = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      return abs(offset - headerOffset) <= 1
    }

    private var isAtTop: Bool {
      guard let collectionView else { return true }
      return collectionView.contentOffset.y + collectionView.adjustedContentInset.top <= 1
    }

    private func visibleAnchor(surviving rows: [String: Row]) -> FeedReadingPosition? {
      guard let collectionView, let dataSource else { return nil }
      let viewportTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      for indexPath in collectionView.indexPathsForVisibleItems.sorted() {
        guard let item = dataSource.itemIdentifier(for: indexPath),
          case .row(let id) = item, rows[id] != nil,
          let attributes = collectionView.layoutAttributesForItem(at: indexPath),
          attributes.frame.maxY > viewportTop
        else {
          continue
        }
        return FeedReadingPosition(rowID: id, offsetFromViewportTop: attributes.frame.minY - viewportTop)
      }
      return nil
    }

    private func restore(_ anchor: FeedReadingPosition, stopsScrolling: Bool = false) {
      guard let collectionView, let dataSource,
        let indexPath = dataSource.indexPath(for: .row(anchor.rowID))
      else {
        return
      }
      collectionView.layoutIfNeeded()
      guard let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { return }
      let minimumY = -collectionView.adjustedContentInset.top
      let maximumY = max(
        collectionView.contentSize.height + collectionView.adjustedContentInset.bottom
          - collectionView.bounds.height,
        minimumY
      )
      let targetY = attributes.frame.minY - anchor.offsetFromViewportTop
        - collectionView.adjustedContentInset.top
      let offsetY = min(max(targetY, minimumY), maximumY)
      if stopsScrolling {
        collectionView.setContentOffset(CGPoint(x: collectionView.contentOffset.x, y: offsetY), animated: false)
      } else {
        collectionView.contentOffset.y = offsetY
      }
    }

    /// Shows the first row at once, ending any scroll still moving.
    private func showFirstRow() {
      guard let collectionView else { return }
      isScrollingToTop = false
      collectionView.setContentOffset(
        CGPoint(x: collectionView.contentOffset.x, y: -collectionView.adjustedContentInset.top),
        animated: false
      )
    }

    /// Rows above the viewport size themselves as the animation reveals them,
    /// and the layout moves the offset to absorb each correction, so one
    /// animation can stop short of the top; each further hop is shorter.
    private func scrollTowardTop() {
      guard let collectionView else { return }
      guard !isAtTop else {
        isScrollingToTop = false
        return
      }
      collectionView.setContentOffset(
        CGPoint(x: collectionView.contentOffset.x, y: -collectionView.adjustedContentInset.top),
        animated: true
      )
    }

    // MARK: UIScrollViewDelegate

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      if isScrollingToTop {
        scrollTowardTop()
      }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      dragDirection.begin()
      isScrollingToTop = false
      // Let the first pull settle naturally. A new drag while its status is
      // visible can scroll through posts without stretching the top again.
      minimumOffsetWhileShowingPullStatus = parent.isShowingPullStatus
        ? min(scrollView.contentOffset.y, -scrollView.adjustedContentInset.top)
        : nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      if let minimum = minimumOffsetWhileShowingPullStatus {
        let top = -scrollView.adjustedContentInset.top
        let limit = min(top, max(minimum, scrollView.contentOffset.y))
        minimumOffsetWhileShowingPullStatus = limit
        if scrollView.contentOffset.y < limit {
          scrollView.contentOffset.y = limit
        }
      }
      if parent.isInteractive, scrollView.isTracking,
        let direction = dragDirection.update(
          translation: scrollView.panGestureRecognizer.translation(in: scrollView.superview).y
        )
      {
        parent.onScrollDirectionChange(direction)
      }
      let canRunSynchronously = !isApplyingUpdate && !isUpdatingUIView
        && (scrollView as? FeedHostingCollectionView)?.isLayingOut != true
        && scrollView.window != nil
        && (scrollView.isDragging || scrollView.isDecelerating)
      if canRunSynchronously {
        hasDeferredReport = false
        reportScrollState()
        flushPendingApplyIfSettled()
      } else {
        scheduleScrollStateReport()
      }
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      if let minimum = minimumOffsetWhileShowingPullStatus {
        targetContentOffset.pointee.y = max(targetContentOffset.pointee.y, minimum)
        reportScrollState()
        return
      }
      reportScrollState(isEndingDrag: true)
      parent.onDragEnded()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate {
        minimumOffsetWhileShowingPullStatus = nil
        flushPendingApplyIfSettled(ignoringScrollState: true)
      }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      minimumOffsetWhileShowingPullStatus = nil
      flushPendingApplyIfSettled(ignoringScrollState: true)
    }

    private func isOverscrollMoving(in scrollView: UIScrollView) -> Bool {
      (scrollView.isDragging || scrollView.isDecelerating)
        && scrollView.contentOffset.y < -scrollView.adjustedContentInset.top - 1
    }

    private func flushPendingApplyIfSettled(ignoringScrollState: Bool = false) {
      guard let collectionView, let pending = pendingApply else { return }
      guard ignoringScrollState || !isOverscrollMoving(in: collectionView) else { return }
      pendingApply = nil
      apply(
        header: pending.header,
        rows: pending.rows,
        footer: pending.footer,
        scrollToTopRequest: pending.scrollToTopRequest,
        contentIdentity: pending.contentIdentity
      )
    }

    private func scheduleScrollStateReport() {
      // UIKit also calls didScroll when SwiftUI is placing the hosted view.
      // Coalesce these notifications outside the current view update.
      guard !hasDeferredReport else { return }
      hasDeferredReport = true
      Task { @MainActor [weak self] in
        guard let self, self.hasDeferredReport else { return }
        self.hasDeferredReport = false
        self.reportScrollState()
        self.flushPendingApplyIfSettled()
      }
    }

    private func reportScrollState(isEndingDrag: Bool = false) {
      guard parent.isInteractive else { return }
      guard !isApplyingUpdate else {
        scheduleScrollStateReport()
        return
      }

      guard let collectionView, collectionView.bounds.height > 0, openingReadingPosition == nil else { return }

      let offset = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      if offset != reportedScrollOffset {
        reportedScrollOffset = offset
        parent.onScrollOffsetChange(offset)
      }
      if let onReadingPositionChange = parent.onReadingPositionChange {
        onReadingPositionChange(isAtTop ? nil : visibleAnchor(surviving: rowsByID))
      }

      let isTrackingPull = minimumOffsetWhileShowingPullStatus == nil
        && (isEndingDrag || collectionView.isTracking)
      let pull = (distance: max(0, -offset), isTracking: isTrackingPull)
      if reportedPull?.distance != pull.distance || reportedPull?.isTracking != pull.isTracking {
        reportedPull = pull
        parent.onPull(pull.distance, pull.isTracking)
      }

      let remaining = collectionView.contentSize.height + collectionView.adjustedContentInset.bottom
        - (collectionView.contentOffset.y + collectionView.bounds.height)
      if !orderedIDs.isEmpty,
        remaining < collectionView.bounds.height * Self.nearEndScreens,
        nearEndReportedRowCount != orderedIDs.count
      {
        nearEndReportedRowCount = orderedIDs.count
        parent.onNearEnd()
      }
    }
  }
}

extension FeedCollectionView where Header == Never, HeaderContent == EmptyView {
  init(
    rows: [Row],
    footer: Footer,
    scrollToTopRequest: Int = 0,
    contentIdentity: AnyHashable? = nil,
    initialReadingPosition: FeedReadingPosition? = nil,
    animatedInsertionID: String? = nil,
    rowSpacing: CGFloat,
    contentInsets: NSDirectionalEdgeInsets,
    isInteractive: Bool = true,
    registersAsContentScrollView: Bool = true,
    @ViewBuilder rowContent: @escaping (Row) -> RowContent,
    @ViewBuilder footerContent: @escaping (Footer) -> FooterContent,
    onNearEnd: @escaping () -> Void,
    onScrollOffsetChange: @escaping (CGFloat) -> Void = { _ in },
    onReadingPositionChange: ((FeedReadingPosition?) -> Void)? = nil,
    onPull: @escaping (_ distance: CGFloat, _ isTracking: Bool) -> Void = { _, _ in },
    onDragEnded: @escaping () -> Void = {},
    onPrefetchRows: @escaping ([Row]) -> Void = { _ in }
  ) {
    self.header = nil
    self.rows = rows
    self.footer = footer
    self.scrollToTopRequest = scrollToTopRequest
    self.headerScrollRequest = nil
    self.contentIdentity = contentIdentity
    self.initialReadingPosition = initialReadingPosition
    self.animatedInsertionID = animatedInsertionID
    self.rowSpacing = rowSpacing
    self.contentInsets = contentInsets
    self.isInteractive = isInteractive
    self.registersAsContentScrollView = registersAsContentScrollView
    self.headerContent = nil
    self.rowContent = rowContent
    self.footerContent = footerContent
    self.onNearEnd = onNearEnd
    self.onScrollOffsetChange = onScrollOffsetChange
    self.onScrollDirectionChange = { _ in }
    self.onReadingPositionChange = onReadingPositionChange
    self.onPull = onPull
    self.onDragEnded = onDragEnded
    self.onPrefetchRows = onPrefetchRows
  }
}

/// The branded pull-to-refresh of a `FeedCollectionView`: the logo draws in as
/// the list is pulled, arms past the trigger distance while a finger is down,
/// and repeats the launch snake pass while the released refresh is in flight.
@MainActor
final class FeedPullRefresh: ObservableObject {
  enum Action: Equatable {
    case nextPost
    case refresh
  }

  static let triggerDistance: CGFloat = 72
  static let nextPostTriggerDistance: CGFloat = 30
  static let indicatorMinimumHeight: CGFloat = 44
  private static let logoRevealDistance: CGFloat = 44

  @Published private(set) var progress: CGFloat = 0
  @Published private(set) var scale: CGFloat = 1
  @Published private(set) var armedAction: Action?
  @Published private var hasNextPostStage = false
  @Published private var hasFullRefreshStage = true
  @Published private(set) var isRefreshing = false
  @Published private(set) var isRevealingRefresh = false
  @Published private(set) var pullDistance: CGFloat = 0
  private var refreshTask: Task<Void, Never>?
  private var didFinishRefreshAction = false
  private let pullHaptics = CHHapticEngine.capabilitiesForHardware().supportsHaptics
    ? FeedPullHaptics() : nil
  private var hapticState = FeedPullHapticState()

  var showsNextPostHint: Bool {
    hasNextPostStage && progress > 0 && (!hasFullRefreshStage || progress < logoStartProgress)
  }

  var logoDrawProgress: CGFloat {
    max(0, (progress - logoStartProgress) / (1 - logoStartProgress))
  }

  var showsRefreshHint: Bool {
    hasFullRefreshStage && hasNextPostStage && armedAction != nil && logoDrawProgress >= 0.5
  }

  var refreshHintOpacity: Double {
    showsRefreshHint ? Double((logoDrawProgress - 0.5) * 2) : 0
  }

  private var logoStartProgress: CGFloat {
    hasNextPostStage ? Self.logoRevealDistance / Self.triggerDistance : 0
  }

  func updatePull(distance: CGFloat, isTracking: Bool) {
    updatePull(distance: distance, isTracking: isTracking, offersNextPost: false)
  }

  func updatePull(
    distance: CGFloat, isTracking: Bool, offersNextPost: Bool, offersFullRefresh: Bool = true
  ) {
    recordPullDistance(distance)
    guard !isRefreshing, refreshTask == nil else { return }

    let step = Int(min(distance / Self.triggerDistance, 1) * 100)
    let progress = CGFloat(step) / 100
    if self.progress != progress {
      if progress > 0, scale == 0 {
        scale = 1
      }
      self.progress = progress
    }
    if hasNextPostStage != offersNextPost {
      hasNextPostStage = offersNextPost
    }
    if hasFullRefreshStage != offersFullRefresh {
      hasFullRefreshStage = offersFullRefresh
    }

    if !isTracking || !offersNextPost { endPullHaptics() }
    guard isTracking else { return }
    let action: Action?
    if offersFullRefresh && distance >= Self.triggerDistance {
      action = .refresh
    } else if offersNextPost && distance >= Self.nextPostTriggerDistance {
      action = .nextPost
    } else {
      action = nil
    }
    if armedAction != action { armedAction = action }
    if offersNextPost, let pullHaptics {
      let hapticDistance = offersFullRefresh ? distance : min(distance, Self.nextPostTriggerDistance)
      let feedback = hapticState.update(distance: hapticDistance, action: action)
      pullHaptics.setIntensity(feedback.intensity)
      if let tick = feedback.tick { pullHaptics.playTick(tick) }
    }
  }

  func recordPullDistance(_ distance: CGFloat) {
    if pullDistance != distance { pullDistance = distance }
  }

  func clearGesturePreview() {
    endPullHaptics()
    progress = 0
    armedAction = nil
    hasNextPostStage = false
  }

  func dragEnded() -> Action? {
    endPullHaptics()
    defer { armedAction = nil }
    return armedAction
  }

  func endPullHaptics() {
    hapticState = FeedPullHapticState()
    pullHaptics?.setIntensity(0)
  }

  func refresh(
    revealingHeader: Bool = false,
    _ action: @escaping @MainActor () async -> Void
  ) {
    guard !isRefreshing, refreshTask == nil else { return }

    endPullHaptics()
    didFinishRefreshAction = false
    var triggerTransaction = Transaction(animation: nil)
    triggerTransaction.disablesAnimations = true
    withTransaction(triggerTransaction) {
      armedAction = nil
      hasNextPostStage = false
      scale = 1
      isRevealingRefresh = revealingHeader
      progress = revealingHeader ? 0 : 1
      isRefreshing = true
    }

    if !revealingHeader {
      scale = 1
    } else {
      withAnimation(.easeInOut(duration: 0.28), completionCriteria: .logicallyComplete) {
        progress = 1
        scale = 1
      } completion: {
        self.isRevealingRefresh = false
        if self.didFinishRefreshAction {
          self.finishRefresh()
        }
      }
    }

    refreshTask = Task { @MainActor in
      await action()
      guard !Task.isCancelled else { return }
      self.finishPresentation()
      self.refreshTask = nil
    }
  }

  /// The visible refresh can finish while its request fills in slower sources.
  func finishPresentation() {
    guard isRefreshing else { return }
    if isRevealingRefresh {
      didFinishRefreshAction = true
    } else {
      finishRefresh()
    }
  }

  private func finishRefresh() {
    didFinishRefreshAction = false
    withAnimation(.easeOut(duration: 0.18)) {
      progress = 0
      scale = 0
      isRefreshing = false
    }
  }

  func reset() {
    clearGesturePreview()
    refreshTask?.cancel()
    refreshTask = nil
    scale = 1
    isRefreshing = false
    isRevealingRefresh = false
    pullDistance = 0
    didFinishRefreshAction = false
  }
}

/// Two soft ramps with one detent per stage while the finger is down.
struct FeedPullHapticState {
  private var furthestAction: FeedPullRefresh.Action?

  @MainActor
  mutating func update(distance: CGFloat, action: FeedPullRefresh.Action?)
    -> (intensity: Float, tick: FeedPullRefresh.Action?)
  {
    if action == .refresh, furthestAction != .refresh {
      furthestAction = .refresh
      return (0, .refresh)
    }
    if action == .nextPost, furthestAction == nil {
      furthestAction = .nextPost
      return (0, .nextPost)
    }
    if furthestAction == .refresh { return (0, nil) }

    let nextPostDistance = FeedPullRefresh.nextPostTriggerDistance
    if distance >= nextPostDistance {
      let fraction = (distance - nextPostDistance) / (FeedPullRefresh.triggerDistance - nextPostDistance)
      return (Float(fraction) * 0.34, nil)
    }
    if furthestAction == nil {
      let startDistance: CGFloat = 6
      let fraction = max(0, (distance - startDistance) / (nextPostDistance - startDistance))
      return (Float(fraction) * 0.24, nil)
    }
    return (0, nil)
  }
}

/// SwiftUI's sensory feedback handles discrete effects. Core Haptics lets the
/// native motor follow the changing distance of the existing scroll gesture.
/// The scroll callback plays the detents immediately even on a pull that
/// crosses a threshold before the continuous engine finishes starting.
@MainActor
private final class FeedPullHaptics {
  private var engine: CHHapticEngine?
  private var player: (any CHHapticAdvancedPatternPlayer)?
  private var isStarting = false
  private var isRunning = false
  private var intensity: Float = 0
  private let nextPostTick = UIImpactFeedbackGenerator(style: .soft)
  private let refreshTick = UIImpactFeedbackGenerator(style: .rigid)

  func setIntensity(_ value: Float) {
    let intensity = (value * 100).rounded() / 100
    guard self.intensity != intensity else { return }
    self.intensity = intensity
    if intensity == 0 {
      try? player?.stop(atTime: CHHapticTimeImmediate)
      player = nil
      return
    }
    if isRunning {
      updatePlayer()
    } else if !isStarting {
      startEngine()
    }
  }

  func playTick(_ action: FeedPullRefresh.Action) {
    switch action {
    case .nextPost: nextPostTick.impactOccurred(intensity: 0.65)
    case .refresh: refreshTick.impactOccurred(intensity: 0.85)
    }
  }

  private func startEngine() {
    if engine == nil, let engine = try? CHHapticEngine() {
      engine.playsHapticsOnly = true
      engine.isAutoShutdownEnabled = true
      engine.stoppedHandler = { [weak self] _ in
        Task { @MainActor in self?.clearPlayer() }
      }
      engine.resetHandler = { [weak self] in
        Task { @MainActor in self?.clearPlayer() }
      }
      self.engine = engine
    }
    guard let engine else { return }
    isStarting = true
    engine.start { [weak self] error in
      let started = error == nil
      Task { @MainActor in
        guard let self else { return }
        self.isStarting = false
        self.isRunning = started
        if started && self.intensity > 0 { self.updatePlayer() }
      }
    }
  }

  private func updatePlayer() {
    guard let engine else { return }
    let level = CHHapticDynamicParameter(parameterID: .hapticIntensityControl, value: intensity, relativeTime: 0)
    do {
      if let player {
        try player.sendParameters([level], atTime: CHHapticTimeImmediate)
      } else {
        let continuous = CHHapticEvent(
          eventType: .hapticContinuous,
          parameters: [
            CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
            CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.15),
          ],
          relativeTime: 0,
          duration: 30
        )
        let pattern = try CHHapticPattern(events: [continuous], parameters: [level])
        let player = try engine.makeAdvancedPlayer(with: pattern)
        try player.start(atTime: CHHapticTimeImmediate)
        self.player = player
      }
    } catch {
      try? player?.stop(atTime: CHHapticTimeImmediate)
      clearPlayer()
    }
  }

  private func clearPlayer() {
    player = nil
    isRunning = false
  }
}

struct FeedPullStatusLabel: View {
  let message: Text
  var isShimmering = true

  var body: some View {
    message
      .font(.subheadline)
      .foregroundStyle(.secondary)
      .monospacedDigit()
      .lineLimit(1)
      .contentTransition(.identity)
      .transaction { $0.animation = nil }
      .skeletonShimmer(isActive: isShimmering)
      .frame(maxWidth: .infinity)
  }
}

struct FeedRefreshIndicator: View {
  static let logoSize: CGFloat = 28
  static let statusSpacing: CGFloat = 4

  @ObservedObject var pullRefresh: FeedPullRefresh
  var refreshStatus: Text? = nil
  @ScaledMetric(relativeTo: .subheadline) private var statusLineHeight: CGFloat = 24

  private var isVisible: Bool {
    pullRefresh.progress > 0 && pullRefresh.scale > 0.01
  }

  private var statusLine: Text? {
    if pullRefresh.isRefreshing { return refreshStatus }
    guard refreshStatus != nil, pullRefresh.showsRefreshHint else { return nil }
    return pullRefresh.armedAction == .refresh
      ? Text("Release to refresh")
      : Text("Keep pulling to refresh")
  }

  private var statusLineOpacity: Double {
    if pullRefresh.isRefreshing { return 1 }
    guard statusLine != nil else { return 0 }
    return pullRefresh.refreshHintOpacity
  }

  private var nextPostHintOpacity: Double {
    guard pullRefresh.showsNextPostHint else { return 0 }
    return min(pullRefresh.progress * FeedPullRefresh.triggerDistance / FeedPullRefresh.nextPostTriggerDistance, 1)
  }

  var body: some View {
    let currentStatus = statusLine
    ZStack {
      Text("Load Next Post")
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(pullRefresh.armedAction == .nextPost ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .opacity(nextPostHintOpacity)
        .accessibilityHidden(!pullRefresh.showsNextPostHint)
        .accessibilityValue(pullRefresh.armedAction == .nextPost ? "Release to load" : "")

      VStack(spacing: Self.statusSpacing) {
        ZStack {
          ALogoView(drawProgress: pullRefresh.logoDrawProgress)
            .opacity(pullRefresh.isRefreshing && !pullRefresh.isRevealingRefresh ? 0 : 1)

          if pullRefresh.isRefreshing && !pullRefresh.isRevealingRefresh {
            ALogoSnakeLoader(startsFullyDrawn: true)
          }
        }
        .frame(width: Self.logoSize, height: Self.logoSize)
        .scaleEffect(pullRefresh.scale)
        .accessibilityLabel(pullRefresh.isRefreshing ? "Refreshing" : "Pull to refresh")
        .accessibilityValue(pullRefresh.armedAction == .refresh ? "Release to refresh" : "")
        .accessibilityHidden(currentStatus != nil || pullRefresh.showsNextPostHint)

        // Reserve the status line's height even while invisible so fading
        // hints in or switching to a shimmering job state never shifts the logo.
        if refreshStatus != nil {
          FeedPullStatusLabel(
            message: currentStatus ?? Text(verbatim: " "),
            isShimmering: pullRefresh.isRefreshing
          )
          .frame(height: statusLineHeight)
          .padding(.horizontal)
          .opacity(statusLineOpacity)
          .accessibilityHidden(currentStatus == nil || pullRefresh.showsNextPostHint)
        }
      }
      .opacity(pullRefresh.showsNextPostHint ? 0 : 1)
    }
    .opacity(isVisible ? 1 : 0)
    .animation(.easeInOut(duration: 0.18), value: isVisible)
    .allowsHitTesting(false)
    .accessibilityHidden(!isVisible)
  }
}

struct FeedRefreshContainer<Content: View>: View {
  @ObservedObject var pullRefresh: FeedPullRefresh
  @ScaledMetric(relativeTo: .subheadline) private var statusLineHeight: CGFloat = 24
  private let isActive: Bool
  private let refreshStatus: Text?
  private let nextPostStatus: Text?
  private let content: Content

  init(
    pullRefresh: FeedPullRefresh,
    isActive: Bool = true,
    refreshStatus: Text? = nil,
    nextPostStatus: Text? = nil,
    @ViewBuilder content: () -> Content
  ) {
    self.pullRefresh = pullRefresh
    self.isActive = isActive
    self.refreshStatus = refreshStatus
    self.nextPostStatus = nextPostStatus
    self.content = content()
  }

  private var refreshIndicatorHeight: CGFloat {
    guard refreshStatus != nil else { return FeedPullRefresh.indicatorMinimumHeight }
    return max(
      FeedPullRefresh.indicatorMinimumHeight,
      FeedRefreshIndicator.logoSize + FeedRefreshIndicator.statusSpacing + statusLineHeight
    )
  }

  private var indicatorHeight: CGFloat {
    if nextPostStatus != nil { return statusLineHeight }
    if pullRefresh.isRefreshing {
      return pullRefresh.isRevealingRefresh
        ? refreshIndicatorHeight * pullRefresh.progress
        : refreshIndicatorHeight
    }
    if refreshStatus != nil {
      return refreshIndicatorHeight * pullRefresh.progress
    }
    return FeedPullRefresh.indicatorMinimumHeight * pullRefresh.progress
  }

  private var isShowingLoad: Bool {
    isActive && (pullRefresh.isRefreshing || nextPostStatus != nil)
  }

  private var additionalSpace: CGFloat {
    guard isShowingLoad else { return 0 }
    // The collection's rubber band already opened this space. Take over only
    // the part that closes as it returns, keeping the collection viewport and
    // row layout stable throughout the pull and the handoff.
    return max(0, indicatorHeight - pullRefresh.pullDistance)
  }

  var body: some View {
    ZStack(alignment: .top) {
      content
        .environment(\.feedIsShowingPullStatus, isShowingLoad)
        .offset(y: additionalSpace)
        .animation(.easeOut(duration: 0.18), value: isShowingLoad)

      if isActive {
        Group {
          if let nextPostStatus {
            FeedPullStatusLabel(message: nextPostStatus)
              .padding(.horizontal)
          } else {
            FeedRefreshIndicator(pullRefresh: pullRefresh, refreshStatus: refreshStatus)
          }
        }
        .frame(maxWidth: .infinity)
        .frame(height: indicatorHeight)
        .allowsHitTesting(false)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// Collection view cells host their SwiftUI content outside the list owner's
/// hierarchy, so each cell receives the owner's environment explicitly.
struct FeedCellEnvironment {
  let nostrData: NostrData
  let navigation: AppNavigation
  let keyManager: KeyManager
  let coordinator: Coordinator
  let contentSafety: ContentSafetyStore
  let mediaPresenter: EventMediaPresenter
  let eventPresenter: FeedEventPresenter
  let modelContext: ModelContext
}

private struct FeedCellEnvironmentModifier: ViewModifier {
  let environment: FeedCellEnvironment
  @ObservedObject var coordinator: Coordinator

  func body(content: Content) -> some View {
    content
      .tint(coordinator.accentColorSwitcher)
      .accentColor(coordinator.accentColorSwitcher)
      .environmentObject(environment.nostrData)
      .environmentObject(environment.navigation)
      .environmentObject(environment.keyManager)
      .environmentObject(environment.coordinator)
      .environmentObject(environment.contentSafety)
      .environmentObject(environment.mediaPresenter)
      .environmentObject(environment.eventPresenter)
      .environment(\.modelContext, environment.modelContext)
  }
}

extension View {
  func feedUsesSharedTopEdge(_ enabled: Bool) -> some View {
    environment(\.feedUsesSharedTopEdge, enabled)
  }

  func feedCellEnvironment(_ environment: FeedCellEnvironment) -> some View {
    modifier(FeedCellEnvironmentModifier(environment: environment, coordinator: environment.coordinator))
  }
}

/// Rows scroll under the bars, and the list's content inset already accounts for
/// them. Without this, a hosted row overlapping a bar adds that safe area to its
/// own height and shrinks again once it moves. Restoring a reading position then
/// never settles.
private final class FeedCell: UICollectionViewCell {
  var representedRowID: String?
  override var safeAreaInsets: UIEdgeInsets { .zero }

  private var originalClipping: Bool?
  lazy var linkPreviewResize = FeedLinkPreviewResize { [weak self] isActive in
    guard let self else { return }
    if isActive {
      // A self-sizing measurement can arrive one frame after SwiftUI has
      // moved the controls. Keep that frame inside this post's native bounds.
      originalClipping = clipsToBounds
      clipsToBounds = true
    } else if let originalClipping {
      clipsToBounds = originalClipping
      self.originalClipping = nil
    }
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    linkPreviewResize.reset()
    representedRowID = nil
  }
}

/// Bridges a UIKit `UICollectionView` hosted inside SwiftUI back to its
/// screen and selected tab. SwiftUI's tab and navigation containers can
/// host the UIKit list at different levels; both bars need its scroll view.
private final class FeedHostingCollectionView: UICollectionView {
  var onLayout: (() -> Void)?
  private(set) var isLayingOut = false
  var registersAsContentScrollView = true {
    didSet {
      guard oldValue != registersAsContentScrollView else { return }
      syncContentScrollViewRegistration()
    }
  }

  private weak var registeredViewController: UIViewController?
  private weak var registeredTabContent: UIViewController?

  override func didMoveToWindow() {
    super.didMoveToWindow()
    syncContentScrollViewRegistration()
  }

  override func layoutSubviews() {
    guard !isLayingOut else {
      super.layoutSubviews()
      return
    }
    isLayingOut = true
    defer { isLayingOut = false }

    // Compositional layout can move the offset by the full change in height
    // when the top of a self-sizing row is offscreen. Keep the same point
    // within the visible post if that point still exists after the resize.
    let readingPoint = contentOffset.y + adjustedContentInset.top
    let displayedCells = visibleCells
    let anchorCell = displayedCells.first {
      $0.frame.minY < readingPoint && $0.frame.maxY > readingPoint
    } as? FeedCell
    let anchorID = anchorCell?.representedRowID
    let oldFrame = anchorCell?.frame

    if displayedCells.contains(where: { ($0 as? FeedCell)?.linkPreviewResize.isActive == true }) {
      UIView.performWithoutAnimation { super.layoutSubviews() }
    } else {
      super.layoutSubviews()
    }

    if let anchorCell, let anchorID, let oldFrame,
      anchorCell.representedRowID == anchorID, indexPath(for: anchorCell) != nil,
      oldFrame.width == anchorCell.frame.width, oldFrame.height != anchorCell.frame.height,
      let layout = collectionViewLayout as? ReadingPositionListLayout, !layout.isHoldingOffset()
    {
      let depth = readingPoint - oldFrame.minY
      if depth < anchorCell.frame.height {
        let top = -adjustedContentInset.top
        let bottom = max(top, contentSize.height - bounds.height + adjustedContentInset.bottom)
        let anchorOffset = min(bottom, max(top, anchorCell.frame.minY + depth - adjustedContentInset.top))
        if abs(anchorOffset - contentOffset.y) > 0.5 {
          if isDragging || isDecelerating {
            contentOffset.y = anchorOffset
          } else {
            // Cancel any viewport bounce UIKit started during the resize.
            setContentOffset(CGPoint(x: contentOffset.x, y: anchorOffset), animated: false)
          }
        }
      }
    }
    if registersAsContentScrollView { syncContentScrollViewRegistration() }
    onLayout?()
  }

  func syncContentScrollViewRegistration() {
    guard registersAsContentScrollView, window != nil else {
      unregisterFromContentScrollView()
      return
    }
    guard let owner = nearestViewController else { return }
    register(with: owner)
    registerTabContent(for: owner)
  }

  func unregisterFromContentScrollView() {
    unregisterFromTabContent()
    guard let registeredViewController else { return }
    for edge: NSDirectionalRectEdge in [.top, .bottom] {
      if registeredViewController.contentScrollView(for: edge) === self {
        registeredViewController.setContentScrollView(nil, for: edge)
      }
    }
    self.registeredViewController = nil
  }

  private func register(with viewController: UIViewController) {
    if registeredViewController !== viewController {
      unregisterFromContentScrollView()
      registeredViewController = viewController
    }
    if viewController.contentScrollView(for: .bottom) !== self
      || viewController.contentScrollView(for: .top) !== self
    {
      viewController.setContentScrollView(self, for: .all)
    }
  }

  private func registerTabContent(for owner: UIViewController) {
    let selected = owner.tabBarController?.selectedViewController
    let visible = owner.navigationController?.topViewController ?? owner
    guard let selected, selected !== owner,
      contains(owner, in: selected), contains(owner, in: visible)
    else {
      unregisterFromTabContent()
      return
    }

    if registeredTabContent !== selected {
      unregisterFromTabContent()
      registeredTabContent = selected
    }
    if selected.contentScrollView(for: .bottom) !== self {
      selected.setContentScrollView(self, for: .bottom)
    }
  }

  private func unregisterFromTabContent() {
    if let registeredTabContent, registeredTabContent.contentScrollView(for: .bottom) === self {
      registeredTabContent.setContentScrollView(nil, for: .bottom)
    }
    registeredTabContent = nil
  }

  private func contains(_ controller: UIViewController, in ancestor: UIViewController) -> Bool {
    var current: UIViewController? = controller
    while let candidate = current {
      if candidate === ancestor { return true }
      current = candidate.parent
    }
    return false
  }

  private var nearestViewController: UIViewController? {
    var responder: UIResponder? = next
    while let current = responder {
      if let viewController = current as? UIViewController {
        return viewController
      }
      responder = current.next
    }
    return nil
  }
}
