import AVFoundation
import AVKit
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
        case .audio:
            guard attachment.byteCount <= maximumByteCount else {
                throw ComposerAttachmentError.preparedFileTooLarge(
                    attachment.fileName,
                    maximumByteCount
                )
            }
            let waveform = await VoiceMessageWaveform.load(from: attachment.sourceURL)
            let audioMetadata = NIPA0.imetaMetadataTags(
                samples: waveform.samples,
                duration: waveform.duration
            )
            return PreparedComposerAttachment(
                uploadFile: uploadFile(
                    for: attachment,
                    at: attachment.sourceURL,
                    additionalMetadataTags: audioMetadata
                ),
                disposableURL: nil
            )
        case .file:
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
        dimensions: String? = nil,
        additionalMetadataTags: [[String]] = []
    ) -> FileCloudUploadFile {
        var metadataTags = dimensions.map { [["dim", $0]] } ?? []
        metadataTags.append(contentsOf: additionalMetadataTags)
        return FileCloudUploadFile(
            fileURL: url,
            fileName: url.lastPathComponent,
            mimeType: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                ?? attachment.mimeType,
            byteCount: byteCount ?? attachment.byteCount,
            metadataTags: metadataTags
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
    static func addresses(available: [String], write: [String], selection: Set<String>?) -> Set<String> {
        (selection ?? Set(write)).intersection(available)
    }

    static func urls(from addresses: Set<String>) -> [URL] {
        addresses.compactMap(URL.init(string:))
    }
}

private enum ComposerFormat: CaseIterable, Hashable {
    case note
    case picture
    case reel
    case voice
    case poll

    var title: String {
        switch self {
        case .note: String(localized: "Note")
        case .picture: String(localized: "Picture")
        case .reel: String(localized: "Reel")
        case .voice: String(localized: "Voice")
        case .poll: String(localized: "Poll")
        }
    }

    var systemImage: String {
        switch self {
        case .note: "text.alignleft"
        case .picture: "photo"
        case .reel: "film"
        case .voice: "mic"
        case .poll: "chart.bar"
        }
    }
}

/// The picture a Reel shows before it plays: a frame of the video or a photo,
/// kept as a file so it uploads like any other attachment.
private struct ReelCover {
    static let maximumSide: CGFloat = 1280

    let image: UIImage
    var attachment: ComposerAttachment
    /// Where in the video the frame is, or was last, taken from.
    let time: Double

    init(image: UIImage, time: Double) throws {
        let scale = min(1, Self.maximumSide / max(image.size.width, image.size.height, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Redrawing also leaves the original photo's metadata behind.
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        let url = try ComposerAttachmentFileStore.outputURL(fileName: "cover.jpg")
        try data.write(to: url)
        attachment = try ComposerAttachment(sourceURL: url)
        self.image = UIImage(data: data) ?? image
        self.time = time
    }

    static func frame(of videoURL: URL, at seconds: Double) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumSide, height: maximumSide)
        let tolerance = CMTime(seconds: 0.1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        guard let image = try? await generator.image(at: time).image else { return nil }
        return UIImage(cgImage: image)
    }
}

private struct ReelPreview: View {
    let cover: UIImage?
    let hasVideo: Bool
    @Binding var includesCaptureLocation: Bool
    let onAdd: () -> Void
    let onPlay: () -> Void
    let onEditCover: () -> Void
    let onRemove: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous)
        ZStack {
            Color.secondary.opacity(0.08)
            if let cover {
                Image(uiImage: cover)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 162, height: 288)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: 162, height: 288)
        .clipShape(shape)
        .mediaBorder(cornerRadius: EmbedCardChrome.cornerRadius)
        .overlay {
            if hasVideo {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.title2)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .tint(.primary)
                .accessibilityLabel("Play Video")
            } else {
                Button(action: onAdd) {
                    VStack(spacing: 8) {
                        Image(systemName: "film").font(.title)
                        Text("Add Video").font(.subheadline.weight(.medium))
                    }
                    .frame(width: 162, height: 288)
                    .contentShape(shape)
                }
                .buttonStyle(.borderless)
            }
        }
        .overlay(alignment: .bottom) {
            if hasVideo {
                Button("Edit Cover", action: onEditCover)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.glass)
                    .tint(.primary)
                    .padding(.bottom, 10)
            }
        }
        .contentShape(shape)
        .contextMenu {
            if hasVideo {
                Toggle(isOn: $includesCaptureLocation) {
                    Label("Include Capture Location", systemImage: "location")
                }
                Button(role: .destructive, action: onRemove) {
                    Label("Remove Video", systemImage: "trash")
                }
            }
        }
    }
}

private struct ReelPlayerSheet: View {
    @State private var player: AVPlayer
    @Environment(\.dismiss) private var dismiss

    init(videoURL: URL) {
        _player = State(initialValue: AVPlayer(url: videoURL))
    }

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        .onAppear { player.play() }
        .onDisappear { player.pause() }
    }
}

/// Chooses a Reel's cover: any frame of the video, or a photo.
private struct ReelCoverPicker: View {
    let videoURL: URL
    let onSelect: (ReelCover) -> Void

    @State private var time: Double
    @State private var duration: Double = 0
    @State private var image: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(videoURL: URL, cover: ReelCover?, onSelect: @escaping (ReelCover) -> Void) {
        self.videoURL = videoURL
        self.onSelect = onSelect
        _time = State(initialValue: cover?.time ?? 0)
        _image = State(initialValue: cover?.image)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Group {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: EmbedCardChrome.cornerRadius, style: .continuous))
                    } else {
                        ProgressView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if duration > 0 {
                    Slider(value: scrubTime, in: 0...duration)
                        .accessibilityLabel("Cover Frame")
                }
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label("Choose from Library", systemImage: "photo")
                }
                if let errorMessage {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
            .padding()
            .navigationTitle("Cover")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: save)
                        .disabled(image == nil)
                }
            }
        }
        .task {
            let length = try? await AVURLAsset(url: videoURL).load(.duration)
            duration = max(0, length?.seconds ?? 0)
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let photo = UIImage(data: data)
                else {
                    errorMessage = "Couldn't load that photo."
                    return
                }
                errorMessage = nil
                image = photo
            }
        }
    }

    /// Only a moving slider replaces the picture, so a chosen photo stays.
    private var scrubTime: Binding<Double> {
        Binding(
            get: { time },
            set: { newTime in
                time = newTime
                photoItem = nil
                Task {
                    let frame = await ReelCover.frame(of: videoURL, at: newTime)
                    // A later position of the slider wins.
                    if time == newTime, let frame { image = frame }
                }
            }
        )
    }

    private func save() {
        guard let image else { return }
        do {
            onSelect(try ReelCover(image: image, time: time))
            dismiss()
        } catch {
            errorMessage = "Couldn't save the cover."
        }
    }
}

struct NewEventView: View {
    let quoteContext: QuoteComposerContext?
    private let focusesOnOpen: Bool
    private let composerHorizontalInset: CGFloat = 16
    private let avatarSize: CGFloat = 44
    private let avatarSpacing: CGFloat = 12

    @State private var selectedPostingOptions: Set<String>?
    @State private var isPostingRelaysPresented = false
    @State private var format: ComposerFormat = .note
    @State private var pollDraft = NIP88.PollDraft()
    @State private var isPollSettingsExpanded = false
    @FocusState private var focusedPollChoiceID: NIP88.PollDraft.Choice.ID?
    @State private var selectedUploadProviderID = ""
    @State private var newEvent = ""
    @State private var pictureTitle = ""
    @State private var reelTitle = ""
    @State private var contentWarning: ComposerContentWarning = .none

    private var includeSensitiveContent: Bool { contentWarning.isSensitive }
    private var sensitiveContentReason: String { contentWarning.reason }
    @State private var isPosting = false
    @State private var isImportingAttachments = false
    @State private var isPhotoPickerPresented = false
    @State private var isPicturePickerPresented = false
    @State private var isReelPickerPresented = false
    @State private var isFileImporterPresented = false
    @State private var isVoiceFileImporterPresented = false
    @State private var photoPickerItems: [PhotosPickerItem] = []
    @State private var picturePickerItems: [PhotosPickerItem] = []
    @State private var reelPickerItem: PhotosPickerItem?
    @State private var attachments: [ComposerAttachment] = []
    @State private var pictureAttachments: [ComposerAttachment] = []
    @State private var reelAttachments: [ComposerAttachment] = []
    @State private var reelCover: ReelCover?
    @State private var isReelCoverPickerPresented = false
    @State private var isReelPlayerPresented = false
    @State private var voiceAttachment: ComposerAttachment?
    @State private var voicePreviewWaveform: VoiceMessageWaveform?
    @StateObject private var voiceRecorder = VoiceMessageRecorder()
    @State private var isPreparingVoiceRecording = false
    @State private var voiceStartTask: Task<Void, Never>?
    @State private var postingStatus: String?
    @State private var presentedArticle: ArticleComposerModel?
    private let articleWorkspace: ArticleComposerModel?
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var storedRelays = NostrData.shared.storedRelays
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject var coordinator: Coordinator
    @EnvironmentObject var keyManager: KeyManager
    @EnvironmentObject private var nostrData: NostrData
    @EnvironmentObject private var contentSafety: ContentSafetyStore
    @Query(sort: \RUserProfile.createdAt, order: .reverse) private var userProfiles: [RUserProfile]

    init(quoteContext: QuoteComposerContext? = nil, focusesOnOpen: Bool = false, articleWorkspace: ArticleComposerModel? = nil) {
        self.quoteContext = quoteContext
        self.focusesOnOpen = focusesOnOpen
        self.articleWorkspace = articleWorkspace
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    composerHeader
                        .listRowInsets(
                            EdgeInsets(top: 16, leading: 0, bottom: format == .poll ? 0 : 12, trailing: 0)
                        )
                        .listRowBackground(Color.clear)
                }
                .listSectionMargins(.horizontal, composerHorizontalInset)

                if format == .poll {
                    pollFields
                    pollSettings
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(6)
            .contentMargins(.top, 0, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .disabled(isPosting)
            .safeAreaBar(edge: .bottom, spacing: 0) { postingBar }
            .navigationTitle(quoteContext == nil ? "New Post" : "Quote Post")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancelComposer)
                }
                if quoteContext == nil {
                    ToolbarItem(placement: .principal) { formatMenu }
                }
            }
            // Full screen: an article needs the width this sheet does not have.
            .fullScreenCover(isPresented: Binding(
                get: { presentedArticle != nil },
                set: { if !$0 { presentedArticle = nil } }
            )) {
                if let presentedArticle {
                    NavigationStack { ArticleComposerView(model: presentedArticle) }
                }
            }
        }
        .sheet(isPresented: $isPostingRelaysPresented) {
            PostingOn(addresses: availablePostingRelays, selectedOptions: postingRelayBinding)
        }
        .photosPicker(
            isPresented: $isPhotoPickerPresented,
            selection: $photoPickerItems,
            maxSelectionCount: maximumPhotoPickerSelectionCount,
            matching: .any(of: [.images, .videos]),
            preferredItemEncoding: .current
        )
        .photosPicker(
            isPresented: $isPicturePickerPresented,
            selection: $picturePickerItems,
            maxSelectionCount: maximumPicturePickerSelectionCount,
            matching: .images,
            preferredItemEncoding: .current
        )
        .photosPicker(
            isPresented: $isReelPickerPresented,
            selection: $reelPickerItem,
            matching: .videos,
            preferredItemEncoding: .current
        )
        .sheet(isPresented: $isReelPlayerPresented) {
            if let video = reelAttachments.first {
                ReelPlayerSheet(videoURL: video.sourceURL)
            }
        }
        .sheet(isPresented: $isReelCoverPickerPresented) {
            if let video = reelAttachments.first {
                ReelCoverPicker(videoURL: video.sourceURL, cover: reelCover) { cover in
                    removeReelCover()
                    reelCover = cover
                }
            }
        }
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.data, .audio],
            allowsMultipleSelection: false,
            onCompletion: importFile
        )
        .fileImporter(
            isPresented: $isVoiceFileImporterPresented,
            allowedContentTypes: [.audio],
            allowsMultipleSelection: false,
            onCompletion: importVoiceFile
        )
        .onChange(of: photoPickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await importPhotoPickerItems(items, target: .note)
            }
        }
        .onChange(of: picturePickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                await importPhotoPickerItems(items, target: .picture)
            }
        }
        .onChange(of: reelPickerItem) { _, item in
            guard let item else { return }
            Task {
                await importPhotoPickerItems([item], target: .reel)
            }
        }
        .onChange(of: activeMentionQuery) { _, _ in
            scheduleMentionSearch()
        }
        .onChange(of: detectedMentionPublicKeys, initial: true) { _, publicKeys in
            guard !publicKeys.isEmpty else { return }
            ProfileMetadataHydrator.shared.requestMissingProfiles(
                publicKeys: publicKeys,
                nostrData: nostrData,
                allowsExternalRelayReads: !keyManager.requiresAuthenticationForExternalRelayReads
            )
        }
        .onAppear {
            if selectedUploadProviderID.isEmpty {
                selectedUploadProviderID = fileCloudProviders.selectedProviderID
            }
        }
        .onChange(of: keyManager.selectedPublicKeyHex) { _, _ in
            selectedPostingOptions = nil
            isPostingRelaysPresented = false
        }
        .onDisappear {
            peopleSearch.cancel()
            cleanupAllMedia()
        }
        .interactiveDismissDisabled(isPosting || isImportingAttachments || isVoiceInteractionActive)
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
        switch format {
        case .note:
            return !trimmedEventContent.isEmpty || !attachments.isEmpty || quoteContext != nil
        case .picture:
            return !pictureAttachments.isEmpty
                && pictureAttachments.allSatisfy { $0.kind == .image }
        case .reel:
            return !reelTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && reelAttachments.first?.kind == .video
        case .voice:
            return voiceAttachment != nil && !isVoiceInteractionActive
        case .poll:
            return pollDraft.canPublish(question: newEvent)
        }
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

    private var audioCapableProviders: [FileCloudProvider] {
        fileCloudProviders.enabledProviders.filter { MediaUploadPolicy.supports(.audio, provider: $0) }
    }

    private var selectedAudioUploadProvider: FileCloudProvider? {
        if let selected = selectedUploadProvider, MediaUploadPolicy.supports(.audio, provider: selected) {
            return selected
        }
        return audioCapableProviders.first ?? selectedUploadProvider
    }

    private var maximumPhotoPickerSelectionCount: Int {
        if attachments.isEmpty {
            return MediaUploadPolicy.maximumImageCount
        }
        guard attachments.allSatisfy({ $0.kind == .image }) else { return 1 }
        return max(1, MediaUploadPolicy.maximumImageCount - attachments.count)
    }

    private var maximumPicturePickerSelectionCount: Int {
        max(1, NostrPicturePost.maximumPictures - pictureAttachments.count)
    }

    private var isVoiceInteractionActive: Bool {
        isPreparingVoiceRecording || voiceRecorder.isRecording
    }

    /// The header names the kind of post; tapping it picks another one.
    private var formatMenu: some View {
        Menu {
            Picker("Post Format", selection: $format.animation(reduceMotion ? nil : .smooth(duration: 0.25))) {
                ForEach(ComposerFormat.allCases, id: \.self) { format in
                    Label(format.title, systemImage: format.systemImage).tag(format)
                }
            }
            if keyManager.canSignWithSelectedIdentity {
                Button("Article", systemImage: "doc.richtext") {
                    if let owner = keyManager.selectedPublicKeyHex {
                        presentedArticle = articleWorkspace?.owner == owner
                            ? articleWorkspace : ArticleComposerModel.workspace(owner: owner)
                    }
                }
            }
        } label: {
            MenuTitle(title: format.title, titles: ComposerFormat.allCases.map(\.title))
        }
        .buttonStyle(.glass)
        .tint(.primary)
        .accessibilityLabel("Post Format")
        .accessibilityValue(format.title)
        .disabled(isPosting || isImportingAttachments || isVoiceInteractionActive)
    }

    @ViewBuilder
    private var composerHeader: some View {
        if format == .reel {
            reelComposer
        } else {
            postComposer
        }
    }

    private var postComposer: some View {
        HStack(alignment: .top, spacing: avatarSpacing) {
            AvatarView(publicKey: composerPublicKey, url: composerAvatarURL, size: avatarSize)
            VStack(alignment: .leading, spacing: 12) {
                composerIdentity
                switch format {
                case .note:
                    composerEditor
                    if !attachments.isEmpty {
                        ComposerAttachmentStrip(
                            attachments: $attachments,
                            isInteractionDisabled: isPosting,
                            onRemove: removeAttachment
                        )
                    }
                    attachmentControls
                case .picture:
                    TextField("Title", text: $pictureTitle)
                        .font(.headline)
                        .textFieldStyle(.plain)
                    composerEditor
                    if !pictureAttachments.isEmpty {
                        ComposerAttachmentStrip(
                            attachments: $pictureAttachments,
                            isInteractionDisabled: isPosting,
                            onRemove: removePictureAttachment
                        )
                    }
                    pictureControls
                case .reel:
                    // Laid out by `reelComposer`, at the full width.
                    EmptyView()
                case .voice:
                    voiceComposerContent
                case .poll:
                    composerEditor
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var composerIdentity: some View {
        let name = Text(verbatim: composerName).fontWeight(.semibold)
        let relays = Text("on ^[\(selectedRelayURLs().count) relay](inflect: true)")
            .foregroundStyle(.tint)
        return Button {
            isPostingRelaysPresented = true
        } label: {
            Text("\(name) \(relays)")
                .font(.subheadline)
                .multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Choose posting relays")
        .disabled(isPosting)
    }

    private var composerName: String {
        if let publicKey = selectedPublicKeyHex,
           let name = profile(for: publicKey)?.name, name.isValidName() {
            return name
        }
        guard !composerPublicKey.isEmpty else { return "Your Account" }
        return String(composerPublicKey.prefix(12)) + "…"
    }

    private var pollFields: some View {
        Section {
            ForEach(Array(pollDraft.choices.enumerated()), id: \.element.id) { index, choice in
                let number = index + 1
                HStack {
                    TextField("Option \(number)", text: pollChoiceText(choice), axis: .vertical)
                        .focused($focusedPollChoiceID, equals: choice.id)
                        .padding(.vertical, 5)
                    if pollDraft.choices.count > 2 {
                        Button(role: .destructive) {
                            if focusedPollChoiceID == choice.id {
                                focusedPollChoiceID = nil
                            }
                            withAnimation(reduceMotion ? nil : .default) {
                                pollDraft.choices.removeAll { $0.id == choice.id }
                            }
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove option \(number)")
                    }
                }
                .frame(minHeight: 44)
                .listRowInsets(.vertical, 0)
            }
            if pollDraft.choices.count < NostrPoll.maximumOptions {
                Button("Add option…") {
                    let choice = NIP88.PollDraft.Choice()
                    withAnimation(reduceMotion ? nil : .default) {
                        pollDraft.choices.append(choice)
                    }
                    focusedPollChoiceID = choice.id
                }
            }
        }
        .listSectionMargins(.leading, pollSectionLeadingInset)
        .listSectionMargins(.trailing, composerHorizontalInset)
    }

    private var pollSectionLeadingInset: CGFloat {
        composerHorizontalInset + avatarSize + avatarSpacing
    }

    private var pollSettings: some View {
        Section {
            DisclosureGroup("Poll Settings", isExpanded: $isPollSettingsExpanded) {
                Toggle("Allow multiple answers", isOn: $pollDraft.allowsMultipleAnswers)
                Toggle("Set closing date", isOn: pollHasClosingDate)
                if let endsAt = pollDraft.endsAt {
                    DatePicker("Closing date and time", selection: pollClosingDate(defaultDate: endsAt))
                        .labelsHidden()
                    if endsAt <= .now {
                        Text("Choose a future closing date.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listSectionMargins(.leading, pollSectionLeadingInset)
        .listSectionMargins(.trailing, composerHorizontalInset)
    }

    private var pollHasClosingDate: Binding<Bool> {
        Binding {
            pollDraft.endsAt != nil
        } set: { enabled in
            withAnimation(reduceMotion ? nil : .default) {
                pollDraft.endsAt = enabled ? (pollDraft.endsAt ?? .now.addingTimeInterval(86_400)) : nil
            }
        }
    }

    private func pollClosingDate(defaultDate: Date) -> Binding<Date> {
        Binding {
            pollDraft.endsAt ?? defaultDate
        } set: { date in
            guard pollDraft.endsAt != nil else { return }
            pollDraft.endsAt = date
        }
    }

    private func pollChoiceText(_ choice: NIP88.PollDraft.Choice) -> Binding<String> {
        // The list can keep reading the field until the removal animation finishes.
        Binding {
            pollDraft.choices.first { $0.id == choice.id }?.text ?? choice.text
        } set: { text in
            guard let index = pollDraft.choices.firstIndex(where: { $0.id == choice.id }) else { return }
            pollDraft.choices[index].text = text
        }
    }

    private var composerEditor: some View {
        VStack(alignment: .leading, spacing: 10) {
            NostrComposerInput(
                text: $newEvent,
                selection: $composerSelection,
                activeMentionQuery: $activeMentionQuery,
                placeholder: editorPlaceholder,
                pillStyle: .composer { profile(for: $0)?.name },
                focusesOnOpen: focusesOnOpen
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
                    HashtagSuggestionList(suggestions: hashtagSuggestions, onSelect: insertHashtag)
                }
            case nil:
                EmptyView()
            }

            ComposerMentionPreviewList(publicKeys: detectedMentionPublicKeys, profile: profile)
            if format == .note || format == .picture || format == .reel {
                ComposerQuotedReferenceList(content: newEvent)
            }
            if let quoteContext {
                OutgoingNotePreview(
                    event: quoteContext.event,
                    authorDisplayName: quoteContext.authorDisplayName,
                    authorAvatarURL: quoteContext.authorAvatarURL
                )
            }
        }
    }

    private var editorPlaceholder: String {
        switch format {
        case .poll:
            return "Ask a question"
        case .picture, .reel:
            return "Add a caption"
        case .note, .voice:
            return quoteContext == nil ? "What's up?" : "Add a comment"
        }
    }

    private var contentWarningMenu: some View {
        Menu {
            Picker("Content Warning", selection: $contentWarning) {
                ForEach(ComposerContentWarning.allCases) { warning in
                    Text(warning.rawValue).tag(warning)
                }
            }
        } label: {
            Image(systemName: contentWarning.isSensitive ? "exclamationmark.triangle.fill" : "exclamationmark.triangle")
                .font(.subheadline.weight(.medium))
                .imageScale(.large)
                .foregroundStyle(contentWarning.isSensitive ? Color.accentColor : Color.primary)
                .frame(width: 28, height: 28)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Content Warning")
        .accessibilityValue(contentWarning.rawValue)
        .disabled(isPosting || isImportingAttachments)
    }

    private var attachmentControls: some View {
        HStack(spacing: 0) {
            Button {
                isPhotoPickerPresented = true
            } label: {
                Image(systemName: "photo.on.rectangle")
                    .font(.subheadline.weight(.medium))
                    .imageScale(.large)
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Photo or Video")
            .disabled(!canPresentPhotoPicker)

            Button {
                isFileImporterPresented = true
            } label: {
                Image(systemName: "doc")
                    .font(.subheadline.weight(.medium))
                    .imageScale(.large)
                    .frame(width: 44, height: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Attach File")
            .disabled(!attachments.isEmpty)

            if !attachments.isEmpty, !fileCloudProviders.enabledProviders.isEmpty {
                uploadServicePicker(providers: fileCloudProviders.enabledProviders, selectionTitle: selectedUploadProvider?.title)
            }
        }
        .buttonStyle(.borderless)
        .disabled(isPosting || isImportingAttachments)
    }

    private var pictureControls: some View {
        HStack(spacing: 12) {
            Button {
                isPicturePickerPresented = true
            } label: {
                Label(
                    pictureAttachments.isEmpty ? "Add Photos" : "Add More",
                    systemImage: "photo.on.rectangle"
                )
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(!canPresentPicturePicker)

            if !pictureAttachments.isEmpty, !fileCloudProviders.enabledProviders.isEmpty {
                uploadServicePicker(
                    providers: fileCloudProviders.enabledProviders,
                    selectionTitle: selectedUploadProvider?.title
                )
            }
        }
        .buttonStyle(.borderless)
        .disabled(isPosting || isImportingAttachments)
    }

    /// A Reel leads with its video, so it takes the full width under the
    /// author instead of the column beside the avatar.
    private var reelComposer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: avatarSpacing) {
                AvatarView(publicKey: composerPublicKey, url: composerAvatarURL, size: avatarSize)
                composerIdentity
            }

            VStack(spacing: 4) {
                ReelPreview(
                    cover: reelCover?.image,
                    hasVideo: !reelAttachments.isEmpty,
                    includesCaptureLocation: reelCaptureLocation,
                    onAdd: { isReelPickerPresented = true },
                    onPlay: { isReelPlayerPresented = true },
                    onEditCover: { isReelCoverPickerPresented = true },
                    onRemove: removeReelAttachment
                )
                if !reelAttachments.isEmpty {
                    Button("Replace Video") { isReelPickerPresented = true }
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                        .buttonStyle(.borderless)
                }
            }
            .frame(maxWidth: .infinity)
            .disabled(isPosting || isImportingAttachments)

            TextField("Title", text: $reelTitle)
                .font(.headline)
                .textFieldStyle(.plain)
            composerEditor

            if !fileCloudProviders.enabledProviders.isEmpty {
                Divider()
                HStack {
                    Label("Media Server", systemImage: "externaldrive")
                        .font(.subheadline)
                    Spacer()
                    uploadServicePicker(
                        providers: fileCloudProviders.enabledProviders,
                        selectionTitle: selectedUploadProvider?.title
                    )
                }
                .disabled(isPosting || isImportingAttachments)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var reelCaptureLocation: Binding<Bool> {
        Binding(
            get: { reelAttachments.first?.includesCaptureLocation ?? false },
            set: { includes in
                guard !reelAttachments.isEmpty else { return }
                reelAttachments[0].includesCaptureLocation = includes
                reelAttachments[0].uploadResult = nil
            }
        )
    }

    @ViewBuilder
    private var voiceComposerContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if isVoiceInteractionActive {
                HStack(spacing: 12) {
                    Image(systemName: "mic.fill")
                        .foregroundStyle(Color.red)

                    if let startedAt = voiceRecorder.startedAt {
                        TimelineView(.periodic(from: startedAt, by: 1)) { context in
                            Text(
                                VoiceMessageRecordingPolicy.durationString(
                                    context.date.timeIntervalSince(startedAt)
                                )
                            )
                            .font(.body.monospacedDigit())
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Preparing microphone")
                    }

                    Spacer(minLength: 8)

                    Button("Cancel", action: cancelVoiceRecording)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(minHeight: 44)

                    Button {
                        finishVoiceRecording()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "stop.circle.fill")
                                .accessibilityHidden(true)
                            Text("Stop")
                        }
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.inlineAction)
                    .disabled(!voiceRecorder.isRecording)
                }
                .embedCard()
            } else if let attachment = voiceAttachment {
                VStack(alignment: .leading, spacing: 10) {
                    VoiceMessagePlayer(
                        url: attachment.sourceURL,
                        knownWaveform: voicePreviewWaveform,
                        controlColor: coordinator.accentColorSwitcher
                    )
                    .id(attachment.id)
                    .embedCard()

                    HStack(spacing: 12) {
                        Text(ByteCountFormatter.string(fromByteCount: attachment.byteCount, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if attachment.uploadResult != nil {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                                .accessibilityLabel("Uploaded")
                        }

                        if !audioCapableProviders.isEmpty {
                            uploadServicePicker(
                                providers: audioCapableProviders,
                                selectionTitle: selectedAudioUploadProvider?.title
                            )
                        }

                        Spacer(minLength: 8)

                        Button(role: .destructive, action: removeVoiceAttachment) {
                            HStack(spacing: 5) {
                                Image(systemName: "trash")
                                    .accessibilityHidden(true)
                                Text("Remove")
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(isPosting)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 16) {
                        Button(action: startVoiceRecording) {
                            HStack(spacing: 6) {
                                Image(systemName: "mic.fill")
                                    .accessibilityHidden(true)
                                Text("Record Voice")
                            }
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.inlineAction)

                        Button {
                            isVoiceFileImporterPresented = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "waveform")
                                    .accessibilityHidden(true)
                                Text("Choose Audio")
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                    }

                    Text("Record or choose an audio clip to publish as a voice post.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .disabled(isPosting || isImportingAttachments)
            }
        }
    }

    private func uploadServicePicker(providers: [FileCloudProvider], selectionTitle: String?) -> some View {
        Menu {
            Picker("Upload Service", selection: $selectedUploadProviderID) {
                ForEach(providers) { provider in
                    Text(provider.title).tag(provider.id)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(selectionTitle ?? "Upload Service")
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(.tint)
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
    }

    private var postingBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = contentWarning.publicationError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            if let publicKey = keyManager.selectedPublicKeyHex, !contentSafety.canPublish(as: publicKey) {
                Label(AppPublicationError.accountRestricted.localizedDescription, systemImage: "hand.raised")
                    .font(.footnote)
            }
            if isImportingAttachments {
                ProgressView().controlSize(.small).accessibilityLabel("Importing attachments")
            } else if let postingStatus {
                Text(postingStatus).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            HStack(spacing: 8) {
                contentWarningMenu
                Spacer()
                Button {
                    Task { await postEvent() }
                } label: {
                    ZStack {
                        Text("Post").opacity(isPosting ? 0 : 1)
                        if isPosting {
                            ProgressView().controlSize(.small)
                                .tint(Color(uiColor: .systemBackground))
                        }
                    }
                }
                .buttonStyle(ComposerPostButtonStyle())
                .disabled(!canPost || isPosting)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var canPresentPhotoPicker: Bool {
        attachments.isEmpty
            || (attachments.allSatisfy { $0.kind == .image }
                && attachments.count < MediaUploadPolicy.maximumImageCount)
    }

    private var canPresentPicturePicker: Bool {
        pictureAttachments.count < NostrPicturePost.maximumPictures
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
                cachedHashtagCounts = HashtagCompletion.cachedCounts()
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
        if format != .voice,
            !trimmedEventContent.isEmpty,
            !TextNoteFeedPolicy.accepts(content: trimmedEventContent)
        {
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
            "POST tapped format=\(format.title.lowercased()) textChars=\(trimmedEventContent.count) attachments=\(attachments.count) pictures=\(pictureAttachments.count) hasVoice=\(voiceAttachment != nil)"
        )

        guard keyManager.selectedPrivateKeyHex != nil else {
            let message = "Save a private key before posting."
            MediaUploadDebug.log(attemptID, "POST aborted reason=missing-private-key")
            presentComposerAlert(title: "Couldn't Post", message: message)
            return
        }

        isPosting = true
        guard let privateKeyHex = await keyManager.authorizedPrivateKey(for: .newPost) else {
            isPosting = false
            MediaUploadDebug.log(attemptID, "POST aborted reason=authentication")
            return
        }

        guard let signer = privkey_to_pubkey(privkey: privateKeyHex),
              signer == keyManager.selectedPublicKeyHex
        else {
            isPosting = false
            presentComposerAlert(title: "Couldn't Post", message: "The selected account changed.")
            return
        }
        guard contentSafety.canPublish(as: signer) else {
            isPosting = false
            presentComposerAlert(title: "Account Restricted", message: AppPublicationError.accountRestricted.localizedDescription)
            return
        }

        let relayUrls = selectedRelayURLs()
        guard !relayUrls.isEmpty else {
            isPosting = false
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
            let draft: NostrWriteEventDraft
            let fallbackDraft: NostrWriteEventDraft?
            let mediaMetadata: [[[String]]]
            switch format {
            case .note:
                let uploadedAttachments = try await uploadAttachments(
                    attachments,
                    provider: selectedUploadProvider,
                    privateKeyHex: privateKeyHex,
                    attemptID: attemptID
                ) { index, uploaded in
                    if attachments.indices.contains(index) {
                        attachments[index].uploadResult = uploaded
                    }
                }
                pendingContent = composedContent(with: uploadedAttachments)
                mediaMetadata = uploadedAttachments.map(\.metadataTags)
                draft = NIP01.textNote(
                    content: pendingContent,
                    isSensitive: includeSensitiveContent,
                    sensitiveReason: sensitiveContentReason,
                    mediaMetadata: mediaMetadata,
                    quoteTarget: quoteContext?.target
                )
                fallbackDraft = draft.nips.contains(.nip27)
                    ? NIP01.textNote(
                        content: pendingContent,
                        isSensitive: includeSensitiveContent,
                        sensitiveReason: sensitiveContentReason,
                        mediaMetadata: mediaMetadata,
                        parseProfileMentions: false,
                        quoteTarget: quoteContext?.target
                    )
                    : nil
            case .picture:
                let uploadedPictures = try await uploadAttachments(
                    pictureAttachments,
                    provider: selectedUploadProvider,
                    privateKeyHex: privateKeyHex,
                    attemptID: attemptID
                ) { index, uploaded in
                    if pictureAttachments.indices.contains(index) {
                        pictureAttachments[index].uploadResult = uploaded
                    }
                }
                mediaMetadata = uploadedPictures.map(\.metadataTags)
                guard let pictureDraft = NIP68.picturePost(
                    title: pictureTitle,
                    description: newEvent,
                    mediaMetadata: mediaMetadata,
                    isSensitive: includeSensitiveContent,
                    sensitiveReason: sensitiveContentReason
                ) else {
                    isPosting = false
                    postingStatus = nil
                    presentComposerAlert(title: "Couldn't Post", message: "Add at least one photo.")
                    return
                }
                pendingContent = pictureDraft.content
                draft = pictureDraft
                fallbackDraft = pictureDraft.nips.contains(.nip27)
                    ? NIP68.picturePost(
                        title: pictureTitle,
                        description: newEvent,
                        mediaMetadata: mediaMetadata,
                        isSensitive: includeSensitiveContent,
                        sensitiveReason: sensitiveContentReason,
                        parseProfileMentions: false
                    )
                    : nil
            case .reel:
                let uploadedVideos = try await uploadAttachments(
                    reelAttachments,
                    provider: selectedUploadProvider,
                    privateKeyHex: privateKeyHex,
                    attemptID: attemptID
                ) { index, uploaded in
                    if reelAttachments.indices.contains(index) {
                        reelAttachments[index].uploadResult = uploaded
                    }
                }
                var coverURL: URL?
                if let cover = reelCover {
                    coverURL = try await uploadAttachments(
                        [cover.attachment],
                        provider: selectedUploadProvider,
                        privateKeyHex: privateKeyHex,
                        attemptID: attemptID
                    ) { _, uploaded in
                        reelCover?.attachment.uploadResult = uploaded
                    }.first?.url
                }
                guard let video = uploadedVideos.first,
                      let reelDraft = NIP71.shortVideo(
                        title: reelTitle, description: newEvent, upload: video, coverURL: coverURL,
                        isSensitive: includeSensitiveContent, sensitiveReason: sensitiveContentReason
                      )
                else {
                    isPosting = false
                    postingStatus = nil
                    presentComposerAlert(title: "Couldn't Post", message: "A Reel needs a title and a playable video.")
                    return
                }
                pendingContent = reelDraft.content
                mediaMetadata = [video.metadataTags]
                draft = reelDraft
                fallbackDraft = reelDraft.nips.contains(.nip27)
                    ? NIP71.shortVideo(
                        title: reelTitle, description: newEvent, upload: video, coverURL: coverURL,
                        isSensitive: includeSensitiveContent, sensitiveReason: sensitiveContentReason,
                        parseProfileMentions: false
                    )
                    : nil
            case .voice:
                guard let attachment = voiceAttachment else {
                    isPosting = false
                    presentComposerAlert(title: "Couldn't Post", message: "Record or choose an audio clip.")
                    return
                }
                let uploadedVoice = try await uploadAttachments(
                    [attachment],
                    provider: selectedAudioUploadProvider,
                    privateKeyHex: privateKeyHex,
                    attemptID: attemptID
                ) { _, uploaded in
                    voiceAttachment?.uploadResult = uploaded
                }
                guard let uploaded = uploadedVoice.first,
                    let voiceDraft = NIPA0.voiceMessage(
                        audioURL: uploaded.url,
                        metadataTags: uploaded.metadataTags,
                        isSensitive: includeSensitiveContent,
                        sensitiveReason: sensitiveContentReason
                    )
                else {
                    isPosting = false
                    postingStatus = nil
                    presentComposerAlert(title: "Couldn't Post", message: "The uploaded audio address is invalid.")
                    return
                }
                pendingContent = voiceDraft.content
                mediaMetadata = [uploaded.metadataTags]
                draft = voiceDraft
                fallbackDraft = nil
            case .poll:
                guard let poll = pollDraft.publication(
                    question: newEvent, relayURLs: relayUrls, contentWarning: contentWarning
                ) else {
                    isPosting = false
                    presentComposerAlert(title: "Couldn't Post", message: "Check your poll options and closing date.")
                    return
                }
                pendingContent = poll.content
                mediaMetadata = []
                draft = poll
                fallbackDraft = nil
            }
            let postEvent = try PostEventContent(privateKeyHex: privateKeyHex, draft: draft)
            let fallbackPostEvent = try fallbackDraft.map {
                try PostEventContent(privateKeyHex: privateKeyHex, draft: $0)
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

    private var availablePostingRelays: [String] {
        guard storedRelays.activeOwnerPublicKey == keyManager.selectedPublicKeyHex else { return [] }
        var seen = Set<String>()
        return storedRelays.activeRelayAddresses.filter { seen.insert($0).inserted }
    }

    private var postingRelayBinding: Binding<Set<String>> {
        Binding(
            get: {
                ComposerRelaySelection.addresses(
                    available: availablePostingRelays, write: storedRelays.writeRelayAddresses,
                    selection: selectedPostingOptions
                )
            },
            set: { selectedPostingOptions = $0 }
        )
    }

    private func selectedRelayURLs() -> [URL] {
        ComposerRelaySelection.urls(from: postingRelayBinding.wrappedValue)
            .sorted { $0.absoluteString < $1.absoluteString }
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

        cleanupAllMedia()
        newEvent = ""
        pictureTitle = ""
        reelTitle = ""
        contentWarning = .none
        dismiss()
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
        guard format == .note else { return false }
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
        _ items: [ComposerAttachment],
        provider: FileCloudProvider?,
        privateKeyHex: String,
        attemptID: String,
        onUploaded: (Int, FileCloudUploadResult) -> Void
    ) async throws -> [FileCloudUploadResult] {
        guard !items.isEmpty else { return [] }
        guard let provider else {
            MediaUploadDebug.log(attemptID, "UPLOAD aborted reason=no-selected-provider")
            throw FileCloudUploadError.noProvider
        }

        MediaUploadDebug.log(
            attemptID,
            "UPLOAD batch provider=\(provider.title) providerID=\(provider.id) mode=\(provider.uploadMode.rawValue) endpoint=\(MediaUploadDebug.endpointLabel(provider.endpointURL)) count=\(items.count) fullQuality=\(fileCloudProviders.usesFullQualityUploads)"
        )

        var results: [FileCloudUploadResult] = []
        results.reserveCapacity(items.count)

        for index in items.indices {
            if let uploaded = items[index].uploadResult {
                MediaUploadDebug.log(
                    attemptID,
                    "UPLOAD reuse index=\(index + 1) host=\(uploaded.url.host ?? "unknown")"
                )
                results.append(uploaded)
                continue
            }

            let attachment = items[index]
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

            postingStatus = items.count == 1
                ? "Preparing \(attachment.kindLabel.lowercased())"
                : "Preparing \(index + 1) of \(items.count)"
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

            postingStatus = items.count == 1
                ? "Uploading \(attachment.kindLabel.lowercased())"
                : "Uploading \(index + 1) of \(items.count)"
            let uploaded = try await FileCloudUploader.upload(
                prepared.uploadFile,
                using: provider,
                privateKeyHex: privateKeyHex,
                attemptID: attemptID
            )
            onUploaded(index, uploaded)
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

    private enum PhotoImportTarget {
        case note
        case picture
        case reel

        func accepts(_ type: UTType) -> Bool {
            if type.conforms(to: .image) { return self != .reel }
            return self != .picture && (type.conforms(to: .movie) || type.conforms(to: .video))
        }
    }

    @MainActor
    private func importPhotoPickerItems(_ items: [PhotosPickerItem], target: PhotoImportTarget) async {
        guard !isPosting else { return }
        isImportingAttachments = true
        defer {
            isImportingAttachments = false
            switch target {
            case .note: photoPickerItems = []
            case .picture: picturePickerItems = []
            case .reel: reelPickerItem = nil
            }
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
                let suggestedType = item.supportedContentTypes.first(where: target.accepts)
                let attachment = try await Task.detached(priority: .userInitiated) {
                    try ComposerAttachment(
                        sourceURL: transferredFile.url,
                        suggestedContentType: suggestedType
                    )
                }.value
                switch target {
                case .note:
                    try addAttachment(attachment)
                case .picture:
                    try addPictureAttachment(attachment)
                case .reel:
                    guard attachment.kind == .video else {
                        throw ComposerAttachmentError.incompatibleSelection
                    }
                    removeReelAttachment()
                    reelAttachments = [attachment]
                    // The first frame is the cover until another is chosen.
                    if let frame = await ReelCover.frame(of: attachment.sourceURL, at: 0) {
                        reelCover = try ReelCover(image: frame, time: 0)
                    }
                }
                MediaUploadDebug.log(
                    "COMPOSER",
                    "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType)"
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
        importSecurityScopedFile(result) { attachment in
            try addAttachment(attachment)
        }
    }

    @MainActor
    private func importVoiceFile(_ result: Result<[URL], Error>) {
        importSecurityScopedFile(result) { attachment in
            guard attachment.kind == .audio else {
                ComposerAttachmentFileStore.remove(attachment.sourceURL)
                throw ComposerAttachmentError.incompatibleSelection
            }
            setVoiceAttachment(attachment)
        }
    }

    @MainActor
    private func importSecurityScopedFile(
        _ result: Result<[URL], Error>,
        onImported: @escaping @MainActor (ComposerAttachment) throws -> Void
    ) {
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
                    try onImported(attachment)
                    MediaUploadDebug.log(
                        "COMPOSER",
                        "IMPORT added kind=\(attachment.kind.rawValue) bytes=\(attachment.byteCount) mime=\(attachment.mimeType)"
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

    private func addPictureAttachment(_ attachment: ComposerAttachment) throws {
        guard attachment.kind == .image,
            MediaUploadPolicy.canAdd(
                attachment.kind,
                to: pictureAttachments.map(\.kind),
                maximumImageCount: NostrPicturePost.maximumPictures
            )
        else {
            ComposerAttachmentFileStore.remove(attachment.sourceURL)
            throw ComposerAttachmentError.incompatibleSelection
        }

        pictureAttachments.append(attachment)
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

    private func removePictureAttachment(id: UUID) {
        guard let index = pictureAttachments.firstIndex(where: { $0.id == id }) else { return }
        let attachment = pictureAttachments.remove(at: index)
        ComposerAttachmentFileStore.remove(attachment.sourceURL)
        MediaUploadDebug.log(
            "COMPOSER",
            "REMOVE picture bytes=\(attachment.byteCount) remaining=\(pictureAttachments.count)"
        )
    }

    private func removeReelAttachment() {
        if let attachment = reelAttachments.first {
            ComposerAttachmentFileStore.remove(attachment.sourceURL)
        }
        reelAttachments.removeAll()
        removeReelCover()
    }

    private func removeReelCover() {
        if let reelCover {
            ComposerAttachmentFileStore.remove(reelCover.attachment.sourceURL)
        }
        reelCover = nil
    }

    @MainActor
    private func startVoiceRecording() {
        guard !isVoiceInteractionActive, !isPosting, !isImportingAttachments else { return }
        VoiceMessagePlaybackCoordinator.shared.pauseActivePlayback()
        isPreparingVoiceRecording = true
        voiceStartTask?.cancel()
        voiceStartTask = Task { @MainActor in
            defer { isPreparingVoiceRecording = false }
            do {
                try await voiceRecorder.start()
            } catch is CancellationError {
                voiceRecorder.cancel()
            } catch {
                voiceRecorder.cancel()
                presentComposerAlert(title: "Couldn't Record", message: userFacingErrorMessage(error))
            }
        }
    }

    @MainActor
    private func finishVoiceRecording() {
        voiceStartTask?.cancel()
        voiceStartTask = nil
        isPreparingVoiceRecording = false

        do {
            let recorded = try voiceRecorder.finish()
            setVoiceAttachment(recorded)
        } catch {
            voiceRecorder.cancel()
            presentComposerAlert(title: "Couldn't Record", message: userFacingErrorMessage(error))
        }
    }

    @MainActor
    private func cancelVoiceRecording() {
        voiceStartTask?.cancel()
        voiceStartTask = nil
        isPreparingVoiceRecording = false
        voiceRecorder.cancel()
    }

    @MainActor
    private func setVoiceAttachment(_ attachment: ComposerAttachment) {
        removeVoiceAttachment()
        voiceAttachment = attachment
        let sourceURL = attachment.sourceURL
        let attachmentID = attachment.id
        Task { @MainActor in
            let waveform = await VoiceMessageWaveform.load(from: sourceURL)
            guard voiceAttachment?.id == attachmentID else { return }
            voicePreviewWaveform = waveform
        }
    }

    @MainActor
    private func removeVoiceAttachment() {
        VoiceMessagePlaybackCoordinator.shared.pauseActivePlayback()
        if let voiceAttachment {
            ComposerAttachmentFileStore.remove(voiceAttachment.sourceURL)
        }
        voiceAttachment = nil
        voicePreviewWaveform = nil
    }

    private func cancelComposer() {
        guard !isPosting, !isImportingAttachments else { return }
        cleanupAllMedia()
        dismiss()
    }

    private func cleanupAllMedia() {
        cancelVoiceRecording()
        attachments.forEach { ComposerAttachmentFileStore.remove($0.sourceURL) }
        attachments.removeAll(keepingCapacity: false)
        pictureAttachments.forEach { ComposerAttachmentFileStore.remove($0.sourceURL) }
        pictureAttachments.removeAll(keepingCapacity: false)
        removeReelAttachment()
        removeVoiceAttachment()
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

    static func maximumPhotoSelectionCount(in attachments: [ComposerAttachment]) -> Int {
        if attachments.isEmpty {
            return MediaUploadPolicy.maximumImageCount
        }
        guard attachments.allSatisfy({ $0.kind == .image }) else { return 1 }
        return max(1, MediaUploadPolicy.maximumImageCount - attachments.count)
    }

    static func canAddPhotoOrVideo(to attachments: [ComposerAttachment]) -> Bool {
        attachments.isEmpty
            || (attachments.allSatisfy { $0.kind == .image }
                && attachments.count < MediaUploadPolicy.maximumImageCount)
    }
}

extension View {
    /// Attaches shared photo/video and file pickers that import attachments into a composer draft.
    func composerAttachmentPickers(
        attachments: Binding<[ComposerAttachment]>,
        isImporting: Binding<Bool>,
        isPhotoPickerPresented: Binding<Bool>,
        isFileImporterPresented: Binding<Bool>,
        isDisabled: Bool,
        onError: @escaping (String) -> Void
    ) -> some View {
        modifier(
            ComposerAttachmentPickingModifier(
                attachments: attachments,
                isImporting: isImporting,
                isPhotoPickerPresented: isPhotoPickerPresented,
                isFileImporterPresented: isFileImporterPresented,
                isDisabled: isDisabled,
                onError: onError
            )
        )
    }
}

private struct ComposerAttachmentPickingModifier: ViewModifier {
    @Binding var attachments: [ComposerAttachment]
    @Binding var isImporting: Bool
    @Binding var isPhotoPickerPresented: Bool
    @Binding var isFileImporterPresented: Bool
    let isDisabled: Bool
    let onError: (String) -> Void

    @State private var photoPickerItems: [PhotosPickerItem] = []

    func body(content: Content) -> some View {
        content
            .photosPicker(
                isPresented: $isPhotoPickerPresented,
                selection: $photoPickerItems,
                maxSelectionCount: ComposerAttachmentCollection.maximumPhotoSelectionCount(in: attachments),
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

    var body: some View {
        Menu {
            Button {
                isPhotoPickerPresented = true
            } label: {
                Label("Photo or Video", systemImage: "photo.on.rectangle")
            }
            .disabled(!ComposerAttachmentCollection.canAddPhotoOrVideo(to: attachments))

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
        .composerAttachmentPickers(
            attachments: $attachments,
            isImporting: $isImporting,
            isPhotoPickerPresented: $isPhotoPickerPresented,
            isFileImporterPresented: $isFileImporterPresented,
            isDisabled: isDisabled,
            onError: onError
        )
    }
}

struct ComposerPostButtonStyle: ButtonStyle {
    var fillsWidth = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(
                isEnabled ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel)
            )
            .frame(maxWidth: fillsWidth ? .infinity : nil)
            .frame(minWidth: fillsWidth ? nil : 58, minHeight: fillsWidth ? 48 : 44)
            .padding(.horizontal, fillsWidth ? 16 : 4)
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
                let normalizedQuery = query.lowercased()
                guard query.utf16.count <= 256,
                    !query.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }),
                    NIP27.profilePublicKey(fromToken: query) == nil,
                    !normalizedQuery.hasPrefix("npub1"),
                    !normalizedQuery.hasPrefix("nprofile1")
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
    enum TokenAppearance: Equatable {
        case pill
        case inlineTint
    }

    /// Ranges of the text (UTF-16) drawn as pills, sorted and not overlapping.
    let pillRanges: (String) -> [NSRange]
    /// What a pill shows for the text it stands for.
    let label: (String) -> String
    /// How a token is drawn: compact capsule pill or inline tinted text.
    var appearance: (String) -> TokenAppearance = { _ in .pill }
    /// Ranges drawn in the tint color without becoming pills.
    var tintedRanges: (String) -> [NSRange] = { _ in [] }
    /// The word being completed at the caret.
    let activeQuery: (String, NSRange) -> ComposerMentionQuery?
    /// Prose capitalizes and corrects; a list of terms does neither.
    var autocapitalization: UITextAutocapitalizationType = .sentences
    var autocorrection: UITextAutocorrectionType = .default

    /// New Post: quoted notes, events and addresses become pills; profile
    /// mentions render as tinted `@username` text; `@` and `#` are completed.
    static func composer(
        profileName: @escaping (String) -> String? = { _ in nil }
    ) -> TextPillStyle {
        TextPillStyle(
            pillRanges: ComposerReferencePills.ranges(in:),
            label: { ComposerReferencePills.label(for: $0, profileName: profileName) },
            appearance: ComposerReferencePills.appearance(for:),
            activeQuery: ComposerMentionEditing.activeQuery(in:selection:)
        )
    }

    static let composer = composer()
}

/// The text field with pills: the post in New Post and a watcher's filters.
struct NostrComposerInput: View {
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var activeMentionQuery: ComposerMentionQuery?
    let placeholder: String
    var pillStyle: TextPillStyle = .composer
    var focusesOnOpen = false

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
                pillStyle: pillStyle,
                focusesOnOpen: focusesOnOpen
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
            case .youTube, .image, .video:
                break
            }
        }

        let eventRanges = NostrEventLinks.matches(in: text)
            .filter { eventIDs.contains($0.reference.id) }
            .map { NSRange($0.range, in: text) }
        let addressRanges = NostrAddressLinks.matches(in: text)
            .filter { coordinates.contains($0.reference.coordinate) }
            .map { NSRange($0.range, in: text) }
        let profileRanges = NIP27.profileMentionRanges(in: text)
            .map { NSRange($0, in: text) }

        var ranges: [NSRange] = []
        for range in (eventRanges + addressRanges + profileRanges).sorted(by: { $0.location < $1.location })
        where ranges.last.map({ NSMaxRange($0) <= range.location }) ?? true {
            ranges.append(range)
        }
        return ranges
    }

    /// `@name` for a known profile, or a short identifier (`npub1…` / `nevent1…`).
    static func label(
        for token: String,
        profileName: (String) -> String? = { _ in nil }
    ) -> String {
        let bare = strippedReferenceToken(token)
        if let publicKey = NIP27.profilePublicKey(fromToken: bare) {
            return VerseWatcher.Summary.text(
                for: .person(publicKey: publicKey),
                name: profileName
            )
        }
        guard bare.count > 18 else { return bare }
        return "\(bare.prefix(10))…\(bare.suffix(5))"
    }

    static func appearance(for token: String) -> TextPillStyle.TokenAppearance {
        let bare = strippedReferenceToken(token)
        return NIP27.profilePublicKey(fromToken: bare) != nil ? .inlineTint : .pill
    }

    private static func strippedReferenceToken(_ token: String) -> String {
        var bare = token
        if bare.lowercased().hasPrefix("nostr:") {
            bare.removeFirst("nostr:".count)
        } else if bare.hasPrefix("@") {
            bare.removeFirst()
        }
        return bare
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
    /// On a pill: the text drawn inside the pill, so resolved profile names update in place.
    static let composerPillLabel = NSAttributedString.Key("composerPillLabel")
}

/// The composer's text view. Copy and cut put the post's text on the
/// pasteboard, so a pill copies as its whole reference.
private final class ComposerTextView: UITextView {
    var requestsInitialFocus = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // The existing UIKit editor owns focus once it is attached to the sheet.
        if requestsInitialFocus, window != nil, becomeFirstResponder() {
            requestsInitialFocus = false
        }
    }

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

    static func renderedPillsMatch(
        _ attributed: NSAttributedString,
        text: String,
        style: TextPillStyle
    ) -> Bool {
        let ranges = style.pillRanges(text)
        var rendered: [(token: String, label: String)] = []
        attributed.enumerateAttribute(
            .composerReferenceToken,
            in: NSRange(location: 0, length: attributed.length)
        ) { value, range, _ in
            guard let token = value as? String else { return }
            let label = attributed.attribute(
                .composerPillLabel,
                at: range.location,
                effectiveRange: nil
            ) as? String ?? ""
            rendered.append((token, label))
        }
        guard ranges.count == rendered.count else { return false }
        let source = text as NSString
        return zip(ranges, rendered).allSatisfy { range, pill in
            guard NSMaxRange(range) <= source.length else { return false }
            let token = source.substring(with: range)
            return token == pill.token && style.label(token) == pill.label
        }
    }
}

private struct NostrComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    @Binding var activeMentionQuery: ComposerMentionQuery?
    let pillStyle: TextPillStyle
    let focusesOnOpen: Bool

    func makeUIView(context: Context) -> UITextView {
        let textView = ComposerTextView()
        textView.requestsInitialFocus = focusesOnOpen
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
        let pillsChangedExternally = !textChangedExternally
            && textView.markedTextRange == nil
            && !ComposerTextAttributes.renderedPillsMatch(
                textView.attributedText,
                text: text,
                style: pillStyle
            )
        if textChangedExternally || pillsChangedExternally {
            context.coordinator.applyHighlighting(
                to: textView,
                text: text,
                selectedRange: textChangedExternally ? selection : nil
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
                appearance: parent.pillStyle.appearance,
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
            appearance: (String) -> TextPillStyle.TokenAppearance,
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

            let boldFont = boldBodyFont(from: font)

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
                        appearance: appearance(token),
                        font: font,
                        tintColor: tintColor,
                        traitCollection: traitCollection
                    )
                )
            }

            return attributed
        }

        private static func boldBodyFont(from font: UIFont) -> UIFont {
            let descriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) ?? font.fontDescriptor
            return UIFont(descriptor: descriptor, size: font.pointSize)
        }

        /// One character that draws a quoted reference as a tinted capsule or a
        /// mention as inline tinted text while keeping the raw token.
        private static func pillString(
            token: String,
            label: String,
            appearance: TextPillStyle.TokenAppearance,
            font: UIFont,
            tintColor: UIColor,
            traitCollection: UITraitCollection
        ) -> NSAttributedString {
            let size: CGSize
            let image: UIImage
            let boundsOriginY: CGFloat
            let format = UIGraphicsImageRendererFormat(for: traitCollection)

            switch appearance {
            case .pill:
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
                size = CGSize(
                    width: ceil(labelSize.width) + horizontalPadding * 2,
                    height: ceil(font.lineHeight)
                )
                boundsOriginY = font.descender
                image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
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

            case .inlineTint:
                let labelAttributes: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: tintColor,
                ]
                let labelSize = (label as NSString).size(withAttributes: labelAttributes)
                size = CGSize(
                    width: ceil(labelSize.width),
                    height: ceil(max(labelSize.height, font.lineHeight))
                )
                boundsOriginY = font.ascender - size.height
                image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    (label as NSString).draw(at: .zero, withAttributes: labelAttributes)
                }
            }

            let attachment = NSTextAttachment(image: image)
            attachment.bounds = CGRect(x: 0, y: boundsOriginY, width: size.width, height: size.height)
            attachment.accessibilityLabel = label

            let pill = NSMutableAttributedString(attachment: attachment)
            pill.addAttributes(
                [
                    .composerReferenceToken: token,
                    .composerPillLabel: label,
                    .font: font,
                ],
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
/// used, so they come from notes the event store already holds.
enum HashtagCompletion {
    static let suggestionLimit = 8

    /// How many of the most recent stored notes use each hashtag: the newest
    /// `noteLimit` notes in the event store, read from its tag index.
    static func cachedCounts(
        noteLimit: Int = 1_000,
        store: NostrEventStore = .shared
    ) -> [String: Int] {
        var hashtagsByNote: [String: Set<String>] = [:]
        for (eventID, value) in store.recentTagValuesNow(name: "t", kinds: [1], limit: noteLimit) {
            let hashtag = String(value.drop(while: { $0 == "#" }))
            guard !hashtag.isEmpty else { continue }
            hashtagsByNote[eventID, default: []].insert(hashtag)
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
                    case .youTube, .image, .video:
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
