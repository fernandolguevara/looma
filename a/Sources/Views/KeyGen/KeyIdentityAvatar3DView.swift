import RealityKit
import SwiftUI
import UIKit

/// A small, non-interactive 3D identity stage for the key screens: Welcome,
/// Add Key and a stored key's detail. Feeds and lists keep the lightweight 2D
/// identity renderer. It fills the frame it is given; the ground shadow scales
/// with that frame.
struct KeyIdentityAvatar3DView: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase

  let identity: String
  let isPlaceholder: Bool

  @State private var stage = KeyIdentityAvatar3DStage()
  @State private var isVisible = false
  @State private var sceneIsReady = false

  private var descriptor: IdentityFaceDescriptor {
    IdentityFaceDescriptor(identity: identity)
  }

  private var idleAnimationID: IdleAnimationID {
    IdleAnimationID(
      identity: identity,
      shouldAnimate: sceneIsReady && scenePhase == .active && !reduceMotion
    )
  }

  private var shouldBreathe: Bool {
    isVisible && idleAnimationID.shouldAnimate
  }

  var body: some View {
    ZStack {
      GroundShadow()

      RealityView { content in
        content.camera = .virtual
        await stage.prepareLighting()
        guard !Task.isCancelled else { return }
        stage.apply(descriptor: descriptor, isPlaceholder: isPlaceholder)
        stage.install(in: &content)
        sceneIsReady = true
      } update: { content in
        content.camera = .virtual
        stage.apply(descriptor: descriptor, isPlaceholder: isPlaceholder)
        stage.setBreathing(shouldBreathe)
      }
      .realityViewCameraControls(.none)
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
    .onAppear { isVisible = true }
    .onDisappear {
      isVisible = false
      stage.setBreathing(false)
    }
    .task(id: sceneIsReady ? identity : nil) {
      guard sceneIsReady else { return }
      await stage.playEntrance(reduceMotion: reduceMotion)
    }
    .task(id: idleAnimationID) {
      guard idleAnimationID.shouldAnimate else {
        stage.resetEyes()
        return
      }

      await stage.animateEyes(descriptor: descriptor)
    }
  }
}

private extension KeyIdentityAvatar3DView {
  struct IdleAnimationID: Hashable {
    let identity: String
    let shouldAnimate: Bool
  }

  /// The soft contact shadow under the character, drawn for a 112-point
  /// stage and scaled to the stage it sits in.
  struct GroundShadow: View {
    private static let designSide: CGFloat = 112

    var body: some View {
      GeometryReader { proxy in
        let scale = min(proxy.size.width, proxy.size.height) / Self.designSide
        Ellipse()
          .fill(.black.opacity(0.16))
          .frame(width: 72 * scale, height: 13 * scale)
          .blur(radius: 5 * scale)
          .position(x: proxy.size.width / 2, y: proxy.size.height / 2 + 43 * scale)
      }
    }
  }
}

@MainActor
private final class KeyIdentityAvatar3DStage {
  private enum Layout {
    static let bodyRadius: Float = 0.5
    static let eyeAspect: Float = 2.4
    static let eyeDepthScale: Float = 0.62
    static let eyeInset: Float = 0.006
  }

  private let sceneRoot = Entity()
  private let characterRoot = Entity()
  // Gaze and blink animate below this pivot, so expressions never restart a breath.
  private let breathingRoot = Entity()
  private let eyesRoot = Entity()
  private let body: ModelEntity
  private let leftEye: ModelEntity
  private let rightEye: ModelEntity

  private var breathingPlayback: AnimationPlaybackController?
  private var lightingPrepared = false

  private var currentDescriptor: IdentityFaceDescriptor?
  private var currentIsPlaceholder = false
  private var eyeWidth: Float = 0.08
  private var eyeSpacing: Float = 0.25
  private var eyeBaseY: Float = 0.06

  init() {
    var eyeMaterial = PhysicallyBasedMaterial()
    eyeMaterial.baseColor = .init(tint: .init(white: 0.10, alpha: 1))
    eyeMaterial.metallic = 0.0
    eyeMaterial.roughness = 0.65
    eyeMaterial.specular = 0.24
    eyeMaterial.clearcoat = 0.0

    body = ModelEntity(
      mesh: .generateSphere(radius: Layout.bodyRadius),
      materials: [Self.bodyMaterial(color: .init(white: 0.62, alpha: 1))]
    )

    // A unit-width capsule has straight sides and semicircular ends.
    let eyeMesh = MeshResource(shape: .generateCapsule(height: Layout.eyeAspect, radius: 0.5))
    leftEye = ModelEntity(mesh: eyeMesh, materials: [eyeMaterial])
    rightEye = ModelEntity(mesh: eyeMesh, materials: [eyeMaterial])

    configureHierarchy()
    configureCamera()
    setEyes(gazeX: 0, gazeY: 0, openAmount: 1)
  }

  func install(in content: inout RealityViewCameraContent) {
    content.add(sceneRoot)
    content.cameraTarget = characterRoot
  }

  func apply(descriptor: IdentityFaceDescriptor, isPlaceholder: Bool) {
    guard currentDescriptor != descriptor || currentIsPlaceholder != isPlaceholder else {
      return
    }

    currentDescriptor = descriptor
    currentIsPlaceholder = isPlaceholder

    func pastelChannel(_ component: UInt8) -> CGFloat {
      0.86 * (CGFloat(component) / 255) + 0.13
    }

    let bodyColor = isPlaceholder
      ? UIColor(white: 0.62, alpha: 1)
      : UIColor(
        red: pastelChannel(descriptor.color.red),
        green: pastelChannel(descriptor.color.green),
        blue: pastelChannel(descriptor.color.blue),
        alpha: 1
      )

    body.model?.materials = [Self.bodyMaterial(color: bodyColor)]

    eyeWidth = Float(descriptor.eyeDiameterRatio) * 0.57
    eyeSpacing = Float(descriptor.eyeCenterSpacingRatio) * 0.62
    eyeBaseY = 0.04 - Float(descriptor.eyeVerticalOffsetRatio) * 0.6
    resetEyes()
  }

  func playEntrance(reduceMotion: Bool) async {
    characterRoot.stopAllAnimations(recursive: false)
    eyesRoot.stopAllAnimations(recursive: true)

    let finalCharacterTransform = Transform.identity
    let finalEyesTransform = eyesRootTransform(gazeX: 0, gazeY: 0)

    guard !reduceMotion else {
      characterRoot.transform = finalCharacterTransform
      eyesRoot.transform = finalEyesTransform
      setEyeOpenAmount(1)
      return
    }

    characterRoot.transform = Transform(
      scale: SIMD3<Float>(repeating: 0.76),
      rotation: Transform.identity.rotation,
      translation: [0, -0.13, 0]
    )
    eyesRoot.transform = finalEyesTransform
    setEyeOpenAmount(0.12)

    let overshoot = Transform(
      scale: SIMD3<Float>(repeating: 1.035),
      rotation: Transform.identity.rotation,
      translation: [0, 0.012, 0]
    )
    characterRoot.move(
      to: overshoot,
      relativeTo: sceneRoot,
      duration: 0.42,
      timingFunction: .cubicBezier(
        controlPoint1: [0.18, 0.78],
        controlPoint2: [0.24, 1]
      )
    )
    moveEyeOpenAmount(1, duration: 0.34, timingFunction: .easeOut)

    do {
      try await sleep(for: 0.4)
      characterRoot.move(
        to: finalCharacterTransform,
        relativeTo: sceneRoot,
        duration: 0.16,
        timingFunction: .easeInOut
      )
      try await sleep(for: 0.16)
    } catch {
      return
    }
  }

  func setBreathing(_ enabled: Bool) {
    guard enabled else {
      breathingPlayback?.stop()
      breathingPlayback = nil
      breathingRoot.transform = .identity
      return
    }
    guard breathingPlayback == nil, let animation = Self.breathingAnimation else { return }
    breathingPlayback = breathingRoot.playAnimation(animation)
  }

  private static let breathingAnimation: AnimationResource? = {
    var inhale = Transform.identity
    var exhale = Transform.identity
    // Arc the eye pair over the sphere, with a slower release past neutral.
    inhale.rotation = simd_quatf(angle: -0.095, axis: [1, 0, 0])
    exhale.rotation = simd_quatf(angle: 0.034, axis: [1, 0, 0])
    return try? AnimationResource.sequence(with: [
      motionPhase(from: .identity, to: inhale, duration: 1.4),
      motionPhase(from: inhale, to: exhale, duration: 2.5),
      motionPhase(from: exhale, to: .identity, duration: 1.0)
    ]).repeat()
  }()

  private static func motionPhase(
    from: Transform,
    to: Transform,
    duration: TimeInterval
  ) throws -> AnimationResource {
    try AnimationResource.generate(with: FromToByAnimation(
      from: from,
      to: to,
      duration: duration,
      timing: .easeInOut,
      bindTarget: .transform
    ))
  }

  func animateEyes(descriptor: IdentityFaceDescriptor) async {
    let catalog = IdentityFaceMotionCatalog.v1
    guard let emotion = catalog.emotion(id: descriptor.emotionID) else {
      resetEyes()
      return
    }

    do {
      try await sleep(for: max(descriptor.initialDelay, 0.75))
      var cycle = 0

      while !Task.isCancelled {
        let gesture = catalog.gesture(
          in: emotion,
          selector: descriptor.gestureSelector,
          cycle: cycle
        )
        let alternator: Float = cycle.isMultiple(of: 2) ? 1 : -1

        for step in gesture.steps {
          try Task.checkCancellation()
          let duration = descriptor.movementDuration * step.durationScale
          let curve = step.curve
          let gazeX = Float(step.x * descriptor.motionAmplitudeRatio)
            * Float(descriptor.motionDirection) * alternator
          let gazeY = Float(step.y * descriptor.motionAmplitudeRatio)

          eyesRoot.move(
            to: eyesRootTransform(gazeX: gazeX, gazeY: gazeY),
            relativeTo: breathingRoot,
            duration: duration,
            timingFunction: .cubicBezier(
              controlPoint1: [Float(curve.x1), Float(curve.y1)],
              controlPoint2: [Float(curve.x2), Float(curve.y2)]
            )
          )
          try await sleep(for: duration + descriptor.holdDuration * step.holdScale)
        }

        try await blink()
        if (cycle + Int(descriptor.gestureSelector % 5)).isMultiple(of: 4) {
          try await sleep(for: 0.16)
          try await blink()
        }

        cycle += 1
        try await sleep(for: descriptor.idleDuration + Double(cycle % 3) * 0.35)
      }
    } catch {
      return
    }
  }

  func resetEyes() {
    eyesRoot.stopAllAnimations(recursive: true)
    setEyes(gazeX: 0, gazeY: 0, openAmount: 1)
  }

  private func configureHierarchy() {
    sceneRoot.name = "Key identity scene"
    characterRoot.name = "Key identity character"
    eyesRoot.name = "Eyes"
    body.name = "Body"
    leftEye.name = "Left eye"
    rightEye.name = "Right eye"

    sceneRoot.addChild(characterRoot)
    characterRoot.addChild(body)
    characterRoot.addChild(breathingRoot)
    breathingRoot.addChild(eyesRoot)
    eyesRoot.addChild(leftEye)
    eyesRoot.addChild(rightEye)
  }

  private func configureCamera() {
    let camera = PerspectiveCamera()
    camera.name = "Key identity camera"
    camera.camera = PerspectiveCameraComponent(
      near: 0.01,
      far: 20,
      fieldOfViewInDegrees: 30
    )
    camera.look(at: .zero, from: [0, 0, 2.35], relativeTo: sceneRoot)
    sceneRoot.addChild(camera)
  }

  func prepareLighting() async {
    guard !lightingPrepared else { return }
    let environment = await Self.studioEnvironment.value
    guard !Task.isCancelled, !lightingPrepared else { return }
    lightingPrepared = true

    let keyLight = SpotLight()
    keyLight.name = "Eye relief light"
    keyLight.light = SpotLightComponent(
      color: UIColor(red: 1, green: 0.93, blue: 0.86, alpha: 1),
      intensity: environment == nil ? 4_500 : 2_400,
      innerAngleInDegrees: 48,
      outerAngleInDegrees: 72,
      attenuationRadius: 5
    )
    keyLight.shadow = SpotLightComponent.Shadow()
    keyLight.look(
      at: [0, 0, 0],
      from: [-1.9, 1.5, 1.5],
      relativeTo: sceneRoot
    )
    sceneRoot.addChild(keyLight)

    if let environment {
      let studioLight = Entity()
      studioLight.name = "Studio environment"
      studioLight.components.set(ImageBasedLightComponent(
        source: .single(environment),
        intensityExponent: 1.9
      ))
      sceneRoot.addChild(studioLight)

      for part in [body, leftEye, rightEye] {
        part.components.set(ImageBasedLightReceiverComponent(imageBasedLight: studioLight))
      }
    } else {
      let fillLight = DirectionalLight()
      fillLight.light = DirectionalLightComponent(color: .white, intensity: 900)
      fillLight.look(at: .zero, from: [1.4, 0.5, 1.4], relativeTo: sceneRoot)
      sceneRoot.addChild(fillLight)
    }
  }

  private func eyesRootTransform(gazeX: Float, gazeY: Float) -> Transform {
    // Rotate around the body center so the eyes follow its surface as they look around.
    let direction = simd_normalize(SIMD3<Float>(gazeX, -gazeY, Layout.bodyRadius))
    return Transform(
      scale: .one,
      rotation: simd_quatf(from: [0, 0, 1], to: direction),
      translation: .zero
    )
  }

  private func setEyes(gazeX: Float, gazeY: Float, openAmount: Float) {
    eyesRoot.transform = eyesRootTransform(gazeX: gazeX, gazeY: gazeY)
    setEyeOpenAmount(openAmount)
  }

  private func setEyeOpenAmount(_ amount: Float) {
    leftEye.transform = eyeTransform(x: -eyeSpacing / 2, openAmount: amount)
    rightEye.transform = eyeTransform(x: eyeSpacing / 2, openAmount: amount)
  }

  private func eyeTransform(x: Float, openAmount: Float) -> Transform {
    let radius = Layout.bodyRadius
    let z = sqrt(radius * radius - x * x - eyeBaseY * eyeBaseY)
    let normal = SIMD3<Float>(x, eyeBaseY, z) / radius
    return Transform(
      scale: [eyeWidth, eyeWidth * openAmount, eyeWidth * Layout.eyeDepthScale],
      rotation: simd_quatf(from: [0, 0, 1], to: normal),
      translation: normal * (radius - Layout.eyeInset)
    )
  }

  private func blink() async throws {
    moveEyeOpenAmount(0.1, duration: 0.08)
    try await sleep(for: 0.08)
    moveEyeOpenAmount(1, duration: 0.12)
    try await sleep(for: 0.12)
  }

  private func moveEyeOpenAmount(
    _ amount: Float,
    duration: TimeInterval,
    timingFunction: AnimationTimingFunction = .easeInOut
  ) {
    leftEye.move(
      to: eyeTransform(x: -eyeSpacing / 2, openAmount: amount),
      relativeTo: eyesRoot,
      duration: duration,
      timingFunction: timingFunction
    )
    rightEye.move(
      to: eyeTransform(x: eyeSpacing / 2, openAmount: amount),
      relativeTo: eyesRoot,
      duration: duration,
      timingFunction: timingFunction
    )
  }

  private static func bodyMaterial(color: UIColor) -> PhysicallyBasedMaterial {
    var material = PhysicallyBasedMaterial()
    material.baseColor = .init(tint: color)
    material.metallic = 0.0
    material.roughness = 0.72
    material.specular = 0.20
    material.clearcoat = 0.0
    return material
  }

  // This map describes light arriving from around the model, in scene coordinates.
  private static let studioEnvironment = Task<EnvironmentResource?, Never> { @MainActor in
    let width = 256
    let height = 128
    let key = simd_normalize(SIMD3<Float>(-0.65, 0.7, 0.5))
    let rim = simd_normalize(SIMD3<Float>(0.35, 0.65, -0.65))
    let warm = SIMD3<Float>(1, 0.86, 0.72)
    let cool = SIMD3<Float>(0.72, 0.85, 1)
    var pixels = [UInt8](repeating: 255, count: width * height * 4)

    for y in 0..<height {
      let latitude = (0.5 - (Float(y) + 0.5) / Float(height)) * .pi
      for x in 0..<width {
        let longitude = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * .pi
        let ray = SIMD3<Float>(cos(latitude) * sin(longitude), sin(latitude), cos(latitude) * cos(longitude))
        let ambient = 0.10 + 0.18 * max(0, ray.y)
        let keyLight = 0.64 * pow(max(0, simd_dot(ray, key)), 6)
        let rimLight = 0.34 * pow(max(0, simd_dot(ray, rim)), 8)
        let light = SIMD3<Float>(repeating: ambient) + keyLight * warm + rimLight * cool
        let index = (y * width + x) * 4
        for channel in 0..<3 {
          pixels[index + channel] = UInt8((min(1, light[channel]) * 255).rounded())
        }
      }
    }

    guard let space = CGColorSpace(name: CGColorSpace.linearSRGB),
      let provider = CGDataProvider(data: Data(pixels) as CFData),
      let image = CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: width * 4, space: space,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
      )
    else { return nil }

    return try? await EnvironmentResource(equirectangular: image)
  }

  private func sleep(for seconds: TimeInterval) async throws {
    try await Task<Never, Never>.sleep(
      nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)
    )
  }
}
