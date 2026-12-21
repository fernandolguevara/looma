// a

import SwiftUI
import UIKit

// MARK: - Main Coordinator

class Coordinator: ObservableObject {

  // MARK: - Account-Scoped Properties

  @Published private(set) var activePublicKey: String?

  @Published var blurredImages: Bool = true {
    didSet { persist(blurredImages, forKey: Self.blurredImagesPreferenceKey) }
  }
  @Published var autoplayVideos: Bool = true {
    didSet { persist(autoplayVideos, forKey: Self.autoplayVideosPreferenceKey) }
  }
  @Published var hideGeneralContentWarnings: Bool = true {
    didSet { persist(hideGeneralContentWarnings, forKey: Self.contentWarningPreferenceKey) }
  }
  @Published var attachmentLoadingMode: Int = AttachmentLoadingMode.automatically.rawValue {
    didSet { persist(attachmentLoadingMode, forKey: Self.attachmentLoadingModePreferenceKey) }
  }
  @Published var accentColor: Int = AccentColorOption.blue.rawValue {
    didSet {
      persist(accentColor, forKey: Self.accentColorPreferenceKey)
      guard !isReloadingAccountPreferences else { return }
      applyAlertAccentColor()
    }
  }
  /// Notification filter for in-app activity banners (`NotificationScope`).
  @Published var notifyMeAbout: Int = NotificationScope.all.rawValue {
    didSet { persist(notifyMeAbout, forKey: Self.notifyMeAboutPreferenceKey) }
  }
  @Published var playNotificationSounds: Bool = false {
    didSet { persist(playNotificationSounds, forKey: Self.playNotificationSoundsPreferenceKey) }
  }

  // MARK: - Global Device Properties

  @AppStorage("themeMode") var themeMode: Int = 0
  @AppStorage("saturationColor") var saturationColor: Double = 0.99
  @AppStorage("selectedFontSize") var selectedFontSize: FontSize = .medium

  private static let blurredImagesPreferenceKey = "blurredImages"
  private static let autoplayVideosPreferenceKey = "autoplayVideos"
  private static let contentWarningPreferenceKey = "hideGeneralContentWarnings"
  private static let attachmentLoadingModePreferenceKey = "attachmentLoadingMode"
  private static let accentColorPreferenceKey = "systemTintColor"
  private static let notifyMeAboutPreferenceKey = "notifyMeAbout"
  private static let playNotificationSoundsPreferenceKey = "playNotificationSounds"
  private static let accountSettingsPrefix = "account-settings.v1"

  private let defaults: UserDefaults
  private var isReloadingAccountPreferences = false

  // MARK: - Coordinator Initializer

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    reloadAccountPreferences()
    /// Override UI Theme mode
    UIView.appearance(whenContainedInInstancesOf: [UIAlertController.self])
      .overrideUserInterfaceStyle = (themeModeSwitcherUI)

    applyAlertAccentColor()
  }

  /// Switches the active account whose per-key preferences (`accentColor`,
  /// `Media Safety`, `Sensitive Content`, `Notifications`) are exposed.
  func activate(publicKey: String?) {
    let normalized = Self.normalizedAccountKey(publicKey)
    guard activePublicKey != normalized else { return }
    activePublicKey = normalized
    reloadAccountPreferences()
    applyAlertAccentColor()
  }

  private func reloadAccountPreferences() {
    isReloadingAccountPreferences = true
    defer { isReloadingAccountPreferences = false }
    blurredImages = readBool(Self.blurredImagesPreferenceKey, default: true)
    autoplayVideos = readBool(Self.autoplayVideosPreferenceKey, default: true)
    hideGeneralContentWarnings = readBool(Self.contentWarningPreferenceKey, default: true)
    attachmentLoadingMode = readInt(
      Self.attachmentLoadingModePreferenceKey,
      default: AttachmentLoadingMode.automatically.rawValue
    )
    accentColor = readInt(Self.accentColorPreferenceKey, default: AccentColorOption.blue.rawValue)
    notifyMeAbout = readInt(Self.notifyMeAboutPreferenceKey, default: NotificationScope.all.rawValue)
    playNotificationSounds = readBool(Self.playNotificationSoundsPreferenceKey, default: false)
  }

  private static func normalizedAccountKey(_ publicKey: String?) -> String? {
    guard let trimmed = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  private func storageKey(_ key: String, for publicKey: String?) -> String {
    guard let publicKey else { return key }
    return "\(Self.accountSettingsPrefix).\(publicKey).\(key)"
  }

  private func readBool(_ key: String, default defaultValue: Bool) -> Bool {
    if let object = defaults.object(forKey: storageKey(key, for: activePublicKey)) as? Bool {
      return object
    }
    if activePublicKey != nil, let fallback = defaults.object(forKey: key) as? Bool {
      return fallback
    }
    return defaultValue
  }

  private func readInt(_ key: String, default defaultValue: Int) -> Int {
    if let object = defaults.object(forKey: storageKey(key, for: activePublicKey)) as? NSNumber {
      return object.intValue
    }
    if activePublicKey != nil, let fallback = defaults.object(forKey: key) as? NSNumber {
      return fallback.intValue
    }
    return defaultValue
  }

  private func persist(_ value: Any, forKey key: String) {
    guard !isReloadingAccountPreferences else { return }
    defaults.set(value, forKey: storageKey(key, for: activePublicKey))
  }

  private func applyAlertAccentColor() {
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

  var selectedNotificationScope: NotificationScope {
    NotificationScope(rawValue: notifyMeAbout) ?? .all
  }

  var notificationScopeTitle: String {
    selectedNotificationScope.title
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

  enum NotificationScope: Int, CaseIterable, Identifiable {
    case all = 0
    case conversations = 1
    case off = 2

    var id: Int { rawValue }

    var title: String {
      switch self {
      case .all: return "All Activity"
      case .conversations: return "Replies & Mentions"
      case .off: return "Off"
      }
    }

    var allowedActivityKinds: Set<ActivityKind> {
      switch self {
      case .all: return ActivityKind.notificationKinds
      case .conversations: return [.reply, .mention]
      case .off: return []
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
