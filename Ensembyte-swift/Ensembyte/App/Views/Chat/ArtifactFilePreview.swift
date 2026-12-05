/**
 * [INPUT]: Uses the displayed artifact, user attachments from its thread, and WorkspaceFileAccess.
 * [OUTPUT]: Provides bounded file reads and in-popover previews for text, PDFs, and raster images.
 * [POS]: Renders file artifacts from authorized bytes without reopening their paths.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

enum ArtifactPreviewLoader {
    struct Request: Hashable, Sendable {
        let path: String
        let workspace: String?
        var attachment: Attachment? = nil
    }

    enum Content: Sendable {
        case text(String)
        case pdf(Data)
        case image(CGImage)
    }

    struct PDFPage: Sendable {
        let image: CGImage
        let number: Int
        let count: Int
    }

    static let maximumBytes = 8 * 1_024 * 1_024
    static let maximumTextBytes = 256 * 1_024
    private static let maximumImagePixels = 32 * 1_024 * 1_024
    private static let thumbnailPixels = 1_600

    static func read(_ request: Request, attachmentsDirectory: URL? = nil) throws -> Data {
        if let attachment = request.attachment, request.path.utf8.elementsEqual(attachment.path.utf8) {
            let directory = attachmentsDirectory ?? Storage.attachmentsDirectory
            let name = attachment.url.lastPathComponent
            if name.hasPrefix(attachment.id.uuidString + "."),
               directory.appendingPathComponent(name).path.utf8.elementsEqual(attachment.path.utf8) {
                let root = directory.deletingLastPathComponent().path
                let relativePath = directory.lastPathComponent + "/" + name
                return try WorkspaceFileAccess(root: root).read(relativePath, maxBytes: maximumBytes)
            }
        }
        guard let workspace = request.workspace else { throw WorkspaceFileAccess.Failure.unavailable }
        return try WorkspaceFileAccess(root: workspace).read(request.path, maxBytes: maximumBytes)
    }

    @concurrent
    static func load(_ request: Request) async throws -> Content? {
        let data = try read(request)
        try Task.checkCancellation()
        if data.starts(with: "%PDF-".utf8) { return .pdf(data) }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, options),
           let identifier = CGImageSourceGetType(source) {
            return thumbnail(from: source, typeIdentifier: identifier as String).map(Content.image)
        }

        guard data.count <= maximumTextBytes,
              !data.contains(where: { $0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return .text(text)
    }

    /// Render one page as a bitmap. PDF actions are outside the drawing operations.
    @concurrent
    static func renderPDFPage(_ number: Int, from data: Data) async -> PDFPage? {
        guard !Task.isCancelled, data.count <= maximumBytes,
              let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider),
              document.isUnlocked, number > 0, number <= document.numberOfPages,
              let page = document.page(at: number) else { return nil }
        let bounds = page.getBoxRect(.cropBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { return nil }
        let rotated = !page.rotationAngle.isMultiple(of: 180)
        let longest = max(bounds.width, bounds.height)
        let width = max(1, Int((rotated ? bounds.height : bounds.width) / longest * CGFloat(thumbnailPixels)))
        let height = max(1, Int((rotated ? bounds.width : bounds.height) / longest * CGFloat(thumbnailPixels)))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(rect)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: rect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        guard !Task.isCancelled, let image = context.makeImage() else { return nil }
        return PDFPage(image: image, number: number, count: document.numberOfPages)
    }

    private static func thumbnail(from source: CGImageSource, typeIdentifier: String) -> CGImage? {
        guard let type = UTType(typeIdentifier), type.conforms(to: .image), !type.conforms(to: .svg),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0,
              width <= maximumImagePixels / height else { return nil }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailPixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct ArtifactFilePreview: View {
    let artifact: Artifact
    let entry: TimelineEntry
    let threadID: UUID
    let workspace: String?
    let model: AppModel?

    var body: some View {
        Group {
            if let request {
                ArtifactPreviewContent(request: request).id(request)
            } else {
                Text("Preview unavailable")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 360)
    }

    static func workspace(for threadID: UUID, in model: AppModel?) -> String? {
        guard let model, model.isLibraryLoaded, !model.isTransferringWorkspace,
              let thread = model.thread(threadID), let project = model.project(thread.projectID) else { return nil }
        return thread.worktreePath ?? project.path
    }

    private var request: ArtifactPreviewLoader.Request? {
        guard let workspace, workspace == Self.workspace(for: threadID, in: model),
              let runtime = model?.existingRuntime(for: threadID),
              runtime.entries.contains(where: { $0 === entry }),
              case .artifact(let current) = entry.item.content, current == artifact else { return nil }
        let attachment = artifact.path.hasPrefix("/")
            ? Self.matchingAttachment(artifact.path, in: runtime.entries) : nil
        return .init(path: artifact.path, workspace: workspace, attachment: attachment)
    }

    static func matchingAttachment(_ path: String, in entries: [TimelineEntry]) -> Attachment? {
        entries.lazy.compactMap { candidate -> Attachment? in
            guard candidate.kind == .user, case .user(let message) = candidate.item.content,
                  !message.isFromHydra, !message.isHydraBrief else { return nil }
            return message.attachments.first { path.utf8.elementsEqual($0.path.utf8) }
        }.first
    }
}

private struct ArtifactPreviewContent: View {
    let request: ArtifactPreviewLoader.Request

    private enum Presentation {
        case loading
        case unavailable
        case text(String)
        case pdf(Data)
        case image(CGImage)
    }

    @State private var state = Presentation.loading

    var body: some View {
        Group {
            switch state {
            case .loading:
                ProgressView("Loading preview…")
            case .unavailable:
                Text("Preview unavailable")
                    .foregroundStyle(.secondary)
            case .text(let text):
                if text.isEmpty {
                    Text("File is empty")
                        .foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        Text(verbatim: text)
                            .font(.chat(.body))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                }
            case .pdf(let bytes):
                ArtifactPDFPreview(bytes: bytes)
            case .image(let image):
                Image(image, scale: 1, label: Text("Image preview"))
                    .resizable()
                    .scaledToFit()
            }
        }
        .task {
            let content = try? await ArtifactPreviewLoader.load(request)
            guard !Task.isCancelled else { return }
            switch content {
            case .text(let text):
                state = .text(text)
            case .pdf(let bytes):
                state = .pdf(bytes)
            case .image(let image):
                state = .image(image)
            case nil:
                state = .unavailable
            }
        }
        .onDisappear { state = .loading }
    }
}

nonisolated enum ArtifactPDFNavigation {
    static func nextPage(from pageNumber: Int, pageCount: Int, delta: Int) -> Int? {
        guard pageCount > 1, delta != 0 else { return nil }
        let target = pageNumber + delta
        guard (1...pageCount).contains(target) else { return nil }
        return target
    }

    static func pageText(number: Int, count: Int) -> String {
        "Page \(number) of \(count)"
    }

    static func pageAccessibilityLabel(number: Int, count: Int) -> String {
        "PDF page \(number) of \(count)"
    }
}

private struct ArtifactPDFPreview: View {
    let bytes: Data
    @State private var pageNumber = 1
    @State private var page: ArtifactPreviewLoader.PDFPage?
    @State private var unavailable = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            if let page {
                Image(page.image, scale: 1, label: Text(ArtifactPDFNavigation.pageAccessibilityLabel(number: page.number, count: page.count)))
                    .resizable()
                    .scaledToFit()
                if page.count > 1 {
                    HStack {
                        Button("Previous page") {
                            if let target = ArtifactPDFNavigation.nextPage(from: pageNumber, pageCount: page.count, delta: -1) {
                                pageNumber = target
                            }
                        }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                        .accessibilityHint("Shows the previous PDF page")
                        .disabled(pageNumber == 1)
                        Text(ArtifactPDFNavigation.pageText(number: page.number, count: page.count))
                            .accessibilityLabel(ArtifactPDFNavigation.pageAccessibilityLabel(number: page.number, count: page.count))
                        Button("Next page") {
                            if let target = ArtifactPDFNavigation.nextPage(from: pageNumber, pageCount: page.count, delta: 1) {
                                pageNumber = target
                            }
                        }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                        .accessibilityHint("Shows the next PDF page")
                        .disabled(pageNumber == page.count)
                    }
                } else {
                    Text(ArtifactPDFNavigation.pageText(number: page.number, count: page.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(ArtifactPDFNavigation.pageAccessibilityLabel(number: page.number, count: page.count))
                }
            } else if unavailable {
                Text("Preview unavailable").foregroundStyle(.secondary)
            } else {
                ProgressView("Loading preview…")
            }
        }
        .focusable()
        .focused($isFocused)
        .onAppear { isFocused = true }
        .onKeyPress(.leftArrow) {
            guard let page,
                  let target = ArtifactPDFNavigation.nextPage(from: pageNumber, pageCount: page.count, delta: -1) else {
                return .ignored
            }
            pageNumber = target
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard let page,
                  let target = ArtifactPDFNavigation.nextPage(from: pageNumber, pageCount: page.count, delta: 1) else {
                return .ignored
            }
            pageNumber = target
            return .handled
        }
        .task(id: pageNumber) {
            let number = pageNumber
            let rendered = await ArtifactPreviewLoader.renderPDFPage(number, from: bytes)
            guard !Task.isCancelled, number == pageNumber else { return }
            page = rendered
            unavailable = rendered == nil
        }
    }
}
