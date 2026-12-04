/**
 * [INPUT]: Uses IDEEditorStore, the native editor view, and temporary workspaces.
 * [OUTPUT]: Tests ordered recovery, workspace scope, legacy export, disk changes, and native undo.
 * [POS]: Exercises editor buffer mutations and recovery through the native editor store.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import Ensembyte

final class Issue66Tests: XCTestCase {
    @MainActor
    func testRestoresUnsavedTextWhenEditorRestartsBeforeSaving() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let file = workspace.directory.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: file)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(file.path, workspace: workspace.directory.path)
        editor.updateText("Unsaved draft", at: file.path, workspace: workspace.directory.path)

        await editor.flushRecovery()
        let restarted = IDEEditorStore(stateDirectory: stateDirectory)
        await restarted.loadState()

        XCTAssertEqual(restarted.openFile(at: file.path, workspace: workspace.directory.path)?.text, "Unsaved draft")
        XCTAssertTrue(restarted.isDirty(file.path, workspace: workspace.directory.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "On disk")
    }

    @MainActor
    func testDeniedSaveAfterWorkspaceSwitchLeavesDraftRecoverableInOriginalWorkspace() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let original = try TemporaryTestWorkspace()
        defer { original.cleanUp() }
        let other = try TemporaryTestWorkspace()
        defer { other.cleanUp() }
        let file = original.directory.appending(path: "notes.txt")
        let otherFile = other.directory.appending(path: "notes.txt")
        try Data("Original workspace".utf8).write(to: file)
        try Data("Other workspace".utf8).write(to: otherFile)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(file.path, workspace: original.directory.path)
        editor.updateText("Original workspace draft", at: file.path, workspace: original.directory.path)

        let saveError = await editor.save(file.path, workspace: other.directory.path)
        XCTAssertNotNil(saveError)
        XCTAssertTrue(editor.isDirty(file.path, workspace: original.directory.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Original workspace")
        XCTAssertEqual(try String(contentsOf: otherFile, encoding: .utf8), "Other workspace")

        await editor.flushRecovery()
        let restarted = IDEEditorStore(stateDirectory: stateDirectory)
        await restarted.loadState()
        await restarted.open(otherFile.path, workspace: other.directory.path)
        XCTAssertEqual(restarted.openFile(at: otherFile.path, workspace: other.directory.path)?.text, "Other workspace")
        XCTAssertFalse(restarted.isDirty(otherFile.path, workspace: other.directory.path))

        await restarted.open(file.path, workspace: original.directory.path)
        XCTAssertEqual(restarted.openFile(at: file.path, workspace: original.directory.path)?.text, "Original workspace draft")
        XCTAssertTrue(restarted.isDirty(file.path, workspace: original.directory.path))
        await restarted.flushRecovery()
    }

    @MainActor
    func testNestedWorkspaceDoesNotSeeParentDraftForSamePath() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let nested = workspace.directory.appending(path: "nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let file = nested.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: file)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(file.path, workspace: workspace.directory.path)
        editor.updateText("Parent draft", at: file.path, workspace: workspace.directory.path)

        await editor.flushRecovery()
        let restarted = IDEEditorStore(stateDirectory: stateDirectory)
        await restarted.loadState()
        await restarted.open(file.path, workspace: nested.path)
        XCTAssertEqual(restarted.openFile(at: file.path, workspace: nested.path)?.text, "On disk")
        XCTAssertEqual(restarted.openFile(at: file.path, workspace: workspace.directory.path)?.text, "Parent draft")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "On disk")
        await restarted.flushRecovery()
    }

    @MainActor
    func testOversizeDraftKeepsLastRecoverySnapshotAndCurrentBuffer() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let file = workspace.directory.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: file)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(file.path, workspace: workspace.directory.path)
        editor.updateText("Recoverable", at: file.path, workspace: workspace.directory.path)
        await editor.flushRecovery()
        let oversized = String(repeating: "x", count: 33 * 1_024 * 1_024)
        editor.updateText(oversized, at: file.path, workspace: workspace.directory.path)
        await editor.flushRecovery()
        XCTAssertNotNil(editor.recoveryError)
        XCTAssertEqual(editor.openFile(at: file.path, workspace: workspace.directory.path)?.text.utf8.count, oversized.utf8.count)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "On disk")

        let restarted = IDEEditorStore(stateDirectory: stateDirectory)
        await restarted.loadState()
        XCTAssertEqual(restarted.openFile(at: file.path, workspace: workspace.directory.path)?.text, "Recoverable")
    }

    @MainActor
    func testSaveCopyPreservesOriginalDiskFileAndUnsavedBuffer() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.path
        let original = workspace.directory.appending(path: "notes.txt")
        let copy = workspace.directory.appending(path: "notes-copy.txt")
        try Data("On disk".utf8).write(to: original)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(original.path, workspace: root)
        editor.updateText("Unsaved draft", at: original.path, workspace: root)
        try await editor.saveCopy(of: original.path, to: "notes-copy.txt", workspace: root)

        XCTAssertTrue(editor.isDirty(original.path, workspace: root))
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "On disk")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "Unsaved draft")
        await editor.flushRecovery()
    }

    @MainActor
    func testMissingOriginalLeavesDirtyDraftAvailableForSaveCopy() async throws {
        let stateDirectory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.path
        let original = workspace.directory.appending(path: "notes.txt")
        let moved = workspace.directory.appending(path: "notes-renamed.txt")
        let copy = workspace.directory.appending(path: "notes-copy.txt")
        try Data("On disk".utf8).write(to: original)

        let editor = IDEEditorStore(stateDirectory: stateDirectory)
        await editor.open(original.path, workspace: root)
        editor.updateText("Unsaved draft", at: original.path, workspace: root)
        try FileManager.default.moveItem(at: original, to: moved)

        await editor.checkDiskDrift(workspace: root)

        XCTAssertEqual(editor.openFile(at: original.path, workspace: root)?.diskAvailability, .missing)
        XCTAssertEqual(editor.displayedFile(at: original.path, workspace: root)?.text, "Unsaved draft")
        let saveError = await editor.save(original.path, workspace: root)
        XCTAssertNotNil(saveError)
        try await editor.saveCopy(of: original.path, to: "notes-copy.txt", workspace: root)

        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "On disk")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "Unsaved draft")
        await editor.flushRecovery()
    }

    @MainActor
    func testUnreadableRecoveryIsPreservedAfterAnotherEdit() async throws {
        try await assertRecoveryFilePreserved(Data("{invalid".utf8))
    }

    @MainActor
    func testOversizeRecoveryIsPreservedAfterAnotherEdit() async throws {
        try await assertRecoveryFilePreserved(Data(repeating: 120, count: 32 * 1_024 * 1_024 + 1))
    }

    @MainActor
    private func assertRecoveryFilePreserved(_ recovery: Data) async throws {
        let directory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let state = directory.appending(path: "editorState.json")
        try recovery.write(to: state)
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let file = workspace.directory.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: file)
        let editor = IDEEditorStore(stateDirectory: directory)
        await editor.loadState()
        await editor.open(file.path, workspace: workspace.directory.path)
        editor.updateText("New draft", at: file.path, workspace: workspace.directory.path)

        await editor.flushRecovery()

        XCTAssertNotNil(editor.recoveryError)
        XCTAssertEqual(try Data(contentsOf: state), recovery)
        XCTAssertEqual(editor.openFile(at: file.path, workspace: workspace.directory.path)?.text, "New draft")
    }

    @MainActor
    func testFlushPersistsLatestRapidEdit() async throws {
        let directory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let file = workspace.directory.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: file)
        let editor = IDEEditorStore(stateDirectory: directory)
        await editor.open(file.path, workspace: workspace.directory.path)
        editor.updateText("First", at: file.path, workspace: workspace.directory.path)
        editor.updateText("Second", at: file.path, workspace: workspace.directory.path)
        editor.updateText("Final", at: file.path, workspace: workspace.directory.path)

        await editor.flushRecovery()

        let restarted = IDEEditorStore(stateDirectory: directory)
        await restarted.loadState()
        XCTAssertEqual(restarted.openFile(at: file.path, workspace: workspace.directory.path)?.text, "Final")
    }

    @MainActor
    func testLegacyDraftRequiresExplicitCopyAfterOriginalIsRenamed() async throws {
        let directory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let nested = workspace.directory.appending(path: "nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let original = nested.appending(path: "notes.txt")
        try Data("On disk".utf8).write(to: original)
        let legacy = IDEPaneState(files: [.init(workspace: nil, path: original.path, text: "Old unsaved draft",
            savedSnapshot: nil, diskSnapshot: nil, editedText: "On disk", hasDiskChange: false)], selectedPath: original.path)
        try JSONEncoder().encode(legacy).write(to: directory.appending(path: "editorState.json"))
        let editor = IDEEditorStore(stateDirectory: directory)
        await editor.loadState()

        await editor.open(original.path, workspace: nested.path)
        XCTAssertEqual(editor.openFile(at: original.path, workspace: nested.path)?.text, "On disk")
        XCTAssertTrue(editor.recoverableDrafts(workspace: workspace.directory.path).isEmpty)
        try FileManager.default.moveItem(at: original, to: nested.appending(path: "renamed.txt"))
        XCTAssertEqual(editor.legacyDraftPaths(workspace: workspace.directory.path), [original.path])

        try await editor.saveLegacyCopy(of: original.path, to: "recovered.txt", workspace: workspace.directory.path)
        await editor.flushRecovery()

        let recovered = workspace.directory.appending(path: "recovered.txt")
        XCTAssertEqual(try String(contentsOf: recovered, encoding: .utf8), "Old unsaved draft")
        XCTAssertEqual(editor.legacyDraftPaths(workspace: workspace.directory.path), [original.path])
    }

    @MainActor
    func testSavePreservesBOMAndUTF16ByteOrder() async throws {
        let directory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.path
        let editor = IDEEditorStore(stateDirectory: directory)
        let encodings: [(String, [UInt8], String.Encoding)] = [
            ("utf8.txt", [0xEF, 0xBB, 0xBF], .utf8),
            ("little.txt", [0xFF, 0xFE], .utf16LittleEndian),
            ("big.txt", [0xFE, 0xFF], .utf16BigEndian),
        ]
        for (name, bom, encoding) in encodings {
            let file = workspace.directory.appending(path: name)
            let original = try XCTUnwrap("On disk".data(using: encoding))
            try (Data(bom) + original).write(to: file)
            await editor.open(file.path, workspace: root)
            XCTAssertEqual(editor.openFile(at: file.path, workspace: root)?.text, "On disk")
            editor.updateText("Edited é", at: file.path, workspace: root)

            let error = await editor.save(file.path, workspace: root)

            XCTAssertNil(error)
            let edited = try XCTUnwrap("Edited é".data(using: encoding))
            XCTAssertEqual(try Data(contentsOf: file), Data(bom) + edited)
        }
        await editor.flushRecovery()
    }

    @MainActor
    func testNativeUndoRedoPreservesExternalEditAtSave() async throws {
        let directory = try isolatedEditorStateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let root = workspace.directory.path
        let file = workspace.directory.appending(path: "notes.txt")
        let original = "On disk"
        try Data(original.utf8).write(to: file)
        let editor = IDEEditorStore(stateDirectory: directory)
        await editor.open(file.path, workspace: root)

        let frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        let hosting = NSHostingView(rootView: IDETextEditor(store: editor, path: file.path, workspace: root))
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }
        let nativeEditor: NSTextView = try await waitForValue("The native editor did not mount with the disk contents.") {
            hosting.layoutSubtreeIfNeeded()
            guard let view = Self.nativeTextEditor(in: hosting), view.string == original else { return nil }
            return view
        }
        XCTAssertTrue(window.makeFirstResponder(nativeEditor))
        XCTAssertTrue(nativeEditor.allowsUndo)
        let undo = try XCTUnwrap(nativeEditor.undoManager)
        undo.removeAllActions()
        undo.groupsByEvent = false
        let selection = NSRange(location: 0, length: (original as NSString).length)
        nativeEditor.setSelectedRange(selection)
        undo.beginUndoGrouping()
        nativeEditor.insertText("Editor draft", replacementRange: selection)
        nativeEditor.breakUndoCoalescing()
        undo.endUndoGrouping()

        XCTAssertEqual(nativeEditor.string, "Editor draft", "Insertion did not update NSTextView.")
        _ = try await waitForValue("The inserted text did not reach the editor buffer.") {
            editor.openFile(at: file.path, workspace: root)?.text == "Editor draft" ? true : nil
        }
        XCTAssertTrue(undo.canUndo)
        undo.undo()
        XCTAssertEqual(nativeEditor.string, original, "AppKit undo did not restore the native text.")
        _ = try await waitForValue("Undo did not update the editor buffer.") {
            editor.openFile(at: file.path, workspace: root)?.text == original ? true : nil
        }

        try Data("External edit".utf8).write(to: file)
        XCTAssertTrue(undo.canRedo)
        undo.redo()
        XCTAssertEqual(nativeEditor.string, "Editor draft", "AppKit redo did not restore the native text.")
        _ = try await waitForValue("Redo did not update the editor buffer.") {
            editor.openFile(at: file.path, workspace: root)?.text == "Editor draft" ? true : nil
        }

        let error = await editor.save(file.path, workspace: root)
        XCTAssertNotNil(error)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "External edit")
        XCTAssertEqual(editor.openFile(at: file.path, workspace: root)?.text, "Editor draft")
        XCTAssertTrue(editor.isDirty(file.path, workspace: root))
        await editor.flushRecovery()
    }

    @MainActor
    private static func nativeTextEditor(in view: NSView) -> NSTextView? {
        if let editor = view as? NSTextView { return editor }
        for child in view.subviews {
            if let editor = nativeTextEditor(in: child) { return editor }
        }
        return nil
    }

    @MainActor
    private func waitForValue<Value>(_ failureMessage: String, _ value: () -> Value?) async throws -> Value {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if let result = value() { return result }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try XCTUnwrap(value(), failureMessage)
    }

    private func isolatedEditorStateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
