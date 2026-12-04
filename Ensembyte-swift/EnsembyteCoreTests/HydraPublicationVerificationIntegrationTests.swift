/**
 * [INPUT]: Uses the Hydra publication preflight and temporary Git repositories.
 * [OUTPUT]: Checks that base movement and human edits stop a verified candidate push.
 * [POS]: Exercises the App publication preflight at Git's final authorization callback.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class HydraPublicationVerificationIntegrationTests: XCTestCase {
    func testVerifiedPublicationPreflightAllowsAnUnchangedLocalPush() async throws {
        try await withCandidate { fixture in
            try await fixture.push()
            let published = try await fixture.git.remoteBranchHead("candidate", at: fixture.origin)
            XCTAssertEqual(published, fixture.candidate)
        }
    }

    func testRemoteTargetMovementStopsPublicationBeforePush() async throws {
        try await withCandidate { fixture in
            try await fixture.checked(["push", "origin", "\(fixture.candidate):refs/heads/main"])
            try await fixture.expectBlockedPush()
        }
    }

    func testHumanEditToCandidatePathStopsPublicationBeforePush() async throws {
        try await withCandidate { fixture in
            try Data("human edit\n".utf8).write(to: fixture.git.directory.appending(path: "tracked.txt"))
            try await fixture.expectBlockedPush()
        }
    }

    func testStagedHumanChangeStopsPublicationBeforePush() async throws {
        try await withCandidate { fixture in
            let edited = fixture.git.directory.appending(path: "tracked.txt")
            try Data("staged human edit\n".utf8).write(to: edited)
            try await fixture.checked(["add", "--", "tracked.txt"])
            try Data("candidate edit\n".utf8).write(to: edited)
            try await fixture.expectBlockedPush()
        }
    }

    func testUnrelatedHumanEditStaysInCheckoutDuringVerifiedPush() async throws {
        try await withCandidate { fixture in
            let edited = fixture.git.directory.appending(path: "unrelated.txt")
            try Data("keep this edit\n".utf8).write(to: edited)
            try await fixture.push()
            XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "keep this edit\n")
            let shipped = try await fixture.git.output(["show", "\(fixture.candidate):unrelated.txt"])
            XCTAssertEqual(shipped.trimmingCharacters(in: .newlines), "unrelated base")
        }
    }

    func testUnrelatedStagedFileNeverEntersCandidateTree() async throws {
        try await withCandidate { fixture in
            let edited = fixture.git.directory.appending(path: "unrelated.txt")
            try Data("human index edit\n".utf8).write(to: edited)
            try await fixture.checked(["add", "--", "unrelated.txt"])
            let tree = try await AppModel.hydraPublicationSourceTree(
                git: fixture.git, selectedPaths: ["tracked.txt"], checkoutHead: fixture.base
            )
            XCTAssertEqual(tree, fixture.sourceTree)
        }
    }

    func testRebaseUsesCapturedBytesAfterTheCheckoutChanges() async throws {
        try await withCandidate { fixture in
            let checkout = fixture.git.directory
            try Data("target edit\n".utf8).write(to: checkout.appending(path: "unrelated.txt"))
            let targetTree = try await fixture.git.captureTree(paths: ["unrelated.txt"])
            let target = try await fixture.git.commitWork(targetTree, parent: fixture.base, message: "Target")
            try Data("human edit\n".utf8).write(to: checkout.appending(path: "tracked.txt"))
            let rebased = try await fixture.git.hydraPublicationTree(
                sourceTree: fixture.sourceTree, checkoutHead: fixture.base, targetHead: target
            )
            let object = try XCTUnwrap(rebased)
            let candidateBytes = try await fixture.git.output(["show", "\(object):tracked.txt"])
            let targetBytes = try await fixture.git.output(["show", "\(object):unrelated.txt"])
            XCTAssertEqual(candidateBytes.trimmingCharacters(in: .newlines), "candidate edit")
            XCTAssertEqual(targetBytes.trimmingCharacters(in: .newlines), "target edit")
            XCTAssertEqual(try String(contentsOf: checkout.appending(path: "tracked.txt"), encoding: .utf8), "human edit\n")
        }
    }

    private struct Fixture: Sendable {
        let git: Git
        let origin: String
        let base: String
        let sourceTree: String
        let candidate: String

        func checked(_ arguments: [String]) async throws {
            try Git.check(await git.run(arguments))
        }

        func push() async throws {
            try await git.pushBranch("candidate", commit: candidate, expectingRemoteHead: nil, origin: origin, authorizeEffect: {
                await AppModel.hydraPublicationSnapshotIsCurrent(
                    git: git, origin: origin, target: "main", targetCommit: base,
                    checkoutHead: base, selectedPaths: ["tracked.txt"], sourceTree: sourceTree
                )
            })
        }

        func expectBlockedPush() async throws {
            do {
                try await push()
                XCTFail("A stale publication must be blocked.")
            } catch is CancellationError {}
            let published = try await git.remoteBranchHead("candidate", at: origin)
            XCTAssertNil(published)
        }
    }

    private func withCandidate(_ body: (Fixture) async throws -> Void) async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let directory = workspace.directory.appending(path: "checkout")
        let remote = workspace.directory.appending(path: "remote.git")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let git = Git(directory.path)
        try Git.check(await git.run(["init", "--initial-branch=main"]))
        try Git.check(await git.run(["init", "--bare", "--initial-branch=main", remote.path]))
        try Git.check(await git.run(["config", "user.name", "Hydra Fixture"]))
        try Git.check(await git.run(["config", "user.email", "fixture@example.invalid"]))
        try Git.check(await git.run(["config", "commit.gpgsign", "false"]))
        try Data("tracked base\n".utf8).write(to: directory.appending(path: "tracked.txt"))
        try Data("unrelated base\n".utf8).write(to: directory.appending(path: "unrelated.txt"))
        try Git.check(await git.run(["add", "--", "tracked.txt", "unrelated.txt"]))
        try Git.check(await git.run(["commit", "-m", "Base"]))
        let base = try await git.commitHash()
        try Git.check(await git.run(["remote", "add", "origin", remote.path]))
        try Git.check(await git.run(["push", "origin", "main"]))
        try Data("candidate edit\n".utf8).write(to: directory.appending(path: "tracked.txt"))
        let sourceTree = try await git.captureTree(paths: ["tracked.txt"])
        let candidate = try await git.commitWork(sourceTree, parent: base, message: "Candidate")
        try await body(.init(git: git, origin: remote.path, base: base, sourceTree: sourceTree, candidate: candidate))
    }
}
