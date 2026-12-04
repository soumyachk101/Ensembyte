/**
 * [INPUT]: Uses the app's Hydra worktree and forge evidence gates with synthetic values.
 * [OUTPUT]: Checks interrupted worktree custody and exact publication evidence.
 * [POS]: Exercises pure application gates before cleanup or publication state can advance.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class HydraGoalEffectsTests: XCTestCase {
    @MainActor
    func testUnregisteredGraphWorktreeStaysOutOfStartupCleanup() {
        let graph = "hydra-00000000-0000-0000-0000-000000000065"
        XCTAssertTrue(AppModel.isHydraGraphWorktree(named: graph))
        XCTAssertFalse(AppModel.isHydraGraphWorktree(named: "hydra-zola-deadbeef"))
        XCTAssertFalse(AppModel.isHydraGraphWorktree(named: graph + "-unrelated"))
    }

    func testPublicationRepositoryRemovesCredentialsAndBindsRequestPath() throws {
        let repo = try XCTUnwrap(AppModel.hydraPublicationRepository("https://test-token@github.com/owner/repo.git"))
        XCTAssertEqual(repo.absoluteString, "https://github.com/owner/repo")
        XCTAssertEqual(AppModel.hydraPublicationRepository("git@github.com:owner/repo.git"), repo)
        let matching = try XCTUnwrap(MergeRequestLink(url: URL(string: "https://github.com/owner/repo/pull/19")!))
        let unrelated = try XCTUnwrap(MergeRequestLink(url: URL(string: "https://github.com/other/repo/pull/19")!))
        XCTAssertTrue(AppModel.hydraRequest(matching, belongsTo: repo))
        XCTAssertFalse(AppModel.hydraRequest(unrelated, belongsTo: repo))
        XCTAssertNil(AppModel.hydraPublicationRepository("http://github.com/owner/repo"))
    }

    @MainActor
    func testOrphanedIntentProtectsOnlyItsRecordedProjects() throws {
        let leadID = UUID()
        let projectID = UUID()
        let time = Date(timeIntervalSinceReferenceDate: 65)
        let task = try HydraGoalCheckpoint.Task(
            delegation: HydraDelegation(task: "Prepare", prompt: "Read files", id: "prepare"), provider: .codex
        )
        var goal = try HydraGoalCheckpoint(id: UUID(), leadThreadID: leadID, sourceTurnID: UUID(),
                                            objective: "Prepare", tasks: [task],
                                            limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: time)
        XCTAssertEqual(AppModel.hydraProjectsWithUnresolvedEffects(goal), [])
        XCTAssertTrue(goal.beginTask("prepare", attemptID: UUID(), operationID: UUID(),
                                     binding: .init(projectID: projectID), at: time))
        XCTAssertEqual(AppModel.hydraProjectsWithUnresolvedEffects(goal), [projectID])
    }

    @MainActor
    func testLandingRequiresRecordedProjectCopyAndCheckout() {
        let projectID = UUID()
        let destination = URL(fileURLWithPath: "/tmp/lead-checkout").resolvingSymlinksInPath().standardizedFileURL.path
        let binding = HydraGoalCheckpoint.AttemptBinding(
            projectID: projectID, worktreePath: "/tmp/head-copy", landingDestination: destination
        )
        XCTAssertTrue(AppModel.hydraLandingMatches(binding, projectID: projectID,
                                                   worktreePath: "/tmp/head-copy", checkout: "/tmp/lead-checkout"))
        XCTAssertFalse(AppModel.hydraLandingMatches(binding, projectID: projectID,
                                                    worktreePath: "/tmp/head-copy", checkout: "/tmp/replacement"))
        XCTAssertFalse(AppModel.hydraLandingMatches(binding, projectID: UUID(),
                                                    worktreePath: "/tmp/head-copy", checkout: "/tmp/lead-checkout"))
    }

    @MainActor
    func testGitHubPublicationEvidenceRequiresExactSourceAndActualMerge() throws {
        let head = String(repeating: "a", count: 40)
        let merge = String(repeating: "b", count: 40)
        func verified(state: String, candidate: String, fork: Bool, target: String = "main") throws -> String? {
            let output = try JSONSerialization.data(withJSONObject: [
                "state": state, "headRefOid": candidate, "headRefName": "hydra", "baseRefName": target,
                "isCrossRepository": fork, "mergeCommit": ["oid": merge],
            ])
            return AppModel.hydraPublicationMergeOID(output, forge: .github, head: head, source: "hydra", target: "main")
        }
        XCTAssertEqual(try verified(state: "MERGED", candidate: head, fork: false), merge)
        XCTAssertNil(try verified(state: "OPEN", candidate: head, fork: false))
        XCTAssertNil(try verified(state: "MERGED", candidate: merge, fork: false))
        XCTAssertNil(try verified(state: "MERGED", candidate: head, fork: true))
        XCTAssertNil(try verified(state: "MERGED", candidate: head, fork: false, target: "another"))
    }

    func testClosedPublicationIsVerifiedOnlyForItsExactUnmergedRequest() throws {
        let head = String(repeating: "a", count: 40)
        func observation(state: String, candidate: String, commit: Any = NSNull()) throws -> Bool {
            let payload = try JSONSerialization.data(withJSONObject: [
                "state": state, "headRefOid": candidate, "headRefName": "hydra",
                "baseRefName": "main", "isCrossRepository": false, "mergeCommit": commit,
            ])
            return AppModel.hydraPublicationIsClosedWithoutMerge(payload, forge: .github, head: head,
                                                                 source: "hydra", target: "main")
        }
        XCTAssertTrue(try observation(state: "CLOSED", candidate: head))
        XCTAssertFalse(try observation(state: "OPEN", candidate: head))
        XCTAssertFalse(try observation(state: "CLOSED", candidate: String(repeating: "b", count: 40)))
        XCTAssertFalse(try observation(state: "CLOSED", candidate: head, commit: ["oid": head]))
    }

    @MainActor
    func testGitLabPublicationEvidenceRejectsMissingCommitAndDifferentProjects() throws {
        let head = String(repeating: "a", count: 40)
        let merge = String(repeating: "c", count: 40)
        func verified(mergeCommit: Any, targetProject: Int) throws -> String? {
            let output = try JSONSerialization.data(withJSONObject: [
                "state": "merged", "sha": head, "source_branch": "hydra", "target_branch": "main",
                "source_project_id": 1, "target_project_id": targetProject, "merge_commit_sha": mergeCommit,
            ])
            return AppModel.hydraPublicationMergeOID(output, forge: .gitlab, head: head, source: "hydra", target: "main")
        }
        XCTAssertEqual(try verified(mergeCommit: merge, targetProject: 1), merge)
        XCTAssertNil(try verified(mergeCommit: NSNull(), targetProject: 1))
        XCTAssertNil(try verified(mergeCommit: merge, targetProject: 2))
    }
}
