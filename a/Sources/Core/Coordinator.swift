// a

import SwiftUI
import UIKit

// MARK: - Main Coordinator

class Coordinator: ObservableObject {

  // MARK: - Properties

  @AppStorage("blurredImages") var blurredImages: Bool = true  //  TODO: Load images only when unblurred
  @AppStorage("autoplayVideos") var autoplayVideos: Bool = true
  @Published var hideGeneralContentWarnings: Bool {
    didSet {
      defaults.set(hideGeneralContentWarnings, forKey: Self.contentWarningPreferenceKey)
    }
  }
  @AppStorage("attachmentLoadingMode") var attachmentLoadingMode: Int = AttachmentLoadingMode.automatically.rawValue
  @AppStorage("themeMode") var themeMode: Int = 0
  @AppStorage("systemTintColor") var accentColor: Int = AccentColorOption.blue.rawValue
  @AppStorage("saturationColor") var saturationColor: Double = 0.99
  /// Works on main app saturation, focus mode should work on independent mode
  @AppStorage("notifyMeAbout") var notifyMeAbout: Int = 0
  @AppStorage("selectedFontSize") var selectedFontSize: FontSize = .medium

  private static let contentWarningPreferenceKey = "hideGeneralContentWarnings"
  private let defaults: UserDefaults

  // MARK: - Coordinator Initializer

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.hideGeneralContentWarnings = defaults.object(forKey: Self.contentWarningPreferenceKey) as? Bool ?? true
    /// Override UI Theme mode
    UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self])
      .overrideUserInterfaceStyle = (themeModeSwitcherUI)

    /// Override UI Accent Color
    UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self]).tintColor = UIColor(
      accentColorSwitcher)
  }

  /// Theme mode switcher (also override system UI to keep theme selection on pop up alerts)
  var themeModeSwitcherUI: UIUserInterfaceStyle {
    switch themeMode {
    case 1:
      return .light
    case 2:
      return .dark
    default:
      return .unspecified
    }
  }

  var preferredColorScheme: ColorScheme? {
    Self.preferredColorScheme(for: themeMode)
  }

  static func preferredColorScheme(for themeMode: Int) -> ColorScheme? {
    switch themeMode {
    case 1:
      return .light
    case 2:
      return .dark
    default:
      return nil
    }
  }

  /// Theme Mode Setter
  func setThemeMode(_ value: Int) {
    guard themeMode != value else { return }
    objectWillChange.send()
    themeMode = value
    UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self])
      .overrideUserInterfaceStyle = (themeModeSwitcherUI)
  }

  /// Accent Color Switcher
  var accentColorSwitcher: Color {
    selectedAccentColor.color
  }

  var selectedAccentColor: AccentColorOption {
    return AccentColorOption(rawValue: accentColor) ?? .blue
  }

  var accentColorTitle: String {
    selectedAccentColor.title
  }

  /// Tint Color Setter
  func setAccentColor(_ value: Int) {
    accentColor = value
    UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self]).tintColor = UIColor(
      accentColorSwitcher)

  }

  /// Get actual system font size
  func getSystemTextSize() -> CGFloat {
    let font = UIFont.preferredFont(forTextStyle: .body)
    let fontMetrics = UIFontMetrics(forTextStyle: .body)
    let scaledFont = fontMetrics.scaledFont(for: font)

    return scaledFont.pointSize
  }

  /// Saturation Color Setter
  func setSaturationColor(_ value: Double) {
    saturationColor = value
  }

  /// Notification filter
  func setNotifyMeAbout(_ value: Int) {
    notifyMeAbout = value
  }

  var selectedAttachmentLoadingMode: AttachmentLoadingMode {
    AttachmentLoadingMode(rawValue: attachmentLoadingMode) ?? .askFirst
  }

  var attachmentLoadingModeTitle: String {
    selectedAttachmentLoadingMode.title
  }

  func setAttachmentLoadingMode(_ value: Int) {
    attachmentLoadingMode = value
  }

  /// Return true if is an iPhone
  var isAnIphone: Bool {
    return
      !(UIDevice.current.userInterfaceIdiom == .mac || UIDevice.current.userInterfaceIdiom == .pad)
  }

  /// Selected font size
  var selectedFontSizeValue: CGFloat {
    get {
      CGFloat(FontSize.allCases.firstIndex(of: selectedFontSize) ?? 0)
    }
    set {
      selectedFontSize = FontSize.allCases[Int(newValue)]
    }
  }

  /// Font size cases
  enum FontSize: String, CaseIterable {
    case extraSmall = "Extra Small"
    case small = "Small"
    case medium = "Medium"
    case large = "Large"
    case extraLarge = "Extra Large"
    case extraExtraLarge = "Extra Extra Large"
    case extraExtraExtraLarge = "Extra Extra Extra Large"
    case accessibilityMedium = "Accessibility Medium"

    var fontSizeValue: CGFloat {
      switch self {
      case .extraSmall:
        return 10
      case .small:
        return 12
      case .medium:
        return 16
      case .large:
        return 20
      case .extraLarge:
        return 24
      case .extraExtraLarge:
        return 28
      case .extraExtraExtraLarge:
        return 32
      case .accessibilityMedium:
        return 36
      }
    }
  }

  enum AccentColorOption: Int, CaseIterable, Identifiable {
    case blue = 0
    case purple
    case pink
    case red
    case orange
    case yellow
    case green
    case graphite

    var id: Int {
      rawValue
    }

    var title: String {
      switch self {
      case .blue: return "Blue"
      case .purple: return "Purple"
      case .pink: return "Pink"
      case .red: return "Red"
      case .orange: return "Orange"
      case .yellow: return "Yellow"
      case .green: return "Green"
      case .graphite: return "Graphite"
      }
    }

    var color: Color {
      switch self {
      case .blue: return Color(uiColor: .systemBlue)
      case .purple: return Color(uiColor: .systemPurple)
      case .pink: return Color(uiColor: .systemPink)
      case .red: return Color(uiColor: .systemRed)
      case .orange: return Color(uiColor: .systemOrange)
      case .yellow: return Color(uiColor: .systemYellow)
      case .green: return Color(uiColor: .systemGreen)
      case .graphite: return Color(uiColor: .systemGray)
      }
    }
  }

  enum AttachmentLoadingMode: Int, CaseIterable, Identifiable {
    case automatically = 0
    case askFirst = 1

    var id: Int {
      rawValue
    }

    var title: String {
      switch self {
      case .automatically: return "Automatically"
      case .askFirst: return "Ask First"
      }
    }
  }

}
