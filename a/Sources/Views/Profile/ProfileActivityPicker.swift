import SwiftUI

/// The profile and its hosted feed header observe the same filter. Changing
/// tabs can update the indicator without reconfiguring the collection header.
@MainActor
@Observable
final class ProfileActivitySelection {
  var filter: ProfileFeedFilter = .all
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
    .sensoryFeedback(.selection, trigger: selection.filter)
  }

  private func tab(_ filter: ProfileFeedFilter) -> some View {
    let isSelected = selection.filter == filter

    return Button {
      selection.filter = filter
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
