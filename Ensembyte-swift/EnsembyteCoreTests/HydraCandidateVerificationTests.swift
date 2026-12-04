/**
 * [INPUT]: Uses locally approved validator policies and disposable Git repositories.
 * [OUTPUT]: Checks exact candidate evidence, command failures, isolation, and cancellation.
 * [POS]: Exercises the production Hydra candidate verifier without a forge or provider.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Darwin
import XCTest

@testable import Ensembyte

final class HydraCandidateVerificationTests: XCTestCase {
    private typealias Verification = HydraCandidateVerification

    func testPolicyRejectsMissingCommandsAndRelativeExecutables() throws {
        XCTAssertThrowsError(try Verification.Policy(projectID: UUID(), repositoryPath: "/private/test", commands: []))
        XCTAssertThrowsError(try command("swift", ["test"]))
        XCTAssertThrowsError(try command("/usr/bin/true", [], timeout: 0))
    }

    func testDecodedPolicyRejectsInvalidCommand() throws {
        let policy = try Verification.Policy(
            projectID: UUID(), repositoryPath: "/private/test", commands: [command("/usr/bin/true", [])]
        )
        let encoded = try JSONEncoder().encode(policy)
        let invalid = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: #""timeoutSeconds":120"#, with: #""timeoutSeconds":0"#)
        XCTAssertThrowsError(try JSONDecoder().decode(Verification.Policy.self, from: Data(invalid.utf8)))
    }

    func testPolicyFingerprintSurvivesPersistenceAndChangesWithArguments() throws {
        let projectID = UUID()
        let before = try Verification.Policy(projectID: projectID, repositoryPath: "/private/test", commands: [
            command("/usr/bin/true", ["original"])
        ])
        let restored = try JSONDecoder().decode(Verification.Policy.self, from: JSONEncoder().encode(before))
        let changed = try Verification.Policy(projectID: projectID, repositoryPath: "/private/test", commands: [
            command("/usr/bin/true", ["replacement"])
        ])
        XCTAssertEqual(before.fingerprint.count, 64)
        XCTAssertEqual(restored.fingerprint, before.fingerprint)
        XCTAssertNotEqual(changed.fingerprint, before.fingerprint)
    }

    func testReplacingAnApprovedExecutableAtTheSamePathRequiresNewApproval() async throws {
        try await withRepository { _, repository, candidate in
            let validator = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: validator) }
            try writeExecutable("#!/bin/sh\nexit 1\n", to: validator)
            let first = try command(validator.path, [])
            let policy = try Verification.Policy(projectID: candidate.projectID, repositoryPath: repository.path, commands: [first])
            let marker = repository.appending(path: "replacement-ran")
            try writeExecutable("#!/bin/sh\n/usr/bin/touch \"$1\"\n", to: validator)
            let newCommand = try command(validator.path, [])
            XCTAssertNotEqual(newCommand.executableDigest, first.executableDigest)
            do {
                _ = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository)
                XCTFail("The path alone must not authorize the replacement executable.")
            } catch let error as HydraCandidateVerifier.Rejected {
                XCTAssertEqual(error, .cannotLaunch("Validator"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testDetachedCheckoutUsesCandidateEvenWhenSourceHasUncommittedEdits() async throws {
        try await withRepository { git, repository, candidate in
            let policy = try Verification.Policy(projectID: candidate.projectID, repositoryPath: repository.path, commands: [
                command("/usr/bin/git", ["rev-parse", "HEAD"], name: "Candidate"),
                command("/usr/bin/grep", ["-x", "candidate", "tracked.txt"], name: "Candidate content"),
                command("/usr/bin/git", ["remote"], name: "No remote"),
                command("/usr/bin/printenv", ["HOME"], name: "Private home"),
            ])
            let evidence = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository)

            XCTAssertTrue(evidence.permits(candidate: candidate, policy: policy))
            XCTAssertEqual(evidence.results.map(\.exitCode), [0, 0, 0, 0])
            XCTAssertEqual(evidence.results[0].output.trimmed, candidate.commit)
            XCTAssertEqual(evidence.results[2].output, "")
            let validatorHome = evidence.results[3].output.trimmed
            XCTAssertFalse(validatorHome.isEmpty)
            XCTAssertNotEqual(validatorHome, FileManager.default.homeDirectoryForCurrentUser.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: validatorHome))
            XCTAssertEqual(try String(contentsOf: repository.appending(path: "tracked.txt"), encoding: .utf8), "user edit\n")
            let sourceHead = try await git.commitHash()
            XCTAssertEqual(sourceHead, candidate.targetCommit)

            let movedTarget = try Verification.Candidate(
                projectID: candidate.projectID, commit: candidate.commit, targetCommit: candidate.commit,
                remote: candidate.remote, targetBranch: candidate.targetBranch
            )
            XCTAssertFalse(evidence.permits(candidate: movedTarget, policy: policy))
            let revised = try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path,
                commands: [command("/usr/bin/git", ["rev-parse", "--verify", "HEAD"])]
            )
            XCTAssertFalse(evidence.permits(candidate: candidate, policy: revised))
        }
    }

    func testFailureStopsBeforeLaterCommandsAndCannotPermitPublication() async throws {
        try await withRepository { _, repository, candidate in
            let policy = try Verification.Policy(projectID: candidate.projectID, repositoryPath: repository.path, commands: [
                command("/usr/bin/false", [], name: "Failure"),
                command("/usr/bin/true", [], name: "Later"),
            ])
            let evidence = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository)
            XCTAssertEqual(evidence.results.map(\.command.name), ["Failure"])
            XCTAssertEqual(evidence.results.map(\.exitCode), [1])
            XCTAssertFalse(evidence.permits(candidate: candidate, policy: policy))
        }
    }

    func testEachValidatorStartsFromTheCandidateWithoutPriorBuildArtifacts() async throws {
        try await withRepository { _, repository, candidate in
            let policy = try Verification.Policy(projectID: candidate.projectID, repositoryPath: repository.path, commands: [
                command("/usr/bin/touch", ["artifact"], name: "Build"),
                command("/bin/test", ["!", "-e", "artifact"], name: "Review"),
            ])
            let evidence = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository)
            XCTAssertTrue(evidence.permits(candidate: candidate, policy: policy))
        }
    }

    func testRevokedLaunchGateStopsTheValidator() async throws {
        try await withRepository { _, repository, candidate in
            let marker = repository.appending(path: "validator-launched")
            let policy = try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path,
                commands: [command("/usr/bin/touch", [marker.path])]
            )
            let gate = HydraPublicationLaunchGate()
            gate.revoke()
            do {
                _ = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository, launchGate: gate)
                XCTFail("The launch gate must stop the validator.")
            } catch {
                XCTAssertTrue(true)
            }
            XCTAssertFalse(gate.hasLaunched)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testRevokingTheLaunchGateStopsAnActiveValidatorAndItsChild() async throws {
        try await withRepository { _, repository, candidate in
            let command = try command("/bin/sh", ["-c", "exec /bin/sleep 30"])
            let policy = try Verification.Policy(projectID: candidate.projectID, repositoryPath: repository.path, commands: [command])
            let gate = HydraPublicationLaunchGate()
            let work = Task { try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository, launchGate: gate) }
            defer { work.cancel() }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(5))
            while !gate.hasLaunched, clock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(gate.hasLaunched)
            gate.revoke()
            do {
                let evidence = try await work.value
                XCTAssertNotNil(evidence.failedResult, "Revocation must prevent successful evidence.")
            } catch {
                XCTAssertTrue(true)
            }
        }
    }

    func testMissingTargetAndExecutableFromCheckoutAreRejected() async throws {
        try await withRepository { _, repository, candidate in
            let wrongTarget = try Verification.Candidate(
                projectID: candidate.projectID, commit: candidate.commit,
                targetCommit: String(repeating: "a", count: candidate.commit.count),
                remote: candidate.remote, targetBranch: candidate.targetBranch
            )
            let policy = try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path, commands: [command("/usr/bin/true", [])]
            )
            do {
                _ = try await HydraCandidateVerifier.verify(wrongTarget, policy: policy, repository: repository)
                XCTFail("An unknown target commit must prevent verification.")
            } catch is HydraCandidateVerifier.Rejected {}
            let local = repository.appending(path: "validator")
            try writeExecutable("#!/bin/sh\nexit 0\n", to: local)
            XCTAssertThrowsError(try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path,
                commands: [command(local.path, [])]
            ))
        }
    }

    func testTimeoutCannotProduceSuccessfulEvidence() async throws {
        try await withRepository { _, repository, candidate in
            let policy = try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path, commands: [command("/bin/sleep", ["30"], timeout: 1)]
            )
            do {
                _ = try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository)
                XCTFail("A timed-out process must block publication.")
            } catch let error as HydraCandidateVerifier.Rejected {
                XCTAssertEqual(error, .timedOut("Validator"))
            }
        }
    }

    func testCancellationCannotProduceEvidence() async throws {
        try await withRepository { _, repository, candidate in
            let policy = try Verification.Policy(
                projectID: candidate.projectID, repositoryPath: repository.path, commands: [command("/bin/sleep", ["30"])]
            )
            let verification = Task { try await HydraCandidateVerifier.verify(candidate, policy: policy, repository: repository) }
            verification.cancel()
            do {
                _ = try await verification.value
                XCTFail("Cancellation must block publication.")
            } catch is CancellationError {}
        }
    }

    private func command(
        _ executable: String, _ arguments: [String], name: String = "Validator", timeout: Int = 120
    ) throws -> Verification.Command {
        try Verification.Command(name: name, executable: executable, arguments: arguments, timeoutSeconds: timeout)
    }

    private func writeExecutable(_ contents: String, to url: URL) throws {
        try Data(contents.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func withRepository(
        _ body: (Git, URL, Verification.Candidate) async throws -> Void
    ) async throws {
        let repository = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: repository) }
        let git = Git(repository.path)
        try Git.check(await git.run(["init", "--initial-branch=main"]))
        try Git.check(await git.run(["config", "user.name", "Fixture"]))
        try Git.check(await git.run(["config", "user.email", "fixture@example.invalid"]))
        let file = repository.appending(path: "tracked.txt")
        try Data("target\n".utf8).write(to: file)
        try Git.check(await git.run(["add", "--", "tracked.txt"]))
        try Git.check(await git.run(["commit", "-m", "target"]))
        let target = try await git.commitHash()
        try Data("candidate\n".utf8).write(to: file)
        let tree = try await git.captureTree(paths: ["tracked.txt"])
        let commit = try await git.commitWork(tree, parent: target, message: "candidate without a branch")
        try Data("user edit\n".utf8).write(to: file)
        let candidate = try Verification.Candidate(
            projectID: UUID(), commit: commit, targetCommit: target, remote: "https://example.invalid/fixture", targetBranch: "main"
        )
        try await body(git, repository, candidate)
    }
}
