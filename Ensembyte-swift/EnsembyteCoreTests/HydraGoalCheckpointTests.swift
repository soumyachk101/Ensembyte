/**
 * [INPUT]: Uses HydraGoalCheckpoint, scheduler resource limits, and synthetic operation records.
 * [OUTPUT]: Provides XCTest regressions for admission, ownership, recovery, and evidence.
 * [POS]: Exercises the durable goal transitions without provider, Git, or network effects.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class HydraGoalCheckpointTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 65)

    func testValidatedGraphRoundTripsAndRejectsUnknownSchema() throws {
        let goal = try makeGoal()
        let data = try JSONEncoder().encode(goal)
        XCTAssertEqual(try JSONDecoder().decode(HydraGoalCheckpoint.self, from: data), goal)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        let unknown = Data(text.replacingOccurrences(of: #""schemaVersion":1"#, with: #""schemaVersion":99"#).utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(HydraGoalCheckpoint.self, from: unknown))
        XCTAssertThrowsError(try makeGoal(dependency: "missing"))
    }

    func testDispatchRequiresPrerequisitesAndCompletionRequiresLandingEvidence() throws {
        var goal = try makeGoal()
        let attempt = UUID()
        XCTAssertFalse(goal.beginTask("dependent", attemptID: UUID(), operationID: UUID(), at: now))
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        XCTAssertFalse(goal.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: now))
        XCTAssertTrue(goal.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        XCTAssertEqual(goal.eligibleTaskIDs, ["dependent"])
        XCTAssertFalse(goal.isComplete)
    }

    func testInterruptedDispatchProviderAndLandingNeverReplay() throws {
        for boundary in [HydraGoalCheckpoint.Operation.Kind.dispatch, .provider, .landing] {
            var goal = try makeGoal()
            let attempt = UUID()
            XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
            if boundary != .dispatch {
                XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: now))
            }
            if boundary == .landing {
                XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: now))
            }

            XCTAssertTrue(goal.reconcileAfterRestart(at: now))
            XCTAssertFalse(goal.reconcileAfterRestart(at: now))
            XCTAssertEqual(goal.tasks[0].state, .recoveryRequired(boundary))
            XCTAssertFalse(goal.resume())
            XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
            XCTAssertFalse(goal.finishTask("prepare", attemptID: attempt, result: .interrupted(.cancelled), at: now))
        }
    }

    func testUnstartedGoalRequiresExplicitResumeAfterRestart() throws {
        var goal = try makeGoal()
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
        XCTAssertTrue(goal.resume())
        XCTAssertEqual(goal.eligibleTaskIDs, ["prepare"])
    }

    func testExplicitRecoveryAbandonsUnknownTaskAndKeepsWorktreeIdentity() throws {
        var goal = try makeGoal()
        let attempt = UUID()
        let worktree = "/synthetic/worktree"
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        XCTAssertTrue(goal.updateAttempt("prepare", attemptID: attempt, binding: .init(worktreePath: worktree)))
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertTrue(goal.abandonInterruptedTask("prepare", attemptID: attempt, at: now))
        XCTAssertFalse(goal.requiresRecovery)
        XCTAssertTrue(goal.isTerminal)
        XCTAssertEqual(goal.tasks[0].attempts.last?.binding.worktreePath, worktree)
        XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
    }

    func testUncertainLandingStaysFencedBeforeRelaunch() throws {
        var goal = try makeGoal()
        let attempt = UUID()
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: now))
        XCTAssertFalse(goal.markLandingUncertain("prepare", attemptID: attempt))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: now))
        XCTAssertTrue(goal.markLandingUncertain("prepare", attemptID: attempt))
        XCTAssertEqual(goal.tasks.first?.state, .recoveryRequired(.landing))
        XCTAssertFalse(goal.finishTask("prepare", attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
    }

    func testLeavingAnUncertainLandingInterruptedKeepsItsProjectFence() throws {
        var goal = try makeGoal()
        let attempt = UUID()
        let project = UUID()
        let binding = HydraGoalCheckpoint.AttemptBinding(projectID: project, worktreePath: "/synthetic/hydra")
        XCTAssertTrue(goal.beginTask("prepare", attemptID: attempt, operationID: UUID(), binding: binding, at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .provider, operationID: UUID(), at: now))
        XCTAssertTrue(goal.advanceTask("prepare", attemptID: attempt, to: .landing, operationID: UUID(), at: now))
        XCTAssertTrue(goal.markLandingUncertain("prepare", attemptID: attempt))
        XCTAssertTrue(goal.abandonInterruptedTask("prepare", attemptID: attempt, at: now))

        let restored = try JSONDecoder().decode(HydraGoalCheckpoint.self, from: JSONEncoder().encode(goal))
        XCTAssertTrue(restored.tasks[0].retainsLandingFence)
        XCTAssertEqual(restored.tasks[0].attempts.last?.binding, binding)
        XCTAssertTrue(restored.requiresRecovery)
        XCTAssertFalse(restored.isTerminal)
        XCTAssertFalse(goal.resume())
        XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
    }

    func testRetryIsExplicitBoundedAndRejectsOldAttempt() throws {
        var goal = try makeGoal(retryLimit: 1)
        let first = UUID()
        let second = UUID()
        XCTAssertTrue(goal.beginTask("prepare", attemptID: first, operationID: UUID(), at: now))
        XCTAssertTrue(goal.finishTask("prepare", attemptID: first, result: .failedBeforeProvider, at: now))
        XCTAssertTrue(goal.eligibleTaskIDs.isEmpty)
        XCTAssertTrue(goal.retryTask("prepare"))
        XCTAssertTrue(goal.beginTask("prepare", attemptID: second, operationID: UUID(), at: now))
        XCTAssertFalse(goal.advanceTask("prepare", attemptID: first, to: .provider, operationID: UUID(), at: now))
        XCTAssertTrue(goal.finishTask("prepare", attemptID: second, result: .failedBeforeProvider, at: now))
        XCTAssertFalse(goal.retryTask("prepare"))
    }

    func testInterruptedPublicationCannotResumeOrCompleteWithoutEvidence() throws {
        var goal = try makeGoal()
        let ids = ["prepare", "dependent"]
        for task in ids {
            let attempt = UUID()
            XCTAssertTrue(goal.beginTask(task, attemptID: attempt, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .provider, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .landing, operationID: UUID(), at: now))
            XCTAssertTrue(goal.finishTask(task, attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        }
        let commit = String(repeating: "a", count: 40)
        XCTAssertTrue(goal.isComplete)
        XCTAssertTrue(goal.beginPublication(operationID: UUID(), projectID: UUID(), candidateCommit: commit, at: now))
        XCTAssertFalse(goal.isComplete)
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertFalse(goal.resume())
        XCTAssertFalse(goal.isComplete)
        XCTAssertThrowsError(try HydraGoalCheckpoint.VerificationEvidence(
            candidateCommit: "not a Git hash", command: "fixture", exitCode: 0, recordedAt: now
        ))
    }

    func testRestartPausesCompletedGoalBeforeAnyPublication() throws {
        var goal = try makeGoal()
        for task in ["prepare", "dependent"] {
            let attempt = UUID()
            XCTAssertTrue(goal.beginTask(task, attemptID: attempt, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .provider, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .landing, operationID: UUID(), at: now))
            XCTAssertTrue(goal.finishTask(task, attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        }
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertTrue(goal.isComplete)
        XCTAssertTrue(goal.isPaused)
        XCTAssertTrue(goal.resume())
        XCTAssertFalse(goal.isPaused)
    }

    func testAbandonedPublicationRemainsFencedUntilIndependentlyResolved() throws {
        var goal = try makeGoal()
        for task in ["prepare", "dependent"] {
            let attempt = UUID()
            XCTAssertTrue(goal.beginTask(task, attemptID: attempt, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .provider, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .landing, operationID: UUID(), at: now))
            XCTAssertTrue(goal.finishTask(task, attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        }
        let operation = UUID()
        let commit = String(repeating: "a", count: 40)
        XCTAssertTrue(goal.beginPublication(operationID: operation, projectID: UUID(), candidateCommit: commit,
                                            remote: "https://github.com/synthetic/local", sourceBranch: "head", targetBranch: "main", at: now))
        let request = try XCTUnwrap(URL(string: "https://github.com/synthetic/local/pull/42"))
        XCTAssertTrue(goal.recordPublicationRequest(operationID: operation, requestURL: request))
        XCTAssertTrue(goal.markPublicationUncertain(operationID: operation))
        XCTAssertTrue(goal.resolvePublicationRecovery(operationID: operation, observedMergeCommit: nil, at: now))
        XCTAssertTrue(goal.requiresRecovery)
        XCTAssertFalse(goal.isTerminal)
        XCTAssertFalse(goal.resume())
        XCTAssertTrue(goal.resolvePublicationRecovery(operationID: operation, observedMergeCommit: commit, at: now))
        XCTAssertTrue(goal.isComplete)
        XCTAssertTrue(goal.resume())
    }

    func testUnlaunchedPublicationCanRetryWithoutClaimingAMerge() throws {
        var goal = try completedGoal()
        let project = UUID()
        let first = UUID()
        let commit = String(repeating: "a", count: 40)
        XCTAssertTrue(goal.beginPublication(operationID: first, projectID: project, candidateCommit: commit,
                                            remoteWriteAuthorized: false, at: now))
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertEqual(goal.publications.first?.outcome, .finished(mergeCommit: nil))
        XCTAssertFalse(goal.requiresRecovery)
        XCTAssertTrue(goal.resume())
        let second = UUID()
        XCTAssertTrue(goal.beginPublication(operationID: second, projectID: project, candidateCommit: commit,
                                            remoteWriteAuthorized: false, at: now))
        XCTAssertTrue(goal.recordPublicationMayLaunch(operationID: second))
        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        XCTAssertEqual(goal.publications.last?.outcome, .recoveryRequired)
        XCTAssertFalse(goal.resume())
    }

    func testRestartKeepsARecordedRequestWhenLaunchStateDisagrees() throws {
        var goal = try completedGoal()
        let projectID = UUID()
        let operationID = UUID()
        let commit = String(repeating: "a", count: 40)
        let remote = "https://github.com/synthetic/local"
        let candidate = try HydraCandidateVerification.Candidate(
            projectID: projectID, commit: commit, targetCommit: String(repeating: "b", count: 40),
            remote: remote, targetBranch: "main"
        )
        let evidence = try HydraGoalCheckpoint.VerificationEvidence(
            candidateCommit: commit, command: "Fixture validator", exitCode: 0, recordedAt: now, candidate: candidate
        )
        XCTAssertTrue(goal.recordVerification(evidence))
        XCTAssertTrue(goal.beginPublication(operationID: operationID, projectID: projectID, candidateCommit: commit,
                                            remote: remote, sourceBranch: "head", targetBranch: "main",
                                            remoteWriteAuthorized: false, at: now))
        let request = try XCTUnwrap(URL(string: remote + "/pull/42"))
        XCTAssertTrue(goal.recordPublicationRequest(operationID: operationID, requestURL: request))
        goal = try JSONDecoder().decode(HydraGoalCheckpoint.self, from: JSONEncoder().encode(goal))

        XCTAssertTrue(goal.reconcileAfterRestart(at: now))
        let publication = try XCTUnwrap(goal.publications.first)
        XCTAssertEqual(publication.operation.id, operationID)
        XCTAssertNil(publication.operation.finishedAt)
        XCTAssertEqual(publication.requestURL, request)
        XCTAssertEqual(publication.outcome, .recoveryRequired)
        XCTAssertEqual(goal.verification, [evidence])
        XCTAssertFalse(goal.resume())
        XCTAssertFalse(goal.resolvePublicationRecovery(operationID: UUID(), observedMergeCommit: commit, at: now))
        let reconciled = goal
        XCTAssertFalse(goal.reconcileAfterRestart(at: now))
        XCTAssertEqual(goal, reconciled)
    }

    func testClosedUnmergedPublicationCannotReplayItsProject() throws {
        var goal = try completedGoal()
        let project = UUID()
        let operation = UUID()
        let commit = String(repeating: "a", count: 40)
        XCTAssertTrue(goal.beginPublication(operationID: operation, projectID: project, candidateCommit: commit, at: now))
        XCTAssertTrue(goal.markPublicationUncertain(operationID: operation))
        XCTAssertTrue(goal.resolvePublicationWithoutMerge(operationID: operation, at: now))
        XCTAssertTrue(goal.requiresRecovery)
        XCTAssertFalse(goal.isTerminal)
        XCTAssertFalse(goal.isComplete)
        XCTAssertFalse(goal.resume())
    }

    private func completedGoal() throws -> HydraGoalCheckpoint {
        var goal = try makeGoal()
        for task in ["prepare", "dependent"] {
            let attempt = UUID()
            XCTAssertTrue(goal.beginTask(task, attemptID: attempt, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .provider, operationID: UUID(), at: now))
            XCTAssertTrue(goal.advanceTask(task, attemptID: attempt, to: .landing, operationID: UUID(), at: now))
            XCTAssertTrue(goal.finishTask(task, attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: now))
        }
        return goal
    }

    private func makeGoal(dependency: String = "prepare", retryLimit: Int = 0) throws -> HydraGoalCheckpoint {
        let prepare = HydraDelegation(task: "Prepare", prompt: "Read local files", id: "prepare", maxRetries: retryLimit)
        let dependent = HydraDelegation(task: "Review", prompt: "Review local files", id: "dependent", dependsOn: [dependency])
        return try .init(
            id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(), objective: "Review local files",
            tasks: [
                try .init(delegation: prepare, provider: .codex),
                try .init(delegation: dependent, provider: .codex)
            ],
            limits: .init(heads: 2, cpuUnits: 2, memoryUnits: 2),
            createdAt: now
        )
    }
}
