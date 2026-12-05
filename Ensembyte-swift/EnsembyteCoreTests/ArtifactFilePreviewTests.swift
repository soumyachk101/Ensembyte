/**
 * [INPUT]: Uses ArtifactPreviewLoader and disposable workspace and attachment fixtures.
 * [OUTPUT]: Covers preview path authorization, byte limits, and format detection.
 * [POS]: Exercises the same bounded loader used by the chat artifact popover.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Ensembyte

final class ArtifactFilePreviewTests: XCTestCase {
    func testReadsRelativeAndAbsoluteWorkspacePaths() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let bytes = Data("Preview café\n".utf8)
        let file = fixture.workspace.appending(path: "notes.txt")
        try bytes.write(to: file)

        XCTAssertEqual(try ArtifactPreviewLoader.read(fixture.request("notes.txt")), bytes)
        XCTAssertEqual(try ArtifactPreviewLoader.read(fixture.request(file.path)), bytes)
    }

    func testRejectsOutsideRootAndTraversal() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let outside = fixture.neighbor.appending(path: "notes.txt")
        try Data("Outside".utf8).write(to: outside)

        assertReadFails(fixture.request(outside.path), with: .outsideWorkspace)
        assertReadFails(fixture.request("../workspace-neighbor/notes.txt"), with: .invalidPath)
    }

    func testRejectsRestrictedPathsAndMissingFiles() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        try Data("Fixture secret".utf8).write(to: fixture.workspace.appending(path: ".env.local"))

        assertReadFails(fixture.request(".env.local"), with: .restricted)
        assertReadFails(fixture.request("missing.txt"), with: .missing)
        assertReadFails(.init(path: "missing.txt", workspace: nil), with: .unavailable)
    }

    func testRejectsSymlinkFilesAndDirectories() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let file = fixture.workspace.appending(path: "notes.txt")
        let outside = fixture.neighbor.appending(path: "notes.txt")
        try Data("Inside".utf8).write(to: file)
        try Data("Outside".utf8).write(to: outside)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: fixture.workspace.appending(path: "inside.txt"), withDestinationURL: file)
        try manager.createSymbolicLink(at: fixture.workspace.appending(path: "outside.txt"), withDestinationURL: outside)
        try manager.createSymbolicLink(at: fixture.workspace.appending(path: "neighbor"), withDestinationURL: fixture.neighbor)

        for path in ["inside.txt", "outside.txt", "neighbor/notes.txt"] {
            assertReadFails(fixture.request(path), with: .restricted)
        }
    }

    func testEnforcesReadByteLimit() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let file = fixture.workspace.appending(path: "report.bin")
        let bytes = Data(repeating: 0x61, count: ArtifactPreviewLoader.maximumBytes)
        try bytes.write(to: file)
        XCTAssertEqual(try ArtifactPreviewLoader.read(fixture.request("report.bin")), bytes)

        try (bytes + Data([0x61])).write(to: file)
        assertReadFails(fixture.request("report.bin"), with: .tooLarge)
    }

    func testReadsOnlyTheRecordedAttachmentFromTheAttachmentDirectory() throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let id = UUID()
        let name = "\(id.uuidString).txt"
        let file = fixture.neighbor.appending(path: name)
        let attachment = Attachment(id: id, name: "notes.txt", path: file.path, mimeType: "text/plain")
        let bytes = Data("Attachment".utf8)
        try bytes.write(to: file)
        let matching = ArtifactPreviewLoader.Request(path: file.path, workspace: fixture.workspace.path, attachment: attachment)
        XCTAssertEqual(try ArtifactPreviewLoader.read(matching, attachmentsDirectory: fixture.neighbor), bytes)

        let other = fixture.neighbor.appending(path: "other.txt")
        try bytes.write(to: other)
        let mismatched = ArtifactPreviewLoader.Request(path: other.path, workspace: fixture.workspace.path, attachment: attachment)
        XCTAssertThrowsError(try ArtifactPreviewLoader.read(mismatched, attachmentsDirectory: fixture.neighbor)) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .outsideWorkspace)
        }
        assertReadFails(fixture.request(file.path), with: .outsideWorkspace)
    }

    func testClassifiesUTF8AndRejectsUnsupportedAndOversizedText() async throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let file = fixture.workspace.appending(path: "report")
        let text = "résumé\n"
        try Data(text.utf8).write(to: file)
        let request = fixture.request("report")

        guard case .text(let contents)? = try await ArtifactPreviewLoader.load(request) else {
            return XCTFail("Expected a UTF-8 text preview.")
        }
        XCTAssertEqual(contents, text)
        try Data([0x00, 0xff]).write(to: file)
        let binary = try await ArtifactPreviewLoader.load(request)
        XCTAssertNil(binary)

        try Data(repeating: 0x61, count: ArtifactPreviewLoader.maximumTextBytes + 1).write(to: file)
        let oversized = try await ArtifactPreviewLoader.load(request)
        XCTAssertNil(oversized)
    }

    @MainActor
    func testAttachmentEvidenceUsesOnlyUserMessagesFromTheOwningThread() {
        let attachment = Attachment(name: "note.txt", path: "/fixture/attachments/note.txt", mimeType: "text/plain")
        let user = TimelineEntry(.init(turnID: nil, content: .user(.init(text: "", attachments: [attachment]))))
        let report = TimelineEntry(.init(turnID: nil, content: .user(.init(text: "", attachments: [attachment], hydraHeads: []))))
        XCTAssertEqual(ArtifactFilePreview.matchingAttachment(attachment.path, in: [user]), attachment)
        XCTAssertNil(ArtifactFilePreview.matchingAttachment(attachment.path, in: [report]))
        XCTAssertNil(ArtifactFilePreview.matchingAttachment(attachment.path, in: []))
    }

    @MainActor
    func testPreviewUsesTheOwningHeadsWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let model = AppModel()
        _ = await model.loadLocalLibrary()
        let project = model.addProject(at: fixture.workspace)
        var head = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        head.worktreePath = fixture.neighbor.path
        model.insertThread(head)
        XCTAssertEqual(ArtifactFilePreview.workspace(for: head.id, in: model), fixture.neighbor.path)
        XCTAssertNil(ArtifactFilePreview.workspace(for: UUID(), in: model))
        model.updateThread(head.id) { $0.worktreePath = nil }
        XCTAssertEqual(ArtifactFilePreview.workspace(for: head.id, in: model), fixture.workspace.path)
    }

    func testClassifiesPDFAndRasterFromBytes() async throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }
        let file = fixture.workspace.appending(path: "report")
        let request = fixture.request("report")
        var pageBounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        let pdf = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf as CFMutableData))
        let writer = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &pageBounds, nil))
        writer.beginPDFPage(nil)
        writer.fill(pageBounds)
        writer.endPDFPage()
        writer.closePDF()
        try (pdf as Data).write(to: file)

        guard case .pdf(let contents)? = try await ArtifactPreviewLoader.load(request) else {
            return XCTFail("Expected a PDF preview.")
        }
        XCTAssertEqual(contents, pdf as Data)
        let rendered = await ArtifactPreviewLoader.renderPDFPage(1, from: contents)
        XCTAssertEqual(rendered?.number, 1)
        XCTAssertEqual(rendered?.count, 1)
        XCTAssertEqual(rendered?.image.width, 1_600)
        XCTAssertEqual(rendered?.image.height, 1_600)
        let missing = await ArtifactPreviewLoader.renderPDFPage(2, from: contents)
        XCTAssertNil(missing)
        let malformed = await ArtifactPreviewLoader.renderPDFPage(1, from: Data("%PDF-1.7\n".utf8))
        XCTAssertNil(malformed)

        let bitmap = try XCTUnwrap(CGContext(
            data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let image = try XCTUnwrap(bitmap.makeImage())
        let png = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        try (png as Data).write(to: file)

        guard case .image(let preview)? = try await ArtifactPreviewLoader.load(request) else {
            return XCTFail("Expected a raster preview.")
        }
        XCTAssertEqual(preview.width, 4)
        XCTAssertEqual(preview.height, 2)
    }

    func testPDFPageNavigationRespectsBoundsAndDisabledStates() {
        XCTAssertNil(ArtifactPDFNavigation.nextPage(from: 1, pageCount: 3, delta: -1))
        XCTAssertEqual(ArtifactPDFNavigation.nextPage(from: 1, pageCount: 3, delta: 1), 2)
        XCTAssertEqual(ArtifactPDFNavigation.nextPage(from: 3, pageCount: 3, delta: -1), 2)
        XCTAssertNil(ArtifactPDFNavigation.nextPage(from: 3, pageCount: 3, delta: 1))
        XCTAssertNil(ArtifactPDFNavigation.nextPage(from: 1, pageCount: 1, delta: 1))
        XCTAssertNil(ArtifactPDFNavigation.nextPage(from: 1, pageCount: 0, delta: 1))

        XCTAssertEqual(ArtifactPDFNavigation.pageText(number: 1, count: 1), "Page 1 of 1")
        XCTAssertEqual(ArtifactPDFNavigation.pageAccessibilityLabel(number: 1, count: 1), "PDF page 1 of 1")
        XCTAssertEqual(ArtifactPDFNavigation.pageText(number: 2, count: 5), "Page 2 of 5")
        XCTAssertEqual(ArtifactPDFNavigation.pageAccessibilityLabel(number: 2, count: 5), "PDF page 2 of 5")
    }

    @MainActor
    func testBadgePopoverCoordinatorRestoresPreviousResponderOnDismiss() {
        final class FocusableView: NSView {
            override var acceptsFirstResponder: Bool { true }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let badge = FocusableView(frame: NSRect(x: 20, y: 20, width: 80, height: 30))
        let popoverContent = FocusableView(frame: NSRect(x: 0, y: 0, width: 80, height: 30))
        window.contentView = root
        root.addSubview(badge)
        root.addSubview(popoverContent)
        XCTAssertTrue(window.makeFirstResponder(badge))

        let coordinator = BadgePopoverCoordinator()
        coordinator.captureFocus(in: window)
        // Simulate focus moving elsewhere (e.g. popover took focus) before Escape close.
        XCTAssertTrue(window.makeFirstResponder(popoverContent))
        coordinator.restoreFocusIfNeeded(in: window, closedByOutsideClick: false)
        XCTAssertTrue(window.firstResponder === badge)

        // When dismissed by clicking outside the popover in the same window, keep user's new target.
        XCTAssertTrue(window.makeFirstResponder(badge))
        coordinator.captureFocus(in: window)
        XCTAssertTrue(window.makeFirstResponder(popoverContent))
        coordinator.restoreFocusIfNeeded(in: window, closedByOutsideClick: true)
        XCTAssertTrue(window.firstResponder === popoverContent)
    }

    func testConcurrentArtifactPreviewAndPDFPageSteppingStaysBounded() async throws {
        let fixture = try Fixture()
        defer { fixture.root.cleanUp() }

        let pdfFile = fixture.workspace.appending(path: "guide.pdf")
        let pdf = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 16, height: 16)
        let ctx = try XCTUnwrap(CGContext(consumer: try XCTUnwrap(CGDataConsumer(data: pdf)), mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
        ctx.beginPDFPage(nil)
        ctx.endPDFPage()
        ctx.closePDF()
        try (pdf as Data).write(to: pdfFile)
        try Data("secret".utf8).write(to: fixture.neighbor.appending(path: "secret.pdf"))

        var page = 1
        for _ in 0..<250 {
            if let next = ArtifactPDFNavigation.nextPage(from: page, pageCount: 25, delta: 1) {
                page = next
            }
        }
        XCTAssertEqual(page, 25)
        for _ in 0..<250 {
            if let prev = ArtifactPDFNavigation.nextPage(from: page, pageCount: 25, delta: -1) {
                page = prev
            }
        }
        XCTAssertEqual(page, 1)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<120 {
                group.addTask {
                    if i.isMultiple(of: 3) {
                        XCTAssertThrowsError(try ArtifactPreviewLoader.read(fixture.request("../workspace-neighbor/secret.pdf")))
                    } else {
                        guard case .pdf(let data)? = try await ArtifactPreviewLoader.load(fixture.request("guide.pdf")) else {
                            return XCTFail("Expected authorized PDF payload")
                        }
                        let rendered = await ArtifactPreviewLoader.renderPDFPage((i % 2) + 1, from: data)
                        XCTAssertEqual(rendered?.count, 2)
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    private func assertReadFails(
        _ request: ArtifactPreviewLoader.Request, with failure: WorkspaceFileAccess.Failure,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try ArtifactPreviewLoader.read(request), file: file, line: line) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, failure, file: file, line: line)
        }
    }

    private struct Fixture {
        let root: TemporaryTestWorkspace
        let workspace: URL
        let neighbor: URL

        init() throws {
            root = try TemporaryTestWorkspace()
            workspace = root.directory.appending(path: "workspace", directoryHint: .isDirectory)
            neighbor = root.directory.appending(path: "workspace-neighbor", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
                try FileManager.default.createDirectory(at: neighbor, withIntermediateDirectories: false)
            } catch {
                root.cleanUp()
                throw error
            }
        }

        func request(_ path: String) -> ArtifactPreviewLoader.Request {
            .init(path: path, workspace: workspace.path)
        }
    }
}
