/**
 * [INPUT]: Uses a private editor recovery directory and synthetic authorized workspaces.
 * [OUTPUT]: Checks restored tab membership, scoped selection, and preservation of closed dirty buffers.
 * [POS]: Exercises real editor persistence without opening the owner's application.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class IDEWorkspaceTabsTests: XCTestCase {
    func testRestartRestoresCleanTabPathsAndIndependentWorkspaceSelections() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspaces = try makeWorkspaces(in: fixture.directory)
        let first = workspaces.first.appending(path: "One.swift").path
        let second = workspaces.first.appending(path: "Two.swift").path
        let other = workspaces.other.appending(path: "One.swift").path
        let store = IDEEditorStore(stateDirectory: workspaces.recovery)
        await store.open(first, workspace: workspaces.first.path)
        await store.open(second, workspace: workspaces.first.path)
        await store.open(other, workspace: workspaces.other.path)
        store.selectRelativeTab(-1, workspace: workspaces.first.path)
        await store.flushRecovery()

        let restarted = IDEEditorStore(stateDirectory: workspaces.recovery)
        await restarted.loadState()
        XCTAssertEqual(restarted.tabs(in: workspaces.first.path).paths, [first, second])
        XCTAssertEqual(restarted.tabs(in: workspaces.first.path).selected, first)
        XCTAssertEqual(restarted.tabs(in: workspaces.other.path).selected, other)
        XCTAssertNil(restarted.openFile(at: first, workspace: workspaces.first.path))
        await restarted.loadTabContents(first, workspace: workspaces.first.path)
        XCTAssertNotNil(restarted.openFile(at: first, workspace: workspaces.first.path))
        XCTAssertNil(restarted.openFile(at: other, workspace: workspaces.other.path))
    }

    func testClosingADirtyTabRetainsItsDraftAndSelectsItsNeighbor() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspaces = try makeWorkspaces(in: fixture.directory)
        let first = workspaces.first.appending(path: "One.swift").path
        let second = workspaces.first.appending(path: "Two.swift").path
        let store = IDEEditorStore(stateDirectory: workspaces.recovery)
        await store.open(first, workspace: workspaces.first.path)
        await store.open(second, workspace: workspaces.first.path)
        store.updateText("let unsaved = true\n", at: second, workspace: workspaces.first.path)
        store.closeTab(second, workspace: workspaces.first.path)
        await store.flushRecovery()

        let restarted = IDEEditorStore(stateDirectory: workspaces.recovery)
        await restarted.loadState()
        XCTAssertEqual(restarted.tabs(in: workspaces.first.path).paths, [first])
        XCTAssertEqual(restarted.tabs(in: workspaces.first.path).selected, first)
        XCTAssertEqual(restarted.recoverableDrafts(workspace: workspaces.first.path).first?.text, "let unsaved = true\n")
        XCTAssertEqual(try String(contentsOfFile: second, encoding: .utf8), "let saved = true\n")
    }

    private func makeWorkspaces(in base: URL) throws -> (first: URL, other: URL, recovery: URL) {
        let first = base.appending(path: "first")
        let other = base.appending(path: "other")
        for root in [first, other] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            for name in ["One.swift", "Two.swift"] {
                try Data("let saved = true\n".utf8).write(to: root.appending(path: name))
            }
        }
        return (first, other, base.appending(path: "editor-state"))
    }
}
