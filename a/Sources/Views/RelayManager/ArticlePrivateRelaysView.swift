import NostrKit
import SwiftData
import SwiftUI

@MainActor
enum ArticlePrivateRelayTargets {
  static func writes(owner: String, relays: StoredRelays, context: ModelContext) -> [URL] {
    let published = PublishedRelayListStore.currentWriteURLs(ownerPublicKey: owner, modelContainer: context.container)
    if !published.isEmpty { return published }
    guard relays.activeOwnerPublicKey == owner else { return [] }
    return PublishedRelayListPolicy.normalizedRelayURLs(from: relays.writeRelayAddresses.joined(separator: ","))
  }
}

struct ArticlePrivateRelaysView: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var nostr: NostrData
  @Environment(\.modelContext) private var context
  @Environment(\.dismiss) private var dismiss
  @ObservedObject private var relays = NostrData.shared.storedRelays
  private let disk = ArticleDraftDisk()
  var onSave: () -> Void = {}
  @State private var urls: [URL] = []
  @State private var savedURLs: [URL] = []
  @State private var newURL = ""
  @State private var currentList: Event?
  @State private var isWorking = false
  @State private var error: String?

  var body: some View {
    Form {
      Section {
        ForEach(urls, id: \.self) { url in
          Text(url.absoluteString)
            .swipeActions {
              Button("Remove", systemImage: "trash", role: .destructive) { urls.removeAll { $0 == url } }
            }
        }
        HStack {
          TextField("wss://relay.example.com", text: $newURL)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onSubmit(add)
          Button("Add Private Relay", systemImage: "plus.circle.fill", action: add)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      } header: {
        Text("Private Relays")
      } footer: {
        Text("Drafts are encrypted for this account. Relay operators may see when they were saved. With no private relay, drafts stay on this device.")
      }
      Section {
        if isWorking { ProgressView() }
        if let error { Text(error).foregroundStyle(.red) }
        Button("Save Private Relays") { Task { await save() } }
          .disabled(urls == savedURLs || isWorking || !keys.canSignWithSelectedIdentity || !nostr.isNetworkEnabled)
      }
    }
    .disabled(isWorking)
    .navigationTitle("Private Storage")
    .navigationBarTitleDisplayMode(.inline)
    .task { await load() }
    .onChange(of: keys.selectedKey) { dismiss() }
  }

  private func add() {
    guard let url = ArticleDraftSync.privateRelayURL(newURL) else {
      error = "Enter a valid secure relay address."
      return
    }
    error = nil
    if !urls.contains(url) { urls.append(url) }
    newURL = ""
  }

  private func load() async {
    guard let owner = keys.selectedPublicKeyHex, let key = keys.selectedPrivateKeyHex else { return }
    isWorking = true
    defer { isWorking = false }
    do {
      let cached = disk.relayList(owner: owner)
      currentList = cached
      urls = try ArticleDraftSync.relayURLs(from: cached, owner: owner, key: key)
      savedURLs = urls
      guard nostr.isNetworkEnabled else { return }
      let endpoints = ArticlePrivateRelayTargets.writes(owner: owner, relays: relays, context: context)
      let remote = await ArticleDraftSync.fetch(owner: owner, kind: ArticleDraftSync.privateRelayListKind, relays: endpoints)
      guard !Task.isCancelled, keys.selectedPublicKeyHex == owner else { return }
      if let latest = ArticleDraftSync.newest([cached].compactMap { $0 } + remote.events), latest.id != cached?.id {
        let published = try ArticleDraftSync.relayURLs(from: latest, owner: owner, key: key)
        try disk.saveRelayList(latest, owner: owner)
        currentList = latest
        urls = published
        savedURLs = published
      }
    } catch {
      self.error = ArticleDraftError.invalidRemoteData.localizedDescription
    }
  }

  private func save() async {
    guard !isWorking, let owner = keys.selectedPublicKeyHex else { return }
    isWorking = true
    error = nil
    defer { isWorking = false }
    guard let key = await keys.authorizedPrivateKey(for: .relayChanges), keys.selectedPublicKeyHex == owner else { return }

    do {
      let write = ArticlePrivateRelayTargets.writes(owner: owner, relays: relays, context: context)
      guard !write.isEmpty else { throw ArticleDraftError.noWriteRelays }
      let remote = await ArticleDraftSync.fetch(owner: owner, kind: ArticleDraftSync.privateRelayListKind, relays: write)
      let latest = ArticleDraftSync.newest([currentList].compactMap { $0 } + remote.events)
      if let latest, latest.id != currentList?.id {
        let published = try ArticleDraftSync.relayURLs(from: latest, owner: owner, key: key)
        try disk.saveRelayList(latest, owner: owner)
        currentList = latest
        savedURLs = published
        error = "The private relay list changed on another device. Review your changes and save again."
        return
      }
      guard keys.selectedPublicKeyHex == owner else { return }
      let event = try ArticleDraftSync.relayList(urls, owner: owner, key: key, after: latest)
      let accepted = await ArticleDraftSync.publish(event, to: write, key: key)
      guard accepted > 0 else { throw ArticleDraftError.relayUnavailable }
      try disk.saveRelayList(event, owner: owner)
      currentList = event
      savedURLs = urls
      onSave()
      dismiss()
    } catch {
      self.error = error.localizedDescription
    }
  }
}
