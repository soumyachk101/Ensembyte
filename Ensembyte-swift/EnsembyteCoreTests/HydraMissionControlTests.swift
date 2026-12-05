/**
 * [INPUT]: Uses synthetic goal graphs, isolated AppModel instances, and a disposable Hydra journal.
 * [OUTPUT]: Checks Mission Control status projection, dependency navigation, bounded paging, ownership-bound worktree reveal authorization, orphan action selection, and the visible accessibility tree.
 * [POS]: Verifies that dashboard labels, recovery controls, and worktree reveals follow the authoritative durable checkpoint and project ownership.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import ApplicationServices
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class HydraMissionControlTests: XCTestCase {
    private let date = Date(timeIntervalSinceReferenceDate: 90)

    func testMissionControlDefaultShortcutYieldsToAnExistingCustomBinding() throws {
        let shortcuts = ShortcutStore.shared
        let action = AppShortcut.openHydraMissionControl
        let existing = AppShortcut.newThread
        let savedAction = shortcuts.chord(for: action)
        let savedExisting = shortcuts.chord(for: existing)
        defer {
            shortcuts.set(savedExisting, for: existing)
            shortcuts.set(savedAction, for: action)
        }

        shortcuts.reset(action)
        shortcuts.reset(existing)
        let defaultChord = try XCTUnwrap(action.defaultChord)
        XCTAssertEqual(defaultChord.keyCode, 16)
        XCTAssertEqual(defaultChord.modifierFlags, [.command, .shift])
        XCTAssertEqual(shortcuts.chord(for: action), defaultChord)
        XCTAssertNotNil(shortcuts.refusal(for: defaultChord, replacing: existing))

        // An override stored by an older version predates the new menu command.
        shortcuts.set(defaultChord, for: existing)
        XCTAssertEqual(shortcuts.chord(for: existing), defaultChord)
        XCTAssertNil(shortcuts.chord(for: action))
    }

    func testTerminalFailureBlocksTheLongestSupportedDependencyChain() throws {
        var goal = try makeGoal(taskCount: 32)
        let attempt = UUID()
        XCTAssertTrue(goal.beginTask("task-0", attemptID: attempt, operationID: UUID(), at: date))
        XCTAssertTrue(goal.finishTask("task-0", attemptID: attempt, result: .failedBeforeProvider, at: date))

        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)
        XCTAssertEqual(snapshot.tasks.count, 32)
        XCTAssertEqual(snapshot.tasks.first?.status, .finished(.failedBeforeProvider))
        XCTAssertEqual(snapshot.tasks.last?.status, .blocked(prerequisite: "task-0"))
        XCTAssertEqual(snapshot.tasks.last?.task.specification.dependencies, ["task-30"])
        XCTAssertNil(snapshot.tasks.first?.task.attempts.last?.measurements?.tokens)
        XCTAssertNil(snapshot.tasks.first?.task.attempts.last?.measurements?.costUSD)
    }

    func testDependencyNavigationFollowsDirectEdgesThroughBranchingAndFanIn() throws {
        let goal = try makeGoal(dependencies: [[], ["task-0"], ["task-0"], ["task-2", "task-1"]])
        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)

        XCTAssertEqual(snapshot.dependencies.successors(of: "task-0").map(\.id), ["task-1", "task-2"])
        XCTAssertEqual(snapshot.dependencies.predecessors(of: "task-3").map(\.id), ["task-2", "task-1"])
        XCTAssertEqual(snapshot.dependencies.successors(of: "task-1").map(\.title), ["Task 3"])
        XCTAssertEqual(snapshot.dependencies.predecessors(of: "task-2").map(\.title), ["Task 0"])
        XCTAssertTrue(snapshot.dependencies.predecessors(of: "task-0").isEmpty)
        XCTAssertTrue(snapshot.dependencies.successors(of: "task-3").isEmpty)
    }

    func testDependencyNavigationRetainsMissingEndpointID() throws {
        let task = try HydraGoalCheckpoint.Task(
            delegation: .init(task: "Dependent task", prompt: "Synthetic", id: "task-0", dependsOn: ["missing-task"]),
            provider: .codex
        )
        let dependencies = HydraMissionControlSnapshot.DependencyIndex(tasks: [task])

        let missing = try XCTUnwrap(dependencies.predecessors(of: task.id).first)
        XCTAssertEqual(missing.id, "missing-task")
        XCTAssertNil(missing.title)
        XCTAssertEqual(dependencies.successors(of: missing.id).map(\.title), ["Dependent task"])
    }

    func testDependencySelectionDoesNotCarryOverToAnotherGoalWithReusedTaskIDs() throws {
        let original = try makeGoal(taskCount: 2)
        let replacement = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: original.leadThreadID, sourceTurnID: original.sourceTurnID,
            objective: original.objective, tasks: original.tasks, limits: original.limits, createdAt: date
        )
        let originalSnapshot = HydraMissionControlSnapshot(checkpoint: original)
        let replacementSnapshot = HydraMissionControlSnapshot(checkpoint: replacement)
        let selection = try XCTUnwrap(originalSnapshot.selection(for: "task-1"))

        XCTAssertEqual(originalSnapshot.selectedTaskID(selection), "task-1")
        XCTAssertNil(replacementSnapshot.selectedTaskID(selection))
        XCTAssertNotNil(replacementSnapshot.selection(for: "task-1"))
        XCTAssertNil(replacementSnapshot.selection(for: "missing-task"))
    }

    func testDependencySelectionSurvivesARefreshedCheckpoint() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let original = try makeGoal(taskCount: 3)
        let displayed = HydraMissionControlSnapshot(checkpoint: original)
        let selection = try XCTUnwrap(displayed.selection(for: "task-1"))
        let saved = try await store.compareAndWrite(original, replacing: nil)
        XCTAssertTrue(saved)

        var updated = original
        XCTAssertTrue(updated.pause())
        let updatedJournal = try await store.compareAndWrite(updated, replacing: original)
        XCTAssertTrue(updatedJournal)
        let loaded = try await store.load(leadThreadID: original.leadThreadID)
        let refreshed = HydraMissionControlSnapshot(checkpoint: try XCTUnwrap(loaded))

        XCTAssertGreaterThan(refreshed.checkpoint.revision, displayed.checkpoint.revision)
        XCTAssertEqual(refreshed.selectedTaskID(selection), "task-1")
        XCTAssertEqual(refreshed.dependencies.predecessors(of: "task-1").map(\.id), ["task-0"])
        XCTAssertEqual(refreshed.dependencies.successors(of: "task-1").map(\.id), ["task-2"])
    }

    func testDependencyNavigationIndexesTheDensestSupportedGoal() throws {
        let ids = (0..<32).map { "task-\($0)" }
        let goal = try makeGoal(dependencies: ids.indices.map { Array(ids.prefix($0)) })
        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)

        for (index, id) in ids.enumerated() {
            XCTAssertEqual(snapshot.dependencies.predecessors(of: id).map(\.id), Array(ids.prefix(index)))
            XCTAssertEqual(snapshot.dependencies.successors(of: id).map(\.id), Array(ids.dropFirst(index + 1)))
            XCTAssertEqual(snapshot.selectedTaskID(snapshot.selection(for: id)), id)
        }
    }

    func testInterruptedJournalRetainsIdentityAndDisablesDispatchActionsAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydraGoalStore(root: root)
        let original = try makeGoal(taskCount: 2)
        let head = UUID()
        let attempt = UUID()
        var interrupted = original
        XCTAssertTrue(interrupted.beginTask("task-0", attemptID: attempt, operationID: UUID(),
                                            binding: .init(headID: head, worktreePath: "/fixtures/head"), at: date))
        let reserved = try await store.compareAndWrite(original, replacing: nil)
        XCTAssertTrue(reserved)
        let dispatched = try await store.compareAndWrite(interrupted, replacing: original)
        XCTAssertTrue(dispatched)

        let journal = HydraRuntimeGoalJournal(leadThreadID: original.leadThreadID, store: store)
        let recovered = await journal.load()
        XCTAssertTrue(recovered)
        let checkpoint = try XCTUnwrap(journal.snapshot)
        var snapshot = HydraMissionControlSnapshot(checkpoint: checkpoint)
        XCTAssertEqual(snapshot.tasks.first?.status, .recoveryRequired(.dispatch))
        XCTAssertEqual(snapshot.tasks.first?.task.attempts.last?.binding.headID, head)
        XCTAssertEqual(snapshot.tasks.first?.task.attempts.last?.binding.worktreePath, "/fixtures/head")
        XCTAssertFalse(snapshot.canResume)
        XCTAssertFalse(snapshot.canRetry)
        XCTAssertTrue(snapshot.canCancel)

        let cancelled = await journal.update(goalID: original.id) { $0.cancel(at: .now) }
        XCTAssertTrue(cancelled)
        snapshot = HydraMissionControlSnapshot(checkpoint: try XCTUnwrap(journal.snapshot))
        XCTAssertFalse(snapshot.canCancel)
        XCTAssertFalse(snapshot.canResume)
        XCTAssertEqual(snapshot.tasks.last?.status, .finished(.interrupted(.cancelled)))
        XCTAssertEqual(snapshot.tasks.first?.status, .recoveryRequired(.dispatch))
    }

    func testStaleDashboardCannotCancelOrPauseTheCurrentGoal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydraGoalStore(root: root)
        let goal = try makeGoal(taskCount: 2)
        let saved = try await store.compareAndWrite(goal, replacing: nil)
        XCTAssertTrue(saved)
        let app = AppModel(hydraGoalStore: store)
        let runtime = app.runtime(for: goal.leadThreadID)
        let loaded = await runtime.loadHydraGoal()
        XCTAssertTrue(loaded)
        let original = try XCTUnwrap(runtime.persistedHydraGoal)
        let obsolete = UUID()

        let cancelled = await runtime.cancelHydraGoal(expectedGoalID: obsolete)
        let paused = await runtime.pauseHydraGoal(expectedGoalID: obsolete)
        let resumed = await runtime.resumeHydraGoal(expectedGoalID: obsolete)
        XCTAssertFalse(cancelled)
        XCTAssertFalse(paused)
        XCTAssertFalse(resumed)
        XCTAssertEqual(runtime.persistedHydraGoal, original)

        let accepted = await runtime.cancelHydraGoal(expectedGoalID: goal.id)
        XCTAssertTrue(accepted)
        XCTAssertTrue(runtime.persistedHydraGoal?.isCancelled == true)
    }

    func testMatchingOrphanCheckpointRoutesThroughAppModel() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let store = HydraGoalStore(root: workspace.directory)
        let original = try makeGoal(taskCount: 2)
        let saved = try await store.compareAndWrite(original, replacing: nil)
        XCTAssertTrue(saved)
        var paused = original
        XCTAssertTrue(paused.pause())
        let savedPause = try await store.compareAndWrite(paused, replacing: original)
        XCTAssertTrue(savedPause)

        let model = AppModel(hydraGoalStore: store)
        _ = await model.reconcileHydraStartup()
        let current = try XCTUnwrap(model.orphanHydraRecoveries.first?.checkpoint)
        let displayed = try await store.load(leadThreadID: original.leadThreadID)
        let snapshot = HydraMissionControlSnapshot(checkpoint: try XCTUnwrap(displayed))
        let actionable = try XCTUnwrap(snapshot.orphanRecoveryCheckpoint(
            lead: model.thread(original.leadThreadID), current: current
        ))
        XCTAssertEqual(actionable, current)

        let cancelled = await model.cancelOrphanHydraGoal(actionable)
        XCTAssertTrue(cancelled)
        let updated = try XCTUnwrap(model.orphanHydraRecoveries.first?.checkpoint)
        XCTAssertTrue(updated.isCancelled)
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: nil, current: updated))
        XCTAssertNil(model.existingRuntime(for: original.leadThreadID))
    }

    func testArchivedOrReplacementLeadSuppressesOrphanActions() throws {
        let goal = try makeGoal(taskCount: 1)
        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)
        var lead = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        lead.id = goal.leadThreadID
        lead.isArchived = true
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: lead, current: goal))
        lead.isArchived = false
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: lead, current: goal))

        lead.parentThreadID = UUID()
        XCTAssertEqual(snapshot.orphanRecoveryCheckpoint(lead: lead, current: goal), goal)
        lead.isArchived = true
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: lead, current: goal))
    }

    func testStaleAndDiskOnlyCheckpointsOfferNoOrphanControls() throws {
        let displayed = try makeGoal(taskCount: 1)
        let snapshot = HydraMissionControlSnapshot(checkpoint: displayed)
        var newer = displayed
        XCTAssertTrue(newer.pause())
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: nil, current: newer))

        let replacement = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: displayed.leadThreadID, sourceTurnID: displayed.sourceTurnID,
            objective: displayed.objective, tasks: displayed.tasks, limits: displayed.limits, createdAt: date
        )
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: nil, current: replacement))
        XCTAssertNil(snapshot.orphanRecoveryCheckpoint(lead: nil, current: nil))
    }

    func testJournalPagingKeepsEveryLeadReachableAndPrefersCurrentChat() {
        let ids = (0..<51).map { _ in UUID() }
        let ordered = HydraMissionControlSnapshot.prioritizedLeadIDs(ids, current: ids.last)
        XCTAssertEqual(ordered.first, ids.last)
        XCTAssertEqual(Set(ordered), Set(ids))
        XCTAssertEqual(HydraMissionControlSnapshot.page(ordered, index: 0).count, 20)
        XCTAssertEqual(HydraMissionControlSnapshot.page(ordered, index: 2).count, 11)
        XCTAssertTrue(HydraMissionControlSnapshot.page(ordered, index: .max).isEmpty)
        XCTAssertEqual(HydraMissionControlSnapshot.pageCount(for: 0), 1)
        XCTAssertEqual(HydraMissionControlSnapshot.pageCount(for: 20), 1)
        XCTAssertEqual(HydraMissionControlSnapshot.pageCount(for: 21), 2)
        XCTAssertTrue(HydraMissionControlSnapshot.page(Array(ids.prefix(20)), index: 1).isEmpty)
    }

    func testSnapshotSummaryCountsActualTaskStatesWithoutFabricatedMetrics() throws {
        var goal = try makeGoal(dependencies: [[], ["task-0"], ["task-0"], [], []])
        let attempt0 = UUID()
        let attempt3 = UUID()
        let attempt4 = UUID()
        XCTAssertTrue(goal.beginTask("task-0", attemptID: attempt0, operationID: UUID(), at: date))
        XCTAssertTrue(goal.finishTask("task-0", attemptID: attempt0, result: .failed, at: date))
        XCTAssertTrue(goal.beginTask("task-3", attemptID: attempt3, operationID: UUID(), at: date))
        XCTAssertTrue(goal.advanceTask("task-3", attemptID: attempt3, to: .provider, operationID: UUID(), at: date))
        XCTAssertTrue(goal.advanceTask("task-3", attemptID: attempt3, to: .landing, operationID: UUID(), at: date))
        XCTAssertTrue(goal.finishTask("task-3", attemptID: attempt3, result: .succeeded(.verifiedNoChanges), at: date))
        XCTAssertTrue(goal.beginTask("task-4", attemptID: attempt4, operationID: UUID(), at: date))

        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)
        XCTAssertEqual(snapshot.summary.total, 5)
        XCTAssertEqual(snapshot.summary.completed, 1)
        XCTAssertEqual(snapshot.summary.failed, 1)
        XCTAssertEqual(snapshot.summary.blocked, 2)
        XCTAssertEqual(snapshot.summary.active, 1)
        XCTAssertEqual(snapshot.summary.recoveryRequired, 0)
        XCTAssertEqual(snapshot.summary.pending, 0)
        XCTAssertTrue(snapshot.summary.summaryLine.contains("1 completed"))
        XCTAssertTrue(snapshot.summary.summaryLine.contains("1 active"))
        XCTAssertTrue(snapshot.summary.summaryLine.contains("2 blocked"))
        XCTAssertTrue(snapshot.summary.summaryLine.contains("1 failed"))
        XCTAssertTrue(snapshot.summary.summaryLine.contains("of 5 tasks"))
    }

    func testAdjacentTaskTraversal() throws {
        let goal = try makeGoal(taskCount: 3)
        let snapshot = HydraMissionControlSnapshot(checkpoint: goal)
        XCTAssertEqual(HydraMissionControlSnapshot.adjacentTaskID(from: nil, in: snapshot.tasks, step: 1), "task-0")
        XCTAssertEqual(HydraMissionControlSnapshot.adjacentTaskID(from: nil, in: snapshot.tasks, step: -1), "task-2")
        XCTAssertEqual(HydraMissionControlSnapshot.adjacentTaskID(from: "task-0", in: snapshot.tasks, step: -1), "task-0")
        XCTAssertEqual(HydraMissionControlSnapshot.adjacentTaskID(from: "task-0", in: snapshot.tasks, step: 1), "task-1")
        XCTAssertEqual(HydraMissionControlSnapshot.adjacentTaskID(from: "task-2", in: snapshot.tasks, step: 1), "task-2")
        XCTAssertNil(HydraMissionControlSnapshot.adjacentTaskID(from: nil, in: [], step: 1))
    }

    func testWorktreeAuthorizationRequiresTrustedProjectGoalTaskAndWorktreeIdentity() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        let authorized = fixture.model.authorizedHydraWorktreeURL(
            for: fixture.checkpoint,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            authoritativeCheckpoint: fixture.checkpoint,
            worktreesDirectory: fixture.worktreesDirectory
        )
        XCTAssertEqual(
            authorized?.standardizedFileURL.path,
            fixture.worktreeDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        )

        var revealed: [URL] = []
        let didReveal = await fixture.model.revealAuthorizedHydraWorktree(
            for: fixture.checkpoint,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { url in
            revealed.append(url)
        }
        XCTAssertTrue(didReveal)
        XCTAssertEqual(revealed.map(\.standardizedFileURL.path), [fixture.worktreeDirectory.resolvingSymlinksInPath().standardizedFileURL.path])

        // Orphaned lead (lead thread removed from library) still authorizes when owning project remains trusted.
        fixture.model.delete(fixture.checkpoint.leadThreadID)
        XCTAssertNil(fixture.model.thread(fixture.checkpoint.leadThreadID))
        XCTAssertNotNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: fixture.checkpoint,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
    }

    func testWorktreeAuthorizationRejectsRemovedOrMissingProjectsWhilePreservingInspection() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        // Read-only inspection retains the checkpoint's recorded path even after project removal.
        let snapshot = HydraMissionControlSnapshot(checkpoint: fixture.checkpoint)
        XCTAssertEqual(snapshot.tasks.first?.task.attempts.last?.binding.worktreePath, fixture.worktreeDirectory.path)

        fixture.model.removeProject(fixture.project)
        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: fixture.checkpoint,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )

        var revealed: [URL] = []
        let didReveal = await fixture.model.revealAuthorizedHydraWorktree(
            for: fixture.checkpoint,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { url in
            revealed.append(url)
        }
        XCTAssertFalse(didReveal)
        XCTAssertTrue(revealed.isEmpty)

        // Missing project directory on disk is also rejected.
        let missingProjectDir = fixture.workspace.directory.appending(path: "missing-project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: missingProjectDir, withIntermediateDirectories: false)
        let restoredProject = fixture.model.addProject(at: missingProjectDir)
        let attemptID = UUID()
        let headID = UUID()
        let worktree = fixture.worktreesDirectory.appending(path: "hydra-\(headID.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: false)
        let missingProjectGoal = try await persistBeganGoal(
            in: fixture.store,
            attemptID: attemptID,
            binding: .init(headID: headID, projectID: restoredProject.id, worktreePath: worktree.path)
        )
        try FileManager.default.removeItem(at: missingProjectDir)

        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: missingProjectGoal,
                taskID: "task-0",
                attemptID: attemptID,
                authoritativeCheckpoint: missingProjectGoal,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
    }

    func testWorktreeAuthorizationRejectsUnrelatedReadableDirectoriesAndWrongIdentity() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        let unrelatedDir = fixture.workspace.directory.appending(path: "unrelated-readable", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: false)
        let wrongHeadDir = fixture.worktreesDirectory.appending(path: "hydra-\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: wrongHeadDir, withIntermediateDirectories: false)
        let subdir = fixture.worktreeDirectory.appending(path: "subdir", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)

        for candidatePath in [unrelatedDir.path, fixture.projectDirectory.path, wrongHeadDir.path, subdir.path, "/tmp"] {
            let attemptID = UUID()
            let headID = UUID()
            let tampered = try await persistBeganGoal(
                in: fixture.store,
                attemptID: attemptID,
                binding: .init(headID: headID, projectID: fixture.project.id, worktreePath: candidatePath)
            )

            XCTAssertNil(
                fixture.model.authorizedHydraWorktreeURL(
                    for: tampered,
                    taskID: "task-0",
                    attemptID: attemptID,
                    authoritativeCheckpoint: tampered,
                    worktreesDirectory: fixture.worktreesDirectory
                ),
                "Unrelated path \(candidatePath) must never be authorized"
            )
            let didReveal = await fixture.model.revealAuthorizedHydraWorktree(
                for: tampered,
                taskID: "task-0",
                attemptID: attemptID,
                worktreesDirectory: fixture.worktreesDirectory
            ) { _ in
                XCTFail("Finder reveal must not run for unrelated path \(candidatePath)")
            }
            XCTAssertFalse(didReveal)
        }

        // Tampered landingDestination outside the owning project is also rejected.
        let landingAttemptID = UUID()
        let landingHeadID = UUID()
        let ownedWorktree = fixture.worktreesDirectory.appending(path: "hydra-\(landingHeadID.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: ownedWorktree, withIntermediateDirectories: false)
        let tamperedLanding = try await persistBeganGoal(
            in: fixture.store,
            attemptID: landingAttemptID,
            binding: .init(headID: landingHeadID, projectID: fixture.project.id, worktreePath: ownedWorktree.path,
                           landingDestination: unrelatedDir.path)
        )
        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: tamperedLanding,
                taskID: "task-0",
                attemptID: landingAttemptID,
                authoritativeCheckpoint: tamperedLanding,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
    }

    func testWorktreeAuthorizationRejectsStaleAndUnpersistedCheckpointsBeforeReveal() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        // Unpersisted checkpoint (no journal in store) cannot authorize.
        var unpersisted = try makeGoal(taskCount: 1)
        let unpersistedAttempt = UUID()
        let unpersistedHead = UUID()
        let unpersistedDir = fixture.worktreesDirectory.appending(path: "hydra-\(unpersistedHead.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: unpersistedDir, withIntermediateDirectories: false)
        XCTAssertTrue(unpersisted.beginTask(
            "task-0", attemptID: unpersistedAttempt, operationID: UUID(),
            binding: .init(headID: unpersistedHead, projectID: fixture.project.id, worktreePath: unpersistedDir.path),
            at: date
        ))
        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: unpersisted,
                taskID: "task-0",
                attemptID: unpersistedAttempt,
                authoritativeCheckpoint: nil,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
        let unpersistedRevealed = await fixture.model.revealAuthorizedHydraWorktree(
            for: unpersisted,
            taskID: "task-0",
            attemptID: unpersistedAttempt,
            worktreesDirectory: fixture.worktreesDirectory
        ) { _ in
            XCTFail("Unpersisted checkpoint must not reveal")
        }
        XCTAssertFalse(unpersistedRevealed)

        // Advance the persisted checkpoint on disk after render; stale snapshot must fail pre-reveal revalidation.
        var newer = fixture.checkpoint
        XCTAssertTrue(newer.pause())
        let wroteNewer = try await fixture.store.compareAndWrite(newer, replacing: fixture.checkpoint)
        XCTAssertTrue(wroteNewer)

        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: newer,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
        let staleRevealed = await fixture.model.revealAuthorizedHydraWorktree(
            for: fixture.checkpoint,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { _ in
            XCTFail("Stale checkpoint must not reveal")
        }
        XCTAssertFalse(staleRevealed)

        // Newer checkpoint itself remains valid and reveals.
        var revealed: [URL] = []
        let newerRevealed = await fixture.model.revealAuthorizedHydraWorktree(
            for: newer,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { revealed.append($0) }
        XCTAssertTrue(newerRevealed)
        XCTAssertEqual(revealed.count, 1)

        // Removing the owning project after render also blocks pre-reveal revalidation.
        fixture.model.removeProject(fixture.project)
        let afterRemoval = await fixture.model.revealAuthorizedHydraWorktree(
            for: newer,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { _ in
            XCTFail("Removed project must block pre-reveal revalidation")
        }
        XCTAssertFalse(afterRemoval)
    }

    func testWorktreeAuthorizationRejectsSymlinkAndCanonicalEscapes() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        let outsideTarget = fixture.workspace.directory.appending(path: "outside-secret", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: outsideTarget, withIntermediateDirectories: false)

        // 1. Symlinked worktree directory inside worktreesDirectory pointing outside.
        let symlinkAttempt = UUID()
        let symlinkHead = UUID()
        let symlinkWorktree = fixture.worktreesDirectory.appending(path: "hydra-\(symlinkHead.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: symlinkWorktree, withDestinationURL: outsideTarget)
        let symlinkGoal = try await persistBeganGoal(
            in: fixture.store,
            attemptID: symlinkAttempt,
            binding: .init(headID: symlinkHead, projectID: fixture.project.id, worktreePath: symlinkWorktree.path)
        )
        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: symlinkGoal,
                taskID: "task-0",
                attemptID: symlinkAttempt,
                authoritativeCheckpoint: symlinkGoal,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )

        // 2. Checkpoint path routed through a symlinked parent directory or '..' traversal.
        let aliasParent = fixture.workspace.directory.appending(path: "alias-worktrees", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: aliasParent, withDestinationURL: fixture.worktreesDirectory)
        let aliasedPath = aliasParent.appending(path: "hydra-\(fixture.headID.uuidString.lowercased())").path
        let traversalPath = fixture.worktreesDirectory.path + "/hydra-\(fixture.headID.uuidString.lowercased())/../hydra-\(fixture.headID.uuidString.lowercased())"

        for escapedPath in [aliasedPath, traversalPath] {
            let attemptID = UUID()
            let escapedGoal = try await persistBeganGoal(
                in: fixture.store,
                attemptID: attemptID,
                binding: .init(headID: fixture.headID, projectID: fixture.project.id, worktreePath: escapedPath)
            )
            XCTAssertNil(
                fixture.model.authorizedHydraWorktreeURL(
                    for: escapedGoal,
                    taskID: "task-0",
                    attemptID: attemptID,
                    authoritativeCheckpoint: escapedGoal,
                    worktreesDirectory: fixture.worktreesDirectory
                ),
                "Escaped path \(escapedPath) must be rejected"
            )
        }

        // 3. Symlinked worktreesDirectory root itself is rejected.
        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: fixture.checkpoint,
                worktreesDirectory: aliasParent
            )
        )

        // 4. Pre-reveal TOCTOU swap: valid directory replaced by a symlink before Finder reveal.
        XCTAssertNotNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: fixture.checkpoint,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )
        try FileManager.default.removeItem(at: fixture.worktreeDirectory)
        try FileManager.default.createSymbolicLink(at: fixture.worktreeDirectory, withDestinationURL: outsideTarget)

        let didRevealAfterSwap = await fixture.model.revealAuthorizedHydraWorktree(
            for: fixture.checkpoint,
            taskID: "task-0",
            attemptID: fixture.attemptID,
            worktreesDirectory: fixture.worktreesDirectory
        ) { _ in
            XCTFail("TOCTOU symlink swap must block Finder reveal")
        }
        XCTAssertFalse(didRevealAfterSwap)
    }

    func testWorktreeAuthorizationRejectsMismatchedHeadThreadAndCannotBypassWithoutAuthority() async throws {
        let fixture = try await makeWorktreeFixture()
        defer { fixture.workspace.cleanUp() }

        // A tampered head thread pointing to another project or lead is rejected.
        var mismatchedHead = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        mismatchedHead.id = fixture.headID
        mismatchedHead.parentThreadID = fixture.checkpoint.leadThreadID
        var info = HydraHeadInfo(index: 0, task: "Task 0", kind: .ensembyte, origin: .delegated)
        info.batchID = fixture.checkpoint.id
        info.graphTaskID = "task-0"
        mismatchedHead.hydra = info
        fixture.model.insertThread(mismatchedHead)

        XCTAssertNil(
            fixture.model.authorizedHydraWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: fixture.attemptID,
                authoritativeCheckpoint: fixture.checkpoint,
                worktreesDirectory: fixture.worktreesDirectory
            )
        )

        // Direct snapshot validation rejects nil/empty/wrong attempt/missing project.
        XCTAssertNil(
            HydraMissionControlSnapshot.validatedWorktreeURL(
                for: fixture.checkpoint,
                taskID: "task-0",
                attemptID: UUID(),
                authority: .init(
                    authoritativeCheckpoint: fixture.checkpoint,
                    projects: fixture.model.projects,
                    threads: [],
                    worktreesDirectory: fixture.worktreesDirectory
                )
            )
        )
    }

    func testVisibleMissionControlOpensAndClosesWithEscape() async throws {
        try await runVisibleMissionControl(inspectAccessibility: false)
    }

    func testVisibleMissionControlExposesTaskAccessibility() async throws {
        try await runVisibleMissionControl(inspectAccessibility: true)
    }

    private func runVisibleMissionControl(inspectAccessibility: Bool) async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_MISSION_CONTROL"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        if inspectAccessibility {
            try XCTSkipUnless(AXIsProcessTrusted(), "macOS has not authorized accessibility inspection from this test host.")
        }
        let manager = WindowManager.shared
        let model = manager.model
        let original = try makeGoal(taskCount: 2)
        let saved = try await model.hydraGoalStore.compareAndWrite(original, replacing: nil)
        XCTAssertTrue(saved)

        NSApp.setActivationPolicy(.regular)
        let window = manager.makeBenchmarkWindow()
        manager.presentBenchmarkWindow(window)
        defer {
            model.isHydraMissionControlPresented = false
            window.orderOut(nil)
        }
        model.isHydraMissionControlPresented = true

        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        var labels: [String] = []
        repeat {
            try await Task.sleep(for: .milliseconds(40))
            if inspectAccessibility, let sheet = window.attachedSheet {
                var roots: [NSObject] = [sheet]
                if let view = sheet.contentView { roots.append(view) }
                labels = Self.accessibilityLabels(in: roots)
            }
        } while (window.attachedSheet == nil || (inspectAccessibility && !labels.contains(where: { $0.contains(original.objective) })))
            && clock.now < deadline

        let sheet = try XCTUnwrap(window.attachedSheet, "The real RootView did not present its Mission Control sheet.")
        let diagnostics = "key=\(sheet.isKeyWindow) visible=\(sheet.isVisible) labels=\(labels)"
        XCTAssertTrue(sheet.isVisible, diagnostics)
        if inspectAccessibility {
            XCTAssertTrue(labels.contains(where: { $0.contains("Lead chat") }), diagnostics)
            XCTAssertTrue(labels.contains(where: { $0.contains(original.objective) }), diagnostics)
            XCTAssertTrue(labels.contains(where: { $0.contains("Refresh goals") }), diagnostics)
            XCTAssertTrue(labels.contains(where: { $0.contains("Task 0") }), diagnostics)
        }
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        NSApp.sendEvent(escape)
        let dismissalDeadline = clock.now + .seconds(1)
        while model.isHydraMissionControlPresented && clock.now < dismissalDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isHydraMissionControlPresented, "Escape did not activate the sheet's Done button.")
    }

    private static func accessibilityLabels(in roots: [NSObject]) -> [String] {
        let children = NSSelectorFromString("accessibilityChildren")
        let label = NSSelectorFromString("accessibilityLabel")
        let value = NSSelectorFromString("accessibilityValue")
        var pending = roots
        var visited: Set<ObjectIdentifier> = []
        var labels: [String] = []
        while let node = pending.popLast(), visited.count < 512 {
            guard visited.insert(ObjectIdentifier(node)).inserted else { continue }
            for selector in [label, value] where node.responds(to: selector) {
                if let text = node.perform(selector)?.takeUnretainedValue() as? String { labels.append(text) }
            }
            if node.responds(to: children), let nodes = node.perform(children)?.takeUnretainedValue() as? [NSObject] {
                pending.append(contentsOf: nodes.reversed())
            }
        }
        return labels
    }

    private struct WorktreeFixture {
        let workspace: TemporaryTestWorkspace
        let store: HydraGoalStore
        let model: AppModel
        let project: Project
        let projectDirectory: URL
        let worktreesDirectory: URL
        let worktreeDirectory: URL
        let checkpoint: HydraGoalCheckpoint
        let attemptID: UUID
        let headID: UUID
    }

    private func makeIsolatedModel(store: HydraGoalStore) -> AppModel {
        let suite = "HydraMissionControlTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppModel(hydraGoalStore: store, settings: AppSettings(defaults: defaults))
    }

    private func makeWorktreeFixture() async throws -> WorktreeFixture {
        let workspace = try TemporaryTestWorkspace()
        let projectDirectory = workspace.directory.appending(path: "project", directoryHint: .isDirectory)
        let worktreesDirectory = workspace.directory.appending(path: "worktrees", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: worktreesDirectory, withIntermediateDirectories: false)

        let store = HydraGoalStore(root: workspace.directory.appending(path: "store", directoryHint: .isDirectory))
        let model = makeIsolatedModel(store: store)
        let project = model.addProject(at: projectDirectory)

        let lead = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(lead)

        let headID = UUID()
        let attemptID = UUID()
        let worktreeDirectory = worktreesDirectory.appending(path: "hydra-\(headID.uuidString.lowercased())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: worktreeDirectory, withIntermediateDirectories: false)

        let landing = projectDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let checkpoint = try await persistBeganGoal(
            in: store,
            leadThreadID: lead.id,
            attemptID: attemptID,
            binding: .init(headID: headID, projectID: project.id, worktreePath: worktreeDirectory.path, landingDestination: landing)
        )

        return WorktreeFixture(
            workspace: workspace,
            store: store,
            model: model,
            project: project,
            projectDirectory: projectDirectory,
            worktreesDirectory: worktreesDirectory,
            worktreeDirectory: worktreeDirectory,
            checkpoint: checkpoint,
            attemptID: attemptID,
            headID: headID
        )
    }

    private func persistBeganGoal(
        in store: HydraGoalStore,
        leadThreadID: UUID = UUID(),
        attemptID: UUID = UUID(),
        binding: HydraGoalCheckpoint.AttemptBinding
    ) async throws -> HydraGoalCheckpoint {
        let task = try HydraGoalCheckpoint.Task(
            delegation: .init(task: "Task 0", prompt: "Synthetic", id: "task-0"),
            provider: .codex
        )
        let initial = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: leadThreadID, sourceTurnID: UUID(), objective: "Synthetic goal",
            tasks: [task], limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: date
        )
        let wroteInitial = try await store.compareAndWrite(initial, replacing: nil)
        XCTAssertTrue(wroteInitial)
        var updated = initial
        XCTAssertTrue(updated.beginTask("task-0", attemptID: attemptID, operationID: UUID(), binding: binding, at: date))
        let wroteUpdated = try await store.compareAndWrite(updated, replacing: initial)
        XCTAssertTrue(wroteUpdated)
        return updated
    }

    private func makeGoal(taskCount: Int) throws -> HydraGoalCheckpoint {
        try makeGoal(dependencies: (0..<taskCount).map { $0 == 0 ? [] : ["task-\($0 - 1)"] })
    }

    private func makeGoal(dependencies: [[String]]) throws -> HydraGoalCheckpoint {
        let tasks = try dependencies.enumerated().map { index, predecessors in
            try HydraGoalCheckpoint.Task(
                delegation: .init(task: "Task \(index)", prompt: "Synthetic", id: "task-\(index)",
                                  dependsOn: predecessors),
                provider: .codex
            )
        }
        return try .init(id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(), objective: "Synthetic goal",
                         tasks: tasks, limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: date)
    }
}
