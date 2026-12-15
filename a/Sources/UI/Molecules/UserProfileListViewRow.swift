// a

import SwiftUI

struct UserProfileListViewRow: View {

  let userProfile: RUserProfile
  /// An optional line under the name, such as why the account is listed.
  var detail: Text? = nil

  var body: some View {
    HStack(spacing: 12) {
      AvatarView(publicKey: userProfile.publicKey, url: userProfile.avatarUrl, size: 44)

      VStack(alignment: .leading, spacing: 3) {
        Text(displayName)
          .font(.body.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(1)

        if userProfile.name.isValidName() {
          Text(shortPublicKey)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }

        if let detail {
          detail
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(.vertical, 4)
    .accessibilityElement(children: .combine)
  }

  private var displayName: String {
    userProfile.name.isValidName() ? userProfile.name : shortPublicKey
  }

  private var shortPublicKey: String {
    (bech32_pubkey(userProfile.publicKey) ?? userProfile.publicKey)
      .accordionString(index: 10)
  }
}

// USER NAME INFO HORIZONTAL FOR PRINCIAPL ITEM ON TOOLBAR
struct UserProfileNavigationTitle: View {

  let userProfile: RUserProfile

  var body: some View {
    HStack {

      // AVATAR
      AvatarView(publicKey: userProfile.publicKey, url: userProfile.avatarUrl, size: 30)

      // USERNAME
      HStack {
        if userProfile.name.isValidName() {
          Text(userProfile.name)
            .font(.system(.subheadline, weight: .bold))
        }

        // PUBKEY
        HStack(alignment: .center, spacing: 2) {
          Text(userProfile.publicKey.prefix(8))
          Image(systemName: "key.horizontal")
        }
        .font(.caption)
        .foregroundColor(.secondary)
      }
    }
  }
}

struct UserProfileListViewRow_Previews: PreviewProvider {
  static var previews: some View {
    NavigationStack {
      List {
        UserProfileListViewRow(userProfile: RUserProfile.preview)
      }
      .listStyle(.plain)
      .navigationTitle("Profiles")
    }
  }
}
