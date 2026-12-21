// a

import LocalAuthentication
import SwiftUI

enum KeyAccessAuthenticator {
  static func authenticate(reason: String) async -> Bool {
    let context = LAContext()
    context.localizedCancelTitle = "Cancel"
    context.localizedFallbackTitle = "Use Passcode"

    var error: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
      return false
    }

    return await withCheckedContinuation { continuation in
      context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) {
        success,
        _ in
        continuation.resume(returning: success)
      }
    }
  }

  static var isAvailable: Bool {
    let context = LAContext()
    var error: NSError?
    return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
  }
}

struct KeyManagerSecuredView: View {
  var body: some View {
    KeyAccessGate(
      title: "Unlock Keys",
      message: "Use Face ID, Touch ID, or your device passcode to manage saved keys.",
      reason: "Unlock saved keys.",
      navigationTitle: "Keys"
    ) {
      KeyManagerView()
    }
  }
}

struct KeyAccessGate<Content: View>: View {
  let title: String
  let message: String
  let reason: String
  let navigationTitle: String
  let content: Content

  @Environment(\.scenePhase) private var scenePhase
  @State private var isUnlocked = false
  @State private var isAuthenticating = false
  @State private var authenticationMessage: String?

  init(
    title: String,
    message: String,
    reason: String,
    navigationTitle: String,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.message = message
    self.reason = reason
    self.navigationTitle = navigationTitle
    self.content = content()
  }

  var body: some View {
    Group {
      if isUnlocked {
        content
      } else {
        lockedView
      }
    }
    .onAppear(perform: authenticate)
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        isUnlocked = false
      }
    }
  }

  private var lockedView: some View {
    VStack(spacing: 18) {
        Image(systemName: "lock.shield")
          .font(.system(size: 46, weight: .regular))
          .foregroundStyle(.secondary)

        VStack(spacing: 7) {
          Text(title)
            .font(.title3.weight(.semibold))

          Text(message)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 310)
        }

        if let authenticationMessage {
          Text(authenticationMessage)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 300)
        }

        Button(action: authenticate) {
          HStack(spacing: 8) {
            if isAuthenticating {
              ProgressView()
            }
            Text(isAuthenticating ? "Unlocking" : "Unlock")
              .fontWeight(.semibold)
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isAuthenticating || !KeyAccessAuthenticator.isAvailable)
        .frame(maxWidth: 260)
    }
    .padding(28)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .navigationTitle(navigationTitle)
    .navigationBarTitleDisplayMode(.inline)
  }

  private func authenticate() {
    guard !isUnlocked && !isAuthenticating else { return }

    guard KeyAccessAuthenticator.isAvailable else {
      authenticationMessage = "Set a device passcode to protect saved keys."
      return
    }

    isAuthenticating = true
    authenticationMessage = nil

    Task {
      let didAuthenticate = await KeyAccessAuthenticator.authenticate(reason: reason)

      await MainActor.run {
        isAuthenticating = false
        isUnlocked = didAuthenticate
        authenticationMessage = didAuthenticate ? nil : "Authentication was canceled."
      }
    }
  }
}

/// Protects an account-scoped screen with the policy of one action.
/// Unlike a one-off signing prompt, this creates a transient KeyManager grant
/// so child screens and the eventual save can share the same authentication.
struct SigningActionAccessGate<Content: View>: View {
  let action: SigningAction
  let scope: UUID?
  let isActive: Bool
  let title: String
  let message: String
  let navigationTitle: String
  let content: Content

  @EnvironmentObject private var keyManager: KeyManager
  @Environment(\.scenePhase) private var scenePhase
  @State private var isAuthenticating = false
  @State private var authenticationMessage: String?

  init(
    action: SigningAction,
    scope: UUID? = nil,
    isActive: Bool = true,
    title: String,
    message: String,
    navigationTitle: String,
    @ViewBuilder content: () -> Content
  ) {
    self.action = action
    self.scope = scope
    self.isActive = isActive
    self.title = title
    self.message = message
    self.navigationTitle = navigationTitle
    self.content = content()
  }

  var body: some View {
    Group {
      if keyManager.hasAuthorizedAccess(for: action, scope: scope) {
        content
      } else {
        lockedView
      }
    }
    .task(id: authenticationContext) {
      guard isActive,
        scenePhase == .active,
        !keyManager.hasAuthorizedAccess(for: action, scope: scope)
      else {
        return
      }
      await authenticate()
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background {
        keyManager.clearAuthorizedAccess(for: action)
      }
    }
  }

  private var authenticationContext: String {
    "\(isActive):\(keyManager.selectedPublicKeyHex ?? "none"):\(keyManager.requiresAuthentication(for: action)):\(scenePhase == .active):\(scope?.uuidString ?? "global")"
  }

  private var lockedView: some View {
    ContentUnavailableView {
      Label(title, systemImage: "lock.shield")
    } description: {
      Text(message)
    } actions: {
      if isAuthenticating {
        ProgressView("Unlocking")
      } else {
        Button("Unlock", action: requestAuthentication)
          .buttonStyle(.borderedProminent)
          .disabled(!KeyAccessAuthenticator.isAvailable)
      }

      if let authenticationMessage {
        Text(authenticationMessage)
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
    .navigationTitle(navigationTitle)
    .navigationBarTitleDisplayMode(.inline)
  }

  private func requestAuthentication() {
    Task { await authenticate() }
  }

  @MainActor
  private func authenticate() async {
    guard !isAuthenticating,
      !keyManager.hasAuthorizedAccess(for: action, scope: scope)
    else {
      return
    }

    isAuthenticating = true
    authenticationMessage = nil
    let didAuthenticate = await keyManager.authorizeAccess(for: action, scope: scope)
    isAuthenticating = false
    authenticationMessage = didAuthenticate ? nil : "Authentication was canceled."
  }
}
