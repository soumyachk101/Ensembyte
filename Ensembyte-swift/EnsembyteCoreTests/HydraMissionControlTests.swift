/**
 * [INPUT]: Uses synthetic goal graphs and a disposable Hydra journal.
 * [OUTPUT]: Checks Mission Control status projection, bounded paging, and orphan action selection.
 * [POS]: Verifies that dashboard labels and recovery controls follow the current durable checkpoint.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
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
    }

    private func makeGoal(taskCount: Int) throws -> HydraGoalCheckpoint {
        let tasks = try (0..<taskCount).map { index in
            try HydraGoalCheckpoint.Task(
                delegation: .init(task: "Task \(index)", prompt: "Synthetic", id: "task-\(index)",
                                  dependsOn: index == 0 ? [] : ["task-\(index - 1)"]),
                provider: .codex
            )
        }
        return try .init(id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(), objective: "Synthetic goal",
                         tasks: tasks, limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: date)
    }
}
