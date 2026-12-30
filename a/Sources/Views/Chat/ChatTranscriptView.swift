// a

import SwiftUI
import UIKit

extension EnvironmentValues {
  @Entry var chatBottomInset: CGFloat = 0
}

/// The conversation list is UIKit because a chat is anchored to its newest row
/// while every row above it sizes itself lazily. `LazyVStack` places a
/// bottom-anchored list from estimated heights and corrects them after drawing,
/// which shifts or blanks the viewport. A collection view reports each
/// self-sizing correction through layout invalidation, where the content offset
/// absorbs it before the frame is drawn. Rows remain SwiftUI views.
struct ChatTranscriptView<Row: Identifiable & Equatable, RowContent: View, HeaderContent: View>:
  UIViewRepresentable
where Row.ID == String {
  @Environment(\.chatBottomInset) private var bottomInset

  let rows: [Row]
  let header: DirectConversationOlderHistoryState
  let isOutgoing: (Row) -> Bool
  let rowContent: (Row) -> RowContent
  let headerContent: (DirectConversationOlderHistoryState) -> HeaderContent
  let onUserScroll: () -> Void
  let onNearTopChange: (Bool) -> Void
  let onScrollActivityChange: (Bool) -> Void
  let onTopVisibleRowChange: (Row.ID?) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(parent: self)
  }

  func makeUIView(context: Context) -> ChatTranscriptCollectionView {
    let coordinator = context.coordinator
    let layout = ReadingPositionListLayout(
      estimatedRowHeight: 64,
      spacing: 4,
      contentInsets: NSDirectionalEdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)
    )
    let collectionView = ChatTranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
    collectionView.backgroundColor = .clear
    collectionView.keyboardDismissMode = .interactive
    collectionView.alwaysBounceVertical = true
    collectionView.contentInsetAdjustmentBehavior = .always
    collectionView.contentInset.bottom = bottomInset
    collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
    collectionView.delegate = coordinator
    coordinator.attach(to: collectionView)
    return collectionView
  }

  func updateUIView(_ collectionView: ChatTranscriptCollectionView, context: Context) {
    if collectionView.contentInset.bottom != bottomInset {
      collectionView.contentInset.bottom = bottomInset
      collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
    }
    context.coordinator.parent = self
    context.coordinator.apply(rows: rows, header: header)
  }

  @MainActor
  final class Coordinator: NSObject, UICollectionViewDelegate {
    enum Item: Hashable {
      case header
      case row(String)
    }

    var parent: ChatTranscriptView

    private weak var collectionView: ChatTranscriptCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>?
    private var rowsByID: [String: Row] = [:]
    private var orderedIDs: [String] = []
    private var header: DirectConversationOlderHistoryState?
    private var isNearTop = false
    private var isScrollActive = false
    private var topVisibleRowID: String?
    private var isApplyingUpdate = false
    private var hasDeferredReport = false

    init(parent: ChatTranscriptView) {
      self.parent = parent
    }

    func attach(to collectionView: ChatTranscriptCollectionView) {
      self.collectionView = collectionView

      let headerRegistration = UICollectionView.CellRegistration<
        UICollectionViewCell, DirectConversationOlderHistoryState
      > { [unowned self] cell, _, state in
        cell.contentConfiguration = UIHostingConfiguration {
          parent.headerContent(state)
        }
        .margins(.all, 0)
        cell.backgroundConfiguration = .clear()
      }

      let rowRegistration = UICollectionView.CellRegistration<UICollectionViewCell, Row?> {
        [unowned self] cell, _, row in
        // Cells are reused across messages; the identity keeps per-message state
        // (playback, downloads) from leaking into the next row.
        cell.contentConfiguration = UIHostingConfiguration {
          if let row {
            parent.rowContent(row).id(row.id)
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
            item: header ?? .available
          )
        case .row(let id):
          return collectionView.dequeueConfiguredReusableCell(
            using: rowRegistration,
            for: indexPath,
            item: rowsByID[id]
          )
        }
      }
    }

    func apply(rows: [Row], header: DirectConversationOlderHistoryState) {
      guard let collectionView, let dataSource else { return }
      isApplyingUpdate = true
      defer { isApplyingUpdate = false }

      let newIDs = rows.map(\.id)
      let newRowsByID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
      let reconfiguredIDs = newIDs.filter { id in
        guard let previous = rowsByID[id] else { return false }
        return previous != newRowsByID[id]
      }
      let headerChanged = self.header != header
      guard newIDs != orderedIDs || !reconfiguredIDs.isEmpty || headerChanged else { return }

      let appendedLastRow = newIDs.last.flatMap { id in
        id != orderedIDs.last && !orderedIDs.contains(id) ? newRowsByID[id] : nil
      }
      if let appendedLastRow, !orderedIDs.isEmpty,
        collectionView.followsBottom || parent.isOutgoing(appendedLastRow)
      {
        collectionView.followsBottom = true
        collectionView.animatesNextBottomPin = true
      }

      let anchor = collectionView.followsBottom ? nil : visibleAnchor()
      let structureChanged = newIDs != orderedIDs
      rowsByID = newRowsByID
      orderedIDs = newIDs
      self.header = header

      var snapshot: NSDiffableDataSourceSnapshot<Int, Item>
      if structureChanged {
        snapshot = NSDiffableDataSourceSnapshot()
        snapshot.appendSections([0])
        snapshot.appendItems(rows.isEmpty ? [] : [.header] + newIDs.map(Item.row))
      } else {
        snapshot = dataSource.snapshot()
      }
      let reconfigured = reconfiguredIDs.map(Item.row) + (headerChanged && !rows.isEmpty ? [.header] : [])
      if !reconfigured.isEmpty, snapshot.itemIdentifiers.contains(where: reconfigured.contains) {
        snapshot.reconfigureItems(reconfigured.filter { snapshot.indexOfItem($0) != nil })
      }
      dataSource.apply(snapshot, animatingDifferences: false)

      if let anchor {
        restore(anchor)
      }
      reportScrollState()
    }

    // MARK: Anchoring

    private struct Anchor {
      let item: Item
      let offsetFromViewportTop: CGFloat
    }

    /// The row at the top of the reading area stays put across updates that are
    /// not following the newest message, such as a page of older history.
    private func visibleAnchor() -> Anchor? {
      guard let collectionView, let dataSource else { return nil }
      let viewportTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let candidates = collectionView.indexPathsForVisibleItems.sorted()
      for indexPath in candidates {
        guard let item = dataSource.itemIdentifier(for: indexPath),
          case .row = item,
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
      let targetY = attributes.frame.minY - anchor.offsetFromViewportTop
        - collectionView.adjustedContentInset.top
      collectionView.setClampedContentOffsetY(targetY)
    }

    // MARK: UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
      parent.onUserScroll()
      setScrollActive(true)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
      if !decelerate {
        setScrollActive(false)
      }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
      setScrollActive(false)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
      collectionView?.didFinishBottomPinAnimation()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      guard let collectionView else { return }
      if collectionView.isTracking || collectionView.isDecelerating {
        collectionView.followsBottom = collectionView.distanceFromBottom <= 8
      }
      reportScrollState()
    }

    private func setScrollActive(_ isActive: Bool) {
      guard isScrollActive != isActive else { return }
      isScrollActive = isActive
      parent.onScrollActivityChange(isActive)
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

      guard let collectionView, let dataSource else { return }

      let viewportTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
      let isNearTop = !orderedIDs.isEmpty && viewportTop <= collectionView.bounds.height
      if isNearTop != self.isNearTop {
        self.isNearTop = isNearTop
        parent.onNearTopChange(isNearTop)
      }

      let topRowID = collectionView.indexPathsForVisibleItems.sorted().lazy
        .compactMap { indexPath -> String? in
          guard case .row(let id) = dataSource.itemIdentifier(for: indexPath),
            let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
            frame.maxY > viewportTop
          else {
            return nil
          }
          return id
        }
        .first
      if topRowID != topVisibleRowID {
        topVisibleRowID = topRowID
        parent.onTopVisibleRowChange(topRowID)
      }
    }
  }
}

final class ChatTranscriptCollectionView: UICollectionView {
  /// True while the newest message is in view; content and viewport changes
  /// then keep the bottom edge fixed instead of the top.
  var followsBottom = true
  var animatesNextBottomPin = false

  private var lastContentHeight: CGFloat = 0
  private var lastBoundsHeight: CGFloat = 0
  private var lastBottomInset: CGFloat = 0
  private var isAnimatingBottomPin = false

  var distanceFromBottom: CGFloat {
    contentSize.height + adjustedContentInset.bottom - (contentOffset.y + bounds.height)
  }

  private var bottomOffsetY: CGFloat {
    max(
      contentSize.height + adjustedContentInset.bottom - bounds.height,
      -adjustedContentInset.top
    )
  }

  override func layoutSubviews() {
    super.layoutSubviews()

    let contentHeight = contentSize.height
    let boundsHeight = bounds.height
    let bottomInset = adjustedContentInset.bottom
    let previousBoundsHeight = lastBoundsHeight
    guard contentHeight != lastContentHeight || boundsHeight != previousBoundsHeight
      || bottomInset != lastBottomInset
    else { return }
    lastContentHeight = contentHeight
    lastBoundsHeight = boundsHeight
    lastBottomInset = bottomInset
    guard boundsHeight > 0, !isTracking, !isDecelerating else { return }

    if followsBottom {
      pinToBottom()
    } else if previousBoundsHeight > 0, boundsHeight != previousBoundsHeight {
      // The keyboard and composer resize the list from the bottom; what sits at
      // the bottom edge stays there, as in Messages.
      setClampedContentOffsetY(contentOffset.y + previousBoundsHeight - boundsHeight)
    }
  }

  func setClampedContentOffsetY(_ y: CGFloat) {
    let clampedY = min(max(y, -adjustedContentInset.top), bottomOffsetY)
    guard clampedY != contentOffset.y else { return }
    contentOffset.y = clampedY
  }

  func didFinishBottomPinAnimation() {
    isAnimatingBottomPin = false
    if followsBottom, distanceFromBottom != 0 {
      pinToBottom()
    }
  }

  private func pinToBottom() {
    let target = CGPoint(x: contentOffset.x, y: bottomOffsetY)
    if animatesNextBottomPin || isAnimatingBottomPin {
      animatesNextBottomPin = false
      isAnimatingBottomPin = true
      setContentOffset(target, animated: true)
    } else if contentOffset != target {
      contentOffset = target
    }
  }
}