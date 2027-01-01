// a

import UIKit

/// A single-column list of self-sizing rows. Rows above the reading area size
/// themselves only when they scroll into view; moving the offset by their
/// correction keeps the rows being read in place.
final class ReadingPositionListLayout: UICollectionViewCompositionalLayout {
  /// Whether the list is held at a chosen offset, which corrections above the
  /// reading area must not move.
  var isHoldingOffset: () -> Bool = { false }

  convenience init(
    estimatedRowHeight: CGFloat,
    spacing: CGFloat,
    contentInsets: NSDirectionalEdgeInsets
  ) {
    let size = NSCollectionLayoutSize(
      widthDimension: .fractionalWidth(1),
      heightDimension: .estimated(estimatedRowHeight)
    )
    let item = NSCollectionLayoutItem(layoutSize: size)
    let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
    let section = NSCollectionLayoutSection(group: group)
    section.interGroupSpacing = spacing
    section.contentInsets = contentInsets
    self.init(section: section)
  }

  override func invalidationContext(
    forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
    withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
  ) -> UICollectionViewLayoutInvalidationContext {
    let context = super.invalidationContext(
      forPreferredLayoutAttributes: preferredAttributes,
      withOriginalAttributes: originalAttributes
    )
    guard let collectionView else { return context }

    let heightDelta = preferredAttributes.frame.height - originalAttributes.frame.height
    let viewportTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
    if heightDelta != 0, originalAttributes.frame.minY < viewportTop, !isHoldingOffset() {
      context.contentOffsetAdjustment.y += heightDelta
    }
    return context
  }
}
