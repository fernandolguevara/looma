// a

import SwiftData
import SwiftUI

struct FollowingView: View {

  @EnvironmentObject var nostrData: NostrData
  @EnvironmentObject private var contentSafety: ContentSafetyStore
  let publicKey: String
  @Query var contactLists: [RContactList]
  @State private var rowLimit = ContactProfileListContent.pageSize

  init(publicKey: String) {
    self.publicKey = publicKey

    let profilePublicKey = publicKey
    var contactListDescriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == profilePublicKey }
    )
    contactListDescriptor.fetchLimit = 1
    _contactLists = Query(contactListDescriptor)
  }

  init(userProfile: RUserProfile) {
    self.init(publicKey: userProfile.publicKey)
  }

  private var contactList: RContactList? {
    contactLists.first
  }

  private var followingKeys: [String] {
    (contactList?.effectiveFollowingPublicKeys ?? [])
      .filter { !contentSafety.isBlocked($0) }
  }

  var body: some View {
    let keys = followingKeys
    Group {
      if contactList?.hasResolvedFollowing != true {
        ContactProfileListLoadingView(title: "Loading following")
      } else if keys.isEmpty {
        ContentUnavailableView(
          "No Following",
          systemImage: "person.2",
          description: Text("This account is not following anyone yet.")
        )
      } else {
        ContactProfileListContent(
          keys: Array(keys.prefix(rowLimit)),
          prefetchKeys: Array(keys.dropFirst(rowLimit).prefix(ContactProfileListContent.pageSize)),
          totalCount: keys.count,
          onRequestNextPage: {
            rowLimit = min(rowLimit + ContactProfileListContent.pageSize, keys.count)
          }
        )
      }
    }
    .task(id: publicKey) {
      nostrData.fetchContactList(forPublicKey: publicKey)
    }
    .navigationTitle("Following")
    .navigationBarTitleDisplayMode(.inline)
  }
}

struct ContactProfileListLoadingView: View {
  let title: String

  var body: some View {
    List {
      HStack(spacing: 10) {
        ProgressView()
          .controlSize(.small)
        Text(title)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: 44, alignment: .center)
      .listRowSeparator(.hidden)
      .accessibilityElement(children: .combine)
      .accessibilityLabel(title)
    }
    .listStyle(.insetGrouped)
  }
}

struct ContactProfileListContent: View {
  static let pageSize = 40

  @EnvironmentObject private var nostrData: NostrData
  @Query private var profiles: [RUserProfile]

  let keys: [String]
  /// The page after the visible one: its metadata is requested ahead of time
  /// so names are already there when the rows scroll in.
  let prefetchKeys: [String]
  let totalCount: Int
  let onRequestNextPage: () -> Void
  let detail: (String) -> Text?
  let showsCopyMenu: Bool

  init(
    keys: [String],
    prefetchKeys: [String] = [],
    totalCount: Int,
    onRequestNextPage: @escaping () -> Void,
    detail: @escaping (String) -> Text? = { _ in nil },
    showsCopyMenu: Bool = false
  ) {
    self.keys = keys
    self.prefetchKeys = prefetchKeys
    self.totalCount = totalCount
    self.onRequestNextPage = onRequestNextPage
    self.detail = detail
    self.showsCopyMenu = showsCopyMenu

    let keySet = Set(keys + prefetchKeys)
    _profiles = Query(filter: #Predicate<RUserProfile> { keySet.contains($0.publicKey) })
  }

  var body: some View {
    let profilesByKey = Dictionary(
      profiles.map { ($0.publicKey, $0) },
      uniquingKeysWith: { first, _ in first }
    )

    List {
      ForEach(keys, id: \.self) { key in
        NavigationLink(value: AppNavigation.Route.profile(publicKey: key)) {
          UserProfileListViewRow(
            userProfile: profilesByKey[key] ?? .createEmpty(withPublicKey: key),
            detail: detail(key)
          )
        }
        .contextMenu {
          if showsCopyMenu {
            if let npub = bech32_pubkey(key) {
              Button("Copy npub", systemImage: "doc.on.doc") { copy(npub) }
            }
            Button("Copy hex key", systemImage: "doc.on.doc") { copy(key) }
          }
        }
        .id(key)
      }

      if keys.count < totalCount {
        HStack {
          Spacer()
          ProgressView()
            .controlSize(.small)
          Spacer()
        }
        .listRowSeparator(.hidden)
        .accessibilityLabel("Loading more profiles")
        .onAppear(perform: onRequestNextPage)
      }
    }
    .listStyle(.insetGrouped)
    .task(id: keys + prefetchKeys) {
      await hydrateVisibleProfiles()
    }
  }

  // A row menu can copy a second representation of the key, which text
  // selection cannot.
  private func copy(_ value: String) {
    UIPasteboard.general.string = value
  }

  private func hydrateVisibleProfiles() async {
    guard nostrData.isNetworkEnabled else { return }
    let hydratedKeys = Set(
      profiles.filter(\.hasFeedDisplayMetadata).map(\.publicKey)
    )
    let missingKeys = (keys + prefetchKeys).filter { !hydratedKeys.contains($0) }
    await ProfileMetadataHydrator.shared.hydrateAll(
      publicKeys: missingKeys,
      nostrData: nostrData
    )
  }
}

struct FollowingView_Previews: PreviewProvider {
  static var previews: some View {
    FollowingView(publicKey: "abc")
      .environmentObject(NostrData.shared)
      .environmentObject(ContentSafetyStore())
      .modelContainer(NostrData.shared.modelContainer)
  }
}
