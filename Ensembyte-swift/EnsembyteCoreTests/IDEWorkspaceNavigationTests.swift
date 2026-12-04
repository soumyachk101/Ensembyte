/**
 * [INPUT]: Uses temporary workspaces, project file search, and editor recovery.
 * [OUTPUT]: Checks keyboard order, split restoration, drafts, and search authorization.
 * [POS]: Exercises the navigation model across workspace and recovery boundaries.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class IDEWorkspaceNavigationTests: XCTestCase {
    func testKeyboardTabsWrapInOrderWithoutTakingTheOtherPane() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let workspace = root.path
        let store = IDEEditorStore(stateDirectory: root.appending(path: "recovery"))
        let first = try write("First.swift", in: root).path
        let second = try write("Second.swift", in: root).path
        let third = try write("Third.swift", in: root).path
        for path in [first, second, third] { await store.open(path, workspace: workspace) }

        store.setSplit(true, workspace: workspace)
        XCTAssertEqual(store.tabs(in: workspace).selection(in: .primary), third)
        XCTAssertEqual(store.tabs(in: workspace).selection(in: .secondary), first)
        store.selectRelativeTab(1, workspace: workspace)
        XCTAssertEqual(store.tabs(in: workspace).selected, second)
        store.activatePane(.secondary, workspace: workspace)
        store.selectRelativeTab(-1, workspace: workspace)
        let tabs = store.tabs(in: workspace)
        XCTAssertEqual(tabs.activePane, .secondary)
        XCTAssertEqual(tabs.selection(in: .primary), second)
        XCTAssertEqual(tabs.selection(in: .secondary), third)

        await store.open(second, workspace: workspace)
        XCTAssertEqual(store.tabs(in: workspace).activePane, .primary)
        XCTAssertEqual(store.tabs(in: workspace).selection(in: .secondary), third)
        await store.flushRecovery()
    }

    func testSplitAndClosedDraftRestoreIndependentlyForEachWorkspace() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let first = try write("project/First.swift", in: root)
        let second = try write("project/Second.swift", in: root)
        let draft = try write("project/Draft.swift", in: root)
        let other = try write("other/First.swift", in: root)
        let workspace = first.deletingLastPathComponent().path
        let otherWorkspace = other.deletingLastPathComponent().path
        let recovery = root.appending(path: "recovery")
        let store = IDEEditorStore(stateDirectory: recovery)
        await store.open(first.path, workspace: workspace)
        await store.open(second.path, workspace: workspace)
        store.setSplit(true, workspace: workspace)
        store.activatePane(.secondary, workspace: workspace)
        await store.open(draft.path, workspace: workspace)
        store.updateText("unsaved", at: draft.path, workspace: workspace)
        store.closeTab(draft.path, workspace: workspace)
        await store.open(other.path, workspace: otherWorkspace)
        await store.flushRecovery()

        let restarted = IDEEditorStore(stateDirectory: recovery)
        await restarted.loadState()
        let tabs = restarted.tabs(in: workspace)
        XCTAssertTrue(tabs.isSplit)
        XCTAssertEqual(tabs.activePane, .secondary)
        XCTAssertEqual(tabs.selection(in: .primary), second.path)
        XCTAssertEqual(tabs.selection(in: .secondary), first.path)
        XCTAssertFalse(restarted.tabs(in: otherWorkspace).isSplit)
        XCTAssertEqual(restarted.tabs(in: otherWorkspace).selected, other.path)
        XCTAssertEqual(restarted.recoverableDrafts(workspace: workspace).map(\.text), ["unsaved"])
        XCTAssertTrue(restarted.recoverableDrafts(workspace: otherWorkspace).isEmpty)

        await restarted.open(draft.path, workspace: workspace)
        restarted.setSplit(false, workspace: workspace)
        XCTAssertEqual(restarted.tabs(in: workspace).selected, draft.path)
        XCTAssertEqual(restarted.openFile(at: draft.path, workspace: workspace)?.text, "unsaved")
        XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "saved")
        await restarted.flushRecovery()
    }

    func testLegacyTabSelectionDecodesAsSinglePane() throws {
        let data = Data(#"{"paths":["/project/a","/project/b"],"selected":"/project/b"}"#.utf8)
        let tabs = try JSONDecoder().decode(IDEEditorStore.WorkspaceTabs.self, from: data)
        XCTAssertFalse(tabs.isSplit)
        XCTAssertEqual(tabs.activePane, .primary)
        XCTAssertEqual(tabs.selected, "/project/b")
        XCTAssertNil(tabs.selection(in: .secondary))
    }

    func testRetiredOpenRequestDoesNotCreateATabOrBuffer() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let store = IDEEditorStore(stateDirectory: root.appending(path: "recovery"))
        let path = try write("File.swift", in: root).path

        await store.open(path, workspace: root.path, isCurrent: { false })
        XCTAssertTrue(store.tabs(in: root.path).paths.isEmpty)
        XCTAssertNil(store.openFile(at: path, workspace: root.path))
    }

    func testUnicodeBufferEditSurvivesSplitRecovery() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let stateDirectory = fixture.directory.appending(path: "recovery")
        let url = try write("File.swift", in: fixture.directory)
        try Data("Café".utf8).write(to: url)
        let store = IDEEditorStore(stateDirectory: stateDirectory)
        await store.open(url.path, workspace: workspace)
        store.setSplit(true, workspace: workspace)
        let edited = "Cafe\u{301}"
        store.updateText(edited, at: url.path, workspace: workspace)
        XCTAssertTrue(store.isDirty(url.path, workspace: workspace))
        await store.flushRecovery()

        let restored = IDEEditorStore(stateDirectory: stateDirectory)
        await restored.loadState()
        let buffer = try XCTUnwrap(restored.openFile(at: url.path, workspace: workspace))
        XCTAssertEqual(Array(buffer.text.utf8), Array(edited.utf8))
        XCTAssertTrue(restored.tabs(in: workspace).isSplit)
    }

    func testSearchRanksRelativePathsAndKeyboardClampsToResults() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        for path in ["needle-zone/notes.swift", "old-needle.swift", "needle-tests.swift", "needle.swift"] {
            _ = try write(path, in: root)
        }
        let request = IDEProjectFileSearch.Request(scope: .init(workspace: root.path, threadID: UUID()), query: "NEEDLE.swift")
        let exact = try await IDEProjectFileSearch.search(request)
        XCTAssertEqual(exact.paths(for: request), ["needle.swift", "old-needle.swift"])

        let broad = IDEProjectFileSearch.Request(scope: request.scope, query: "needle")
        let outcome = try await IDEProjectFileSearch.search(broad)
        let paths = outcome.paths(for: broad)
        XCTAssertEqual(paths, ["needle-tests.swift", "needle.swift", "old-needle.swift", "needle-zone/notes.swift"])
        XCTAssertEqual(IDEProjectFileSearch.movedSelection(0, by: -1, count: paths.count), 0)
        XCTAssertEqual(IDEProjectFileSearch.movedSelection(0, by: 1, count: paths.count), 1)
        XCTAssertEqual(IDEProjectFileSearch.movedSelection(3, by: 1, count: paths.count), 3)
        XCTAssertEqual(IDEProjectFileSearch.movedSelection(0, by: 1, count: 0), 0)
    }

    func testSearchBoundsDirectoryVisitsAndResultCount() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        for path in ["b.swift", "a.swift", "Sources/nested.swift"] {
            _ = try write(path, in: root)
        }
        let request = IDEProjectFileSearch.Request(scope: .init(workspace: root.path, threadID: UUID()), query: ".swift")
        let shallow = try await IDEProjectFileSearch.search(request, limits: .init(directories: 1))
        XCTAssertEqual(shallow.paths(for: request), ["a.swift", "b.swift"])
        XCTAssertTrue(shallow.isLimited)
        let entryCap = try await IDEProjectFileSearch.search(request, limits: .init(entriesPerDirectory: 1))
        XCTAssertLessThanOrEqual(entryCap.paths(for: request).count, 1)
        XCTAssertTrue(entryCap.isLimited)
        let capped = try await IDEProjectFileSearch.search(request, limits: .init(results: 1))
        XCTAssertEqual(capped.paths(for: request), ["a.swift"])
        XCTAssertTrue(capped.isLimited)
        let complete = try await IDEProjectFileSearch.search(request)
        XCTAssertEqual(complete.paths(for: request).count, 3)
        XCTAssertFalse(complete.isLimited)
    }

    func testSearchExcludesDeniedPathsAndRevalidatesItsTarget() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let allowed = try write("project/allowed.swift", in: root)
        let workspace = allowed.deletingLastPathComponent()
        let outside = try write("outside.swift", in: root)
        for path in ["project/.hidden.swift", "project/.hidden/inside.swift", "project/secret.pem"] {
            _ = try write(path, in: root)
        }
        try FileManager.default.createSymbolicLink(at: workspace.appending(path: "link.swift"), withDestinationURL: outside)
        let request = IDEProjectFileSearch.Request(scope: .init(workspace: workspace.path, threadID: UUID()), query: "")
        let outcome = try await IDEProjectFileSearch.search(request)
        XCTAssertEqual(outcome.paths(for: request), ["allowed.swift"])
        let hidden = await outcome.openPath(".hidden.swift", for: request)
        let escaped = await outcome.openPath("../outside.swift", for: request)
        let approved = await outcome.openPath("allowed.swift", for: request)
        XCTAssertNil(hidden)
        XCTAssertNil(escaped)
        XCTAssertEqual(approved, allowed.path)
        try FileManager.default.removeItem(at: allowed)
        try FileManager.default.createSymbolicLink(at: allowed, withDestinationURL: outside)
        let replaced = await outcome.openPath("allowed.swift", for: request)
        XCTAssertNil(replaced)
    }

    func testSearchRejectsAReplacementWorkspaceAtTheSamePath() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        let file = try write("project/file.swift", in: root)
        let workspace = file.deletingLastPathComponent()
        let request = IDEProjectFileSearch.Request(scope: .init(workspace: workspace.path, threadID: UUID()), query: "")
        let outcome = try await IDEProjectFileSearch.search(request)
        try FileManager.default.moveItem(at: workspace, to: root.appending(path: "retired-project"))
        _ = try write("project/file.swift", in: root)

        let target = await outcome.openPath("file.swift", for: request)
        XCTAssertNil(target)
    }

    func testSearchHonorsCancellationBeforeTraversal() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let request = IDEProjectFileSearch.Request(
            scope: .init(workspace: fixture.directory.path, threadID: UUID()), query: ""
        )
        let search = Task {
            _ = withUnsafeCurrentTask { $0?.cancel() }
            return try await IDEProjectFileSearch.search(request)
        }
        do {
            _ = try await search.value
            XCTFail("A canceled request returned search results")
        } catch is CancellationError {}
    }

    func testSearchRetiresResultsAfterQueryWorkspaceOrThreadChanges() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let root = fixture.directory
        _ = try write("a.swift", in: root)
        let scope = IDEProjectFileSearch.Scope(workspace: root.path, threadID: UUID())
        let request = IDEProjectFileSearch.Request(scope: scope, query: "swift")
        let outcome = try await IDEProjectFileSearch.search(request)
        XCTAssertEqual(outcome.paths(for: request), ["a.swift"])

        let changedQuery = IDEProjectFileSearch.Request(scope: scope, query: "a")
        let changedWorkspace = IDEProjectFileSearch.Request(
            scope: .init(workspace: root.appending(path: "other").path, threadID: scope.threadID), query: "swift"
        )
        let changedThread = IDEProjectFileSearch.Request(
            scope: .init(workspace: scope.workspace, threadID: UUID()), query: "swift"
        )
        let restartedQuery = IDEProjectFileSearch.Request(scope: scope, query: "swift")
        for obsolete in [changedQuery, changedWorkspace, changedThread, restartedQuery] {
            XCTAssertTrue(outcome.paths(for: obsolete).isEmpty)
            let target = await outcome.openPath("a.swift", for: obsolete)
            XCTAssertNil(target)
        }
    }

    private func write(_ path: String, in root: URL) throws -> URL {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: url)
        return url
    }
}
