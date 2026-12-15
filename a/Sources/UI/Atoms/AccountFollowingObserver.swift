// a

import SwiftData
import SwiftUI

/// One account's NIP-02 follow list as views use it.
struct AccountFollowing: Equatable {
  let ownerPublicKey: String
  let publicKeys: [String]
  let publicKeySet: Set<String>
  let isResolved: Bool

  init(ownerPublicKey: String, publicKeys: [String]?) {
    self.ownerPublicKey = ownerPublicKey
    isResolved = publicKeys != nil
    self.publicKeys = publicKeys ?? []
    publicKeySet = Set(self.publicKeys.map { $0.lowercased() })
  }

  func follows(_ publicKey: String) -> Bool {
    publicKeySet.contains(publicKey.lowercased())
  }
}

/// Reads only one account's stored follow list and reports it. Crew's wider
/// circles store many other accounts' lists, so a screen that needs the
/// selected account's follows never queries every stored list. Give it the
/// account's identity (`.id(publicKey)`) so a key switch starts a new query.
struct AccountFollowingObserver: View {
  let publicKey: String
  let onChange: (AccountFollowing) -> Void
  @Query private var lists: [RContactList]

  init(publicKey: String, onChange: @escaping (AccountFollowing) -> Void) {
    self.publicKey = publicKey
    self.onChange = onChange
    let ownerPublicKey = publicKey
    var descriptor = FetchDescriptor<RContactList>(
      predicate: #Predicate { $0.publicKey == ownerPublicKey }
    )
    descriptor.fetchLimit = 1
    _lists = Query(descriptor)
  }

  private var resolvedKeys: [String]? {
    guard let list = lists.first, list.hasResolvedFollowing else { return nil }
    return list.effectiveFollowingPublicKeys
  }

  var body: some View {
    Color.clear
      .accessibilityHidden(true)
      .onChange(of: resolvedKeys, initial: true) { _, publicKeys in
        onChange(AccountFollowing(ownerPublicKey: publicKey, publicKeys: publicKeys))
      }
  }
}

extension View {
  /// Keeps `following` current with the stored follow list of `publicKey`.
  func observingFollowing(
    of publicKey: String?,
    into following: Binding<AccountFollowing?>
  ) -> some View {
    background {
      if let publicKey {
        AccountFollowingObserver(publicKey: publicKey) { following.wrappedValue = $0 }
          .id(publicKey)
      }
    }
  }
}
