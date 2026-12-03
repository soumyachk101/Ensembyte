/**
 * [INPUT]: Uses IDEFileIO, WorkspaceFileAccess revisions, and TemporaryTestWorkspace.
 * [OUTPUT]: Tests preservation of reviewed disk bytes and rejection of unsafe overwrites.
 * [POS]: Exercises the IDE overwrite service against disposable workspaces.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class IDEConflictOverwriteTests: XCTestCase {
    func testOverwriteBacksUpExactExternalBytesAndSavesDraft() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        let externalBytes = Data("\u{FEFF}External café\r\n".utf8)
        let draft = "Editor draft\n"
        try externalBytes.write(to: original)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace))

        try IDEFileIO.overwritePreservingOriginal(
            text: draft, to: original.path, workspace: workspace, expecting: reviewed.revision, backupAt: backup.path
        )

        XCTAssertEqual(try Data(contentsOf: backup), externalBytes)
        XCTAssertEqual(try Data(contentsOf: original), Data("\u{FEFF}\(draft)".utf8))
    }

    func testOverwriteRejectsStaleRevisionWithoutCreatingBackup() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        try Data("Reviewed".utf8).write(to: original)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace))
        let latestBytes = Data("New external edits".utf8)
        try latestBytes.write(to: original)

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: "Draft", to: original.path, workspace: workspace, expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: original), latestBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testOverwritePreservesOriginalAndOccupiedBackup() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        let externalBytes = Data("External edits".utf8)
        let backupBytes = Data("Earlier backup".utf8)
        try externalBytes.write(to: original)
        try backupBytes.write(to: backup)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace))

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: "Draft", to: original.path, workspace: workspace, expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .changed)
        }
        XCTAssertEqual(try Data(contentsOf: original), externalBytes)
        XCTAssertEqual(try Data(contentsOf: backup), backupBytes)
    }

    func testOverwriteDeniesBackupOutsideWorkspace() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.appending(path: "workspace")
        let original = workspace.appending(path: "original.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        let externalBytes = Data("External edits".utf8)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try externalBytes.write(to: original)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace.path))

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: "Draft", to: original.path, workspace: workspace.path,
            expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .outsideWorkspace)
        }
        XCTAssertEqual(try Data(contentsOf: original), externalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testOverwriteDeniesOriginalOutsideWorkspace() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.appending(path: "workspace")
        let original = fixture.directory.appending(path: "original.txt")
        let backup = workspace.appending(path: "backup.txt")
        let externalBytes = Data("External edits".utf8)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        try externalBytes.write(to: original)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: fixture.directory.path))

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: "Draft", to: original.path, workspace: workspace.path,
            expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .outsideWorkspace)
        }
        XCTAssertEqual(try Data(contentsOf: original), externalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testOverwriteRejectsDraftOverUTF8ByteLimitWithoutCreatingBackup() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        let externalBytes = Data("External edits".utf8)
        try externalBytes.write(to: original)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace))
        let draft = String(repeating: "é", count: 4 * 1_024 * 1_024) + "a"

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: draft, to: original.path, workspace: workspace, expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? WorkspaceFileAccess.Failure, .tooLarge)
        }
        XCTAssertEqual(try Data(contentsOf: original), externalBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }
    func testOverwriteRejectsReadOnlyFileBeforeCreatingBackup() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "readonly.txt")
        let backup = fixture.directory.appending(path: "backup.txt")
        try Data("External edits".utf8).write(to: original)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: original.path)
        let reviewed = try XCTUnwrap(IDEFileIO.open(original.path, workspace: workspace))

        XCTAssertThrowsError(try IDEFileIO.overwritePreservingOriginal(
            text: "Draft", to: original.path, workspace: workspace,
            expecting: reviewed.revision, backupAt: backup.path
        )) {
            XCTAssertEqual($0 as? IDEFileIO.WriteFailure, .readOnly)
        }
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "External edits")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    @MainActor
    func testEditorReviewShowsBothDiffsAndPreservesLatestEditWhenApprovalIsStale() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        try Data("base\n".utf8).write(to: original)

        try XCTSkipUnless(EnsembyteApp.isUnitTestHost && !CaptureRun.isEnabled)
        let editor = IDEEditorStore(stateDirectory: fixture.directory.appending(path: "editor-state"))
        await editor.open(original.path, workspace: workspace)
        editor.updateText("draft\n", at: original.path, workspace: workspace)
        try Data("external\n".utf8).write(to: original)
        let review = try await editor.reviewConflict(at: original.path, workspace: workspace)
        XCTAssertTrue(review.editorDiff.contains("+draft"))
        XCTAssertTrue(review.diskDiff.contains("+external"))

        try Data("new external version\n".utf8).write(to: original)
        do {
            try await editor.overwriteReviewedConflict(review)
            XCTFail("A fresh disk revision requires a new review.")
        } catch WorkspaceFileAccess.Failure.changed {
            XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "new external version\n")
        }
        XCTAssertEqual(editor.openFile(at: original.path, workspace: workspace)?.text, "draft\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: review.backupPath))
    }

    @MainActor
    func testEditorApprovalSavesTheReviewedDraftAndClearsConflict() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let original = fixture.directory.appending(path: "original.txt")
        try Data("base".utf8).write(to: original)
        try XCTSkipUnless(EnsembyteApp.isUnitTestHost && !CaptureRun.isEnabled)
        let editor = IDEEditorStore(stateDirectory: fixture.directory.appending(path: "editor-state"))
        await editor.open(original.path, workspace: workspace)
        editor.updateText("draft", at: original.path, workspace: workspace)
        try Data("external".utf8).write(to: original)
        let review = try await editor.reviewConflict(at: original.path, workspace: workspace)

        try await editor.overwriteReviewedConflict(review)

        XCTAssertFalse(editor.isDirty(original.path, workspace: workspace))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "draft")
        XCTAssertEqual(try String(contentsOfFile: review.backupPath, encoding: .utf8), "external")
    }

}
