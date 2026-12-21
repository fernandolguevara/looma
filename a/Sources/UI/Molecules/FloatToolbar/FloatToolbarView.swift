// a

import SwiftData
import SwiftUI

/// Leading account avatar button that opens the stored-key switcher, relays,
/// and settings sheet on compact layouts.
struct AccountMenuToolbarButton: View {
  @EnvironmentObject var keyManager: KeyManager
  let action: () -> Void

  private var toolbarPublicKey: String {
    keyManager.publicKey(for: keyManager.selectedKey) ?? keyManager.pendingPublicKey
  }

  private var toolbarPublicKeyHex: String? {
    keyManager.publicKeyHex(for: keyManager.selectedKey)
      ?? PublicKeyIdentity.publicKeyHex(from: keyManager.pendingPublicKey)
  }

  var body: some View {
    Button(action: action) {
      ToolbarAvatarView(
        publicKey: toolbarPublicKey,
        publicKeyHex: toolbarPublicKeyHex,
        size: 32
      )
      .overlay {
        Circle()
          .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
      }
      .frame(width: 36, height: 36)
      .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("Account Menu")
  }
}

/// Trailing compose button for creating a new post from primary screens.
struct NewPostToolbarButton: View {
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      Image(systemName: "plus")
    }
    .accessibilityLabel("New Post")
  }
}

private struct PrimaryRootChromeToolbarModifier: ViewModifier {
  let onMenuTap: (() -> Void)?
  let onNewPostTap: (() -> Void)?

  func body(content: Content) -> some View {
    content.toolbar {
      if let onMenuTap {
        ToolbarItem(placement: .topBarLeading) {
          AccountMenuToolbarButton(action: onMenuTap)
        }
        .sharedBackgroundVisibility(.hidden)
      }

      if let onNewPostTap {
        ToolbarItem(placement: .topBarTrailing) {
          NewPostToolbarButton(action: onNewPostTap)
        }
      }
    }
  }
}

extension View {
  func primaryRootChromeToolbar(
    onMenuTap: (() -> Void)?,
    onNewPostTap: (() -> Void)?
  ) -> some View {
    modifier(
      PrimaryRootChromeToolbarModifier(
        onMenuTap: onMenuTap,
        onNewPostTap: onNewPostTap
      )
    )
  }
}

private struct ToolbarAvatarView: View {
  @Query private var userProfiles: [RUserProfile]

  let publicKey: String
  let size: CGFloat

  init(publicKey: String, publicKeyHex: String?, size: CGFloat) {
    self.publicKey = publicKey
    self.size = size
    let publicKeyHex = publicKeyHex ?? ""
    _userProfiles = Query(
      filter: #Predicate<RUserProfile> { profile in
        profile.publicKey == publicKeyHex
      }
    )
  }

  var body: some View {
    AvatarView(publicKey: publicKey, url: userProfiles.first?.avatarUrl, size: size)
  }
}

struct PrimaryChromeToolbarButtons_Previews: PreviewProvider {
  static var previews: some View {
    NavigationStack {
      Text("Preview")
        .toolbar {
          ToolbarItem(placement: .topBarLeading) {
            AccountMenuToolbarButton {}
          }
          .sharedBackgroundVisibility(.hidden)

          ToolbarItem(placement: .topBarTrailing) {
            NewPostToolbarButton {}
          }
        }
    }
    .environmentObject(KeyManager())
  }
}
