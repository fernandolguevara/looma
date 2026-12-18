import CryptoKit
import Foundation
import SwiftUI

enum IdentityFaceVersion: UInt8, CaseIterable, Codable, Hashable, Sendable {
  case v1 = 1

  static let current = IdentityFaceVersion.v1
}

struct IdentityFaceColor: Equatable, Hashable, Sendable {
  let red: UInt8
  let green: UInt8
  let blue: UInt8

  static let black = IdentityFaceColor(red: 0, green: 0, blue: 0)
  static let white = IdentityFaceColor(red: 255, green: 255, blue: 255)

  var hex: String {
    String(format: "#%02X%02X%02X", red, green, blue)
  }

  var relativeLuminance: Double {
    func linear(_ component: UInt8) -> Double {
      let value = Double(component) / 255
      return value <= 0.04045
        ? value / 12.92
        : pow((value + 0.055) / 1.055, 2.4)
    }

    return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
  }

  func contrastRatio(with other: IdentityFaceColor) -> Double {
    let lighter = max(relativeLuminance, other.relativeLuminance)
    let darker = min(relativeLuminance, other.relativeLuminance)
    return (lighter + 0.05) / (darker + 0.05)
  }

  fileprivate var swiftUIColor: Color {
    Color(
      red: Double(red) / 255,
      green: Double(green) / 255,
      blue: Double(blue) / 255
    )
  }
}

struct IdentityFaceDescriptor: Equatable, Hashable, Sendable {
  let version: IdentityFaceVersion
  let color: IdentityFaceColor
  let eyeDiameterRatio: Double
  let eyeCenterSpacingRatio: Double
  let eyeVerticalOffsetRatio: Double
  let emotionID: String
  let motionAmplitudeRatio: Double
  let motionDirection: Double
  let gestureSelector: UInt16
  let initialDelay: Double
  let idleDuration: Double
  let movementDuration: Double
  let holdDuration: Double

  private init(
    version: IdentityFaceVersion,
    color: IdentityFaceColor,
    eyeDiameterRatio: Double,
    eyeCenterSpacingRatio: Double,
    eyeVerticalOffsetRatio: Double,
    emotionID: String,
    motionAmplitudeRatio: Double,
    motionDirection: Double,
    gestureSelector: UInt16,
    initialDelay: Double,
    idleDuration: Double,
    movementDuration: Double,
    holdDuration: Double
  ) {
    self.version = version
    self.color = color
    self.eyeDiameterRatio = eyeDiameterRatio
    self.eyeCenterSpacingRatio = eyeCenterSpacingRatio
    self.eyeVerticalOffsetRatio = eyeVerticalOffsetRatio
    self.emotionID = emotionID
    self.motionAmplitudeRatio = motionAmplitudeRatio
    self.motionDirection = motionDirection
    self.gestureSelector = gestureSelector
    self.initialDelay = initialDelay
    self.idleDuration = idleDuration
    self.movementDuration = movementDuration
    self.holdDuration = holdDuration
  }

  init(
    identity: String,
    version: IdentityFaceVersion = .current,
    catalog: IdentityFaceMotionCatalog = .v1
  ) {
    switch version {
    case .v1:
      self = Self.v1(identity: identity, catalog: catalog)
    }
  }

  private static func v1(
    identity: String,
    catalog: IdentityFaceMotionCatalog
  ) -> IdentityFaceDescriptor {
    let bytes = seed(for: identity)
    let hue = unit(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
    let saturation = 0.84 + unit(bytes[2]) * 0.16
    var lightness = 0.50 + unit(bytes[3]) * 0.08
    var color = hslColor(hue: hue, saturation: saturation, lightness: lightness)

    // Eyes are black and sit on this circle, so the color stays vivid and
    // bright enough for them to read.
    while color.contrastRatio(with: .black) < 4.5, lightness < 0.78 {
      lightness = min(0.78, lightness + 0.02)
      color = hslColor(hue: hue, saturation: saturation, lightness: lightness)
    }

    let emotionSelector = UInt16(bytes[7]) << 8 | UInt16(bytes[14])
    let gestureSelector = UInt16(bytes[15]) << 8 | UInt16(bytes[16])
    let emotion = catalog.emotion(selector: emotionSelector)

    return IdentityFaceDescriptor(
      version: .v1,
      color: color,
      eyeDiameterRatio: catalog.eyeDiameterRatio,
      eyeCenterSpacingRatio: 0.34 + unit(bytes[5]) * 0.13,
      eyeVerticalOffsetRatio: -0.12 + unit(bytes[6]) * 0.16,
      emotionID: emotion.id,
      motionAmplitudeRatio: 0.042 + unit(bytes[8]) * 0.036,
      motionDirection: bytes[9].isMultiple(of: 2) ? 1 : -1,
      gestureSelector: gestureSelector,
      initialDelay: 0.9 + unit(bytes[10]) * 3.8,
      idleDuration: 2.8 + unit(bytes[11]) * 4.2,
      movementDuration: 0.14 + unit(bytes[12]) * 0.14,
      holdDuration: 0.22 + unit(bytes[13]) * 0.48
    )
  }

  private static func canonicalIdentity(_ identity: String) -> String {
    let canonical = PublicKeyIdentity.avatarKey(from: identity)
    return canonical.isEmpty ? "a:identity-face:anonymous" : canonical
  }

  private static func seed(for identity: String) -> [UInt8] {
    let canonical = canonicalIdentity(identity)
    return Array(SHA256.hash(data: Data("a:identity-face:v1:\(canonical)".utf8)))
  }

  private static func hslColor(
    hue: Double,
    saturation: Double,
    lightness: Double
  ) -> IdentityFaceColor {
    let chroma = (1 - abs(2 * lightness - 1)) * saturation
    let sector = hue * 6
    let intermediate = chroma * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1))
    let components: (Double, Double, Double)

    switch sector {
    case 0..<1: components = (chroma, intermediate, 0)
    case 1..<2: components = (intermediate, chroma, 0)
    case 2..<3: components = (0, chroma, intermediate)
    case 3..<4: components = (0, intermediate, chroma)
    case 4..<5: components = (intermediate, 0, chroma)
    default: components = (chroma, 0, intermediate)
    }

    let match = lightness - chroma / 2
    return IdentityFaceColor(
      red: byte(components.0 + match),
      green: byte(components.1 + match),
      blue: byte(components.2 + match)
    )
  }

  private static func unit(_ value: UInt8) -> Double {
    Double(value) / Double(UInt8.max)
  }

  private static func unit(_ value: UInt16) -> Double {
    Double(value) / Double(UInt16.max)
  }

  private static func byte(_ value: Double) -> UInt8 {
    UInt8((min(max(value, 0), 1) * 255).rounded())
  }
}

struct IdentityFaceAvatarView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  private let catalog: IdentityFaceMotionCatalog
  private let descriptor: IdentityFaceDescriptor
  private let animatesEyes: Bool
  private let isPlaceholder: Bool

  @State private var gazeOffset = CGSize.zero
  @State private var eyeOpenAmount: CGFloat = 1
  @State private var isVisible = false

  init(
    identity: String,
    version: IdentityFaceVersion = .current,
    animatesEyes: Bool = true,
    isPlaceholder: Bool = false
  ) {
    let catalog = IdentityFaceMotionCatalog.v1
    self.catalog = catalog
    descriptor = IdentityFaceDescriptor(identity: identity, version: version, catalog: catalog)
    self.animatesEyes = animatesEyes
    self.isPlaceholder = isPlaceholder
  }

  var body: some View {
    GeometryReader { proxy in
      let side = min(proxy.size.width, proxy.size.height)
      let eyeDiameter = side * descriptor.eyeDiameterRatio
      let eyeWidth = eyeDiameter * 0.78
      let eyeHeight = eyeDiameter * 1.62
      let eyeGap = max(0, side * descriptor.eyeCenterSpacingRatio - eyeWidth)

      ZStack {
        Circle()
          .fill(isPlaceholder ? SkeletonTone.resting : descriptor.color.swiftUIColor)

        HStack(spacing: eyeGap) {
          eye
            .frame(width: eyeWidth, height: eyeHeight)
          eye
            .frame(width: eyeWidth, height: eyeHeight)
        }
        .offset(
          x: gazeOffset.width * side,
          y: (descriptor.eyeVerticalOffsetRatio + gazeOffset.height) * side
        )
      }
      .frame(width: side, height: side)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .aspectRatio(1, contentMode: .fit)
    .accessibilityHidden(true)
    .onAppear { isVisible = true }
    .onDisappear { isVisible = false }
    .task(id: shouldAnimate) {
      guard shouldAnimate else {
        resetEyes()
        return
      }
      await animateEyes()
    }
  }

  private var eye: some View {
    Capsule()
      .fill(Color.black)
      .scaleEffect(y: eyeOpenAmount, anchor: .center)
  }

  private var shouldAnimate: Bool {
    !isPlaceholder && animatesEyes && isVisible && scenePhase == .active && !reduceMotion
  }

  @MainActor
  private func animateEyes() async {
    guard let emotion = catalog.emotion(id: descriptor.emotionID) else {
      resetEyes()
      return
    }

    do {
      try await sleep(for: descriptor.initialDelay)
      var cycle = 0

      while !Task.isCancelled {
        let gesture = catalog.gesture(
          in: emotion,
          selector: descriptor.gestureSelector,
          cycle: cycle
        )
        let alternator: Double = cycle.isMultiple(of: 2) ? 1 : -1

        for step in gesture.steps {
          try Task.checkCancellation()
          let duration = descriptor.movementDuration * step.durationScale
          let curve = step.curve
          withAnimation(
            .timingCurve(curve.x1, curve.y1, curve.x2, curve.y2, duration: duration)
          ) {
            gazeOffset = CGSize(
              width: step.x * descriptor.motionAmplitudeRatio
                * descriptor.motionDirection * alternator,
              height: step.y * descriptor.motionAmplitudeRatio
            )
          }
          try await sleep(for: duration + descriptor.holdDuration * step.holdScale)
        }

        try await blink()
        if (cycle + Int(descriptor.gestureSelector % 5)).isMultiple(of: 4) {
          try await sleep(for: 0.16)
          try await blink()
        }

        cycle += 1
        let breathingRoom = descriptor.idleDuration + Double(cycle % 3) * 0.35
        try await sleep(for: breathingRoom)
      }
    } catch is CancellationError {
      resetEyes()
    } catch {
      resetEyes()
    }
  }

  @MainActor
  private func blink() async throws {
    try await setEyeOpenAmount(0.14, duration: 0.08)
    try await setEyeOpenAmount(1, duration: 0.12)
  }

  @MainActor
  private func setEyeOpenAmount(_ amount: CGFloat, duration: Double) async throws {
    withAnimation(.easeInOut(duration: duration)) {
      eyeOpenAmount = amount
    }
    try await sleep(for: duration)
  }

  @MainActor
  private func resetEyes() {
    var transaction = Transaction()
    transaction.disablesAnimations = true
    withTransaction(transaction) {
      gazeOffset = .zero
      eyeOpenAmount = 1
    }
  }

  private func sleep(for seconds: Double) async throws {
    try await Task<Never, Never>.sleep(
      nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)
    )
  }
}

#Preview("Identity faces") {
  LazyVGrid(columns: Array(repeating: GridItem(.fixed(72), spacing: 16), count: 4), spacing: 16) {
    ForEach(0..<20) { index in
      IdentityFaceAvatarView(identity: "identity-face-preview-\(index)")
        .frame(width: 72, height: 72)
    }
  }
  .padding()
  .background(Color(.systemBackground))
}
