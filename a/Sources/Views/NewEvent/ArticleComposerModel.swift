import Foundation
import ImageIO
import NostrKit
import SwiftUI
import UIKit

@MainActor
@Observable
final class ArticleComposerModel {
  private static let activeWorkspaces = NSMapTable<NSString, ArticleComposerModel>(
    keyOptions: .strongMemory, valueOptions: .weakMemory)

  static func workspace(owner: String) -> ArticleComposerModel {
    let key = owner as NSString
    if let workspace = activeWorkspaces.object(forKey: key) { return workspace }
    let workspace = ArticleComposerModel(owner: owner)
    activeWorkspaces.setObject(workspace, forKey: key)
    return workspace
  }

  private let disk: ArticleDraftDisk
  @ObservationIgnored private var syncTask: Task<Void, Never>?
  @ObservationIgnored private var nextSync: SyncRequest?
  @ObservationIgnored private var needsRelayDiscovery = false
  let owner: String
  private var catalog = ArticleDraftCatalog()
  private(set) var selectedID: String?
  private(set) var isLoaded = false
  private(set) var isPublishing = false
  private(set) var isSyncing = false
  private(set) var hasPrivateRelays = false
  private(set) var syncFailed = false
  private(set) var preservedConflict = false
  private(set) var revision = 0
  var publishedLink: URL?
  var error: String?

  init(owner: String, disk: ArticleDraftDisk = ArticleDraftDisk()) {
    self.owner = owner
    self.disk = disk
  }

  private struct SyncRequest {
    let key: String
    let writeRelays: [URL]
    let canUseNetwork: @MainActor () -> Bool
  }

  var drafts: [ArticleDraft] { catalog.drafts }
  var closedTabs: Set<String> { catalog.closedTabs ?? [] }
  var selected: ArticleDraft? { selectedID.flatMap(draft) }
  var hasPendingDrafts: Bool { catalog.records.values.contains(where: \.needsSync) }
  var hasLocalWorkspace: Bool { disk.hasDrafts(owner: owner) }
  var hasCachedPrivateStorage: Bool { disk.relayList(owner: owner) != nil }

  func draft(_ id: String) -> ArticleDraft? { catalog.records[id]?.draft }

  func load() {
    guard !isLoaded else { return }
    do {
      catalog = try disk.load(owner: owner)
      isLoaded = true
      selectedID = drafts.first { !closedTabs.contains($0.id) }?.id
    } catch {
      self.error = "Your local drafts couldn’t be opened. Try again."
    }
  }

  func create() {
    guard isLoaded else { return }
    let draft = ArticleDraft()
    var updated = catalog
    updated.records[draft.id] = ArticleDraftRecord(draft: draft, needsSync: false)
    updated.addToOrder(draft.id)
    if persist(updated) { selectedID = draft.id }
  }

  func open(_ id: String) {
    guard catalog.records[id]?.draft != nil else { return }
    var updated = catalog
    updated.closedTabs = closedTabs.subtracting([id])
    if persist(updated) { selectedID = id }
  }

  func close(_ id: String) {
    var updated = catalog
    updated.closedTabs = closedTabs.union([id])
    if persist(updated), id == selectedID {
      selectedID = drafts.first { !closedTabs.contains($0.id) }?.id
    }
  }

  func edit(_ draft: ArticleDraft) {
    guard catalog.records[draft.id]?.draft != nil else { return }
    var updated = catalog
    updated.edit(draft)
    if persist(updated) { revision += 1 }
  }

  func remove(_ id: String) {
    var updated = catalog
    updated.remove(id)
    if persist(updated) {
      if id == selectedID { selectedID = drafts.first { !closedTabs.contains($0.id) }?.id }
      revision += 1
    }
  }

  func storePhoto(_ data: Data, for id: String, asCover: Bool) {
    guard var draft = catalog.records[id]?.draft else { return }
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 2_048,
      ] as CFDictionary),
      let bytes = UIImage(cgImage: image).jpegData(compressionQuality: 0.88) else {
      error = ArticleDraftError.invalidCover.localizedDescription
      return
    }
    do {
      let photo = try disk.storePhoto(bytes, owner: owner)
      if asCover {
        draft.cover = photo
      } else {
        draft.markdown += "\n\n![Image](\(photo))\n"
      }
      edit(draft)
    } catch {
      self.error = "The cover couldn’t be saved on this device."
    }
  }

  func localCover(_ draft: ArticleDraft) -> URL? {
    draft.cover.flatMap { localPhoto($0) }
  }

  func localPhoto(_ reference: String) -> URL? {
    disk.photoURL(reference, owner: owner)
  }

  func missingInlinePhotos(_ draft: ArticleDraft) -> [String] {
    draft.inlinePhotos.filter { localPhoto($0) == nil }
  }

  func scheduleSync(
    key: String, writeRelays: [URL], discoverRelays: Bool, canUseNetwork: @escaping @MainActor () -> Bool
  ) {
    nextSync = SyncRequest(key: key, writeRelays: writeRelays, canUseNetwork: canUseNetwork)
    needsRelayDiscovery = needsRelayDiscovery || discoverRelays
    guard syncTask == nil else { return }
    syncTask = Task { [weak self] in
      guard let self else { return }
      defer { syncTask = nil }
      while let request = nextSync, !Task.isCancelled {
        let discover = needsRelayDiscovery
        nextSync = nil
        needsRelayDiscovery = false
        if !discover {
          try? await Task.sleep(for: .seconds(2))
          if nextSync != nil { continue }
        }
        guard !Task.isCancelled, request.canUseNetwork() else { continue }
        await sync(request, discoverRelays: discover)
      }
    }
  }

  func endSession() {
    nextSync = nil
    needsRelayDiscovery = false
    syncTask?.cancel()
  }

  private func sync(_ request: SyncRequest, discoverRelays: Bool) async {
    guard isLoaded, !isSyncing, !isPublishing else { return }
    isSyncing = true
    syncFailed = false
    defer { isSyncing = false }

    do {
      var list = disk.relayList(owner: owner)
      if discoverRelays && !request.writeRelays.isEmpty {
        let remote = await ArticleDraftSync.fetch(owner: owner, kind: ArticleDraftSync.privateRelayListKind, relays: request.writeRelays)
        guard !Task.isCancelled, request.canUseNetwork() else { return }
        let newest = ArticleDraftSync.newest([list].compactMap { $0 } + remote.events)
        if let newest, newest.id != list?.id {
          try disk.saveRelayList(newest, owner: owner)
          list = newest
        }
      }

      let urls = try ArticleDraftSync.relayURLs(from: list, owner: owner, key: request.key)
      hasPrivateRelays = !urls.isEmpty
      guard !urls.isEmpty else { return }

      let remote = await ArticleDraftSync.fetch(owner: owner, kind: ArticleDraftSync.wrapKind, relays: urls, authentication: request.key)
      guard !Task.isCancelled, !isPublishing else { return }
      let groups = Dictionary(grouping: remote.events.compactMap { event in
        ArticleDraftSync.draftID(event).map { (id: $0, event: event) }
      }, by: \.id)

      var updated = catalog
      var selectedConflictID: String?
      var foundConflict = false
      var unreadableDrafts = Set<String>()
      for (id, entries) in groups {
        guard let event = ArticleDraftSync.newest(entries.map(\.event)) else { continue }
        let version = ArticleDraftVersion(event)
        if let base = updated.records[id]?.base, version <= base { continue }
        if updated.records[id]?.pending?.id == event.id { continue }
        do {
          let incoming = try ArticleDraftSync.unwrap(event, owner: owner, key: request.key)
          if let fork = updated.accept(id: id, draft: incoming.draft, version: version, parentWrapID: incoming.parentWrapID) {
            foundConflict = true
            if selectedID == id { selectedConflictID = fork }
          }
        } catch {
          unreadableDrafts.insert(id)
          syncFailed = true
        }
      }
      guard persist(updated) else { return }
      preservedConflict = foundConflict || preservedConflict
      if let selectedConflictID {
        selectedID = selectedConflictID
      } else if selected == nil {
        selectedID = drafts.first { !closedTabs.contains($0.id) }?.id
      }

      guard remote.complete else {
        syncFailed = true
        return
      }
      let targets = Set(urls.map(\.absoluteString))
      if targets != catalog.lastSyncTargets {
        updated = catalog
        if updated.lastSyncTargets != nil {
          let resumeIDs = updated.records.compactMap { $0.value.base == nil ? nil : $0.key }
          for id in resumeIDs { updated.records[id]?.needsSync = true }
        }
        updated.lastSyncTargets = targets
        guard persist(updated) else { return }
      }

      for id in catalog.records.keys.sorted() {
        guard !Task.isCancelled, !isPublishing, request.canUseNetwork() else { return }
        guard !unreadableDrafts.contains(id), var record = catalog.records[id], record.needsSync else { continue }
        let event = try record.pending ?? ArticleDraftSync.wrap(record, id: id, owner: owner, key: request.key)
        record.pending = event
        updated = catalog
        updated.records[id] = record
        guard persist(updated) else { return }

        let accepted = await ArticleDraftSync.publish(event, to: urls, key: request.key)
        guard !Task.isCancelled else { return }
        guard catalog.records[id]?.pending?.id == event.id else { continue }
        if accepted == urls.count {
          record.pending = nil
          record.previousAttempt = nil
          record.parentWrapID = record.base?.eventID ?? ""
          record.base = ArticleDraftVersion(event)
          record.needsSync = false
          updated = catalog
          updated.records[id] = record
          guard persist(updated) else { return }
        } else {
          syncFailed = true
        }
      }
    } catch {
      syncFailed = true
    }
  }

  func publish(
    _ draft: ArticleDraft, postingRelays: [URL], keys: KeyManager, safety: ContentSafetyStore
  ) async {
    guard !isPublishing, draft.hasContent else { return }
    isPublishing = true
    error = nil
    defer { isPublishing = false }

    guard let key = await keys.authorizedPrivateKey(for: .newPost),
      owner == keys.selectedPublicKeyHex else { return }

    do {
      try safety.requirePublication(as: owner)
      guard !postingRelays.isEmpty else { throw ArticleDraftError.noWriteRelays }
      guard draft.markdown.count <= NostrArticleDocument.maximumContentLength else { throw ArticleDraftError.tooLong }
      if let warning = draft.contentWarning.flatMap(ComposerContentWarning.init(rawValue:)),
        let publicationError = warning.publicationError {
        error = publicationError
        return
      }
      let (cover, markdown) = try await uploadPhotos(draft, key: key)
      guard owner == keys.selectedPublicKeyHex else { return }
      let post = try PostEventContent(privateKeyHex: key, draft: draft.publication(coverURL: cover, body: markdown))
      let receivedBy = try await send(post, to: postingRelays, safety: safety)
      NostrData.shared.storeAcceptedEvent(post.event)
      remove(draft.id)
      let articleID = draft.articleIdentifier ?? draft.id
      if let address = NostrAddressReference(coordinate: "30023:\(owner):\(articleID)", relayHint: receivedBy.absoluteString) {
        publishedLink = URL(string: "nostr:\(address.encoded)")
      }
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func uploadPhotos(_ draft: ArticleDraft, key: String) async throws -> (cover: URL?, markdown: String) {
    let cover = draft.cover.flatMap(NostrArticleDocument.webURL)
    let localCover = draft.cover?.hasPrefix(ArticleDraft.photoPrefix) == true ? draft.cover : nil
    if draft.cover != nil, cover == nil, localCover == nil { throw ArticleDraftError.invalidCover }
    var sources = [String: URL]()
    for reference in Set(draft.inlinePhotos + [localCover].compactMap { $0 }) {
      guard let file = localPhoto(reference) else { throw ArticleDraftError.missingPhoto }
      sources[reference] = file
    }
    var uploads = [String: URL]()
    var body = draft.markdown
    for (reference, file) in sources {
      let remote = try await uploadPhoto(file, key: key)
      body = body.replacingOccurrences(of: reference, with: remote.absoluteString)
      uploads[reference] = remote
    }
    return (cover ?? localCover.flatMap { uploads[$0] }, body)
  }

  private func uploadPhoto(_ url: URL, key: String) async throws -> URL {
    let providers = FileCloudProviderStore.shared
    guard let provider = providers.selectedProvider else { throw FileCloudUploadError.noProvider }
    let attachment = try ComposerAttachment(sourceURL: url)
    let prepared = try await ComposerAttachmentProcessor.prepare(attachment, fullQuality: providers.usesFullQualityUploads)
    defer {
      if let url = prepared.disposableURL { ComposerAttachmentFileStore.remove(url) }
    }
    let result = try await FileCloudUploader.upload(prepared.uploadFile, using: provider, privateKeyHex: key,
      attemptID: MediaUploadDebug.makeAttemptID())
    return result.url
  }

  private func send(_ post: PostEventContent, to urls: [URL], safety: ContentSafetyStore) async throws -> URL {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
      var accepted = false
      var remaining = urls.count
      for url in urls {
        post.sendToNostr(relayUrl: url, contentSafety: safety) { result in
          Task { @MainActor in
            remaining -= 1
            guard !accepted else { return }
            if case .success(let relay) = result {
              accepted = true
              continuation.resume(returning: relay)
            } else if remaining == 0 {
              continuation.resume(throwing: ArticleDraftError.publicationFailed)
            }
          }
        }
      }
    }
  }

  @discardableResult
  private func persist(_ newCatalog: ArticleDraftCatalog) -> Bool {
    do {
      try disk.save(newCatalog, owner: owner)
      catalog = newCatalog
      return true
    } catch {
      self.error = "Your changes couldn’t be saved on this device."
      return false
    }
  }
}
