import AVFoundation
import CoreTransferable
import Foundation
import ImageIO
import NostrKit
import PhotosUI
import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

struct ComposerTransferredFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .item) { receivedFile in
            try ComposerAttachmentFileStore.copyIntoWorkspace(receivedFile.file)
        }
    }
}

enum ComposerAttachmentFileStore {
    private static var directory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("a-composer-attachments", isDirectory: true)
    }

    static func copyIntoWorkspace(_ sourceURL: URL) throws -> ComposerTransferredFile {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destinationURL = uniqueURL(for: sourceURL.lastPathComponent)
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return ComposerTransferredFile(url: destinationURL)
    }

    static func copySecurityScopedFile(_ sourceURL: URL) throws -> URL {
        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        return try copyIntoWorkspace(sourceURL).url
    }

    static func outputURL(fileName: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return uniqueURL(for: fileName)
    }

    static func remove(_ url: URL) {
        guard url.path.hasPrefix(directory.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func uniqueURL(for fileName: String) -> URL {
        let sourceName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = sourceName.isEmpty ? "attachment" : sourceName
        let extensionName = URL(fileURLWithPath: safeName).pathExtension
        let stem = URL(fileURLWithPath: safeName).deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let uniqueName = "\(stem)-\(UUID().uuidString)"
        return extensionName.isEmpty
            ? directory.appendingPathComponent(uniqueName)
            : directory.appendingPathComponent(uniqueName).appendingPathExtension(extensionName)
    }
}

struct ComposerAttachment: Identifiable, Sendable {
    let id: UUID
    let sourceURL: URL
    let fileName: String
    let contentTypeIdentifier: String
    let kind: MediaUploadContentKind
    let byteCount: Int64
    let thumbnailData: Data?
    var includesCaptureLocation: Bool
    var uploadResult: FileCloudUploadResult?

    init(
        sourceURL: URL,
        suggestedContentType: UTType? = nil,
        includesCaptureLocation: Bool = false
    ) throws {
        let values = try sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
        let contentType = suggestedContentType
            ?? values.contentType
            ?? UTType(filenameExtension: sourceURL.pathExtension)
            ?? .data
        let kind = Self.kind(for: contentType)
        let byteCount = Int64(values.fileSize ?? 0)
        let maximumByteCount = MediaUploadPolicy.maximumSourceByteCount(for: kind)

        guard byteCount > 0 else {
            throw ComposerAttachmentError.emptyFile(sourceURL.lastPathComponent)
        }
        guard byteCount <= maximumByteCount else {
            throw ComposerAttachmentError.sourceTooLarge(
                sourceURL.lastPathComponent,
                maximumByteCount
            )
        }

        id = UUID()
        self.sourceURL = sourceURL
        fileName = sourceURL.lastPathComponent
        contentTypeIdentifier = contentType.identifier
        self.kind = kind
        self.byteCount = byteCount
        thumbnailData = kind == .image ? Self.thumbnailData(for: sourceURL) : nil
        self.includesCaptureLocation = includesCaptureLocation
        uploadResult = nil
    }

    var contentType: UTType {
        UTType(contentTypeIdentifier) ?? .data
    }

    var mimeType: String {
        contentType.preferredMIMEType ?? "application/octet-stream"
    }

    var kindLabel: String {
        switch kind {
        case .image: return "Photo"
        case .video: return "Video"
        case .audio: return "Audio"
        case .file: return "File"
        }
    }

    var systemImage: String {
        switch kind {
        case .image: return "photo"
        case .video: return "video.fill"
        case .audio: return "waveform"
        case .file: return "doc.fill"
        }
    }

    private static func kind(for type: UTType) -> MediaUploadContentKind {
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        return .file
    }

    private static func thumbnailData(for url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: 320,
                ] as CFDictionary
            )
        else {
            return nil
        }

        return UIImage(cgImage: image).jpegData(compressionQuality: 0.78)
    }
}

struct PreparedComposerAttachment: Sendable {
    let uploadFile: FileCloudUploadFile
    let disposableURL: URL?
}

enum ComposerAttachmentError: LocalizedError {
    case emptyFile(String)
    case sourceTooLarge(String, Int64)
    case preparedFileTooLarge(String, Int64)
    case incompatibleSelection
    case providerDoesNotSupport(String, String)
    case couldNotPrepare(String)

    var errorDescription: String? {
        switch self {
        case .emptyFile(let fileName):
            return "\(fileName) is empty."
        case .sourceTooLarge(let fileName, let maximumByteCount):
            return "\(fileName) exceeds the \(Self.byteCount(maximumByteCount)) selection limit."
        case .preparedFileTooLarge(let fileName, let maximumByteCount):
            return "\(fileName) could not be reduced below \(Self.byteCount(maximumByteCount))."
        case .incompatibleSelection:
            return "Add up to four photos, or one video, audio item, or file."
        case .providerDoesNotSupport(let provider, let kind):
            return "\(provider) does not advertise support for this \(kind.lowercased())."
        case .couldNotPrepare(let fileName):
            return "\(fileName) could not be prepared for upload."
        }
    }

    private static func byteCount(_ byteCount: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

private struct ComposerAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum ComposerAttachmentProcessor {
    static func prepare(
        _ attachment: ComposerAttachment,
        fullQuality: Bool,
        maximumByteCount: Int64 = MediaUploadPolicy.maximumUploadByteCount,
        optimizedImageLongEdge: Int = MediaUploadPolicy.optimizedImageLongEdge
    ) async throws -> PreparedComposerAttachment {
        switch attachment.kind {
        case .image:
            return try await Task.detached(priority: .userInitiated) {
                try prepareImage(
                    attachment,
                    fullQuality: fullQuality,
                    maximumByteCount: maximumByteCount,
                    optimizedImageLongEdge: optimizedImageLongEdge
                )
            }.value
        case .video:
            return try await prepareVideo(
                attachment,
                fullQuality: fullQuality,
                maximumByteCount: maximumByteCount
            )
        case .audio, .file:
            guard attachment.byteCount <= maximumByteCount else {
                throw ComposerAttachmentError.preparedFileTooLarge(
                    attachment.fileName,
                    maximumByteCount
                )
            }
            return PreparedComposerAttachment(
                uploadFile: uploadFile(for: attachment, at: attachment.sourceURL),
                disposableURL: nil
            )
        }
    }

    private static func prepareImage(
        _ attachment: ComposerAttachment,
        fullQuality: Bool,
        maximumByteCount: Int64,
        optimizedImageLongEdge: Int
    ) throws -> PreparedComposerAttachment {
        guard let source = CGImageSourceCreateWithURL(attachment.sourceURL as CFURL, nil) else {
            guard attachment.byteCount <= maximumByteCount else {
                throw ComposerAttachmentError.preparedFileTooLarge(
                    attachment.fileName,
                    maximumByteCount
                )
            }
            return PreparedComposerAttachment(
                uploadFile: uploadFile(for: attachment, at: attachment.sourceURL),
                disposableURL: nil
            )
        }

        let frameCount = CGImageSourceGetCount(source)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longEdge = max(width, height)
        let extensionName = attachment.sourceURL.pathExtension.lowercased()
        let shouldOptimize = !fullQuality
            && frameCount == 1
            && (longEdge > optimizedImageLongEdge
                || attachment.byteCount > maximumByteCount / 2
                || ["heic", "heif", "tif", "tiff"].contains(extensionName))

        if shouldOptimize {
            return try optimizedImage(
                attachment,
                source: source,
                properties: properties,
                maximumByteCount: maximumByteCount,
                optimizedImageLongEdge: optimizedImageLongEdge
            )
        }

        if frameCount > 1, attachment.byteCount > maximumByteCount {
            throw ComposerAttachmentError.preparedFileTooLarge(
                attachment.fileName,
                maximumByteCount
            )
        }

        if attachment.includesCaptureLocation {
            guard attachment.byteCount <= maximumByteCount else {
                throw ComposerAttachmentError.preparedFileTooLarge(
                    attachment.fileName,
                    maximumByteCount
                )
            }
            return PreparedComposerAttachment(
                uploadFile: uploadFile(
                    for: attachment,
                    at: attachment.sourceURL,
                    dimensions: dimensions(width: width, height: height)
                ),
                disposableURL: nil
            )
        }

        guard let sourceType = CGImageSourceGetType(source) else {
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }
        let outputURL = try ComposerAttachmentFileStore.outputURL(fileName: attachment.fileName)
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            sourceType,
            frameCount,
            nil
        ) else {
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }

        let copied = CGImageDestinationCopyImageSource(
            destination,
            source,
            [kCGImageMetadataShouldExcludeGPS: true] as CFDictionary,
            nil
        )
        guard copied else {
            ComposerAttachmentFileStore.remove(outputURL)
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }

        let outputByteCount = try byteCount(of: outputURL)
        guard outputByteCount <= maximumByteCount else {
            ComposerAttachmentFileStore.remove(outputURL)
            throw ComposerAttachmentError.preparedFileTooLarge(
                attachment.fileName,
                maximumByteCount
            )
        }

        return PreparedComposerAttachment(
            uploadFile: uploadFile(
                for: attachment,
                at: outputURL,
                byteCount: outputByteCount,
                dimensions: dimensions(width: width, height: height)
            ),
            disposableURL: outputURL
        )
    }

    private static func optimizedImage(
        _ attachment: ComposerAttachment,
        source: CGImageSource,
        properties: [CFString: Any]?,
        maximumByteCount: Int64,
        optimizedImageLongEdge: Int
    ) throws -> PreparedComposerAttachment {
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: optimizedImageLongEdge,
            ] as CFDictionary
        ) else {
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }

        let hasAlpha = image.alphaInfo == .first
            || image.alphaInfo == .last
            || image.alphaInfo == .premultipliedFirst
            || image.alphaInfo == .premultipliedLast
        let outputType = hasAlpha ? UTType.png : UTType.jpeg
        let outputName = URL(fileURLWithPath: attachment.fileName)
            .deletingPathExtension()
            .lastPathComponent
            + "."
            + (outputType.preferredFilenameExtension ?? "jpg")
        let outputURL = try ComposerAttachmentFileStore.outputURL(fileName: outputName)
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            outputType.identifier as CFString,
            1,
            nil
        ) else {
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }

        var outputProperties: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        if !hasAlpha {
            outputProperties[kCGImageDestinationLossyCompressionQuality] = 0.84
        }
        if attachment.includesCaptureLocation,
            let gps = properties?[kCGImagePropertyGPSDictionary]
        {
            outputProperties[kCGImagePropertyGPSDictionary] = gps
        }

        CGImageDestinationAddImage(destination, image, outputProperties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            ComposerAttachmentFileStore.remove(outputURL)
            throw ComposerAttachmentError.couldNotPrepare(attachment.fileName)
        }

        let outputByteCount = try byteCount(of: outputURL)
        guard outputByteCount <= maximumByteCount else {
            ComposerAttachmentFileStore.remove(outputURL)
            throw ComposerAttachmentError.preparedFileTooLarge(
                attachment.fileName,
                maximumByteCount
            )
        }

        return PreparedComposerAttachment(
            uploadFile: FileCloudUploadFile(
                fileURL: outputURL,
                fileName: outputURL.lastPathComponent,
                mimeType: outputType.preferredMIMEType ?? "image/jpeg",
                byteCount: outputByteCount,
                metadataTags: [["dim", "\(image.width)x\(image.height)"]]
            ),
            disposableURL: outputURL
        )
    }

    private static func prepareVideo(
        _ attachment: ComposerAttachment,
        fullQuality: Bool,
        maximumByteCount: Int64
    ) async throws -> PreparedComposerAttachment {
        if fullQuality, attachment.byteCount > maximumByteCount {
            throw ComposerAttachmentError.preparedFileTooLarge(
                attachment.fileName,
                maximumByteCount
            )
        }
        if fullQuality, attachment.includesCaptureLocation {
            return PreparedComposerAttachment(
                uploadFile: uploadFile(for: attachment, at: attachment.sourceURL),
                disposableURL: nil
            )
        }

        let asset = AVURLAsset(url: attachment.sourceURL)
        let requiresCompression = attachment.byteCount > maximumByteCount
        var presets: [String]

        if requiresCompression {
            let ratio = Double(maximumByteCount) / Double(max(attachment.byteCount, 1))
            presets = ratio > 0.35
                ? [AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality]
                : [AVAssetExportPresetLowQuality]
        } else {
            presets = [AVAssetExportPresetPassthrough]
        }
        let dimensionTag = try await videoDimensionTag(for: asset)
        var lastOutputURL: URL?

        for preset in presets {
            if let lastOutputURL {
                ComposerAttachmentFileStore.remove(lastOutputURL)
            }

            guard let exporter = AVAssetExportSession(asset: asset, presetName: preset) else {
                continue
            }
            let outputType: AVFileType = exporter.supportedFileTypes.contains(.mp4) ? .mp4 : .mov
            let outputExtension = UTType(outputType.rawValue)?.preferredFilenameExtension
                ?? (outputType == .mp4 ? "mp4" : "mov")
            let outputName = URL(fileURLWithPath: attachment.fileName)
                .deletingPathExtension()
                .lastPathComponent + "." + outputExtension
            let outputURL = try ComposerAttachmentFileStore.outputURL(fileName: outputName)
            lastOutputURL = outputURL

            if !attachment.includesCaptureLocation {
                exporter.metadataItemFilter = .forSharing()
            }
            exporter.fileLengthLimit = maximumByteCount
            exporter.canPerformMultiplePassesOverSourceMediaData = false

            do {
                try await exporter.export(to: outputURL, as: outputType)
            } catch {
                ComposerAttachmentFileStore.remove(outputURL)
                continue
            }

            let outputByteCount = try byteCount(of: outputURL)
            if outputByteCount <= maximumByteCount {
                return PreparedComposerAttachment(
                    uploadFile: FileCloudUploadFile(
                        fileURL: outputURL,
                        fileName: outputURL.lastPathComponent,
                        mimeType: UTType(outputType.rawValue)?.preferredMIMEType ?? "video/mp4",
                        byteCount: outputByteCount,
                        metadataTags: dimensionTag.map { [$0] } ?? []
                    ),
                    disposableURL: outputURL
                )
            }
        }

        if let lastOutputURL {
            ComposerAttachmentFileStore.remove(lastOutputURL)
        }
        throw ComposerAttachmentError.preparedFileTooLarge(
            attachment.fileName,
            maximumByteCount
        )
    }

    private static func videoDimensionTag(for asset: AVAsset) async throws -> [String]? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let renderedSize = naturalSize.applying(transform)
        let width = Int(abs(renderedSize.width).rounded())
        let height = Int(abs(renderedSize.height).rounded())
        guard width > 0, height > 0 else { return nil }
        return ["dim", "\(width)x\(height)"]
    }

    private static func uploadFile(
        for attachment: ComposerAttachment,
        at url: URL,
        byteCount: Int64? = nil,
        dimensions: String? = nil
    ) -> FileCloudUploadFile {
        FileCloudUploadFile(
            fileURL: url,
            fileName: url.lastPathComponent,
            mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? attachment.mimeType,
            byteCount: byteCount ?? attachment.byteCount,
            metadataTags: dimensions.map { [["dim", $0]] } ?? []
        )
    }

    private static func dimensions(width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        return "\(width)x\(height)"
    }

    private static func byteCount(of url: URL) throws -> Int64 {
        Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
}

struct QuoteComposerContext: Identifiable, Hashable {
    let event: EventViewModel
    let authorDisplayName: String
    let authorAvatarURL: URL?

    var id: String { event.id }

    var target: NIP18.QuoteTarget {
        NIP18.QuoteTarget(
            eventID: event.id,
            publicKey: event.pubkey,
            eventKind: event.kind,
            relayHint: event.threadTarget.focused.primaryRelayHint
        )
    }

    var reference: NostrEventReference {
        NostrEventReference(
            id: event.id,
            relayHints: event.threadTarget.focused.primaryRelayHint.map { [$0] } ?? [],
            kind: event.kind,
            publicKey: event.pubkey
        )
    }
}

enum ComposerRelaySelection {
    static func urls(from addresses: Set<String>) -> [URL] {
        addresses.compactMap(URL.init(string:))
    }
}

struct NewEventView: View {
    let quoteContext: QuoteComposerContext?

    @State private var selectedPostingOptions: Set<String> = []
    @State private var selectedUploadProviderID = ""
    @State private var newEvent = ""
    @State private var contentWarning: ComposerContentWarning = .none

    private var includeSensitiveContent: Bool { contentWarning.isSensitive }
    private var sensitiveContentReason: String { contentWarning.reason }
    @State private var isPosting = false
    @State private var isImportingAttachments = false
    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var attachments: [ComposerAttachment] = []
    @State private var postingStatus: String?
    @State private var composerAlert: ComposerAlert?
    @State private var composerSelection = NSRange(location: 0, length: 0)
    @State private var activeMentionQuery: ComposerMentionQuery?
    /// @mentions use the app's one people search, in its completion mode.
    @State private var peopleSearch = ProfileSearchController(options: .completion)
    /// Hashtags of notes cached from the person's relays, read at the first `#`.
    @State private var cachedHashtagCounts: [String: Int]?

    // TOOLBAR STATE
    @StateObject var toolbarState = ToolbarState()
    @ObservedObject private var fileCloudProviders = FileCloudProviderStore.shared
    @Environment(\.presentationMode) var presentationMode
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject var coordinator: Coordinator
    @EnvironmentObject var keyManager: KeyManager
    @EnvironmentObject private var nostrData: NostrData
    @EnvironmentObject private var contentSafety: ContentSafetyStore
    @Query(sort: \RUserProfile.createdAt, order: .reverse) private var userProfiles: [RUserProfile]

    init(quoteContext: QuoteComposerContext? = nil) {
        self.quoteContext = quoteContext
    }

    var body: some View {
        VStack {
            HStack {
                Button {
                    cancelComposer()
                } label: {
                    Text("Cancel")
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    Task {
                        await postEvent()
                    }
                } label: {
                    ZStack {
                        Text("Post")
                            .opacity(isPosting ? 0 : 1)

                        if isPosting {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Color(uiColor: .systemBackground))
                        }
                    }
                }
                .buttonStyle(ComposerPostButtonStyle())
                .disabled(!canPost || isPosting)
            }
            ScrollView {
                HStack(alignment: .top) {
                    AvatarView(
                        publicKey: composerPublicKey,
                        url: composerAvatarURL,
                        size: 70
                    )
                    VStack(alignment: .leading, spacing: 10) {
                        NostrComposerInput(
                            text: $newEvent,
                            selection: $composerSelection,
                            activeMentionQuery: $activeMentionQuery,
                            placeholder: quoteContext == nil ? "Share something" : "Add a comment"
                        )

                        switch activeMentionQuery?.kind {
                        case .mention?:
                            if !mentionSuggestions.isEmpty || peopleSearch.isSearchingRelays {
                                ComposerMentionSuggestionList(
                                    profiles: mentionSuggestions,
                                    isSearching: peopleSearch.isSearchingRelays,
                                    onSelect: insertMention
                                )
                            }
                        case .hashtag?:
                            if !hashtagSuggestions.isEmpty {
                                HashtagSuggestionList(
                                    suggestions: hashtagSuggestions,
                                    onSelect: insertHashtag
                                )
                            }
                        case nil:
                            EmptyView()
                        }

                        ComposerMentionPreviewList(
                            publicKeys: detectedMentionPublicKeys,
                            profile: profile
                        )

                        ComposerQuotedReferenceList(content: newEvent)

                        if let quoteContext {
                            OutgoingNotePreview(
                                event: quoteContext.event,
                                authorDisplayName: quoteContext.authorDisplayName,
                                authorAvatarURL: quoteContext.authorAvatarURL
                            )
                        }

                        if !attachments.isEmpty {
                            ComposerAttachmentStrip(
                                attachments: $attachments,
                                isInteractionDisabled: isPosting,
                                onRemove: removeAttachment
                            )
                        }
                    }
                }
            }
            Spacer()

            HStack(spacing: 12) {
                attachmentMenu

                if isImportingAttachments {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Importing attachments")
                } else if let postingStatus {
                    Text(postingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !attachments.isEmpty {
                    Text(selectedUploadProvider?.title ?? "Choose an upload service")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }

            PostingOn(
                selectedOptions: $selectedPostingOptions,
                contentWarning: $contentWarning
            )
            .disabled(isPosting)
            if let publicKey = keyManager.selectedPublicKeyHex, !contentSafety.canPublish(as: publicKey) {
                Label(AppPublicationError.accountRestricted.localizedDescription, systemImage: "hand.raised")
                    .font(.footnote)
            }
        }
        .padding()
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $photoPickerItems,
            maxSelectionCount: maximumPhotoPickerSelectionCount,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.data, .audio],
            allowsMultipleSelection: false,
            onCompletion: importFile
        )
        .onChange(of: photoPickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await importPhotoPickerItems(items)
            }
        }
        .onChange(of: activeMentionQuery) { _, _ in
            scheduleMentionSearch()
        }
        .onAppear {
            if selectedUploadProviderID.isEmpty {
                selectedUploadProviderID = fileCloudProviders.selectedProviderID
            }
        }
        .onDisappear {
            peopleSearch.cancel()
            cleanupAttachments()
        }
        .interactiveDismissDisabled(isPosting || isImportingAttachments)
        .alert(item: $composerAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private var trimmedEventContent: String {
        newEvent.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasPostContent: Bool {
        !trimmedEventContent.isEmpty || !attachments.isEmpty || quoteContext != nil
    }

    private var canPost: Bool {
        hasPostContent && contentWarning.isPublishable
            && (keyManager.selectedPublicKeyHex.map { contentSafety.canPublish(as: $0) } ?? true)
            && !selectedRelayURLs().isEmpty
    }

    private var selectedUploadProvider: FileCloudProvider? {
        fileCloudProviders.enabledProviders.first { $0.id == selectedUploadProviderID }
            ?? fileCloudProviders.selectedProvider
    }

    private var maximumPhotoPickerSelectionCount: Int {
        if attachments.isEmpty {
            return MediaUploadPolicy.maximumImageCount
        }
        guard attachments.allSatisfy({ $0.kind == .image }) else { return 1 }
        return max(1, MediaUploadPolicy.maximumImageCount - attachments.count)
    }

    private var attachmentMenu: some View {
        Menu {
            Button {
                isPhotoPickerPresented = true
            } label: {
                Label("Photo or Video", systemImage: "photo.on.rectangle")
            }
            .disabled(!canPresentPhotoPicker)

            Button {
                isFileImporterPresented = true
            } label: {
                Label("File", systemImage: "doc")
            }
            .disabled(!attachments.isEmpty)

            if !fileCloudProviders.enabledProviders.isEmpty {
                Divider()

                Picker("Upload Service", selection: $selectedUploadProviderID) {
                    ForEach(fileCloudProviders.enabledProviders) { provider in
                        Text(provider.title).tag(provider.id)
                    }
                }
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isPosting || isImportingAttachments)
        .accessibilityLabel("Add Attachment")
    }

    private var canPresentPhotoPicker: Bool {
        attachments.isEmpty
            || (attachments.allSatisfy { $0.kind == .image }
                && attachments.count < MediaUploadPolicy.maximumImageCount)
    }

    private var detectedMentionPublicKeys: [String] {
        NostrInlineText.profileMentionPublicKeys(in: newEvent)
    }

    private var mentionSuggestions: [ProfileSearchProfile] {
        Array(peopleSearch.results.compactMap(\.profile).prefix(8))
    }

    private var hashtagSuggestions: [HashtagSuggestion] {
        guard let activeMentionQuery, activeMentionQuery.kind == .hashtag else { return [] }
        return HashtagCompletion.suggestions(
            for: activeMentionQuery.query.lowercased(),
            counts: cachedHashtagCounts ?? [:]
        )
    }

    private func scheduleMentionSearch() {
        guard let activeMentionQuery else {
            peopleSearch.cancel()
            return
        }

        switch activeMentionQuery.kind {
        case .mention:
            let contentSafety = contentSafety
            peopleSearch.search(
                activeMentionQuery.query,
                context: ProfileSearchController.Context(
                    modelContext: modelContext,
                    nostrData: nostrData,
                    activePublicKey: selectedPublicKeyHex,
                    isBlocked: { contentSafety.isBlocked($0) }
                )
            )
        case .hashtag:
            peopleSearch.cancel()
            if cachedHashtagCounts == nil {
                cachedHashtagCounts = HashtagCompletion.cachedCounts(in: modelContext)
            }
        }
    }

    private func insertMention(_ profile: ProfileSearchProfile) {
        guard let activeMentionQuery,
            let replacement = ComposerMentionEditing.replacing(
                activeMentionQuery,
                in: newEvent,
                publicKey: profile.publicKey
            )
        else {
            return
        }

        newEvent = replacement.text
        composerSelection = replacement.selection
        self.activeMentionQuery = nil
        peopleSearch.cancel()
    }

    private func insertHashtag(_ suggestion: HashtagSuggestion) {
        guard let activeMentionQuery,
            let replacement = ComposerMentionEditing.replacing(
                activeMentionQuery,
                in: newEvent,
                hashtag: suggestion.hashtag
            )
        else {
            return
        }

        newEvent = replacement.text
        composerSelection = replacement.selection
        self.activeMentionQuery = nil
    }

    private var composerPublicKey: String {
        guard let publicKeyHex = selectedPublicKeyHex else {
            return keyManager.pendingPublicKey
        }

        return bech32_pubkey(publicKeyHex) ?? publicKeyHex
    }

    private var composerAvatarURL: URL? {
        guard let publicKeyHex = selectedPublicKeyHex else { return nil }
        return userProfiles.first { $0.publicKey == publicKeyHex }?.avatarUrl
    }

    private func profile(for publicKey: String) -> RUserProfile? {
        userProfiles.first { $0.publicKey == publicKey }
    }

    private var selectedPublicKeyHex: String? {
        if let privateKeyHex = keyManager.selectedPrivateKeyHex {
            return privkey_to_pubkey(privkey: privateKeyHex)
        }

        guard case .pub(let publicKeyHex) = decode_bech32_key(keyManager.selectedKey) else {
            return nil
        }

        return publicKeyHex
    }

    @MainActor
    private func postEvent() async {
        guard hasPostContent, !isPosting else { return }
        if !trimmedEventContent.isEmpty, !TextNoteFeedPolicy.accepts(content: trimmedEventContent) {
            presentComposerAlert(title: "Couldn't Post", message: TextNoteFeedPolicy.rejectedContentMessage)
            return
        }
        if let error = contentWarning.publicationError {
            presentComposerAlert(title: "Content Not Permitted", message: error)
            return
        }
        let attemptID = MediaUploadDebug.makeAttemptID()
        composerAlert = nil
        MediaUploadDebug.log(
            attemptID,
            "POST tapped textChars=\(trimmedEventContent.count) attachments=\(attachments.count) kinds=\(attachments.map { $0.kind.rawValue }.joined(separator: ","))"
        )

        guard keyManager.selectedPrivateKeyHex != nil else {
            let message = "Save a private key before posting."
            MediaUploadDebug.log(attemptID, "POST aborted reason=missing-private-key")
            presentComposerAlert(title: "Couldn't Post", message: message)
            return
        }

        guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newPost) else {
            MediaUploadDebug.log(attemptID, "POST aborted reason=authentication")
            return
        }

        guard let signer = privkey_to_pubkey(privkey: privateKeyHex), contentSafety.canPublish(as: signer) else {
            presentComposerAlert(title: "Account Restricted", message: AppPublicationError.accountRestricted.localizedDescription)
            return
        }

        let relayUrls = selectedRelayURLs()
        guard !relayUrls.isEmpty else {
            let message = "Select at least one relay before posting."
            MediaUploadDebug.log(attemptID, "POST aborted reason=no-active-relay")
            presentComposerAlert(title: "Couldn't Post", message: message)
            return
        }
        MediaUploadDebug.log(
            attemptID,
            "POST relays=\(relayUrls.map { MediaUploadDebug.endpointLabel($0) }.joined(separator: ","))"
        )

        var pendingContent = composedContent(with: [])

        do {
            isPosting = true
            let uploadedAttachments = try await uploadAttachments(
                privateKeyHex: privateKeyHex,
                attemptID: attemptID
            )
            pendingContent = composedContent(with: uploadedAttachments)
            let mediaMetadata = uploadedAttachments.map(\.metadataTags)
            let draft = NIP01.textNote(
                content: pendingContent,
                isSensitive: includeSensitiveContent,
                sensitiveReason: sensitiveContentReason,
                mediaMetadata: mediaMetadata,
                quoteTarget: quoteContext?.target
            )
            let postEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
            let fallbackPostEvent: PostEventContent?

            if draft.nips.contains(.nip27) {
                let fallbackDraft = NIP01.textNote(
                    content: pendingContent,
                    isSensitive: includeSensitiveContent,
                    sensitiveReason: sensitiveContentReason,
                    mediaMetadata: mediaMetadata,
                    parseProfileMentions: false,
                    quoteTarget: quoteContext?.target
                )
                fallbackPostEvent = try PostEventContent(
                    privateKeyHex: privateKeyHex,
                    draft: fallbackDraft
                )
            } else {
                fallbackPostEvent = nil
            }

            MediaUploadDebug.log(
                attemptID,
                "DRAFT ready event=\(postEvent.event.id.prefix(8)) contentChars=\(pendingContent.count) imeta=\(mediaMetadata.count)"
            )
            publish(
                postEvent,
                to: relayUrls,
                fallbackPostEvent: fallbackPostEvent,
                attemptID: attemptID
            )
        } catch {
            isPosting = false
            postingStatus = nil
            let reason = userFacingErrorMessage(error)
            let didSavePendingPost = savePendingPost(content: pendingContent)
            MediaUploadDebug.log(
                attemptID,
                "POST failed savedPending=\(didSavePendingPost) errorType=\(String(describing: type(of: error))) reason=\(shortErrorMessage(error))"
            )
            let message = didSavePendingPost
                ? "The post was not sent. A copy was saved to retry.\n\n\(reason)"
                : "Nothing was posted.\n\n\(reason)"
            presentComposerAlert(title: "Couldn't Post", message: message)
        }
    }

    private func selectedRelayURLs() -> [URL] {
        ComposerRelaySelection.urls(from: selectedPostingOptions)
    }

    private func publish(
        _ postEvent: PostEventContent,
        to relayUrls: [URL],
        fallbackPostEvent: PostEventContent? = nil,
        attemptID: String
    ) {
        var completedCount = 0
        var failedCount = 0
        var didStoreAcceptedEvent = false
        var didCompleteComposer = false
        var firstFailureMessage: String?

        print(
            "[Post] SEND event=\(postEvent.event.id.prefix(8)) relays=\(relayUrls.count) contentLength=\(postEvent.content.count)"
        )
        MediaUploadDebug.log(
            attemptID,
            "RELAY send event=\(postEvent.event.id.prefix(8)) count=\(relayUrls.count)"
        )

        for relayUrl in relayUrls {
            postEvent.sendToNostr(relayUrl: relayUrl, contentSafety: contentSafety) { result in
                Task { @MainActor in
                    completedCount += 1

                    switch result {
                    case .success:
                        print(
                            "[Post] ACCEPT event=\(postEvent.event.id.prefix(8)) relay=\(relayUrl.absoluteString)"
                        )
                        if !didStoreAcceptedEvent {
                            NostrData.shared.storeAcceptedEvent(postEvent.event)
                            didStoreAcceptedEvent = true
                        }

                        if !didCompleteComposer {
                            didCompleteComposer = true
                            MediaUploadDebug.log(
                                attemptID,
                                "RELAY accepted event=\(postEvent.event.id.prefix(8)) relay=\(MediaUploadDebug.endpointLabel(relayUrl))"
                            )
                            finishPostingSuccess(attemptID: attemptID)
                        }
                    case .failure(let error):
                        failedCount += 1
                        print(
                            "[Post] REJECT event=\(postEvent.event.id.prefix(8)) relay=\(relayUrl.absoluteString) reason=\(shortErrorMessage(error))"
                        )
                        if firstFailureMessage == nil {
                            firstFailureMessage = shortErrorMessage(error)
                        }
                        MediaUploadDebug.log(
                            attemptID,
                            "RELAY rejected event=\(postEvent.event.id.prefix(8)) relay=\(MediaUploadDebug.endpointLabel(relayUrl)) reason=\(shortErrorMessage(error))"
                        )
                    }

                    guard completedCount == relayUrls.count else { return }
                    guard !didCompleteComposer else { return }

                    if failedCount == relayUrls.count, let fallbackPostEvent {
                        print("[Post] RETRY event=\(postEvent.event.id.prefix(8)) mode=plain-text")
                        MediaUploadDebug.log(attemptID, "RELAY retry mode=plain-text-mentions")
                        publish(fallbackPostEvent, to: relayUrls, attemptID: attemptID)
                        return
                    }

                    finishPostingFailure(
                        firstFailureMessage: firstFailureMessage,
                        pendingContent: postEvent.content,
                        attemptID: attemptID
                    )
                }
            }
        }
    }

    @MainActor
    private func finishPostingSuccess(attemptID: String) {
        isPosting = false
        postingStatus = nil
        MediaUploadDebug.log(attemptID, "POST complete")
        EfimerousManager.shared.showMessage("Posted")

        cleanupAttachments()
        newEvent = ""
        contentWarning = .none
        presentationMode.wrappedValue.dismiss()
    }

    @MainActor
    private func finishPostingFailure(
        firstFailureMessage: String?,
        pendingContent: String,
        attemptID: String
    ) {
        isPosting = false
        postingStatus = nil
        let didSavePendingPost = savePendingPost(content: pendingContent)
        let reason = firstFailureMessage ?? "No relay accepted the event."
        MediaUploadDebug.log(
            attemptID,
            "POST relay-failure savedPending=\(didSavePendingPost) reason=\(reason)"
        )
        let message = didSavePendingPost
            ? "No relay accepted the post. A copy was saved to retry.\n\n\(reason)"
            : "No relay accepted the post.\n\n\(reason)"
        presentComposerAlert(title: "Couldn't Post", message: message)
    }

    @discardableResult
    private func savePendingPost(content: String? = nil) -> Bool {
        let content = (content ?? trimmedEventContent)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty else {
            return false
        }

        let pendingPost = PendingPost(
            content: content,
            timestamp: Date(),
            isSensitiveContent: includeSensitiveContent,
            sensitiveContentReason: sensitiveContentReason.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        modelContext.insert(pendingPost)
        try? modelContext.save()
        return true
    }

    @MainActor
    private func uploadAttachments(
        privateKeyHex: String,
        attemptID: String
    ) async throws -> [FileCloudUploadResult] {
        guard !attachments.isEmpty else { return [] }
        guard let provider = selectedUploadProvider else {
            MediaUploadDebug.log(attemptID, "UPLOAD aborted reason=no-selected-provider")
            throw FileCloudUploadError.noProvider
        }

        MediaUploadDebug.log(
            attemptID,
            "UPLOAD batch provider=\(provider.title) providerID=\(provider.id) mode=\(provider.uploadMode.rawValue) endpoint=\(MediaUploadDebug.endpointLabel(provider.endpointURL)) count=\(attachments.count) fullQuality=\(fileCloudProviders.usesFullQualityUploads)"
        )

        var results: [FileCloudUploadResult] = []
        results.reserveCapacity(attachments.count)

        for index in attachments.indices {
            if let uploaded = attachments[index].uploadResult {
                MediaUploadDebug.log(
                    attemptID,
                    "UPLOAD reuse index=\(index + 1) host=\(uploaded.url.host ?? "unknown")"
                )
                results.append(uploaded)
                continue
            }

            let attachment = attachments[index]
            guard MediaUploadPolicy.supports(attachment.kind, provider: provider) else {
                MediaUploadDebug.log(
                    attemptID,
                    "UPLOAD unsupported index=\(index + 1) kind=\(attachment.kind.rawValue) provider=\(provider.title)"
                )
                throw ComposerAttachmentError.providerDoesNotSupport(
                    provider.title,
                    attachment.kindLabel
                )
            }

            postingStatus = attachments.count == 1
                ? "Preparing \(attachment.kindLabel.lowercased())"
                : "Preparing \(index + 1) of \(attachments.count)"
            MediaUploadDebug.log(
                attemptID,
                "PREPARE start index=\(index + 1) kind=\(attachment.kind.rawValue) sourceBytes=\(attachment.byteCount) mime=\(attachment.mimeType) captureLocation=\(attachment.includesCaptureLocation)"
            )
            let prepared = try await ComposerAttachmentProcessor.prepare(
                attachment,
                fullQuality: fileCloudProviders.usesFullQualityUploads
            )
            defer {
                if let disposableURL = prepared.disposableURL {
                    ComposerAttachmentFileStore.remove(disposableURL)
                }
            }
            MediaUploadDebug.log(
                attemptID,
                "PREPARE complete index=\(index + 1) outputBytes=\(prepared.uploadFile.byteCount) mime=\(prepared.uploadFile.mimeType) derivedFile=\(prepared.disposableURL != nil) tags=\(prepared.uploadFile.metadataTags.compactMap(\.first).joined(separator: ","))"
            )

            postingStatus = attachments.count == 1
                ? "Uploading \(attachment.kindLabel.lowercased())"
                : "Uploading \(index + 1) of \(attachments.count)"
            let uploaded = try await FileCloudUploader.upload(
                prepared.uploadFile,
                using: provider,
                privateKeyHex: privateKeyHex,
                attemptID: attemptID
            )
            attachments[index].uploadResult = uploaded
            results.append(uploaded)
        }

        postingStatus = "Publishing"
        return results
    }

    private func composedContent(with uploadedAttachments: [FileCloudUploadResult]) -> String {
        var components: [String] = []
        if !trimmedEventContent.isEmpty {
            components.append(trimmedEventContent)
        }
        components.append(contentsOf: uploadedAttachments.map { $0.url.absoluteString })
        if let quoteContext {
            components.append(quoteContext.reference.canonicalLink)
        }
        return components.joined(separator: "\n\n")
    }

    @MainActor
    private func importPhotoPickerItems(_ items: [PhotosPickerItem]) async {
        guard !isPosting else { return }
        isImportingAttachments = true
        defer {
            isImportingAttachments = false
            photoPickerItems = []
        }

        for item in items {
            var importedURL: URL?
            do {
                guard let transferredFile = try await item.loadTransferable(
                    type: ComposerTransferredFile.self
                ) else {
                    throw ComposerAttachmentError.couldNotPrepare("Attachment")
                }
                importedURL = transferredFile.url
                let suggestedType = item.supportedContentTypes.first {
                    $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .video)
                }
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try ComposerAttachment(
                        sourceURL: transferredFile.url,
                        suggestedContentType: suggestedType
                    )
                }.value
                try addAttachment(attachment)
                MediaUploadDebug.log(
                    "COMPOSER",
                    "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType) total=\(attachments.count)"
                )
                importedURL = nil
            } catch {
                if let importedURL {
                    ComposerAttachmentFileStore.remove(importedURL)
                }
                let message = userFacingErrorMessage(error)
                MediaUploadDebug.log("COMPOSER", "IMPORT failed reason=\(shortErrorMessage(error))")
                presentComposerAlert(title: "Couldn't Add Attachment", message: message)
            }
        }
    }

    @MainActor
    private func importFile(_ result: Result<[URL], Error>) {
        do {
            guard let sourceURL = try result.get().first else { return }
            isImportingAttachments = true

            Task { @MainActor in
                defer { isImportingAttachments = false }

                do {
                    let attachment = try await Task.detached(priority: .userInitiated) {
                        let localURL = try ComposerAttachmentFileStore.copySecurityScopedFile(sourceURL)
                        do {
                            return try ComposerAttachment(sourceURL: localURL)
                        } catch {
                            ComposerAttachmentFileStore.remove(localURL)
                            throw error
                        }
                    }.value
                    try addAttachment(attachment)
                    MediaUploadDebug.log(
                        "COMPOSER",
                        "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType) total=\(attachments.count)"
                    )
                } catch {
                    let message = userFacingErrorMessage(error)
                    MediaUploadDebug.log("COMPOSER", "IMPORT failed reason=\(shortErrorMessage(error))")
                    presentComposerAlert(title: "Couldn't Add Attachment", message: message)
                }
            }
        } catch {
            let message = userFacingErrorMessage(error)
            MediaUploadDebug.log("COMPOSER", "IMPORT failed reason=\(shortErrorMessage(error))")
            presentComposerAlert(title: "Couldn't Add Attachment", message: message)
        }
    }

    private func addAttachment(_ attachment: ComposerAttachment) throws {
        guard MediaUploadPolicy.canAdd(
            attachment.kind,
            to: attachments.map(\.kind)
        ) else {
            ComposerAttachmentFileStore.remove(attachment.sourceURL)
            throw ComposerAttachmentError.incompatibleSelection
        }

        attachments.append(attachment)
    }

    private func removeAttachment(id: UUID) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let attachment = attachments.remove(at: index)
        ComposerAttachmentFileStore.remove(attachment.sourceURL)
        MediaUploadDebug.log(
            "COMPOSER",
            "REMOVE kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) remaining=\(attachments.count)"
        )
    }

    private func cancelComposer() {
        cleanupAttachments()
        presentationMode.wrappedValue.dismiss()
    }

    private func cleanupAttachments() {
        attachments.forEach { ComposerAttachmentFileStore.remove($0.sourceURL) }
        attachments.removeAll(keepingCapacity: false)
    }

    private func shortErrorMessage(_ error: Error) -> String {
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            return "Could not post"
        }

        guard message.count > 140 else {
            return message
        }

        return "\(message.prefix(140))..."
    }

    private func userFacingErrorMessage(_ error: Error) -> String {
        if let uploadError = error as? FileCloudUploadError {
            return uploadError.userMessage
        }
        return shortErrorMessage(error)
    }

    @MainActor
    private func presentComposerAlert(title: String, message: String) {
        composerAlert = ComposerAlert(title: title, message: message)
    }
}

struct ComposerAttachmentStrip: View {
    @Binding var attachments: [ComposerAttachment]
    let isInteractionDisabled: Bool
    let onRemove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach($attachments) { $attachment in
                    ComposerAttachmentCard(
                        attachment: $attachment,
                        isInteractionDisabled: isInteractionDisabled,
                        onRemove: { onRemove(attachment.id) }
                    )
                }
            }
            .padding(.vertical, 2)
        }
        .scrollIndicators(.hidden)
        .frame(height: 138)
        .accessibilityLabel("Selected attachments")
    }
}

private struct ComposerAttachmentCard: View {
    @Binding var attachment: ComposerAttachment
    let isInteractionDisabled: Bool
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                attachmentPreview

                Menu {
                    if attachment.kind == .image || attachment.kind == .video {
                        Toggle(isOn: includesCaptureLocation) {
                            Label("Include Capture Location", systemImage: "location")
                        }
                        .disabled(attachment.uploadResult != nil)
                    }

                    Button(role: .destructive, action: onRemove) {
                        Label("Remove Attachment", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.primary, .regularMaterial)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .padding(4)
                .disabled(isInteractionDisabled)
                .accessibilityLabel("Attachment Options")
            }

            Text(attachment.fileName)
                .font(.caption)
                .lineLimit(1)

            HStack(spacing: 4) {
                Text(ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file))

                if attachment.uploadResult != nil {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityLabel("Uploaded")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .frame(width: 124, alignment: .leading)
    }

    private var attachmentPreview: some View {
        Group {
            if let thumbnailData = attachment.thumbnailData,
                let image = UIImage(data: thumbnailData)
            {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: attachment.systemImage)
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.08))
            }
        }
        .frame(width: 124, height: 94)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }

    private var includesCaptureLocation: Binding<Bool> {
        Binding(
            get: { attachment.includesCaptureLocation },
            set: { newValue in
                attachment.includesCaptureLocation = newValue
                attachment.uploadResult = nil
            }
        )
    }
}

enum ComposerAttachmentCollection {
    static func add(
        _ attachment: ComposerAttachment,
        to attachments: inout [ComposerAttachment]
    ) throws {
        guard MediaUploadPolicy.canAdd(
            attachment.kind,
            to: attachments.map(\.kind)
        ) else {
            ComposerAttachmentFileStore.remove(attachment.sourceURL)
            throw ComposerAttachmentError.incompatibleSelection
        }

        attachments.append(attachment)
    }

    static func remove(id: UUID, from attachments: inout [ComposerAttachment]) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let attachment = attachments.remove(at: index)
        ComposerAttachmentFileStore.remove(attachment.sourceURL)
    }

    static func cleanup(_ attachments: inout [ComposerAttachment]) {
        attachments.forEach { ComposerAttachmentFileStore.remove($0.sourceURL) }
        attachments.removeAll(keepingCapacity: false)
    }
}

struct ComposerAttachmentPickerButton: View {
    enum LabelStyle {
        case plus
        case paperclip
    }

    @Binding var attachments: [ComposerAttachment]
    @Binding var isImporting: Bool
    let labelStyle: LabelStyle
    let isDisabled: Bool
    let onError: (String) -> Void

    @State private var isPhotoPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var photoPickerItems: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button {
                isPhotoPickerPresented = true
            } label: {
                Label("Photo or Video", systemImage: "photo.on.rectangle")
            }
            .disabled(!canPresentPhotoPicker)

            Button {
                isFileImporterPresented = true
            } label: {
                Label("File", systemImage: "doc")
            }
            .disabled(!attachments.isEmpty)
        } label: {
            Image(systemName: labelStyle == .plus ? "plus" : "paperclip")
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled || isImporting)
        .accessibilityLabel("Add Attachment")
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $photoPickerItems,
            maxSelectionCount: maximumPhotoPickerSelectionCount,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.data, .audio],
            allowsMultipleSelection: false,
            onCompletion: importFile
        )
        .onChange(of: photoPickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await importPhotoPickerItems(items)
            }
        }
    }

    private var maximumPhotoPickerSelectionCount: Int {
        if attachments.isEmpty {
            return MediaUploadPolicy.maximumImageCount
        }
        guard attachments.allSatisfy({ $0.kind == .image }) else { return 1 }
        return max(1, MediaUploadPolicy.maximumImageCount - attachments.count)
    }

    private var canPresentPhotoPicker: Bool {
        attachments.isEmpty
            || (attachments.allSatisfy { $0.kind == .image }
                && attachments.count < MediaUploadPolicy.maximumImageCount)
    }

    @MainActor
    private func importPhotoPickerItems(_ items: [PhotosPickerItem]) async {
        guard !isDisabled else { return }
        isImporting = true
        defer {
            isImporting = false
            photoPickerItems = []
        }

        for item in items {
            var importedURL: URL?
            do {
                guard let transferredFile = try await item.loadTransferable(
                    type: ComposerTransferredFile.self
                ) else {
                    throw ComposerAttachmentError.couldNotPrepare("Attachment")
                }
                importedURL = transferredFile.url
                let suggestedType = item.supportedContentTypes.first {
                    $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .video)
                }
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try ComposerAttachment(
                        sourceURL: transferredFile.url,
                        suggestedContentType: suggestedType
                    )
                }.value
                try ComposerAttachmentCollection.add(attachment, to: &attachments)
                importedURL = nil
                MediaUploadDebug.log(
                    "COMPOSER",
                    "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType) total=\(attachments.count)"
                )
            } catch {
                if let importedURL {
                    ComposerAttachmentFileStore.remove(importedURL)
                }
                report(error)
            }
        }
    }

    @MainActor
    private func importFile(_ result: Result<[URL], Error>) {
        do {
            guard let sourceURL = try result.get().first else { return }
            isImporting = true

            Task { @MainActor in
                defer { isImporting = false }

                do {
                    let attachment = try await Task.detached(priority: .userInitiated) {
                        let localURL = try ComposerAttachmentFileStore.copySecurityScopedFile(sourceURL)
                        do {
                            return try ComposerAttachment(sourceURL: localURL)
                        } catch {
                            ComposerAttachmentFileStore.remove(localURL)
                            throw error
                        }
                    }.value
                    try ComposerAttachmentCollection.add(attachment, to: &attachments)
                    MediaUploadDebug.log(
                        "COMPOSER",
                        "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType) total=\(attachments.count)"
                    )
                } catch {
                    report(error)
                }
            }
        } catch {
            report(error)
        }
    }

    private func report(_ error: Error) {
        let message: String
        if let uploadError = error as? FileCloudUploadError {
            message = uploadError.userMessage
        } else {
            let localized = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            message = localized.isEmpty ? "The attachment could not be added." : localized
        }
        MediaUploadDebug.log("COMPOSER", "IMPORT failed reason=\(message)")
        onError(message)
    }
}

private struct ComposerPostButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(
                isEnabled ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel)
            )
            .frame(minWidth: 58, minHeight: 34)
            .padding(.horizontal, 4)
            .background(
                isEnabled ? Color(uiColor: .label) : Color(uiColor: .secondarySystemFill),
                in: Capsule()
            )
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The word being completed at the caret: an `@` mention or a `#` hashtag.
struct ComposerMentionQuery: Equatable {
    enum Kind: Equatable {
        case mention
        case hashtag
    }

    let query: String
    let replacementRange: NSRange
    var kind: Kind = .mention
}

enum ComposerMentionEditing {
    static func activeQuery(in text: String, selection: NSRange) -> ComposerMentionQuery? {
        let source = text as NSString
        guard selection.length == 0,
            selection.location <= source.length
        else {
            return nil
        }

        var cursor = selection.location
        while cursor > 0 {
            let candidateLocation = cursor - 1
            let scalar = source.character(at: candidateLocation)

            if scalar == 35 { // #
                if candidateLocation > 0,
                    isIdentifierCharacter(source.character(at: candidateLocation - 1))
                {
                    cursor = candidateLocation
                    continue
                }

                let queryRange = NSRange(
                    location: candidateLocation + 1,
                    length: selection.location - candidateLocation - 1
                )
                let query = source.substring(with: queryRange)
                guard query.utf16.count <= 64,
                    query.utf16.allSatisfy(isIdentifierCharacter)
                else {
                    return nil
                }

                return ComposerMentionQuery(
                    query: query,
                    replacementRange: NSRange(
                        location: candidateLocation,
                        length: selection.location - candidateLocation
                    ),
                    kind: .hashtag
                )
            }

            if scalar == 64 { // @
                if candidateLocation > 0 {
                    let previousScalar = source.character(at: candidateLocation - 1)
                    if isIdentifierCharacter(previousScalar) {
                        cursor = candidateLocation
                        continue
                    }
                }

                let queryRange = NSRange(
                    location: candidateLocation + 1,
                    length: selection.location - candidateLocation - 1
                )
                let query = source.substring(with: queryRange)
                guard query.utf16.count <= 256,
                    !query.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) })
                else {
                    return nil
                }

                return ComposerMentionQuery(
                    query: query,
                    replacementRange: NSRange(
                        location: candidateLocation,
                        length: selection.location - candidateLocation
                    )
                )
            }

            if isBoundary(scalar) {
                return nil
            }
            cursor = candidateLocation
        }

        return nil
    }

    static func replacing(
        _ mention: ComposerMentionQuery,
        in text: String,
        publicKey: String
    ) -> (text: String, selection: NSRange)? {
        guard ProfileSearchProfile.isValidPublicKey(publicKey),
            let npub = bech32_pubkey(publicKey)
        else {
            return nil
        }

        let source = text as NSString
        guard mention.replacementRange.location >= 0,
            NSMaxRange(mention.replacementRange) <= source.length,
            source.substring(with: mention.replacementRange).hasPrefix("@")
        else {
            return nil
        }

        let nextLocation = NSMaxRange(mention.replacementRange)
        let alreadyHasTrailingWhitespace = nextLocation < source.length
            && isBoundary(source.character(at: nextLocation))
        let replacement = "@\(npub)" + (alreadyHasTrailingWhitespace ? "" : " ")
        let updated = source.replacingCharacters(in: mention.replacementRange, with: replacement)
        let selection = NSRange(
            location: mention.replacementRange.location + (replacement as NSString).length,
            length: 0
        )
        return (updated, selection)
    }

    /// The text with the typed `#word` replaced by the chosen hashtag and a
    /// space, and the caret after it.
    static func replacing(
        _ query: ComposerMentionQuery,
        in text: String,
        hashtag: String
    ) -> (text: String, selection: NSRange)? {
        let source = text as NSString
        guard query.kind == .hashtag,
            !hashtag.isEmpty,
            query.replacementRange.location >= 0,
            NSMaxRange(query.replacementRange) <= source.length,
            source.substring(with: query.replacementRange).hasPrefix("#")
        else {
            return nil
        }

        let nextLocation = NSMaxRange(query.replacementRange)
        let alreadyHasTrailingWhitespace = nextLocation < source.length
            && isBoundary(source.character(at: nextLocation))
        let replacement = "#\(hashtag)" + (alreadyHasTrailingWhitespace ? "" : " ")
        let updated = source.replacingCharacters(in: query.replacementRange, with: replacement)
        let selection = NSRange(
            location: query.replacementRange.location + (replacement as NSString).length,
            length: 0
        )
        return (updated, selection)
    }

    private static func isIdentifierCharacter(_ scalar: unichar) -> Bool {
        guard let unicodeScalar = UnicodeScalar(scalar) else { return false }
        return CharacterSet.alphanumerics.contains(unicodeScalar)
            || unicodeScalar == "_"
    }

    private static func isBoundary(_ scalar: unichar) -> Bool {
        guard let unicodeScalar = UnicodeScalar(scalar) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(unicodeScalar)
    }
}

/// What a pill field draws as pills, how it labels them, what it tints, and
/// which word at the caret it completes. The text itself never changes.
struct TextPillStyle {
    /// Ranges of the text (UTF-16) drawn as pills, sorted and not overlapping.
    let pillRanges: (String) -> [NSRange]
    /// What a pill shows for the text it stands for.
    let label: (String) -> String
    /// Ranges drawn in the tint color without becoming pills.
    var tintedRanges: (String) -> [NSRange] = { _ in [] }
    /// The word being completed at the caret.
    let activeQuery: (String, NSRange) -> ComposerMentionQuery?
    /// Prose capitalizes and corrects; a list of terms does neither.
    var autocapitalization: UITextAutocapitalizationType = .sentences
    var autocorrection: UITextAutocorrectionType = .default

    /// New Post: quoted notes, events and addresses become pills; `@` and `#`
    /// are completed.
    static let composer = TextPillStyle(
        pillRanges: ComposerReferencePills.ranges(in:),
        label: ComposerReferencePills.label(for:),
        activeQuery: ComposerMentionEditing.activeQuery(in:selection:)
    )
}

/// The text field with pills: the post in New Post and a watcher's filters.
struct NostrComposerInput: View {
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var activeMentionQuery: ComposerMentionQuery?
    let placeholder: String
    var pillStyle: TextPillStyle = .composer

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .allowsHitTesting(false)
            }

            NostrComposerTextView(
                text: $text,
                selection: $selection,
                activeMentionQuery: $activeMentionQuery,
                pillStyle: pillStyle
            )
        }
    }
}

/// Which quoted references the composer draws as compact pills, and how text
/// positions map between what is shown (one character per pill) and the
/// post's text (the whole `nostr:nevent…`). The post's text never changes:
/// pills are only how it is displayed.
enum ComposerReferencePills {
    /// Ranges of the post's text (UTF-16) whose reference gets a preview card:
    /// the same notes, articles and addresses `EventContentParser` extracts.
    static func ranges(in text: String) -> [NSRange] {
        let embeds = EventContentParser.references(in: text).embeds
        var eventIDs = Set<String>()
        var coordinates = Set<String>()
        for embed in embeds {
            switch embed {
            case .event(let reference):
                eventIDs.insert(reference.id)
            case .article(let reference), .address(let reference):
                coordinates.insert(reference.coordinate)
            case .youTube, .image, .video, .link:
                break
            }
        }

        let eventRanges = NostrEventLinks.matches(in: text)
            .filter { eventIDs.contains($0.reference.id) }
            .map { NSRange($0.range, in: text) }
        let addressRanges = NostrAddressLinks.matches(in: text)
            .filter { coordinates.contains($0.reference.coordinate) }
            .map { NSRange($0.range, in: text) }

        var ranges: [NSRange] = []
        for range in (eventRanges + addressRanges).sorted(by: { $0.location < $1.location })
        where ranges.last.map({ NSMaxRange($0) <= range.location }) ?? true {
            ranges.append(range)
        }
        return ranges
    }

    /// "nevent1qqs…mctwt": the kind of identifier and its two ends.
    static func label(for token: String) -> String {
        var bare = token
        if bare.lowercased().hasPrefix("nostr:") {
            bare.removeFirst("nostr:".count)
        }
        guard bare.count > 18 else { return bare }
        return "\(bare.prefix(10))…\(bare.suffix(5))"
    }

    /// Where a position of the post's text falls on screen. Inside a pill it
    /// falls after it.
    static func displayLocation(forTextLocation location: Int, pills: [NSRange]) -> Int {
        var shift = 0
        for pill in pills {
            if location >= NSMaxRange(pill) {
                shift += pill.length - 1
            } else if location > pill.location {
                return pill.location - shift + 1
            } else {
                break
            }
        }
        return location - shift
    }

    /// Where a position on screen falls in the post's text.
    static func textLocation(forDisplayLocation location: Int, pills: [NSRange]) -> Int {
        var shift = 0
        for pill in pills {
            let displayStart = pill.location - shift
            guard location > displayStart else { break }
            shift += pill.length - 1
        }
        return location + shift
    }
}

private extension NSAttributedString.Key {
    /// On a pill: the full reference it stands for in the post's text.
    static let composerReferenceToken = NSAttributedString.Key("composerReferenceToken")
}

/// The composer's text view. Copy and cut put the post's text on the
/// pasteboard, so a pill copies as its whole reference.
private final class ComposerTextView: UITextView {
    override func copy(_ sender: Any?) {
        guard let text = selectedPostText else { return super.copy(sender) }
        UIPasteboard.general.string = text
    }

    override func cut(_ sender: Any?) {
        guard let text = selectedPostText else { return super.cut(sender) }
        UIPasteboard.general.string = text
        let range = selectedRange
        textStorage.replaceCharacters(in: range, with: "")
        selectedRange = NSRange(location: range.location, length: 0)
        delegate?.textViewDidChange?(self)
    }

    private var selectedPostText: String? {
        guard selectedRange.length > 0,
            NSMaxRange(selectedRange) <= attributedText.length
        else {
            return nil
        }
        return ComposerTextAttributes.postText(
            from: attributedText.attributedSubstring(from: selectedRange)
        )
    }
}

private enum ComposerTextAttributes {
    /// The post's text behind what is shown: each pill back to its reference.
    static func postText(from attributed: NSAttributedString) -> String {
        var text = ""
        let source = attributed.string as NSString
        attributed.enumerateAttribute(
            .composerReferenceToken,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            if let token = value as? String {
                text += token
            } else {
                text += source.substring(with: range)
            }
        }
        return text
    }

    /// The ranges the pills of `attributed` stand for in the post's text.
    static func pillTextRanges(in attributed: NSAttributedString) -> [NSRange] {
        var ranges: [NSRange] = []
        var shift = 0
        attributed.enumerateAttribute(
            .composerReferenceToken,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            guard let token = value as? String else { return }
            let length = (token as NSString).length
            ranges.append(NSRange(location: range.location + shift, length: length))
            shift += length - range.length
        }
        return ranges
    }
}

private struct NostrComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var activeMentionQuery: ComposerMentionQuery?
    let pillStyle: TextPillStyle

    func makeUIView(context: Context) -> UITextView {
        let textView = ComposerTextView()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.isOpaque = false
        textView.isScrollEnabled = false
        textView.keyboardDismissMode = .interactive
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.font = .preferredFont(forTextStyle: .body)
        textView.textColor = .label
        textView.autocapitalizationType = pillStyle.autocapitalization
        textView.autocorrectionType = pillStyle.autocorrection
        textView.spellCheckingType = pillStyle.autocorrection == .no ? .no : .default
        context.coordinator.applyHighlighting(to: textView, text: text)
        return textView
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UITextView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width else { return nil }
        let fittingSize = uiView.sizeThatFits(
            CGSize(width: width, height: .greatestFiniteMagnitude)
        )
        return CGSize(width: width, height: max(44, fittingSize.height))
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        textView.adjustsFontForContentSizeCategory = true

        let textChangedExternally = ComposerTextAttributes.postText(from: textView.attributedText) != text
        if textChangedExternally {
            context.coordinator.applyHighlighting(
                to: textView,
                text: text,
                selectedRange: selection
            )
        } else if context.coordinator.postSelection(of: textView) != selection {
            context.coordinator.applySelection(selection, to: textView)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: NostrComposerTextView
        private var isApplyingAttributes = false

        init(parent: NostrComposerTextView) {
            self.parent = parent
        }

        /// The selection in the post's text.
        func postSelection(of textView: UITextView) -> NSRange {
            let pills = ComposerTextAttributes.pillTextRanges(in: textView.attributedText)
            let display = textView.selectedRange
            let start = ComposerReferencePills.textLocation(forDisplayLocation: display.location, pills: pills)
            let end = ComposerReferencePills.textLocation(
                forDisplayLocation: NSMaxRange(display),
                pills: pills
            )
            return NSRange(location: start, length: end - start)
        }

        private func displayRange(for range: NSRange, pills: [NSRange]) -> NSRange {
            let start = ComposerReferencePills.displayLocation(forTextLocation: range.location, pills: pills)
            let end = ComposerReferencePills.displayLocation(forTextLocation: NSMaxRange(range), pills: pills)
            return NSRange(location: start, length: max(0, end - start))
        }

        /// Deleting backward over a pill turns it back into plain text without
        /// its last character, so the reference can be edited like any text.
        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText replacement: String
        ) -> Bool {
            guard replacement.isEmpty,
                range.length == 1,
                textView.markedTextRange == nil,
                range.location < textView.attributedText.length,
                let token = textView.attributedText.attribute(
                    .composerReferenceToken,
                    at: range.location,
                    effectiveRange: nil
                ) as? String
            else {
                return !appliesPillChange(in: textView, range: range, replacement: replacement)
            }

            let font = textView.font ?? .preferredFont(forTextStyle: .body)
            let plain = NSAttributedString(
                string: String(token.dropLast()),
                attributes: [.font: font, .foregroundColor: textView.textColor ?? .label]
            )
            isApplyingAttributes = true
            textView.textStorage.replaceCharacters(in: range, with: plain)
            textView.selectedRange = NSRange(location: range.location + plain.length, length: 0)
            isApplyingAttributes = false
            textViewDidChange(textView)
            return false
        }

        /// An edit that adds, removes or changes a pill (pasting a reference,
        /// typing against one) changes the shown text's length. It is applied
        /// here, before UIKit edits the old text, so UIKit never works with
        /// positions of a text that is no longer shown, and the caret lands
        /// after what was pasted. Every other edit is UIKit's own.
        private func appliesPillChange(
            in textView: UITextView,
            range: NSRange,
            replacement: String
        ) -> Bool {
            guard textView.markedTextRange == nil else { return false }

            let attributed = textView.attributedText ?? NSAttributedString()
            let currentText = ComposerTextAttributes.postText(from: attributed)
            let currentPills = ComposerTextAttributes.pillTextRanges(in: attributed)
            let start = ComposerReferencePills.textLocation(forDisplayLocation: range.location, pills: currentPills)
            let end = ComposerReferencePills.textLocation(forDisplayLocation: NSMaxRange(range), pills: currentPills)
            let textRange = NSRange(location: start, length: end - start)
            let current = currentText as NSString
            guard NSMaxRange(textRange) <= current.length else { return false }

            let updatedText = current.replacingCharacters(in: textRange, with: replacement)
            let updated = updatedText as NSString
            let updatedPills = parent.pillStyle.pillRanges(updatedText)
            guard currentPills.map(current.substring(with:)) != updatedPills.map(updated.substring(with:))
            else {
                return false
            }

            let caret = NSRange(location: start + (replacement as NSString).length, length: 0)
            applyHighlighting(to: textView, text: updatedText, selectedRange: caret)
            parent.text = updatedText
            parent.selection = caret
            parent.activeMentionQuery = parent.pillStyle.activeQuery(updatedText, caret)
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingAttributes else { return }

            let postText = ComposerTextAttributes.postText(from: textView.attributedText)
            let selection = postSelection(of: textView)
            parent.text = postText
            parent.selection = selection
            parent.activeMentionQuery = parent.pillStyle.activeQuery(postText, selection)
            guard textView.markedTextRange == nil else { return }
            applyHighlighting(to: textView, text: postText, selectedRange: selection)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingAttributes else { return }
            let postText = ComposerTextAttributes.postText(from: textView.attributedText)
            let selection = postSelection(of: textView)
            parent.selection = selection
            parent.activeMentionQuery = parent.pillStyle.activeQuery(postText, selection)
        }

        /// Draws the post's text: emphasis in bold and each quoted reference
        /// as a pill. `selectedRange` is in the post's text.
        func applyHighlighting(
            to textView: UITextView,
            text: String,
            selectedRange: NSRange? = nil
        ) {
            let selectedRange = selectedRange ?? postSelection(of: textView)
            let contentOffset = textView.contentOffset
            let font = textView.font ?? .preferredFont(forTextStyle: .body)
            let pills = parent.pillStyle.pillRanges(text)

            isApplyingAttributes = true
            textView.attributedText = Self.attributedString(
                for: text,
                pills: pills,
                tinted: parent.pillStyle.tintedRanges(text),
                label: parent.pillStyle.label,
                font: font,
                textColor: textView.textColor ?? .label,
                tintColor: textView.tintColor.resolvedColor(with: textView.traitCollection),
                traitCollection: textView.traitCollection
            )
            textView.typingAttributes = [
                .font: font,
                .foregroundColor: textView.textColor ?? .label,
            ]
            textView.selectedRange = Self.clampedRange(
                displayRange(for: selectedRange, pills: pills),
                length: textView.attributedText.length
            )
            textView.setContentOffset(contentOffset, animated: false)
            isApplyingAttributes = false
        }

        /// `selection` is in the post's text.
        func applySelection(_ selection: NSRange, to textView: UITextView) {
            let pills = ComposerTextAttributes.pillTextRanges(in: textView.attributedText)
            let clampedSelection = Self.clampedRange(
                displayRange(for: selection, pills: pills),
                length: textView.attributedText.length
            )
            guard textView.selectedRange != clampedSelection else { return }

            isApplyingAttributes = true
            textView.selectedRange = clampedSelection
            isApplyingAttributes = false
        }

        private static func attributedString(
            for text: String,
            pills: [NSRange],
            tinted: [NSRange],
            label: (String) -> String,
            font: UIFont,
            textColor: UIColor,
            tintColor: UIColor,
            traitCollection: UITraitCollection
        ) -> NSAttributedString {
            let attributed = NSMutableAttributedString(
                string: text,
                attributes: [
                    .font: font,
                    .foregroundColor: textColor,
                ]
            )

            let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor
            let boldFont = UIFont(descriptor: descriptor, size: font.pointSize)

            for range in NostrInlineText.emphasisRanges(in: text) {
                attributed.addAttribute(
                    .font,
                    value: boldFont,
                    range: NSRange(range, in: text)
                )
            }

            for range in tinted where NSMaxRange(range) <= attributed.length {
                attributed.addAttribute(.foregroundColor, value: tintColor, range: range)
            }

            let source = text as NSString
            for pill in pills.reversed() {
                let token = source.substring(with: pill)
                attributed.replaceCharacters(
                    in: pill,
                    with: pillString(
                        token: token,
                        label: label(token),
                        font: font,
                        tintColor: tintColor,
                        traitCollection: traitCollection
                    )
                )
            }

            return attributed
        }

        /// One character that draws a quoted reference as a tinted capsule.
        private static func pillString(
            token: String,
            label: String,
            font: UIFont,
            tintColor: UIColor,
            traitCollection: UITraitCollection
        ) -> NSAttributedString {
            let labelFont = UIFont.preferredFont(
                forTextStyle: .subheadline,
                compatibleWith: traitCollection
            )
            let labelAttributes: [NSAttributedString.Key: Any] = [
                .font: labelFont,
                .foregroundColor: tintColor,
            ]
            let labelSize = (label as NSString).size(withAttributes: labelAttributes)
            let horizontalPadding: CGFloat = 8
            let size = CGSize(
                width: ceil(labelSize.width) + horizontalPadding * 2,
                height: ceil(font.lineHeight)
            )

            let format = UIGraphicsImageRendererFormat(for: traitCollection)
            let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                let capsule = UIBezierPath(
                    roundedRect: CGRect(origin: .zero, size: size),
                    cornerRadius: size.height / 2
                )
                tintColor.withAlphaComponent(0.16).setFill()
                capsule.fill()
                (label as NSString).draw(
                    at: CGPoint(x: horizontalPadding, y: (size.height - labelSize.height) / 2),
                    withAttributes: labelAttributes
                )
            }

            let attachment = NSTextAttachment(image: image)
            attachment.bounds = CGRect(x: 0, y: font.descender, width: size.width, height: size.height)
            attachment.accessibilityLabel = label

            let pill = NSMutableAttributedString(attachment: attachment)
            pill.addAttributes(
                [.composerReferenceToken: token, .font: font],
                range: NSRange(location: 0, length: pill.length)
            )
            return pill
        }

        private static func clampedRange(_ range: NSRange, length: Int) -> NSRange {
            let location = min(range.location, length)
            let remainingLength = max(0, length - location)
            return NSRange(location: location, length: min(range.length, remainingLength))
        }
    }
}

/// The card of suggestions shown while typing a mention, a person or a
/// hashtag: under the composer's text, and floating under a watcher's filters.
/// One surface and one row style, so every completion looks the same.
struct TypingSuggestionList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    var isSearching = false
    var searchingTitle = "Searching profiles…"
    let accessibilityTitle: String
    let onSelect: (Item) -> Void
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                Button {
                    onSelect(item)
                } label: {
                    row(item)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if item.id != items.last?.id {
                    Divider().padding(.leading, 54)
                }
            }

            if isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(searchingTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityTitle)
    }
}

/// One suggestion: a 34-point leading mark, a title and a secondary line.
struct TypingSuggestionRow<Leading: View>: View {
    let title: String
    let subtitle: String?
    var trailingSystemImage: String? = nil
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        HStack(spacing: 10) {
            leading()
                .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let trailingSystemImage {
                Image(systemName: trailingSystemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Profiles to choose from while typing a name: the composer's @mentions and
/// the people of a My Verse watcher.
struct ComposerMentionSuggestionList: View {
    let profiles: [ProfileSearchProfile]
    let isSearching: Bool
    let onSelect: (ProfileSearchProfile) -> Void

    var body: some View {
        TypingSuggestionList(
            items: profiles,
            isSearching: isSearching,
            accessibilityTitle: "Mention suggestions",
            onSelect: onSelect
        ) { profile in
            TypingSuggestionRow(
                title: displayName(for: profile),
                subtitle: secondaryLabel(for: profile),
                trailingSystemImage: "at"
            ) {
                AvatarView(publicKey: profile.publicKey, url: profile.avatarURL, size: 34)
            }
        }
    }

    private func displayName(for profile: ProfileSearchProfile) -> String {
        profile.name.isValidName()
            ? profile.name
            : (bech32_pubkey(profile.publicKey) ?? profile.publicKey).accordionString(index: 8)
    }

    private func secondaryLabel(for profile: ProfileSearchProfile) -> String {
        let nip05 = profile.nip05.trimmingCharacters(in: .whitespacesAndNewlines)
        if !nip05.isEmpty { return nip05 }
        return (bech32_pubkey(profile.publicKey) ?? profile.publicKey).accordionString(index: 10)
    }
}

/// A hashtag to complete, with how many recent cached notes use it.
struct HashtagSuggestion: Identifiable, Equatable {
    var id: String { hashtag }
    let hashtag: String
    let count: Int
}

/// Hashtags offered while typing `#`, in the composer and a watcher's filters.
/// Nostr has no way to ask relays which hashtags exist or how often they are
/// used, so they come from notes already cached from the person's relays.
enum HashtagCompletion {
    static let suggestionLimit = 8

    /// How many of the most recent cached notes use each hashtag: the newest
    /// `noteLimit` notes in the event store, read from its tag index, and when
    /// the store holds fewer, older notes only SwiftData holds.
    static func cachedCounts(
        in modelContext: ModelContext,
        noteLimit: Int = 1_000,
        store: NostrEventStore = .shared
    ) -> [String: Int] {
        var hashtagsByNote: [String: Set<String>] = [:]
        for (eventID, value) in store.recentTagValuesNow(name: "t", kinds: [1], limit: noteLimit) {
            let hashtag = String(value.drop(while: { $0 == "#" }))
            guard !hashtag.isEmpty else { continue }
            hashtagsByNote[eventID, default: []].insert(hashtag)
        }

        let storedNoteIDs = store.recentEventSummariesNow(kinds: [1], limit: noteLimit).map(\.id)
        if storedNoteIDs.count < noteLimit {
            var descriptor = FetchDescriptor<RTextNote>(
                sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
            )
            descriptor.fetchLimit = noteLimit
            let storedIDs = Set(storedNoteIDs)
            let legacyNotes = ((try? modelContext.fetch(descriptor)) ?? [])
                .filter { !storedIDs.contains($0.eventId) }
                .prefix(noteLimit - storedNoteIDs.count)
            for note in legacyNotes {
                hashtagsByNote[note.eventId, default: []].formUnion(note.taggedHashtags)
            }
        }

        var counts: [String: Int] = [:]
        for hashtags in hashtagsByNote.values {
            for hashtag in hashtags where (2...32).contains(hashtag.count) {
                counts[hashtag, default: 0] += 1
            }
        }
        return counts
    }

    /// Cached hashtags most used first, then starter topics; those that start
    /// with the typed text come before those that only contain it.
    static func suggestions(
        for query: String,
        counts: [String: Int],
        starters: [String] = WelcomeInterest.defaultTags,
        excluding: Set<String> = [],
        limit: Int = suggestionLimit
    ) -> [HashtagSuggestion] {
        var candidates = counts
        for starter in starters where candidates[starter] == nil {
            candidates[starter] = 0
        }

        return candidates
            .filter { hashtag, _ in
                !excluding.contains(hashtag) && hashtag != query
                    && (query.isEmpty || hashtag.contains(query))
            }
            .sorted { lhs, rhs in
                let lhsPrefix = lhs.key.hasPrefix(query)
                let rhsPrefix = rhs.key.hasPrefix(query)
                if lhsPrefix != rhsPrefix { return lhsPrefix }
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .prefix(limit)
            .map { HashtagSuggestion(hashtag: $0.key, count: $0.value) }
    }
}

/// Hashtags to choose from while typing `#`.
struct HashtagSuggestionList: View {
    let suggestions: [HashtagSuggestion]
    let onSelect: (HashtagSuggestion) -> Void

    var body: some View {
        TypingSuggestionList(
            items: suggestions,
            accessibilityTitle: "Hashtag suggestions",
            onSelect: onSelect
        ) { suggestion in
            TypingSuggestionRow(
                title: "#\(suggestion.hashtag)",
                subtitle: subtitle(for: suggestion.count)
            ) {
                Image(systemName: "number")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color.secondary.opacity(0.12), in: Circle())
            }
        }
    }

    private func subtitle(for count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: "In 1 recent post"
        default: "In \(count) recent posts"
        }
    }
}

/// The notes, events and addressable events the post's text quotes, shown
/// as they will appear in the post. Publishing tags each one with `q`
/// (NIP-18). They only preview here: tapping does not leave the composer.
private struct ComposerQuotedReferenceList: View {
    let content: String

    var body: some View {
        let embeds = EventContentParser.references(in: content).embeds
        if !embeds.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(embeds, id: \.self) { embed in
                    switch embed {
                    case .event(let reference):
                        EventReferencePreview(
                            reference: reference,
                            sourceEventID: "",
                            missingTitle: "Quoted note not found.",
                            unavailableTitle: "Quoted note unavailable.",
                            loadingTitle: "Loading quoted note",
                            accessibilityNoun: "quoted note"
                        )
                    case .article(let reference):
                        ArticleReferencePreview(reference: reference)
                    case .address(let reference):
                        AddressableReferencePreview(reference: reference)
                    case .youTube, .image, .video, .link:
                        EmptyView()
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct ComposerMentionPreviewList: View {
    let publicKeys: [String]
    let profile: (String) -> RUserProfile?

    var body: some View {
        if !publicKeys.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(publicKeys, id: \.self) { publicKey in
                    ComposerMentionPreviewRow(
                        publicKey: publicKey,
                        profile: profile(publicKey)
                    )
                }
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

private struct ComposerMentionPreviewRow: View {
    let publicKey: String
    let profile: RUserProfile?

    var body: some View {
        HStack(spacing: 10) {
            AvatarView(publicKey: publicKey, url: profile?.avatarUrl, size: 34)

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(shortPublicKey)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text("Mention")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(displayName), mention")
    }

    private var displayName: String {
        MessagingProfileText.displayName(for: profile, publicKey: publicKey)
    }

    private var shortPublicKey: String {
        (bech32_pubkey(publicKey) ?? publicKey).accordionString(index: 10)
    }
}

// Model for pending posts
@Model
final class PendingPost {
    var content: String
    var timestamp: Date
    var isSensitiveContent: Bool = false
    var sensitiveContentReason: String = ""

    init(
        content: String,
        timestamp: Date,
        isSensitiveContent: Bool = false,
        sensitiveContentReason: String = ""
    ) {
        self.content = content
        self.timestamp = timestamp
        self.isSensitiveContent = isSensitiveContent
        self.sensitiveContentReason = sensitiveContentReason
    }
}


struct NewEventView_Previews: PreviewProvider {
  static var previews: some View {
    NewEventView()
      .environmentObject(Coordinator())
      .environmentObject(KeyManager())
      .environmentObject(NostrData.shared.initPreview())
      .modelContainer(NostrData.shared.modelContainer)
  }
}

//BLURRED SHEET

extension View {
  // MARK: Custom View Modifier
  func blurredSheet<Content: View>(
    _ style: AnyShapeStyle, show: Binding<Bool>,
    onDismiss:
      @escaping () -> Void, @ViewBuilder content: @escaping () -> Content
  ) -> some View {
    self
      .sheet(isPresented: show, onDismiss: onDismiss) {
        content()
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .presentationBackground(style)
      }
  }
}
