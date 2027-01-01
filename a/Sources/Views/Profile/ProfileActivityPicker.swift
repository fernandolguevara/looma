import SwiftUI
import UIKit

/// The profile and its hosted feed header observe the same filter. Changing
/// tabs can update the indicator without reconfiguring the collection header.
@MainActor
@Observable
final class ProfileActivitySelection {
  private(set) var filter: ProfileFeedFilter = .all
  /// Whether the pills float over the posts: the reader is scrolling back up
  /// and has not reached the header's tabs yet.
  private(set) var isFloating = false
  /// Read by the profile together with `filter`, so the new section's rows and
  /// their place arrive in one update.
  private(set) var scrollRequest: FeedHeaderScrollRequest?
  @ObservationIgnored private var tabsOffset: CGFloat?
  @ObservationIgnored private var scrollOffset: CGFloat = 0
  @ObservationIgnored private var isScrollingBack = false

  /// A section picked from the floating pills opens at its first row; one
  /// picked in the header leaves the profile where it is.
  func select(_ filter: ProfileFeedFilter) {
    guard filter != self.filter else { return }
    if isFloating, let tabsOffset {
      scrollRequest = FeedHeaderScrollRequest(id: (scrollRequest?.id ?? 0) + 1, headerOffset: tabsOffset)
    }
    self.filter = filter
  }

  func updateTabsOffset(_ offset: CGFloat) {
    tabsOffset = offset
    // The header can still grow after a section opened, as its text wraps.
    if let request = scrollRequest, request.headerOffset != offset {
      scrollRequest = FeedHeaderScrollRequest(id: request.id, headerOffset: offset)
    }
    updateFloating()
  }

  func updateScrollOffset(_ offset: CGFloat) {
    scrollOffset = offset
    updateFloating()
  }

  func updateScrollDirection(_ direction: FeedScrollDirection) {
    isScrollingBack = direction == .towardStart
    updateFloating()
  }

  private func updateFloating() {
    // Offsets are rounded to pixels, so the two can meet a fraction apart.
    let isPastTabs = tabsOffset.map { scrollOffset > 0 && scrollOffset >= $0 - 0.5 } ?? false
    // VoiceOver scrolls without a drag, so its pills do not wait for one.
    let floats = isPastTabs && (isScrollingBack || UIAccessibility.isVoiceOverRunning)
    if isFloating != floats { isFloating = floats }
  }
}

struct ProfileActivityPicker: View {
  let selection: ProfileActivitySelection
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize
  @Namespace private var indicator

  private var transition: Animation? { reduceMotion ? nil : .smooth(duration: 0.22) }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        HStack(spacing: 0) {
          ForEach(ProfileFeedFilter.allCases) { filter in
            tab(filter)
              .id(filter)
          }
        }
        .animation(transition, value: selection.filter)
      }
      .contentMargins(.horizontal, 16, for: .scrollContent)
      .frame(height: dynamicTypeSize.isAccessibilitySize ? nil : 44)
      .scrollIndicators(.hidden)
      .onChange(of: selection.filter, initial: true) { previous, selected in
        withAnimation(previous == selected ? nil : transition) {
          proxy.scrollTo(selected)
        }
      }
    }
    .opacity(selection.isFloating ? 0 : 1)
    .accessibilityHidden(selection.isFloating)
  }

  private func tab(_ filter: ProfileFeedFilter) -> some View {
    let isSelected = selection.filter == filter

    return Button {
      selection.select(filter)
    } label: {
      Text(filter.title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(isSelected ? .primary : .secondary)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
          if isSelected {
            Rectangle()
              .fill(.primary)
              .frame(height: 2)
              .padding(.horizontal, 12)
              .matchedGeometryEffect(id: "selection", in: indicator)
              .transition(.identity)
              .allowsHitTesting(false)
              .accessibilityHidden(true)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}

/// The profile's sections as pills over its posts, shown on the way back up
/// until the header's own tabs return.
struct ProfileFloatingActivityPicker: View {
  let selection: ProfileActivitySelection
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  private var transition: Animation? { reduceMotion ? nil : .snappy(duration: 0.22) }

  var body: some View {
    pills
      .opacity(selection.isFloating ? 1 : 0)
      .offset(y: selection.isFloating || reduceMotion ? 0 : -10)
      .allowsHitTesting(selection.isFloating)
      .accessibilityHidden(!selection.isFloating)
      .animation(transition, value: selection.isFloating)
  }

  private var pills: some View {
    ScrollViewReader { proxy in
      ScrollView(.horizontal) {
        GlassEffectContainer(spacing: 8) {
          HStack(spacing: 8) {
            ForEach(ProfileFeedFilter.allCases) { filter in
              pill(filter)
                .id(filter)
            }
          }
        }
        .animation(transition, value: selection.filter)
      }
      .contentMargins(.horizontal, 16, for: .scrollContent)
      .scrollIndicators(.hidden)
      .scrollClipDisabled()
      // The posts below already have the navigation bar's edge effect.
      .scrollEdgeEffectHidden()
      .fixedSize(horizontal: false, vertical: true)
      .onChange(of: selection.filter, initial: true) { previous, selected in
        withAnimation(previous == selected ? nil : transition) {
          proxy.scrollTo(selected)
        }
      }
    }
  }

  private func pill(_ filter: ProfileFeedFilter) -> some View {
    GlassFilterPill(title: filter.title, isSelected: selection.filter == filter) {
      selection.select(filter)
    }
  }
}

/// A Liquid Glass capsule filter pill matching the floating profile picker:
/// primary tint when selected, regular interactive glass otherwise.
struct GlassFilterPill: View {
  let title: String
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Text(title)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(isSelected ? Color(.systemBackground) : .primary)
        .fixedSize()
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 36)
        .glassEffect(
          isSelected ? .regular.tint(.primary).interactive() : .regular.interactive(), in: .capsule
        )
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }
}
