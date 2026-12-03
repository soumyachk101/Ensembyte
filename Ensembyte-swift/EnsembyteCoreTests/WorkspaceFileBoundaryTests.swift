/**
 * [INPUT]: Uses NativeFileTools, IDEFileIO, IDEFileTree, and temporary file fixtures.
 * [OUTPUT]: Tests workspace authorization, redacted denials, and bounded file I/O.
 * [POS]: Exercises native tool and IDE entry points with disposable workspace data.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class WorkspaceFileBoundaryTests: XCTestCase {
    func testNativeToolsCreateMissingDirectoriesAndReadBackEdits() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let path = "Sources/Feature/example.txt"

        try await fixture.tools.writeFile(path: path, content: "draft\nnotes")
        try await fixture.tools.editFile(path: path, old: "draft", new: "ready")

        let text = try await fixture.tools.readFile(path)
        XCTAssertEqual(text, "ready\nnotes")
        let contents = try await fixture.tools.listFiles("Sources", recursive: true)
        XCTAssertTrue(contents.contains(path))
    }

    func testNestedWorkspaceDeniesParentAndSiblingPathsWithoutAbsoluteDiagnostics() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let paths = ["../workspace-neighbor/example.txt", fixture.neighbor.appendingPathComponent("example.txt").path]

        for path in paths {
            XCTAssertThrowsError(try fixture.tools.resolveURL(path)) { error in
                XCTAssertFalse(error.localizedDescription.contains(fixture.root.path))
            }
        }
    }

    func testAuthorizationRejectsDirectoryAliasToAnUnselectedWorkspace() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try FileManager.default.createSymbolicLink(
            at: fixture.workspace.appendingPathComponent("neighbor"),
            withDestinationURL: fixture.neighbor
        )

        XCTAssertThrowsError(try fixture.tools.resolveURL("neighbor"))
    }

    func testAuthorizationRejectsSensitiveFileNamesBeforeOpening() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }

        XCTAssertThrowsError(try fixture.tools.resolveURL(".env.local")) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .restricted)
        }
    }

    func testNativeReadAndEditRejectOversizedText() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let path = "large.txt"
        let file = fixture.workspace.appendingPathComponent(path)
        let original = Data([0x61]) + Data(repeating: 0x62, count: 1_000_000)
        try original.write(to: file)

        do {
            _ = try await fixture.tools.readFile(path)
            XCTFail("The native file read must enforce its byte limit.")
        } catch {}

        do {
            try await fixture.tools.editFile(path: path, old: "a", new: "c")
            XCTFail("The native edit must enforce the byte limit before loading the file.")
        } catch {}

        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testNativeMissingFileAfterRenameDoesNotReadAStalePath() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.tools.writeFile(path: "before.txt", content: "workspace note")
        try FileManager.default.moveItem(
            at: fixture.workspace.appendingPathComponent("before.txt"),
            to: fixture.workspace.appendingPathComponent("after.txt")
        )

        do {
            _ = try await fixture.tools.readFile("before.txt")
            XCTFail("A renamed file must no longer open at its previous path.")
        } catch {}

        let current = try await fixture.tools.readFile("after.txt")
        XCTAssertEqual(current, "workspace note")
    }

    func testIDEEditorReadRejectsOversizedText() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let file = fixture.workspace.appendingPathComponent("large.txt")
        try Data(repeating: 0x61, count: 8 * 1_024 * 1_024 + 1).write(to: file)

        XCTAssertTrue(IDEFileIO.readText(at: file.path, workspace: fixture.workspace.path) == nil)
    }

    func testIDEServicesReadSmallUTF8AndListWorkspaceEntries() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let file = fixture.workspace.appendingPathComponent("notes.txt")
        let text = "Workspace notes"
        try Data(text.utf8).write(to: file)

        XCTAssertEqual(IDEFileIO.readText(at: file.path, workspace: fixture.workspace.path), text)
        XCTAssertEqual(IDEFileTree.readText(at: file.path, workspace: fixture.workspace.path), text)
        XCTAssertEqual(IDEFileTree.children(of: fixture.workspace.path, workspace: fixture.workspace.path)?.map(\.name), ["notes.txt"])
    }

    func testRevisionCheckedSavePreservesNewerDiskContents() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let path = fixture.workspace.appendingPathComponent("shared.txt")
        try Data("prior contents".utf8).write(to: path)
        let original = try XCTUnwrap(IDEFileIO.open(path.path, workspace: fixture.workspace.path))
        try Data("newer external contents".utf8).write(to: path, options: .atomic)
        XCTAssertThrowsError(try IDEFileIO.write(
            text: "my editor buffer", to: path.path, workspace: fixture.workspace.path, expecting: original.revision
        ))
        XCTAssertEqual(try String(contentsOf: path, encoding: .utf8), "newer external contents")
    }

    func testTwoThousandConcurrentWorkspaceReadsStayBoundedAndScoped() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let access = WorkspaceFileAccess(root: fixture.workspace.path)
        try Data("workspace only".utf8).write(to: fixture.workspace.appending(path: "notes.txt"))
        let results = await withTaskGroup(of: Int.self) { group in
            for worker in 0..<32 {
                group.addTask {
                    var successful = 0
                    for index in stride(from: worker, to: 2_000, by: 32) {
                        let allowed = index.isMultiple(of: 2)
                        let file = allowed ? "notes.txt" : ".env.local"
                        let read = try? access.read(file, maxBytes: 100)
                        if allowed ? read == Data("workspace only".utf8) : read == nil { successful += 1 }
                    }
                    return successful
                }
            }
            var total = 0
            for await value in group { total += value }
            return total
        }
        XCTAssertEqual(results, 2_000)
    }

    private struct Fixture {
        let root: URL
        let workspace: URL
        let neighbor: URL
        let tools: NativeFileTools

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .resolvingSymlinksInPath()
            workspace = root.appendingPathComponent("workspace")
            neighbor = root.appendingPathComponent("workspace-neighbor")
            let manager = FileManager.default
            try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do {
                try manager.createDirectory(at: workspace, withIntermediateDirectories: false)
                try manager.createDirectory(at: neighbor, withIntermediateDirectories: false)
            } catch {
                try? manager.removeItem(at: root)
                throw error
            }
            tools = NativeFileTools(workingDirectory: workspace.path)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
