import PhotosUI
import SwiftData
import SwiftUI

struct ArticleComposerView: View {
  @EnvironmentObject private var keys: KeyManager
  @EnvironmentObject private var safety: ContentSafetyStore
  @EnvironmentObject private var coordinator: Coordinator
  @EnvironmentObject private var nostr: NostrData
  @Environment(\.modelContext) private var context
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dismiss) private var dismiss
  @State private var model: ArticleComposerModel
  @State private var isSplit = false
  @State private var showsPreview = false
  @State private var isPhotoPickerPresented = false
  @State private var coverURLDraftID: String?
  @State private var coverURL = ""
  @State private var markdownSelection: TextSelection?
  @State private var photo: PhotosPickerItem?
  @State private var photoDraftID: String?
  @State private var photoIsCover = false
  @State private var isImportingCover = false
  @State private var pendingDeletion: String?
  @State private var isDeleteConfirmationPresented = false
  @State private var postingRelays: Set<String>?
  @State private var showsPostingRelays = false
  @State private var showsPrivateRelays = false
  @ObservedObject private var relays = NostrData.shared.storedRelays
  @ObservedObject private var network = NetworkPathMonitor.shared

  init(model: ArticleComposerModel) {
    _model = State(initialValue: model)
  }

  var body: some View {
    VStack(spacing: 0) {
      if model.isLoaded {
        tabs
        Divider()
        if let link = model.publishedLink {
          HStack {
            ShareLink(item: link) { Label("Share Published Article", systemImage: "square.and.arrow.up") }
            Spacer(minLength: 8)
            Button("Dismiss", systemImage: "xmark") { model.publishedLink = nil }
              .labelStyle(.iconOnly)
          }
          .padding(.horizontal, 16)
          .padding(.vertical, 8)
        }
        if let draft = model.selected {
          HStack(spacing: 0) {
            editor(for: draft)
              .frame(maxWidth: .infinity)
            if isSplit {
              Divider()
              preview(for: draft)
                .frame(maxWidth: .infinity)
            }
          }
        } else {
          ContentUnavailableView {
            Label("Article Drafts", systemImage: "doc.text")
          } actions: {
            Button("New Article", systemImage: "plus") { model.create() }
          }
        }
      } else {
        ContentUnavailableView {
          Label("Drafts Unavailable", systemImage: "doc.text")
        } actions: {
          Button("Try Again") { model.load(); scheduleSync(discover: true) }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // Room for the editor and its preview side by side.
    .onGeometryChange(for: Bool.self) { $0.size.width >= 690 } action: { fits in
      isSplit = fits
      if fits { showsPreview = false }
    }
    .navigationTitle("Article")
    .navigationSubtitle(status)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { toolbar }
    .navigationDestination(isPresented: $showsPreview) {
      if let draft = model.selected {
        preview(for: draft)
          .navigationTitle("Preview")
          .navigationBarTitleDisplayMode(.inline)
      }
    }
    .photosPicker(isPresented: $isPhotoPickerPresented, selection: $photo, matching: .images)
    .alert("Cover Image URL", isPresented: Binding(
      get: { coverURLDraftID != nil }, set: { if !$0 { coverURLDraftID = nil } }
    )) {
      TextField("https://", text: $coverURL)
        .keyboardType(.URL)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
      Button("Use Image") {
        let value = coverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = coverURLDraftID, !value.isEmpty { change(id) { $0.cover = value } }
        coverURLDraftID = nil
      }
      Button("Cancel", role: .cancel) { coverURLDraftID = nil }
    }
    .sheet(isPresented: $showsPostingRelays) {
      PostingOn(addresses: availablePostingRelays, selectedOptions: postingSelection)
    }
    .navigationDestination(isPresented: $showsPrivateRelays) {
      ArticlePrivateRelaysView { scheduleSync() }
    }
    .task {
      model.load()
      scheduleSync(discover: true)
    }
    .onChange(of: keys.selectedKey) {
      dismiss()
    }
    .onChange(of: scenePhase) {
      if scenePhase == .active { scheduleSync(discover: true) }
    }
    .onChange(of: network.isConnected) {
      if network.isConnected { scheduleSync(discover: true) }
    }
    .onChange(of: nostr.isNetworkEnabled) {
      if nostr.isNetworkEnabled { scheduleSync(discover: true) }
    }
    .onChange(of: relays.writeRelayAddresses) { scheduleSync(discover: true) }
    .onChange(of: model.revision) {
      if model.hasPrivateRelays { scheduleSync() }
    }
    .onChange(of: model.selectedID) { markdownSelection = nil }
    .onChange(of: photo) { _, item in
      guard let item, let id = photoDraftID else { return }
      let asCover = photoIsCover
      Task {
        isImportingCover = true
        defer { isImportingCover = false; photo = nil }
        do {
          guard let data = try await item.loadTransferable(type: Data.self) else {
            throw ArticleDraftError.invalidCover
          }
          if keys.selectedPublicKeyHex == model.owner { model.storePhoto(data, for: id, asCover: asCover) }
        } catch {
          model.error = error.localizedDescription
        }
      }
    }
    .confirmationDialog("Delete this draft?", isPresented: $isDeleteConfirmationPresented, titleVisibility: .visible) {
      Button("Delete Draft", role: .destructive) {
        if let id = pendingDeletion { model.remove(id) }
        pendingDeletion = nil
      }
      Button("Cancel", role: .cancel) { pendingDeletion = nil }
    }
    .alert("Article", isPresented: Binding(
      get: { model.error != nil }, set: { if !$0 { model.error = nil } }
    )) {
      Button("OK") { model.error = nil }
    } message: {
      Text(model.error ?? "")
    }
  }

  private var tabs: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 8) { draftPills; draftControls }
      HStack(spacing: 8) {
        ScrollView(.horizontal) { HStack(spacing: 8) { draftPills } }
          .scrollIndicators(.hidden)
        draftControls
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .padding(.horizontal, 16)
    .padding(.vertical, 8)
    .disabled(model.isPublishing)
  }

  private var draftPills: some View {
    ForEach(model.drafts.filter { !model.closedTabs.contains($0.id) }) { draft in
      let isSelected = draft.id == model.selectedID
      HStack(spacing: 0) {
        Button(displayTitle(draft)) { model.open(draft.id) }
          .lineLimit(1)
          .frame(maxWidth: 150)
          .padding(.leading, 12)
          .padding(.vertical, 10)
          .accessibilityAddTraits(isSelected ? .isSelected : [])
        Button {
          model.close(draft.id)
        } label: {
          Image(systemName: "xmark")
            .font(.caption2.weight(.semibold))
            .frame(width: 36, height: 36)
        }
        .accessibilityLabel("Close \(displayTitle(draft))")
      }
      .buttonStyle(.plain)
      .background(isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.12), in: Capsule())
    }
  }

  private var draftControls: some View {
    Group {
      Button("New Draft", systemImage: "plus") { model.create() }
        .labelStyle(.iconOnly)
        .buttonStyle(.glass)
      Menu {
        ForEach(model.drafts) { draft in
          Button(displayTitle(draft), systemImage: "doc.text") { model.open(draft.id) }
        }
        if let id = model.selectedID {
          Button("Delete Current Draft", systemImage: "trash", role: .destructive) {
            pendingDeletion = id
            isDeleteConfirmationPresented = true
          }
        }
      } label: {
        Label("Drafts", systemImage: "folder")
          .labelStyle(.iconOnly)
      }
      .buttonStyle(.glass)
      .disabled(model.drafts.isEmpty)
    }
  }

  @ToolbarContentBuilder
  private var toolbar: some ToolbarContent {
    ToolbarItem(placement: .cancellationAction) {
      Button("Close", systemImage: "xmark") { dismiss() }
        .disabled(model.isPublishing || isImportingCover)
    }
    if !isSplit, model.selected != nil {
      ToolbarItem(placement: .primaryAction) {
        Button("Preview", systemImage: "arrow.up.left.and.arrow.down.right") { showsPreview = true }
      }
    }
    ToolbarItem(placement: .primaryAction) {
      Menu("More", systemImage: "ellipsis") {
        if let draft = model.selected {
          Picker("Content Warning", systemImage: "eye.slash", selection: field(\.contentWarning, in: draft)) {
            ForEach(ComposerContentWarning.allCases) { warning in
              Text(warning.rawValue).tag(warning.isSensitive ? Optional(warning.rawValue) : nil)
            }
            if let warning = draft.contentWarning, ComposerContentWarning(rawValue: warning) == nil {
              Text(warning).tag(Optional(warning))
            }
          }
          .pickerStyle(.menu)
          Divider()
        }
        Button("Posting Relays", systemImage: "antenna.radiowaves.left.and.right") { showsPostingRelays = true }
        Button("Private Storage", systemImage: "lock") { showsPrivateRelays = true }
        if model.hasPrivateRelays || model.syncFailed {
          Button("Sync Drafts", systemImage: "arrow.trianglehead.clockwise") { scheduleSync(discover: true) }
        }
      }
      .disabled(model.isPublishing)
    }
    ToolbarItem(placement: .confirmationAction) {
      if model.isPublishing {
        ProgressView().accessibilityLabel("Publishing article")
      } else {
        Button("Publish") {
          guard let draft = model.selected else { return }
          let selected = ComposerRelaySelection.urls(from: postingSelection.wrappedValue)
          Task {
            await model.publish(draft, postingRelays: selected, keys: keys, safety: safety)
            scheduleSync()
          }
        }
        .disabled(model.selected?.hasContent != true || isImportingCover || !keys.canSignWithSelectedIdentity
          || !nostr.isNetworkEnabled || !network.isConnected)
      }
    }
  }

  private var status: String {
    guard model.isLoaded else { return "" }
    if isImportingCover { return String(localized: "Adding photo…") }
    if model.isSyncing { return String(localized: "Syncing drafts…") }
    if model.syncFailed { return String(localized: "Sync failed") }
    if model.preservedConflict { return String(localized: "Both versions saved in Drafts") }
    if model.hasPrivateRelays && !model.hasPendingDrafts {
      return String(localized: "Synced to private storage")
    }
    return String(localized: "Saved on this device")
  }

  private func editor(for draft: ArticleDraft) -> some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 16) {
        cover(for: draft)
        TextField("Title", text: field(\.title, in: draft), axis: .vertical)
          .font(ArticlePaper.font(.largeTitle, weight: .bold))
        TextField("Summary", text: field(\.summary, in: draft), axis: .vertical)
          .font(ArticlePaper.font(.title3))
          .foregroundStyle(.secondary)
        Divider()
        TextField(
          "Write in Markdown", text: field(\.markdown, in: draft), selection: $markdownSelection,
          axis: .vertical
        )
        .lineLimit(12...)
        .accessibilityLabel("Article Body")
        if !model.missingInlinePhotos(draft).isEmpty {
          Label("Some photos are on another device", systemImage: "photo.badge.exclamationmark")
            .foregroundStyle(.secondary)
        }
      }
      .textFieldStyle(.plain)
      .frame(maxWidth: 680)
      .padding(.horizontal, 20)
      .padding(.vertical, 16)
      .frame(maxWidth: .infinity)
    }
    .scrollDismissesKeyboard(.interactively)
    .safeAreaBar(edge: .bottom) { formatBar(for: draft.id) }
    .disabled(model.isPublishing)
    .id(draft.id)
  }

  @ViewBuilder
  private func cover(for draft: ArticleDraft) -> some View {
    if let cover = draft.cover {
      Group {
        if cover.hasPrefix(ArticleDraft.photoPrefix) {
          if let url = model.localCover(draft), let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image)
              .resizable()
              .scaledToFit()
              .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
              .accessibilityLabel("Cover photo")
          } else {
            Label("Cover photo is on another device", systemImage: "photo.badge.exclamationmark")
              .foregroundStyle(.secondary)
          }
        } else if let url = NostrArticleDocument.webURL(cover) {
          ArticleImageView(url: url, alt: String(localized: "Cover photo"),
            loadsImage: coordinator.selectedAttachmentLoadingMode == .automatically)
        } else {
          Label("This cover address isn’t valid", systemImage: "photo.badge.exclamationmark")
            .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, maxHeight: 280)
      Menu("Change Cover", systemImage: "photo") {
        coverSources(for: draft.id)
        Button("Remove Cover", systemImage: "trash", role: .destructive) { change(draft.id) { $0.cover = nil } }
      }
      .disabled(isImportingCover)
    } else {
      Menu {
        coverSources(for: draft.id)
      } label: {
        Label("Add Cover", systemImage: "photo.badge.plus")
          .frame(maxWidth: .infinity, minHeight: 88)
          .background(
            Color.secondary.opacity(0.08),
            in: RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
      }
      .disabled(isImportingCover)
    }
  }

  @ViewBuilder
  private func coverSources(for id: String) -> some View {
    Button("Choose Photo", systemImage: "photo.on.rectangle") { pickPhoto(for: id, asCover: true) }
    Button("Image URL", systemImage: "link") {
      coverURL = model.draft(id)?.cover.flatMap(NostrArticleDocument.webURL)?.absoluteString ?? ""
      coverURLDraftID = id
    }
  }

  private func formatBar(for id: String) -> some View {
    HStack(spacing: 4) {
      formatButton("Heading", systemImage: "number") {
        formatMarkdown(in: id, start: "## ", end: "", placeholder: "Heading")
      }
      formatButton("Bold", systemImage: "bold") {
        formatMarkdown(in: id, start: "**", end: "**", placeholder: "Bold text")
      }
      formatButton("Insert Link", systemImage: "link") {
        formatMarkdown(in: id, start: "[", end: "](https://example.com)", placeholder: "Link")
      }
      formatButton("Insert Photo", systemImage: "photo") { pickPhoto(for: id, asCover: false) }
        .disabled(isImportingCover)
    }
    .padding(.horizontal, 8)
    .glassEffect(.regular.interactive(), in: Capsule())
    .padding(.vertical, 8)
  }

  private func formatButton(
    _ title: LocalizedStringKey, systemImage: String, action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      Label(title, systemImage: systemImage)
        .labelStyle(.iconOnly)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
  }

  private func preview(for draft: ArticleDraft) -> some View {
    ScrollView {
      if let document = draft.preview(owner: model.owner, localImage: model.localPhoto) {
        ArticleDocumentView(document: document,
          loadsImages: coordinator.selectedAttachmentLoadingMode == .automatically,
          allowsExternalRelayReads: false, onOpenAuthor: {}, onOpenComments: {}, isPreview: true,
          localCover: model.localCover(draft).flatMap { UIImage(contentsOfFile: $0.path) })
      }
    }
    .background(ArticlePaper.background)
  }

  private func field<Value>(_ keyPath: WritableKeyPath<ArticleDraft, Value>, in draft: ArticleDraft) -> Binding<Value> {
    Binding(get: { model.draft(draft.id)?[keyPath: keyPath] ?? draft[keyPath: keyPath] }, set: { value in
      change(draft.id) { $0[keyPath: keyPath] = value }
    })
  }

  private func pickPhoto(for id: String, asCover: Bool) {
    photoDraftID = id
    photoIsCover = asCover
    isPhotoPickerPresented = true
  }

  private func change(_ id: String, update: (inout ArticleDraft) -> Void) {
    guard var current = model.draft(id) else { return }
    update(&current)
    model.edit(current)
  }

  private func formatMarkdown(in id: String, start: String, end: String, placeholder: String) {
    guard var draft = model.draft(id) else { return }
    let range: Range<String.Index>
    if case let .selection(selection)? = markdownSelection?.indices,
      selection.lowerBound >= draft.markdown.startIndex, selection.upperBound <= draft.markdown.endIndex {
      range = selection
    } else {
      range = draft.markdown.endIndex..<draft.markdown.endIndex
    }
    let offset = draft.markdown.distance(from: draft.markdown.startIndex, to: range.lowerBound)
    let selectedText = range.isEmpty ? placeholder : String(draft.markdown[range])
    let replacement = start + selectedText + end
    draft.markdown.replaceSubrange(range, with: replacement)
    model.edit(draft)
    let cursor = draft.markdown.index(draft.markdown.startIndex, offsetBy: min(draft.markdown.count, offset + replacement.count))
    markdownSelection = TextSelection(insertionPoint: cursor)
  }

  private func displayTitle(_ draft: ArticleDraft) -> String {
    draft.displayTitle.isEmpty ? "Untitled" : draft.displayTitle
  }

  private var availablePostingRelays: [String] {
    guard relays.activeOwnerPublicKey == model.owner else { return [] }
    var seen = Set<String>()
    return relays.activeRelayAddresses.filter { seen.insert($0).inserted }
  }

  private var postingSelection: Binding<Set<String>> {
    Binding(get: {
      ComposerRelaySelection.addresses(available: availablePostingRelays, write: relays.writeRelayAddresses,
        selection: postingRelays)
    }, set: { postingRelays = $0 })
  }

  private func scheduleSync(discover: Bool = false) {
    let owner = model.owner
    guard owner == keys.selectedPublicKeyHex, let key = keys.selectedPrivateKeyHex else { return }
    let write = ArticlePrivateRelayTargets.writes(owner: owner, relays: relays, context: context)
    model.scheduleSync(key: key, writeRelays: write, discoverRelays: discover) { [keys, nostr, network] in
      keys.selectedPublicKeyHex == owner && nostr.isNetworkEnabled && network.isConnected
    }
  }
}
