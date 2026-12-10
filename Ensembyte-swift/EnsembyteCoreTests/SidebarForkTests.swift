/**
 * [INPUT]: Uses Library, ChatThread, ThreadContinuation, AppModel, and SidebarForkLayout from Ensembyte.
 * [OUTPUT]: Verifies lenient fork decoding, thread/head forking with persistence, source deletion promotion, fold state, and sidebar nesting.
 * [POS]: Covers Step 1 fork model, AppModel lifecycle, and sidebar tree invariants.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class SidebarForkTests: XCTestCase {
    func testChatThreadLenientlyDecodesLegacyAndForkedPayloads() throws {
        let projectID = UUID()
        let threadID = UUID()
        let legacyJSON = """
        {
          "id": "\(threadID.uuidString)",
          "projectID": "\(projectID.uuidString)",
          "title": "Legacy chat",
          "createdAt": 0,
          "updatedAt": 0,
          "provider": "codex",
          "fastMode": false,
          "runtimeMode": "supervised",
          "interactionMode": "build",
          "isPinned": false,
          "isArchived": false,
          "hasUnread": false,
          "hasCustomTitle": true
        }
        """
        let legacy = try JSONDecoder().decode(ChatThread.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.forkedFromThreadID)
        XCTAssertTrue(legacy.expandsForks)
        XCTAssertFalse(legacy.foldsForks)

        let sourceID = UUID()
        var forked = ChatThread(projectID: projectID, provider: .claude, model: "sonnet", effort: "high", runtimeMode: .fullAccess, fastMode: true)
        forked.forkedFromThreadID = sourceID
        forked.foldsForks = true
        let roundTripped = try JSONDecoder().decode(ChatThread.self, from: try JSONEncoder().encode(forked))
        XCTAssertEqual(roundTripped.forkedFromThreadID, sourceID)
        XCTAssertTrue(roundTripped.foldsForks)
        XCTAssertFalse(roundTripped.expandsForks)
    }

    @MainActor
    func testAppModelForksThreadAndHydraHeadPersistingContextAndSelection() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let env = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
            throw XCTSkip("Fork persistence tests require the isolated Swift test home.")
        }
        try LibraryStore(root: Storage.root).save(Library())

        let app = AppModel()
        let loaded = await app.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let source = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let accountID = UUID()
        app.updateThread(source.id) {
            $0.title = "Implement parser"
            $0.hasCustomTitle = true
            $0.provider = .claude
            $0.model = "claude-sonnet-4"
        }
        app.updateThread(source.id) {
            $0.providerAccountID = accountID
        }
        let runtime = app.runtime(for: source.id)
        await runtime.ensureLoaded()
        runtime.rehearseTurn("Parse expressions cleanly")
        runtime.saveNow()

        let forked = try XCTUnwrap(app.fork(source.id))
        XCTAssertEqual(forked.forkedFromThreadID, source.id)
        XCTAssertNil(forked.parentThreadID)
        XCTAssertNil(forked.hydra)
        XCTAssertEqual(forked.projectID, project.id)
        XCTAssertEqual(forked.provider, .claude)
        XCTAssertEqual(forked.model, "claude-sonnet-4")
        XCTAssertEqual(forked.providerAccountID, accountID)
        XCTAssertEqual(app.selectedThreadID, forked.id)

        let forkedRuntime = app.runtime(for: forked.id)
        await forkedRuntime.ensureLoaded()
        XCTAssertEqual(forkedRuntime.continuation?.sourceThreadID, source.id)
        XCTAssertTrue(forkedRuntime.continuation?.context.contains("Parse expressions cleanly") == true)

        // Forking a Hydra head creates an independent non-head thread linked to the head.
        var head = ChatThread(projectID: project.id, provider: .grok, model: "grok-3", effort: nil, runtimeMode: .fullAccess)
        head.title = "Scout auth flow"
        head.hasCustomTitle = true
        head.parentThreadID = source.id
        head.providerAccountID = accountID
        head.hydra = HydraHeadInfo(index: 0, task: "Scout auth flow", kind: .ensembyte, origin: .delegated)
        app.insertThread(head)

        let headFork = try XCTUnwrap(app.fork(head.id))
        XCTAssertEqual(headFork.forkedFromThreadID, head.id)
        XCTAssertNil(headFork.parentThreadID)
        XCTAssertNil(headFork.hydra)
        XCTAssertEqual(headFork.projectID, project.id)
        XCTAssertEqual(headFork.provider, .grok)
        XCTAssertEqual(headFork.providerAccountID, accountID)
        XCTAssertEqual(app.selectedThreadID, headFork.id)

        // Fold toggle persists across a fresh AppModel load (relaunch).
        app.toggleForksFold(source.id)
        XCTAssertTrue(try XCTUnwrap(app.thread(source.id)).foldsForks)
        XCTAssertFalse(app.sidebarThreads.contains { $0.id == forked.id })
        app.saveBeforeQuit()

        let relaunched = AppModel()
        let relaunchLoaded = await relaunched.loadLocalLibrary()
        XCTAssertTrue(relaunchLoaded)
        XCTAssertEqual(relaunched.thread(forked.id)?.forkedFromThreadID, source.id)
        XCTAssertEqual(relaunched.thread(headFork.id)?.forkedFromThreadID, head.id)
        XCTAssertTrue(try XCTUnwrap(relaunched.thread(source.id)).foldsForks)
        XCTAssertFalse(relaunched.sidebarThreads.contains { $0.id == forked.id })

        relaunched.toggleForksFold(source.id)
        XCTAssertFalse(try XCTUnwrap(relaunched.thread(source.id)).foldsForks)
        XCTAssertTrue(relaunched.sidebarThreads.contains { $0.id == forked.id })
    }

    @MainActor
    func testDeletingSourcePromotesForksToTopLevelWithoutDeletingThem() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let env = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
            throw XCTSkip("Fork deletion tests require the isolated Swift test home.")
        }
        try LibraryStore(root: Storage.root).save(Library())

        let app = AppModel()
        let loaded = await app.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let parent = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let parentFork = try XCTUnwrap(app.fork(parent.id))

        var head = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        head.parentThreadID = parent.id
        head.hydra = HydraHeadInfo(index: 0, task: "Head", kind: .ensembyte, origin: .delegated)
        app.insertThread(head)
        let headFork = try XCTUnwrap(app.fork(head.id))

        app.delete(parent.id)
        XCTAssertNil(app.thread(parent.id))
        XCTAssertNil(app.thread(head.id))
        XCTAssertNotNil(app.thread(parentFork.id))
        XCTAssertNotNil(app.thread(headFork.id))
        XCTAssertNil(app.thread(parentFork.id)?.forkedFromThreadID)
        XCTAssertNil(app.thread(headFork.id)?.forkedFromThreadID)
        let topLevelIDs = Set(app.threads(in: project).map(\.id))
        XCTAssertTrue(topLevelIDs.contains(parentFork.id))
        XCTAssertTrue(topLevelIDs.contains(headFork.id))
    }

    func testSidebarForkLayoutHandlesNestingFoldingVisibilityAndContentionAtScale() {
        let projectID = UUID()
        let parent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        var head = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        head.parentThreadID = parent.id
        head.hydra = HydraHeadInfo(index: 0, task: "Worker", kind: .ensembyte, origin: .delegated)

        var parentFork = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        parentFork.forkedFromThreadID = parent.id
        var headFork = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        headFork.forkedFromThreadID = head.id
        var settledFork = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        settledFork.forkedFromThreadID = parent.id
        settledFork.isSettled = true

        let visibleThreadMode: Set<UUID> = [parent.id, head.id]
        XCTAssertTrue(SidebarForkLayout.isNested(parentFork, visibleSources: visibleThreadMode))
        XCTAssertTrue(SidebarForkLayout.isNested(headFork, visibleSources: visibleThreadMode))
        XCTAssertFalse(SidebarForkLayout.isNested(settledFork, visibleSources: visibleThreadMode))

        // When head is hidden (card mode or folded group), headFork promotes to top-level.
        XCTAssertFalse(SidebarForkLayout.isNested(headFork, visibleSources: [parent.id]))

        // 2,500 fork resolution passes remain consistent and fast.
        var manyForks: [ChatThread] = []
        manyForks.reserveCapacity(2_500)
        for idx in 0..<2_500 {
            var item = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            item.forkedFromThreadID = idx.isMultiple(of: 2) ? parent.id : head.id
            manyForks.append(item)
        }
        let grouped = SidebarForkLayout.forksBySource(in: manyForks, visibleSources: visibleThreadMode)
        XCTAssertEqual(grouped[parent.id]?.count, 1_250)
        XCTAssertEqual(grouped[head.id]?.count, 1_250)
    }

    @MainActor
    func testThreadAndHeadMenusIncludeForkAction() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let env = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
            throw XCTSkip("Menu action tests require the isolated Swift test home.")
        }
        try LibraryStore(root: Storage.root).save(Library())

        let app = AppModel()
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let lead = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        var head = ChatThread(projectID: project.id, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        head.parentThreadID = lead.id
        head.hydra = HydraHeadInfo(index: 0, task: "Audit", kind: .ensembyte, origin: .delegated)
        app.insertThread(head)

        let requests = SidebarMenuRequests()
        let threadMenu = ThreadActions.makeContextMenu(model: app, thread: lead, settleFirst: true, requests: requests)
        let headMenu = ThreadActions.makeContextMenu(model: app, thread: head, settleFirst: false, requests: requests)
        let threadEllipsis = ThreadActions.make(model: app, thread: lead, onRename: {}, onDelete: {})
        let headEllipsis = ThreadActions.make(model: app, thread: head, onRename: {}, onDelete: {})
        XCTAssertTrue(threadMenu.contains { $0.title == "Fork" })
        XCTAssertTrue(headMenu.contains { $0.title == "Fork" })
        XCTAssertTrue(threadEllipsis.contains { $0.title == "Fork" })
        XCTAssertTrue(headEllipsis.contains { $0.title == "Fork" })
    }
}
