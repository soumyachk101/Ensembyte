/**
 * [INPUT]: Uses the runtime journal, a temporary goal store, and synthetic operations.
 * [OUTPUT]: Provides XCTest coverage for durable claims and restart behavior.
 * [POS]: Tests the journal admission boundary used before Hydra side effects.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class HydraRuntimeGoalTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 65)

    func testDisablingAutoMergeImmediatelyRevokesRegisteredLaunches() throws {
        let suite = "Ensembyte.HydraPublicationSettings." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let first = HydraPublicationLaunchGate()
        let second = HydraPublicationLaunchGate()
        XCTAssertFalse(settings.registerHydraPublication(first))

        settings.hydraAutoMerge = true
        XCTAssertTrue(settings.registerHydraPublication(first))
        XCTAssertTrue(settings.registerHydraPublication(second))
        settings.hydraAutoMerge = false

        XCTAssertThrowsError(try first.launch { XCTFail("The opted-out effect must not launch.") })
        XCTAssertThrowsError(try second.launch { XCTFail("The opted-out effect must not launch.") })
        XCTAssertFalse(first.hasLaunched)
        XCTAssertFalse(second.hasLaunched)
        XCTAssertFalse(AppSettings(defaults: defaults).hydraAutoMerge)

        settings.hydraAutoMerge = true
        XCTAssertThrowsError(try first.launch { XCTFail("Opting in again cannot reauthorize a revoked operation.") })
        let fresh = HydraPublicationLaunchGate()
        XCTAssertTrue(settings.registerHydraPublication(fresh))
        XCTAssertNoThrow(try fresh.launch {})
        XCTAssertTrue(fresh.hasLaunched)
    }

    func testJournalStoresDispatchBeforeReportingOwnership() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let goal = try makeGoal()
        let store = HydraGoalStore(root: workspace.directory)
        let journal = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let admitted = await journal.admit(goal)
        XCTAssertTrue(admitted)
        XCTAssertFalse(journal.retainsEffectOwnership)
        let attempt = UUID()
        let operation = UUID()
        let headID = UUID()
        let claimed = await journal.update(goalID: goal.id) {
            $0.beginTask("prepare", attemptID: attempt, operationID: operation, binding: .init(headID: headID), at: self.now)
        }
        XCTAssertTrue(claimed)
        XCTAssertTrue(journal.retainsEffectOwnership)
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, journal.snapshot)
        XCTAssertEqual(saved?.tasks.first?.attempts.first?.currentOperation?.id, operation)
        XCTAssertEqual(saved?.tasks.first?.attempts.first?.binding.headID, headID)
        XCTAssertEqual(saved?.revision, 1)
    }

    func testSecondRuntimeCannotOverwriteAClaimFromAStaleRevision() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let goal = try makeGoal()
        let store = HydraGoalStore(root: workspace.directory)
        let journal = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let admitted = await journal.admit(goal)
        XCTAssertTrue(admitted)
        var newer = goal
        XCTAssertTrue(newer.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: now))
        let injected = try await store.compareAndWrite(newer, replacing: goal)
        XCTAssertTrue(injected)
        let claimed = await journal.update(goalID: goal.id) {
            $0.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: self.now)
        }
        XCTAssertFalse(claimed)
        XCTAssertNotNil(journal.failure)
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, newer)
    }

    func testStartupCommitsRecoveryBeforeMakingCheckpointAvailable() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        var goal = try makeGoal()
        let store = HydraGoalStore(root: workspace.directory)
        let admitted = try await store.compareAndWrite(goal, replacing: nil)
        XCTAssertTrue(admitted)
        let original = goal
        let attempt = UUID()
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        let claimed = try await store.compareAndWrite(goal, replacing: original)
        XCTAssertTrue(claimed)

        let journal = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let loaded = await journal.load()
        XCTAssertTrue(loaded)
        XCTAssertEqual(journal.snapshot?.tasks.first?.state, .recoveryRequired(.dispatch))
        XCTAssertEqual(journal.snapshot?.eligibleTaskIDs, [])
        XCTAssertTrue(journal.retainsEffectOwnership)
        let saved = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(saved, journal.snapshot)
        let resolved = await journal.update(goalID: goal.id) {
            $0.abandonInterruptedTask("prepare", attemptID: attempt, at: self.now)
        }
        XCTAssertTrue(resolved)
        XCTAssertFalse(journal.retainsEffectOwnership)
    }

    func testAnotherRuntimeCannotReconcileALiveOwnedCheckpoint() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let goal = try makeGoal()
        let store = HydraGoalStore(root: workspace.directory)
        var first: HydraRuntimeGoalJournal? = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let admitted = await first?.admit(goal)
        XCTAssertEqual(admitted, true)
        let claimed = await first?.update(goalID: goal.id) {
            $0.beginTask("prepare", attemptID: UUID(), operationID: UUID(), at: self.now)
        }
        XCTAssertEqual(claimed, true)
        let other = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)

        let loadedWhileOwned = await other.load()
        XCTAssertFalse(loadedWhileOwned)
        let unchanged = try await store.load(leadThreadID: goal.leadThreadID)
        XCTAssertEqual(unchanged?.tasks.first?.state, .active)

        first = nil
        let recovered = await other.load()
        XCTAssertTrue(recovered)
        XCTAssertEqual(other.snapshot?.tasks.first?.state, .recoveryRequired(.dispatch))
    }

    func testNewGoalCannotReplacePausedCompletedPublicationCheckpoint() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        var goal = try makeGoal()
        let store = HydraGoalStore(root: workspace.directory)
        let written = try await store.compareAndWrite(goal, replacing: nil)
        XCTAssertTrue(written)
        let attempt = UUID()
        var previous = goal
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        let claimed = try await store.compareAndWrite(goal, replacing: previous)
        XCTAssertTrue(claimed)
        for stage in [HydraGoalCheckpoint.Operation.Kind.provider, .landing] {
            previous = goal
            XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: stage, operationID: UUID(), at: now))
            let advanced = try await store.compareAndWrite(goal, replacing: previous)
            XCTAssertTrue(advanced)
        }
        previous = goal
        XCTAssertTrue(goal.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        let finished = try await store.compareAndWrite(goal, replacing: previous)
        XCTAssertTrue(finished)
        let journal = HydraRuntimeGoalJournal(leadThreadID: goal.leadThreadID, store: store)
        let loaded = await journal.load()
        XCTAssertTrue(loaded)
        XCTAssertEqual(journal.snapshot?.isPaused, true)
        let replacement = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: goal.leadThreadID, sourceTurnID: UUID(), objective: goal.objective,
            tasks: try makeGoal().tasks, limits: goal.limits, createdAt: now
        )
        let admitted = await journal.admit(replacement)
        XCTAssertFalse(admitted)
        XCTAssertEqual(journal.snapshot?.id, goal.id)
    }

    func testGraphRecoveryRequiresManualChoiceForQueuedAndLimitSends() {
        XCTAssertFalse(HydraGraphHeadLifecycle.allowsAutomaticContinuation(isGraphHead: true))
        XCTAssertTrue(HydraGraphHeadLifecycle.allowsAutomaticContinuation(isGraphHead: false))
        var lifecycle = HydraGraphHeadLifecycle()
        lifecycle.recordProviderLimit()
        XCTAssertEqual(lifecycle.stopReason, .providerLimit)
        XCTAssertEqual(lifecycle.workOutcome(reportStatus: .completed), .interrupted)
        lifecycle.settle()
        XCTAssertNil(lifecycle.stopReason)
    }

    func testExplicitGraphFollowUpDoesNotDrainEarlierQueuedPrompts() {
        var policy = HydraGraphFollowUpPolicy()
        let old = FollowUpPrompt(text: "Previously queued", attachments: [])
        let new = FollowUpPrompt(text: "Queued after explicit send", attachments: [])
        XCTAssertNil(policy.nextIndex(in: [old]))
        policy.allowAfterExplicitSend(holding: [old])
        XCTAssertEqual(policy.nextIndex(in: [old, new]), 1)
        var first = old
        var second = new
        first.bundleID = UUID()
        second.bundleID = first.bundleID
        XCTAssertNil(policy.nextIndex(in: [first, second]))
    }

    func testSchedulerRebuildExcludesDispatchUntilItFinishes() {
        var ownership = HydraGraphDispatchOwnership()
        XCTAssertTrue(ownership.claim(.rebuild))
        XCTAssertFalse(ownership.claim(.dispatch))
        ownership.release(.dispatch)
        XCTAssertFalse(ownership.claim(.dispatch))
        ownership.release(.rebuild)
        XCTAssertTrue(ownership.claim(.dispatch))
        XCTAssertFalse(ownership.claim(.rebuild))
    }

    func testReleasedUnclaimedReservationCanBeRetriedWithoutReusingAttemptID() throws {
        let goal = try makeGoal()
        var scheduler = try goal.makeScheduler()
        let first = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertTrue(scheduler.releaseReservation(first.attemptID))
        let second = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(first.task.id, second.task.id)
        XCTAssertNotEqual(first.attemptID, second.attemptID)
        XCTAssertFalse(scheduler.releaseReservation(first.attemptID))
        XCTAssertTrue(scheduler.markStarted(second.attemptID))
        XCTAssertFalse(scheduler.releaseReservation(second.attemptID))
    }

    func testRemoteUncertaintyCanBeRecordedBeforeRestart() throws {
        var goal = try makeGoal()
        let attempt = UUID()
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: now))
        XCTAssertTrue(goal.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        let operation = UUID()
        XCTAssertTrue(goal.beginPublication(operationID: operation, projectID: UUID(), candidateCommit: String(repeating: "a", count: 40), at: now))
        XCTAssertFalse(goal.markPublicationUncertain(operationID: UUID()))
        XCTAssertTrue(goal.markPublicationUncertain(operationID: operation))
        XCTAssertTrue(goal.requiresRecovery)
        XCTAssertFalse(goal.finishPublication(operationID: operation, mergeCommit: nil, at: now))
    }

    private func makeGoal() throws -> HydraGoalCheckpoint {
        try .init(
            id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(), objective: "Prepare local files",
            tasks: [try .init(delegation: .init(task: "Prepare", prompt: "Read files", id: "prepare"), provider: .codex)],
            limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: now
        )
    }
}
