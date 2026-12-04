/**
 * [INPUT]: Uses the app's orphan recovery actions, goal journals, and temporary editor recovery files.
 * [OUTPUT]: Checks maintenance eligibility, orphan inspection, and preservation across recovery actions.
 * [POS]: Exercises startup and explicit recovery without a provider session or a live forge.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Dispatch
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class OrphanHydraRecoveryTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 65)

    func testInspectAndPreserveReconciledOrphanWithoutCreatingRuntime() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: store)
        let worktree = workspace.directory.appending(path: "orphan-worktree")
        let file = worktree.appending(path: "local.txt")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: false)
        try Data("dirty worktree".utf8).write(to: file)
        let editorDirectory = workspace.directory.appending(path: "editor")
        let editor = IDEEditorStore(stateDirectory: editorDirectory)
        await editor.open(file.path, workspace: worktree.path)
        editor.updateText("unsaved draft", at: file.path, workspace: worktree.path)
        await editor.flushRecovery()

        let projectID = UUID()
        let attemptID = UUID()
        let operationID = UUID()
        var active = goal
        XCTAssertTrue(active.beginTask("prepare", attemptID: attemptID, operationID: operationID,
                                       binding: .init(projectID: projectID, worktreePath: worktree.path), at: now))
        try await write(active, over: goal, in: store)

        let app = AppModel(hydraGoalStore: store)
        let ready = await app.reconcileHydraStartup()
        XCTAssertTrue(ready)
        let checkpoint = try XCTUnwrap(app.orphanHydraRecoveries.first?.checkpoint)
        XCTAssertEqual(checkpoint.tasks.first?.state, .recoveryRequired(.dispatch))
        XCTAssertEqual(checkpoint.tasks.first?.attempts.last?.id, attemptID)
        XCTAssertEqual(checkpoint.tasks.first?.attempts.last?.currentOperation?.id, operationID)
        for _ in 0..<2 {
            let inspected = await app.inspectOrphanHydraGoal(checkpoint)
            let preserved = await app.preserveOrphanHydraGoal(checkpoint)
            XCTAssertTrue(inspected)
            XCTAssertTrue(preserved)
        }

        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, checkpoint)
        let cancelled = await app.cancelOrphanHydraGoal(checkpoint)
        XCTAssertTrue(cancelled)
        let retained = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertTrue(retained?.isCancelled == true)
        XCTAssertEqual(retained?.tasks.first?.attempts.last?.id, attemptID)
        XCTAssertEqual(retained?.tasks.first?.attempts.last?.currentOperation?.id, operationID)
        XCTAssertEqual(retained?.tasks.first?.attempts.last?.binding.worktreePath, worktree.path)
        XCTAssertTrue(app.orphanedHydraWorktreeNames.contains(worktree.lastPathComponent))
        XCTAssertNil(app.thread(goal.leadThreadID))
        XCTAssertNil(app.existingRuntime(for: goal.leadThreadID))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "dirty worktree")
        let restoredEditor = IDEEditorStore(stateDirectory: editorDirectory)
        await restoredEditor.loadState()
        XCTAssertEqual(restoredEditor.openFile(at: file.path, workspace: worktree.path)?.text, "unsaved draft")
    }

    func testOrphanOwnedElsewhereStaysBusyAndUnchanged() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try makeGoal()
        let owner = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let admitted = await owner.admit(goal)
        let claimed = await owner.update(goalID: goal.id) {
            $0.beginTask("prepare", attemptID: UUID(), operationID: UUID(),
                         binding: .init(projectID: UUID()), at: self.now)
        }
        XCTAssertTrue(admitted)
        XCTAssertTrue(claimed)
        let owned = try XCTUnwrap(owner.snapshot)

        let app = AppModel(hydraGoalStore: store)
        let ready = await app.reconcileHydraStartup()
        let cancelled = await app.cancelOrphanHydraGoal(owned)
        XCTAssertFalse(ready)
        XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
        XCTAssertFalse(cancelled)
        XCTAssertNil(app.orphanHydraRecoveries.first?.checkpoint)
        XCTAssertNotNil(app.orphanHydraRecoveries.first?.status)
        XCTAssertNil(app.existingRuntime(for: goal.leadThreadID))
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, owned)
        XCTAssertEqual(owner.snapshot, owned)
    }

    func testUnreadableInventoryFencesStartupAndRefreshUntilRepaired() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: store)
        let unknown = store.journalURL(leadThreadID: goal.leadThreadID)
            .deletingLastPathComponent().appendingPathComponent("unknown.json")
        try Data().write(to: unknown)

        let app = AppModel(hydraGoalStore: store)
        let ready = await app.reconcileHydraStartup()
        XCTAssertFalse(ready)
        XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
        XCTAssertNotNil(app.hydraInventoryFailure)

        await app.refreshOrphanHydraGoal(goal.leadThreadID)
        XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
        XCTAssertNotNil(app.hydraInventoryFailure)
        XCTAssertNotNil(app.orphanHydraRecoveries.first?.checkpoint)

        try FileManager.default.removeItem(at: unknown)
        await app.refreshOrphanHydraGoal(goal.leadThreadID)
        XCTAssertTrue(app.hydraStartupRecoveryAllowsMaintenance)
        XCTAssertNil(app.hydraInventoryFailure)
    }

    func testRefreshAfterOwnerReleasesPreservesAttemptWithoutRepeatingRecovery() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try makeGoal()
        let projectID = UUID()
        let attemptID = UUID()
        let operationID = UUID()
        let worktree = workspace.directory.appendingPathComponent("held-worktree")
        let file = worktree.appendingPathComponent("local.txt")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: false)
        try Data("local edits".utf8).write(to: file)
        let app = AppModel(hydraGoalStore: store)

        do {
            let owner = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
            let admitted = await owner.admit(goal)
            XCTAssertTrue(admitted)
            let started = await owner.update(goalID: goal.id) {
                $0.beginTask("prepare", attemptID: attemptID, operationID: operationID,
                             binding: .init(projectID: projectID, worktreePath: worktree.path), at: self.now)
            }
            XCTAssertTrue(started)
            let ready = await app.reconcileHydraStartup()
            XCTAssertFalse(ready)
            XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
            XCTAssertEqual(owner.snapshot?.tasks.first?.state, .active)
            XCTAssertTrue(app.orphanedHydraWorktreeNames.contains(worktree.lastPathComponent))
        }

        await app.refreshOrphanHydraGoal(goal.leadThreadID)
        XCTAssertTrue(app.hydraStartupRecoveryAllowsMaintenance)
        let recovered = try XCTUnwrap(app.orphanHydraRecoveries.first?.checkpoint)
        XCTAssertEqual(recovered.tasks.first?.state, .recoveryRequired(.dispatch))
        XCTAssertEqual(recovered.tasks.first?.attempts.map(\.id), [attemptID])
        XCTAssertEqual(recovered.tasks.first?.attempts.last?.currentOperation?.id, operationID)
        XCTAssertTrue(app.hydraPublicationIsFenced(projectID: projectID, excluding: UUID()))
        XCTAssertNil(app.existingRuntime(for: goal.leadThreadID))

        for _ in 0..<2 {
            await app.refreshOrphanHydraGoal(goal.leadThreadID)
            XCTAssertTrue(app.hydraStartupRecoveryAllowsMaintenance)
            let saved = try await store.load(leadThreadID: goal.leadThreadID)
            XCTAssertEqual(saved, recovered)
            XCTAssertEqual(app.orphanHydraRecoveries.first?.checkpoint, recovered)
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "local edits")
    }

    func testRefreshingOneOrphanKeepsMaintenanceFencedForAnUnscopedSibling() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: store)
        let sibling = try await seed(in: store)
        var active = sibling
        XCTAssertTrue(active.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: now))
        try await write(active, over: sibling, in: store)

        let app = AppModel(hydraGoalStore: store)
        let ready = await app.reconcileHydraStartup()
        XCTAssertFalse(ready)
        await app.refreshOrphanHydraGoal(goal.leadThreadID)
        XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
        let unresolved = try XCTUnwrap(app.orphanHydraRecoveries.first { $0.id == sibling.leadThreadID }?.checkpoint)
        XCTAssertEqual(unresolved.tasks.first?.state, .recoveryRequired(.dispatch))

        var acknowledged = unresolved
        let attempt = try XCTUnwrap(unresolved.tasks.first?.attempts.last)
        XCTAssertTrue(acknowledged.abandonInterruptedTask("prepare", attemptID: attempt.id, at: now))
        try await write(acknowledged, over: unresolved, in: store)
        await app.refreshOrphanHydraGoal(goal.leadThreadID)
        XCTAssertTrue(app.hydraStartupRecoveryAllowsMaintenance)
    }

    func testOverlappingRefreshKeepsNewerInventoryFailureFenced() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let seedStore = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: seedStore)
        let sibling = try await seed(in: seedStore)
        let enteredWrite = XCTestExpectation(description: "Older refresh reached its restart write")
        let releaseWrite = DispatchSemaphore(value: 0)
        let goalURL = seedStore.journalURL(leadThreadID: goal.leadThreadID)
        let store = HydraGoalStore(root: workspace.directory, diskWriter: DiskWriter(), atomicWrite: { data, url in
            if url == goalURL {
                enteredWrite.fulfill()
                guard releaseWrite.wait(timeout: .now() + .seconds(10)) == .success else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            try LibraryStore.writeAtomically(data, to: url)
        })
        let app = AppModel(hydraGoalStore: store)
        let older = Task {
            await app.refreshOrphanHydraGoal(goal.leadThreadID)
            return app.hydraStartupRecoveryAllowsMaintenance
        }
        defer { releaseWrite.signal() }
        guard await XCTWaiter.fulfillment(of: [enteredWrite], timeout: 5) == .completed else {
            return XCTFail("The older refresh did not reach its restart write.")
        }

        let unknown = goalURL.deletingLastPathComponent().appendingPathComponent("unknown.json")
        try Data().write(to: unknown)
        let newerStarted = XCTestExpectation(description: "Newer refresh requested while older refresh is suspended")
        let newer = Task {
            newerStarted.fulfill()
            await app.refreshOrphanHydraGoal(sibling.leadThreadID)
        }
        guard await XCTWaiter.fulfillment(of: [newerStarted], timeout: 5) == .completed else {
            return XCTFail("The newer refresh did not start.")
        }
        XCTAssertTrue(app.orphanHydraActionsInProgress.contains(sibling.leadThreadID))
        releaseWrite.signal()

        let allowedAfterOlder = await older.value
        await newer.value
        XCTAssertFalse(allowedAfterOlder)
        XCTAssertFalse(app.hydraStartupRecoveryAllowsMaintenance)
        XCTAssertNotNil(app.hydraInventoryFailure)
    }

    func testStaleAndDisappearedCheckpointsRejectActions() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: store)
        let app = AppModel(hydraGoalStore: store)
        _ = await app.reconcileHydraStartup()
        let displayed = try XCTUnwrap(app.orphanHydraRecoveries.first?.checkpoint)

        var advanced = displayed
        XCTAssertTrue(advanced.resume())
        XCTAssertTrue(advanced.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: now))
        // Persist both transitions so the stale action encounters a fresh, still active attempt.
        var resumed = displayed
        XCTAssertTrue(resumed.resume())
        try await write(resumed, over: displayed, in: store)
        try await write(advanced, over: resumed, in: store)
        let stale = await app.cancelOrphanHydraGoal(displayed)
        XCTAssertFalse(stale)
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, advanced)
        XCTAssertEqual(saved?.tasks.first?.state, .active)

        try FileManager.default.removeItem(at: store.journalURL(leadThreadID: goal.leadThreadID))
        let missing = await app.inspectOrphanHydraGoal(displayed)
        let preserved = await app.preserveOrphanHydraGoal(displayed)
        XCTAssertFalse(missing)
        XCTAssertFalse(preserved)
        XCTAssertNotNil(app.orphanHydraRecoveries.first?.status)
        XCTAssertNil(app.existingRuntime(for: goal.leadThreadID))
        let disappeared = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertNil(disappeared)
    }

    func testAmbiguousPublicationStaysFencedAcrossCancellationAndRestart() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let goal = try await seed(in: store)
        let app = AppModel(hydraGoalStore: store)
        let project = app.addProject(at: workspace.directory)
        let worktree = workspace.directory.appending(path: "retained-worktree")
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: false)
        let attempt = UUID()
        let operation = UUID()
        let remote = "https://github.com/synthetic/fixture"
        let repository = try XCTUnwrap(URL(string: remote))
        let mismatchedRequest = try XCTUnwrap(URL(string: "https://github.com/synthetic/unrelated/pull/1"))
        let transitions: [(inout HydraGoalCheckpoint) -> Bool] = [
            { $0.beginTask("prepare", attemptID: attempt, operationID: UUID(),
                           binding: .init(projectID: project.id, worktreePath: worktree.path), at: self.now) },
            { $0.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: self.now) },
            { $0.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: self.now) },
            { $0.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: self.now) },
            { $0.beginPublication(operationID: operation, projectID: project.id,
                                  candidateCommit: String(repeating: "a", count: 40), remote: remote,
                                  sourceBranch: "candidate", targetBranch: "main", at: self.now) }
        ]
        var current = goal
        for transition in transitions {
            var next = current
            XCTAssertTrue(transition(&next))
            try await write(next, over: current, in: store)
            current = next
        }

        _ = await app.reconcileHydraStartup()
        let checkpoint = try XCTUnwrap(app.orphanHydraRecoveries.first?.checkpoint)
        let observed = await app.reconcileOrphanHydraPublication(
            checkpoint, operationID: operation, requestURL: mismatchedRequest
        )
        XCTAssertFalse(observed)
        let cancelled = await app.cancelOrphanHydraGoal(checkpoint)
        XCTAssertTrue(cancelled)
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        let retained = try XCTUnwrap(saved)
        XCTAssertTrue(retained.isCancelled)
        XCTAssertEqual(retained.publications.first?.outcome, .recoveryRequired)
        XCTAssertEqual(retained.publications.first?.operation.id, operation)
        XCTAssertEqual(retained.tasks.first?.attempts.last?.binding.worktreePath, worktree.path)
        let repeated = await app.cancelOrphanHydraGoal(retained)
        XCTAssertTrue(repeated)
        let savedAgain = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(savedAgain, retained)
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree.path))
        XCTAssertTrue(app.hydraPublicationIsFenced(projectID: UUID(), repository: repository, excluding: UUID()))

        let restarted = AppModel(hydraGoalStore: store)
        _ = await restarted.reconcileHydraStartup()
        XCTAssertTrue(restarted.hydraPublicationIsFenced(projectID: project.id, repository: nil, excluding: UUID()))
        XCTAssertTrue(restarted.hydraPublicationIsFenced(projectID: UUID(), repository: repository, excluding: UUID()))
        XCTAssertNil(restarted.existingRuntime(for: goal.leadThreadID))
    }

    private func seed(in store: HydraGoalStore) async throws -> HydraGoalCheckpoint {
        let goal = try makeGoal()
        let created = try await store.compareAndWrite(goal, replacing: nil)
        XCTAssertTrue(created)
        return goal
    }

    private func makeGoal() throws -> HydraGoalCheckpoint {
        let task = HydraDelegation(task: "Prepare", prompt: "Read local files", id: "prepare")
        return try HydraGoalCheckpoint(id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(),
                                          objective: "Recover local work",
                                          tasks: [.init(delegation: task, provider: .codex)],
                                          limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: now)
    }

    private func write(_ next: HydraGoalCheckpoint, over previous: HydraGoalCheckpoint,
                       in store: HydraGoalStore) async throws {
        let written = try await store.compareAndWrite(next, replacing: previous)
        XCTAssertTrue(written)
    }
}
