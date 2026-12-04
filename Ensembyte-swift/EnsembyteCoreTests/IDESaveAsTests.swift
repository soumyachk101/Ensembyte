/**
 * [INPUT]: Uses IDEFileIO and TemporaryTestWorkspace.
 * [OUTPUT]: Tests exclusive UTF-8 file creation and workspace boundary denials.
 * [POS]: Exercises the IDE save-as service with disposable files and workspaces.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class IDESaveAsTests: XCTestCase {
    func testSaveAsCreatesRegularUTF8FileAndPreservesOriginal() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let original = fixture.directory.appending(path: "original.txt")
        let destination = fixture.directory.appending(path: "copy.txt")
        let originalBytes = Data("Text on disk".utf8)
        let draft = "Draft with café\n"
        try originalBytes.write(to: original)

        try IDEFileIO.writeNew(text: draft, to: destination.path, workspace: fixture.directory.path)

        XCTAssertEqual(try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile, true)
        XCTAssertEqual(try Data(contentsOf: destination), Data(draft.utf8))
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
    }

    func testSaveAsPreservesExistingDestination() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let destination = fixture.directory.appending(path: "existing.txt")
        let existingBytes = Data("Existing text".utf8)
        try existingBytes.write(to: destination)

        XCTAssertThrowsError(try IDEFileIO.writeNew(
            text: "Draft", to: destination.path, workspace: fixture.directory.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: destination), existingBytes)
    }

    func testSaveAsDeniesPathInSiblingWorkspace() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.appending(path: "workspace")
        let sibling = fixture.directory.appending(path: "workspace-neighbor")
        let destination = sibling.appending(path: "copy.txt")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: false)

        XCTAssertThrowsError(try IDEFileIO.writeNew(
            text: "Draft", to: destination.path, workspace: workspace.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .outsideWorkspace)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sibling.path), [])
    }

    func testSaveAsPreservesSymbolicLinkAndItsTarget() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let target = fixture.directory.appending(path: "target.txt")
        let destination = fixture.directory.appending(path: "link.txt")
        let targetBytes = Data("Target text".utf8)
        try targetBytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)

        XCTAssertThrowsError(try IDEFileIO.writeNew(
            text: "Draft", to: destination.path, workspace: fixture.directory.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .restricted)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
    }

    func testSaveAsRejectsBufferOverUTF8ByteLimit() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let destination = fixture.directory.appending(path: "large.txt")
        let draft = String(repeating: "é", count: 4 * 1_024 * 1_024) + "a"

        XCTAssertThrowsError(try IDEFileIO.writeNew(
            text: draft, to: destination.path, workspace: fixture.directory.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .tooLarge)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }
}
