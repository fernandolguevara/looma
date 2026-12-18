// a

import SwiftData
import SwiftUI
import UIKit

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
  /// Cells are reconfigured only when these values change, so they must carry
  /// everything their content reads.
  let header: Header?
  let rows: [Row]
  let footer: Footer
  /// Each new value scrolls the feed back to its first row.
  let scrollToTopRequest: Int
  /// Which list the rows belong to. Rows under a new identity are another
  /// list, not an update of this one: they show from the first row, at once,
  /// and the reading position of the old list is not carried over.
  let contentIdentity: AnyHashable?
  let rowSpacing: CGFloat
  let contentInsets: NSDirectionalEdgeInsets
  let headerContent: ((Header) -> HeaderContent)?
  let rowContent: (Row) -> RowContent
  let footerContent: (Footer) -> FooterContent
  let onNearEnd: () -> Void
  let onScrollOffsetChange: (CGFloat) -> Void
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
    contentIdentity: AnyHashable? = nil,
    rowSpacing: CGFloat,
    contentInsets: NSDirectionalEdgeInsets,
    @ViewBuilder headerContent: @escaping (Header) -> HeaderContent,
    @ViewBuilder rowContent: @escaping (Row) -> RowContent,
    @ViewBuilder footerContent: @escaping (Footer) -> FooterContent,
    onNearEnd: @escaping () -> Void,
    onScrollOffsetChange: @escaping (CGFloat) -> Void = { _ in },
    onPull: @escaping (_ distance: CGFloat, _ isTracking: Bool) -> Void = { _, _ in },
    onDragEnded: @escaping () -> Void = {},
    onPrefetchRows: @escaping ([Row]) -> Void = { _ in }
  ) {
    self.header = header
    self.rows = rows
    self.footer = footer
    self.scrollToTopRequest = scrollToTopRequest
    self.contentIdentity = contentIdentity
    self.rowSpacing = rowSpacing
    self.contentInsets = contentInsets
    self.headerContent = headerContent
    self.rowContent = rowContent
    self.footerContent = footerContent
    self.onNearEnd = onNearEnd
    self.onScrollOffsetChange = onScrollOffsetChange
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
    let collectionView = UICollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.alwaysBounceVertical = true
    collectionView.keyboardDismissMode = .interactive
    collectionView.contentInsetAdjustmentBehavior = .always
    collectionView.selfSizingInvalidation = .enabledIncludingConstraints
    collectionView.delegate = coordinator
    collectionView.prefetchDataSource = coordinator
    coordinator.attach(to: collectionView)
    return collectionView
  }

  func updateUIView(_: UICollectionView, context: Context) {
    context.coordinator.parent = self
    context.coordinator.apply(
      header: header,
      rows: rows,
      footer: footer,
      scrollToTopRequest: scrollToTopRequest,
      contentIdentity: contentIdentity
    )
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
    enum Item: Hashable {
      case header
      case row(String)
      case footer
    }

    private static var nearEndScreens: CGFloat { 2 }

    var parent: FeedCollectionView

    private weak var collectionView: UICollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>?
    private var header: Header?
    private var rowsByID: [String: Row] = [:]
    private var orderedIDs: [String] = []
    private var footer: Footer?
    private var hasApplied = false
    private var scrollToTopRequest: Int?
    private var contentIdentity: AnyHashable?
    private var isScrollingToTop = false
    private var reportedScrollOffset: CGFloat?
    private var nearEndReportedRowCount: Int?
    private var reportedPull: (distance: CGFloat, isTracking: Bool)?
    private var isApplyingUpdate = false
    private var hasDeferredReport = false

    init(parent: FeedCollectionView) {
      self.parent = parent
    }

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
      let rows = indexPaths.compactMap { indexPath -> Row? in
        guard case .row(let id) = dataSource?.itemIdentifier(for: indexPath) else { return nil }
        return rowsByID[id]
      }
      guard !rows.isEmpty else { return }
      parent.onPrefetchRows(rows)
    }

    func attach(to collectionView: UICollectionView) {
      self.collectionView = collectionView

      let headerRegistration = UICollectionView.CellRegistration<UICollectionViewCell, Header?> {
        [unowned self] cell, _, header in
        cell.contentConfiguration = UIHostingConfiguration {
          if let header, let headerContent = parent.headerContent {
            headerContent(header)
          }
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      let rowRegistration = UICollectionView.CellRegistration<UICollectionViewCell, Row?> {
        [unowned self] cell, _, row in
        // Cells are reused across posts; the identity keeps per-post state
        // (expansion, blur, pending reactions) from leaking into the next row.
        cell.contentConfiguration = UIHostingConfiguration {
          if let row {
            parent.rowContent(row).id(row.id)
          }
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      let footerRegistration = UICollectionView.CellRegistration<UICollectionViewCell, Footer?> {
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
      guard collectionView != nil, let dataSource else { return }
      isApplyingUpdate = true
      defer { isApplyingUpdate = false }

      let isNewList = hasApplied && contentIdentity != self.contentIdentity
      self.contentIdentity = contentIdentity

      let newIDs = rows.map(\.id)
      let newRowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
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
        let anchor = structureChanged && !isNewList && !isAtTop
          ? visibleAnchor(surviving: newRowsByID) : nil
        hasApplied = true
        self.header = header
        rowsByID = newRowsByID
        orderedIDs = newIDs
        self.footer = footer
        if footerChanged {
          nearEndReportedRowCount = nil
        }

        if isNewList {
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
        dataSource.apply(snapshot, animatingDifferences: false)

        if let anchor {
          restore(anchor)
        }
      }

      if isNewList {
        showFirstRow()
        if let collectionView, collectionView.window != nil, collectionView.bounds.width > 0 {
          collectionView.setNeedsLayout()
        }
      }

      if let previousRequest = self.scrollToTopRequest, previousRequest != scrollToTopRequest {
        isScrollingToTop = true
        scrollTowardTop()
      }
      self.scrollToTopRequest = scrollToTopRequest

      reportScrollState()
    }

    // MARK: Anchoring

    private struct Anchor {
      let item: Item
      let offsetFromViewportTop: CGFloat
    }

    private var isAtTop: Bool {
      guard let collectionView else { return true }
      return collectionView.contentOffset.y + collectionView.adjustedContentInset.top <= 1
    }

    private func visibleAnchor(surviving rows: [String: Row]) -> Anchor? {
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
        return Anchor(item: item, offsetFromViewportTop: attributes.frame.minY - viewportTop)
      }
      return nil
    }

    private func restore(_ anchor: Anchor) {
      guard let collectionView, let dataSource,
        let indexPath = dataSource.indexPath(for: anchor.item)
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
      collectionView.contentOffset.y = min(max(targetY, minimumY), maximumY)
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
      isScrollingToTop = false
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      reportScrollState()
    }

    func scrollViewWillEndDragging(
      _ scrollView: UIScrollView,
      withVelocity velocity: CGPoint,
      targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
      reportScrollState()
      parent.onDragEnded()
    }

    private func reportScrollState() {
      // Updates applied from `updateUIView` move the offset while SwiftUI is
      // rendering; the parent's state can only change once that update ends.
      if isApplyingUpdate {
        guard !hasDeferredReport else { return }
        hasDeferredReport = true
        Task { @MainActor [weak self] in
          self?.hasDeferredReport = false
          self?.reportScrollState()
        }
        return
      }

      guard let collectionView, collectionView.bounds.height > 0 else { return }

      let offset = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      if offset != reportedScrollOffset {
        reportedScrollOffset = offset
        parent.onScrollOffsetChange(offset)
      }

      let pull = (distance: max(0, -offset), isTracking: collectionView.isTracking)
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
    rowSpacing: CGFloat,
    contentInsets: NSDirectionalEdgeInsets,
    @ViewBuilder rowContent: @escaping (Row) -> RowContent,
    @ViewBuilder footerContent: @escaping (Footer) -> FooterContent,
    onNearEnd: @escaping () -> Void,
    onScrollOffsetChange: @escaping (CGFloat) -> Void = { _ in },
    onPull: @escaping (_ distance: CGFloat, _ isTracking: Bool) -> Void = { _, _ in },
    onDragEnded: @escaping () -> Void = {},
    onPrefetchRows: @escaping ([Row]) -> Void = { _ in }
  ) {
    self.header = nil
    self.rows = rows
    self.footer = footer
    self.scrollToTopRequest = scrollToTopRequest
    self.contentIdentity = contentIdentity
    self.rowSpacing = rowSpacing
    self.contentInsets = contentInsets
    self.headerContent = nil
    self.rowContent = rowContent
    self.footerContent = footerContent
    self.onNearEnd = onNearEnd
    self.onScrollOffsetChange = onScrollOffsetChange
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
  static let triggerDistance: CGFloat = 72
  static let indicatorMinimumHeight: CGFloat = 44

  @Published private(set) var progress: CGFloat = 0
  @Published private(set) var scale: CGFloat = 1
  @Published private(set) var isArmed = false
  @Published private(set) var isRefreshing = false
  @Published private(set) var isRevealingRefresh = false
  @Published private(set) var refreshHeaderHeight = FeedPullRefresh.indicatorMinimumHeight
  private var refreshTask: Task<Void, Never>?
  private var didFinishRefreshAction = false

  func updatePull(distance: CGFloat, isTracking: Bool) {
    guard !isRefreshing else { return }

    let refreshHeaderHeight = max(Self.indicatorMinimumHeight, distance)
    if self.refreshHeaderHeight != refreshHeaderHeight {
      self.refreshHeaderHeight = refreshHeaderHeight
    }

    let step = Int(min(distance / Self.triggerDistance, 1) * 100)
    let progress = CGFloat(step) / 100
    if self.progress != progress {
      if progress > 0, scale == 0 {
        scale = 1
      }
      self.progress = progress
    }

    guard isTracking else { return }
    let isArmed = progress >= 1
    if self.isArmed != isArmed {
      self.isArmed = isArmed
    }
  }

  /// Returns whether the released pull asks for a refresh.
  func dragEnded() -> Bool {
    isArmed
  }

  func refresh(
    revealingHeader: Bool = false,
    _ action: @escaping @MainActor () async -> Void
  ) {
    guard !isRefreshing else { return }

    didFinishRefreshAction = false
    var triggerTransaction = Transaction(animation: nil)
    triggerTransaction.disablesAnimations = true
    withTransaction(triggerTransaction) {
      isArmed = false
      scale = 1
      isRevealingRefresh = revealingHeader
      progress = revealingHeader ? 0 : 1
      isRefreshing = true
    }

    if revealingHeader {
      refreshHeaderHeight = Self.indicatorMinimumHeight
      withAnimation(.easeInOut(duration: 0.28), completionCriteria: .logicallyComplete) {
        progress = 1
        scale = 1.08
      } completion: {
        self.isRevealingRefresh = false
        if self.didFinishRefreshAction {
          self.finishRefresh()
        }
      }
    } else {
      withAnimation(.easeInOut(duration: 0.14)) {
        scale = 1.08
      }
      withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
        refreshHeaderHeight = Self.indicatorMinimumHeight
      }
    }

    refreshTask?.cancel()
    refreshTask = Task { @MainActor in
      await action()
      guard !Task.isCancelled else { return }
      if self.isRevealingRefresh {
        self.didFinishRefreshAction = true
      } else {
        self.finishRefresh()
      }
    }
  }

  private func finishRefresh() {
    didFinishRefreshAction = false
    withAnimation(.easeOut(duration: 0.18)) {
      progress = 0
      scale = 0
      isRefreshing = false
    }
    refreshTask = nil
  }

  func reset() {
    refreshTask?.cancel()
    refreshTask = nil
    progress = 0
    scale = 1
    isArmed = false
    isRefreshing = false
    isRevealingRefresh = false
    refreshHeaderHeight = Self.indicatorMinimumHeight
    didFinishRefreshAction = false
  }
}

struct FeedRefreshIndicator: View {
  @ObservedObject var pullRefresh: FeedPullRefresh

  private var isVisible: Bool {
    pullRefresh.progress > 0 && pullRefresh.scale > 0.01
  }

  var body: some View {
    Group {
      if pullRefresh.isRevealingRefresh {
        ALogoView(drawProgress: pullRefresh.progress)
      } else if pullRefresh.isRefreshing {
        ALogoSnakeLoader(startsFullyDrawn: true)
      } else {
        ALogoView(drawProgress: pullRefresh.progress)
      }
    }
    .frame(width: 28, height: 28)
    .scaleEffect(pullRefresh.scale)
    .opacity(isVisible ? 1 : 0)
    .animation(.easeInOut(duration: 0.18), value: isVisible)
    .allowsHitTesting(false)
    .accessibilityHidden(!isVisible)
    .accessibilityLabel(pullRefresh.isRefreshing ? "Refreshing" : "Pull to refresh")
    .accessibilityValue(pullRefresh.isArmed ? "Release to refresh" : "")
  }
}

struct FeedRefreshContainer<Content: View>: View {
  @ObservedObject var pullRefresh: FeedPullRefresh
  private let content: Content

  init(
    pullRefresh: FeedPullRefresh,
    @ViewBuilder content: () -> Content
  ) {
    self.pullRefresh = pullRefresh
    self.content = content()
  }

  private var pullIndicatorHeight: CGFloat {
    FeedPullRefresh.indicatorMinimumHeight * min(max(pullRefresh.progress, 0), 1)
  }

  private var refreshHeaderExcess: CGFloat {
    max(
      0,
      pullRefresh.refreshHeaderHeight - FeedPullRefresh.indicatorMinimumHeight
    )
  }

  private var revealedHeaderHeight: CGFloat {
    FeedPullRefresh.indicatorMinimumHeight * min(max(pullRefresh.progress, 0), 1)
  }

  var body: some View {
    ZStack(alignment: .top) {
      VStack(spacing: 0) {
        if pullRefresh.isRefreshing {
          ALogoView()
            .frame(width: 28, height: 28)
            .opacity(0)
            .frame(
              height: pullRefresh.isRevealingRefresh ? revealedHeaderHeight : nil
            )
            .frame(
              minHeight: pullRefresh.isRevealingRefresh
                ? 0
                : FeedPullRefresh.indicatorMinimumHeight
            )
            .padding(.bottom, pullRefresh.isRevealingRefresh ? 0 : refreshHeaderExcess)
        }

        content
      }

      FeedRefreshIndicator(pullRefresh: pullRefresh)
        .frame(maxWidth: .infinity)
        .frame(
          minHeight: pullRefresh.isRefreshing && !pullRefresh.isRevealingRefresh
            ? FeedPullRefresh.indicatorMinimumHeight
            : 0,
          idealHeight: pullRefresh.isRevealingRefresh
            ? revealedHeaderHeight
            : pullRefresh.isRefreshing
              ? FeedPullRefresh.indicatorMinimumHeight
              : pullIndicatorHeight,
          maxHeight: pullRefresh.isRefreshing && !pullRefresh.isRevealingRefresh
            ? nil
            : pullRefresh.isRevealingRefresh
              ? revealedHeaderHeight
              : pullIndicatorHeight
        )
        .padding(
          .bottom,
          pullRefresh.isRefreshing && !pullRefresh.isRevealingRefresh
            ? refreshHeaderExcess
            : 0
        )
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
  func feedCellEnvironment(_ environment: FeedCellEnvironment) -> some View {
    modifier(FeedCellEnvironmentModifier(environment: environment, coordinator: environment.coordinator))
  }
}
