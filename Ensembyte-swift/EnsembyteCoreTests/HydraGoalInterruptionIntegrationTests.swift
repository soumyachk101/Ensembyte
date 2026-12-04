/**
 * [INPUT]: Uses app startup, the goal journal, editor recovery, the Codex session adapter, and isolated Git fixtures.
 * [OUTPUT]: Exercises restart at worktree creation, provider send, patch application, and publication.
 * [POS]: Drops journal ownership after real local effects, then loads the persisted checkpoint afresh.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class HydraGoalInterruptionIntegrationTests: XCTestCase {
    private let clock = TestClock()
    private let tracked = "tracked.txt"

    func testRestartAfterWorktreeCreationKeepsDispatchUnknown() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)

        try await beforeRestart(fixture) { journal in
            _ = try await self.claimDispatch(journal, fixture: fixture)
            let registered = try await fixture.git.output(["worktree", "list", "--porcelain"])
            XCTAssertTrue(registered.contains(fixture.copy.resolvingSymlinksInPath().path))
        }

        let recovery = try await restart(fixture, boundary: .dispatch)
        XCTAssertEqual(recovery.tasks.first?.attempts.last?.binding.worktreePath, fixture.copy.path)
        XCTAssertEqual(try readFile(fixture.copy), "original\n")
        XCTAssertEqual(try readFile(fixture.git.directory), "original\n")
    }

    func testRestartAfterFakeCodexTurnSendPreservesTheOwnedWorktree() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let executable = try workspace.writeCLI(Self.providerCLI)

        try await beforeRestart(fixture) { journal in
            let attempt = try await self.claimDispatch(journal, fixture: fixture)
            try await self.advance(journal, fixture: fixture, attempt: attempt, to: .provider)
            let session = CodexSession(configuration: SessionConfiguration(
                provider: .codex, executable: executable, workingDirectory: fixture.copy,
                environment: workspace.environment, resumeID: nil, resumeAt: nil, model: nil, effort: nil,
                runtimeMode: .autoAcceptEdits, interactionMode: .build, apiKey: nil, hydra: nil, antiSlopEnabled: false
            ))
            defer { session.stop() }
            let sessionID = try await session.start()
            let bound = await journal.update(goalID: fixture.goal.id) {
                $0.updateAttempt("prepare", attemptID: attempt, binding: .init(providerSessionID: sessionID))
            }
            XCTAssertTrue(bound)
            try await session.send(TurnInput(
                text: "Write the local fixture", images: [], model: nil, effort: nil,
                runtimeMode: .autoAcceptEdits, interactionMode: .build, command: nil
            ))
            XCTAssertEqual(try self.readFile(fixture.copy), "provider edit\n")
            await session.stopAndWait(timeout: 2)
        }

        let recovery = try await restart(fixture, boundary: .provider)
        XCTAssertEqual(recovery.tasks.first?.attempts.last?.binding.providerSessionID, "fixture-hydra-session")
        XCTAssertEqual(try readFile(fixture.copy), "provider edit\n")
        XCTAssertEqual(try readFile(fixture.git.directory), "original\n")
        let sends = try String(contentsOf: fixture.copy.appending(path: "provider-sends"), encoding: .utf8)
        XCTAssertEqual(sends.split(whereSeparator: \.isNewline).count, 1)
    }

    func testRestartAfterApplyingPatchDoesNotCompleteTheTask() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let resultingTree = try await beforeRestart(fixture) { journal in
            let attempt = try await self.claimDispatch(journal, fixture: fixture)
            try await self.advance(journal, fixture: fixture, attempt: attempt, to: .provider)
            try Data("provider edit\n".utf8).write(to: fixture.copy.appending(path: self.tracked))
            let worktree = Git(fixture.copy.path)
            let candidate = try await worktree.captureTree()
            let patch = try await worktree.diff(from: fixture.commit, to: candidate, binary: true)
            let target = try await fixture.git.hydraLandingTarget()
            let before = try await fixture.git.captureTree()
            let expected = try await fixture.git.expectedHydraLandingTree(from: before, patch: patch, target: target)
            try await self.advance(journal, fixture: fixture, attempt: attempt, to: .landing)
            let conflicts = try await fixture.git.apply(patch, landingTarget: target)
            XCTAssertTrue(conflicts.isEmpty)
            let landed = try await fixture.git.hydraLandingResult(expected: expected, target: target)
            let recorded = await journal.update(goalID: fixture.goal.id) {
                $0.updateAttempt("prepare", attemptID: attempt, binding: .init(resultTree: landed))
            }
            XCTAssertTrue(recorded)
            return landed
        }

        let recovery = try await restart(fixture, boundary: .landing)
        XCTAssertEqual(recovery.tasks.first?.attempts.last?.binding.resultTree, resultingTree)
        XCTAssertNil(recovery.tasks.first?.attempts.last?.result)
        let checkout = try await fixture.git.captureTree()
        XCTAssertEqual(checkout, resultingTree)
        XCTAssertEqual(try readFile(fixture.git.directory), "provider edit\n")
        XCTAssertEqual(try readFile(fixture.copy), "provider edit\n")
    }

    func testRestartAfterLeasedPushKeepsRemoteOutcomeUnknown() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let remote = workspace.directory.appending(path: "remote.git")
        try await checked(fixture.git, ["init", "--bare", "--initial-branch=main", remote.path])
        try await checked(fixture.git, ["remote", "add", "origin", remote.path])
        try await checked(fixture.git, ["push", "origin", "main"])
        let project = UUID()
        let operation = UUID()

        try await beforeRestart(fixture) { journal in
            try await self.completeWithoutEdits(journal, fixture: fixture)
            let prepared = await journal.update(goalID: fixture.goal.id) {
                $0.beginPublication(operationID: operation, projectID: project, candidateCommit: fixture.commit,
                                    remoteWriteAuthorized: false, at: self.clock.now)
            }
            XCTAssertTrue(prepared)
            let authorized = await journal.update(goalID: fixture.goal.id) {
                $0.recordPublicationMayLaunch(operationID: operation)
            }
            XCTAssertTrue(authorized)
            let gate = HydraPublicationLaunchGate()
            try await fixture.git.pushBranch("fixture-candidate", commit: fixture.commit, expectingRemoteHead: nil,
                                             origin: remote.path, launchGate: gate)
            XCTAssertTrue(gate.hasLaunched)
        }

        let recovery = try await restart(fixture)
        XCTAssertEqual(recovery.publications.first?.operation.id, operation)
        XCTAssertEqual(recovery.publications.first?.outcome, .recoveryRequired)
        XCTAssertFalse(recovery.isComplete)
        var expected = recovery
        XCTAssertFalse(expected.resume())
        XCTAssertFalse(expected.beginPublication(operationID: UUID(), projectID: project,
                                                 candidateCommit: fixture.commit, at: clock.now))
        let published = try await fixture.git.remoteBranchHead("fixture-candidate", at: remote.path)
        XCTAssertEqual(published, fixture.commit)
    }

    func testRestartAfterFakeForgeMergeRequiresIndependentOutcomeEvidence() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let repository = "https://github.com/fixture-org/fixture-repo"
        let requestURL = try XCTUnwrap(URL(string: repository + "/pull/65"))
        let request = try XCTUnwrap(MergeRequestLink(url: requestURL))
        try await checked(fixture.git, ["remote", "add", "origin", repository])
        let merge = String(repeating: "b", count: 40)
        let forge = FakeForge(head: fixture.commit, merge: merge)
        let operation = UUID()

        try await beforeRestart(fixture) { journal in
            try await self.completeWithoutEdits(journal, fixture: fixture)
            let prepared = await journal.update(goalID: fixture.goal.id) {
                $0.beginPublication(operationID: operation, projectID: UUID(), candidateCommit: fixture.commit,
                                    remote: repository, sourceBranch: "fixture-candidate", targetBranch: "main",
                                    remoteWriteAuthorized: false, at: self.clock.now)
            }
            XCTAssertTrue(prepared)
            let recorded = await journal.update(goalID: fixture.goal.id) {
                $0.recordPublicationRequest(operationID: operation, requestURL: requestURL)
            }
            XCTAssertTrue(recorded)
            let authorized = await journal.update(goalID: fixture.goal.id) {
                $0.recordPublicationMayLaunch(operationID: operation)
            }
            XCTAssertTrue(authorized)
            try await fixture.git.mergePullRequest(
                request, origin: repository, source: "fixture-candidate", target: "main", expectedHead: fixture.commit,
                runForge: { _, arguments, _, _ in try await forge.run(arguments) }
            )
        }

        let recovery = try await restart(fixture)
        XCTAssertEqual(recovery.publications.first?.outcome, .recoveryRequired)
        XCTAssertEqual(recovery.publications.first?.requestURL, requestURL)
        let mergedCount = await forge.mergeCount
        XCTAssertEqual(mergedCount, 1)
        let observed = try await forge.observation()
        let evidence = try XCTUnwrap(AppModel.hydraPublicationMergeOID(
            observed, forge: .github, head: fixture.commit, source: "fixture-candidate", target: "main"
        ))
        let journal = HydraRuntimeGoalJournal(leadThreadID: fixture.goal.leadThreadID, store: fixture.store)
        let recovered = await journal.update(goalID: fixture.goal.id) {
            $0.resolvePublicationRecovery(operationID: operation, observedMergeCommit: evidence, at: self.clock.now)
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(journal.snapshot?.publications.first?.outcome, .finished(mergeCommit: merge))
        let finalMergeCount = await forge.mergeCount
        XCTAssertEqual(finalMergeCount, 1)
    }

    func testStartupReconcilesAnOrphanedOperationAndPreservesEditsAcrossRestarts() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let projectID = UUID()
        let attemptID = UUID()
        let headID = UUID()
        let accountID = UUID()
        let providerOperationID = UUID()
        let editedFile = fixture.copy.appending(path: tracked)
        let stateDirectory = workspace.directory.appending(path: "ide")
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: false)

        try await beforeRestart(fixture) { journal in
            let claimed = await journal.update(goalID: fixture.goal.id) {
                $0.beginTask("prepare", attemptID: attemptID, operationID: UUID(),
                             binding: .init(headID: headID, projectID: projectID,
                                            worktreePath: fixture.copy.path, baseCommit: fixture.commit),
                             at: self.clock.now)
            }
            XCTAssertTrue(claimed)
            try await fixture.git.addDetachedWorktree(at: fixture.copy.path, commit: fixture.commit)
            let advanced = await journal.update(goalID: fixture.goal.id) {
                $0.advanceTask("prepare", attemptID: attemptID, to: .provider,
                               operationID: providerOperationID, at: self.clock.now)
            }
            XCTAssertTrue(advanced)
            let bound = await journal.update(goalID: fixture.goal.id) {
                $0.updateAttempt("prepare", attemptID: attemptID,
                                 binding: .init(providerAccountID: accountID, providerSessionID: "saved-session"))
            }
            XCTAssertTrue(bound)
            try Data("Dirty worktree".utf8).write(to: editedFile)
            let editor = IDEEditorStore(stateDirectory: stateDirectory)
            await editor.open(editedFile.path, workspace: fixture.copy.path)
            editor.updateText("Unsaved draft", at: editedFile.path, workspace: fixture.copy.path)
            await editor.flushRecovery()
        }

        let app = AppModel(hydraGoalStore: fixture.store)
        let ready = await app.reconcileHydraStartup()
        XCTAssertTrue(ready)
        XCTAssertNil(app.existingRuntime(for: fixture.goal.leadThreadID))
        XCTAssertTrue(app.hydraPublicationIsFenced(projectID: projectID, excluding: UUID()))
        XCTAssertTrue(app.orphanedHydraWorktreeNames.contains(fixture.copy.lastPathComponent))
        let saved = try await fixture.store.load(leadThreadID: fixture.goal.leadThreadID)
        let recovered = try XCTUnwrap(saved)
        XCTAssertEqual(recovered.tasks.first?.state, .recoveryRequired(.provider))
        let attempt = try XCTUnwrap(recovered.tasks.first?.attempts.last)
        XCTAssertEqual(attempt.id, attemptID)
        XCTAssertEqual(attempt.currentOperation?.id, providerOperationID)
        XCTAssertEqual(attempt.binding.headID, headID)
        XCTAssertEqual(attempt.binding.providerAccountID, accountID)
        XCTAssertEqual(attempt.binding.providerSessionID, "saved-session")
        XCTAssertEqual(recovered.eligibleTaskIDs, [])

        let repeated = await AppModel(hydraGoalStore: fixture.store).reconcileHydraStartup()
        XCTAssertTrue(repeated)
        let savedAgain = try await fixture.store.load(leadThreadID: fixture.goal.leadThreadID)
        XCTAssertEqual(savedAgain, recovered)
        XCTAssertEqual(try readFile(fixture.copy), "Dirty worktree")
        XCTAssertEqual(try readFile(fixture.git.directory), "original\n")
        let restartedEditor = IDEEditorStore(stateDirectory: stateDirectory)
        await restartedEditor.loadState()
        XCTAssertEqual(restartedEditor.openFile(at: editedFile.path, workspace: fixture.copy.path)?.text, "Unsaved draft")
    }

    func testStartupDefersAnOwnedLegacyJournalAndKeepsItsMissingArtifactInspectable() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let fixture = try await repository(in: workspace)
        let operationID = UUID()

        try await beforeRestart(fixture) { journal in
            let claimed = await journal.update(goalID: fixture.goal.id) {
                $0.beginTask("prepare", attemptID: UUID(), operationID: operationID,
                             binding: .init(worktreePath: fixture.copy.path), at: self.clock.now)
            }
            XCTAssertTrue(claimed)
            let readyWhileOwned = await AppModel(hydraGoalStore: fixture.store).reconcileHydraStartup()
            XCTAssertFalse(readyWhileOwned)
            let savedWhileOwned = try await fixture.store.load(leadThreadID: fixture.goal.leadThreadID)
            XCTAssertEqual(savedWhileOwned, journal.snapshot)
            XCTAssertEqual(savedWhileOwned?.tasks.first?.state, .active)
        }

        let app = AppModel(hydraGoalStore: fixture.store)
        let ready = await app.reconcileHydraStartup()
        XCTAssertFalse(ready)
        let saved = try await fixture.store.load(leadThreadID: fixture.goal.leadThreadID)
        XCTAssertEqual(saved?.tasks.first?.state, .recoveryRequired(.dispatch))
        XCTAssertEqual(saved?.tasks.first?.attempts.last?.currentOperation?.id, operationID)
        XCTAssertNil(saved?.tasks.first?.attempts.last?.binding.projectID)
        XCTAssertTrue(app.orphanedHydraWorktreeNames.contains(fixture.copy.lastPathComponent))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.copy.path))
    }

    private actor FakeForge {
        let head: String
        let merge: String
        private(set) var mergeCount = 0

        init(head: String, merge: String) {
            self.head = head
            self.merge = merge
        }

        func run(_ arguments: [String]) throws -> ShellResult {
            switch Array(arguments.prefix(2)) {
            case ["pr", "view"]:
                return ShellResult(status: 0, stdout: try observation(), stderr: Data())
            case ["pr", "merge"]:
                guard arguments.suffix(2).elementsEqual(["--match-head-commit", head]), mergeCount == 0 else {
                    throw ShellError("Invalid or repeated merge in the local fixture.")
                }
                mergeCount += 1
                return ShellResult(status: 0, stdout: Data(), stderr: Data())
            default:
                throw ShellError("Unexpected forge command in the local fixture.")
            }
        }

        func observation() throws -> Data {
            var result: [String: Any] = [
                "state": mergeCount == 0 ? "OPEN" : "MERGED",
                "headRefOid": head,
                "headRefName": "fixture-candidate",
                "baseRefName": "main",
                "isCrossRepository": false
            ]
            if mergeCount > 0 { result["mergeCommit"] = ["oid": merge] }
            return try JSONSerialization.data(withJSONObject: result)
        }
    }

    private struct Repository {
        let git: Git
        let copy: URL
        let commit: String
        let goal: HydraGoalCheckpoint
        let store: HydraGoalStore
    }

    private func repository(in workspace: TemporaryTestWorkspace) async throws -> Repository {
        let root = workspace.directory.appending(path: "repo")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let git = Git(root.path)
        try await checked(git, ["init", "--initial-branch=main"])
        try await checked(git, ["config", "user.name", "Hydra Fixture"])
        try await checked(git, ["config", "user.email", "fixture@example.invalid"])
        try await checked(git, ["config", "commit.gpgsign", "false"])
        try Data("original\n".utf8).write(to: root.appending(path: tracked))
        try await checked(git, ["add", "--", tracked])
        try await checked(git, ["commit", "-m", "fixture"])
        let commit = try await git.commitHash()
        let goal = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: UUID(), sourceTurnID: UUID(), objective: "Complete the local fixture",
            tasks: [
                try .init(delegation: .init(task: "Prepare", prompt: "Edit the local fixture", id: "prepare"), provider: .codex),
                try .init(delegation: .init(task: "Review", prompt: "Review changes", id: "review", dependsOn: ["prepare"]), provider: .codex)
            ],
            limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: clock.now
        )
        return Repository(git: git, copy: workspace.directory.appending(path: "owned-worktree"),
                          commit: commit, goal: goal, store: HydraGoalStore(root: workspace.directory))
    }

    private func beforeRestart<Value>(
        _ fixture: Repository, _ body: (HydraRuntimeGoalJournal) async throws -> Value
    ) async throws -> Value {
        let journal = HydraRuntimeGoalJournal(leadThreadID: fixture.goal.leadThreadID, store: fixture.store)
        let admitted = await journal.admit(fixture.goal)
        XCTAssertTrue(admitted)
        return try await body(journal)
    }

    private func restart(
        _ fixture: Repository, boundary: HydraGoalCheckpoint.Operation.Kind? = nil
    ) async throws -> HydraGoalCheckpoint {
        let journal = HydraRuntimeGoalJournal(leadThreadID: fixture.goal.leadThreadID, store: fixture.store)
        let loaded = await journal.load()
        XCTAssertTrue(loaded)
        let snapshot = try XCTUnwrap(journal.snapshot, journal.failure ?? "Missing restart checkpoint.")
        XCTAssertTrue(snapshot.isPaused)
        XCTAssertTrue(snapshot.requiresRecovery)
        XCTAssertTrue(snapshot.eligibleTaskIDs.isEmpty)
        if let boundary {
            XCTAssertEqual(snapshot.tasks.first?.state, .recoveryRequired(boundary))
            var scheduler = try snapshot.makeScheduler()
            XCTAssertTrue(scheduler.reserveReady(at: clock.now).isEmpty)
        }
        return snapshot
    }

    private func claimDispatch(_ journal: HydraRuntimeGoalJournal, fixture: Repository) async throws -> UUID {
        let attempt = UUID()
        let binding = HydraGoalCheckpoint.AttemptBinding(headID: UUID(), projectID: UUID(),
                                                         worktreePath: fixture.copy.path, baseCommit: fixture.commit)
        let claimed = await journal.update(goalID: fixture.goal.id) {
            $0.beginTask("prepare", attemptID: attempt, operationID: UUID(), binding: binding, at: self.clock.now)
        }
        XCTAssertTrue(claimed)
        try await fixture.git.addDetachedWorktree(at: fixture.copy.path, commit: fixture.commit)
        return attempt
    }

    private func advance(
        _ journal: HydraRuntimeGoalJournal, fixture: Repository, attempt: UUID, to kind: HydraGoalCheckpoint.Operation.Kind
    ) async throws {
        let advanced = await journal.update(goalID: fixture.goal.id) {
            $0.advanceTask("prepare", attemptID: attempt, to: kind, operationID: UUID(), at: self.clock.now)
        }
        XCTAssertTrue(advanced)
    }

    private func completeWithoutEdits(_ journal: HydraRuntimeGoalJournal, fixture: Repository) async throws {
        for task in fixture.goal.tasks {
            let attempt = UUID()
            let begun = await journal.update(goalID: fixture.goal.id) {
                $0.beginTask(task.id, attemptID: attempt, operationID: UUID(), at: self.clock.now)
            }
            XCTAssertTrue(begun)
            for stage in [HydraGoalCheckpoint.Operation.Kind.provider, .landing] {
                let advanced = await journal.update(goalID: fixture.goal.id) {
                    $0.advanceTask(task.id, attemptID: attempt, to: stage, operationID: UUID(), at: self.clock.now)
                }
                XCTAssertTrue(advanced)
            }
            let completed = await journal.update(goalID: fixture.goal.id) {
                $0.finishTask(task.id, attemptID: attempt, result: .succeeded(.verifiedNoChanges), at: self.clock.now)
            }
            XCTAssertTrue(completed)
        }
    }

    private func checked(_ git: Git, _ arguments: [String]) async throws {
        try Git.check(await git.run(arguments))
    }

    private func readFile(_ directory: URL) throws -> String {
        try String(contentsOf: directory.appending(path: tracked), encoding: .utf8)
    }

    private static let providerCLI = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"thread/start"'*) result='{"thread":{"id":"fixture-hydra-session"}}' ;;
                *'"method":"turn/start"'*)
                    printf 'provider edit\n' > tracked.txt
                    printf 'sent\n' >> provider-sends
                    result='{"turn":{"id":"fixture-hydra-turn"}}' ;;
                *) exit 3 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 4
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
        done
        """#
}
