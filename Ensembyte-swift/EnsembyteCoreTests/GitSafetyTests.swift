/**
 * [INPUT]: Uses the Git service and temporary repositories with local Git only.
 * [OUTPUT]: Checks safe worktree cleanup and preservation of local edits.
 * [POS]: Exercises Git through the application's production command wrapper.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Synchronization
import XCTest

@testable import Ensembyte

final class GitSafetyTests: XCTestCase {
  func testCleanupPreservesUntrackedWorktreeFile() async throws {
    try await withWorktree { git, worktree in
      let file = worktree.appending(path: "untracked.txt")
      try Data("keep this new file".utf8).write(to: file)
      do {
        try await git.removeWorktree(at: worktree.path)
        XCTFail("A worktree with untracked content must stay registered.")
      } catch {
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep this new file")
      }
    }
  }

  func testCleanupPreservesStagedAndUnstagedWorktreeEdits() async throws {
    try await withWorktree { git, worktree in
      let file = worktree.appending(path: "tracked.txt")
      let head = Git(worktree.path)
      try Data("staged".utf8).write(to: file)
      try await checked(head, ["add", "--", "tracked.txt"])
      try Data("unstaged".utf8).write(to: file)
      do {
        try await git.removeWorktree(at: worktree.path)
        XCTFail("A dirty worktree must stay registered.")
      } catch {
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "unstaged")
        let staged = try await head.output(["show", ":tracked.txt"])
        XCTAssertEqual(staged, "staged")
      }
    }
  }

  func testCleanupRemovesCleanWorktree() async throws {
    try await withWorktree { git, worktree in
      try await git.removeWorktree(at: worktree.path)
      XCTAssertFalse(FileManager.default.fileExists(atPath: worktree.path))
    }
  }

  func testLandingRejectsBranchChangedInTheSameWorktree() async throws {
    try await withWorktree { _, worktree in
      let git = Git(worktree.path)
      let file = worktree.appending(path: "tracked.txt")
      let target = try await git.hydraLandingTarget()
      try Data("candidate".utf8).write(to: file)
      let patch = try await git.output(["diff", "--binary"])
      try await checked(git, ["restore", "--", "tracked.txt"])
      try await checked(git, ["switch", "-c", "replacement"])

      do {
        _ = try await git.apply(patch, landingTarget: target)
        XCTFail("A patch must stay bound to its recorded branch.")
      } catch is GitLandingTarget.Rejected {
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
      }
    }
  }

  func testLandingRejectsGitOperationStartedAfterTargetCapture() async throws {
    try await withWorktree { _, worktree in
      let git = Git(worktree.path)
      let file = worktree.appending(path: "tracked.txt")
      let target = try await git.hydraLandingTarget()
      try Data("candidate".utf8).write(to: file)
      let patch = try await git.output(["diff", "--binary"])
      try await checked(git, ["restore", "--", "tracked.txt"])
      let mergeHead = try await git.output(["rev-parse", "--path-format=absolute", "--git-path", "MERGE_HEAD"])
      let head = try await git.commitHash()
      try Data(head.utf8).write(to: URL(fileURLWithPath: mergeHead.trimmingCharacters(in: .newlines)))

      do {
        _ = try await git.apply(patch, landingTarget: target)
        XCTFail("A Git operation started after the claim must prevent apply.")
      } catch is GitLandingTarget.Rejected {
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
      }
    }
  }

  func testLandingRejectsBranchTipMovedWithoutChangingItsName() async throws {
    try await withWorktree { _, worktree in
      let git = Git(worktree.path)
      let file = worktree.appending(path: "tracked.txt")
      let target = try await git.hydraLandingTarget()
      try Data("candidate".utf8).write(to: file)
      let patch = try await git.output(["diff", "--binary"])
      try await checked(git, ["restore", "--", "tracked.txt"])
      try await checked(git, ["commit", "--allow-empty", "-m", "Branch moved"])
      do {
        _ = try await git.apply(patch, landingTarget: target)
        XCTFail("The landing must reject a new HEAD even on the same branch.")
      } catch is GitLandingTarget.Rejected {
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
      }
    }
  }

  func testLandingIdentityDistinguishesReplacementAtTheSamePathAndBranch() async throws {
    try await withWorktree { git, worktree in
      let target = try await Git(worktree.path).hydraLandingTarget()
      let old = worktree.deletingLastPathComponent().appending(path: "moved-worktree")
      try await checked(git, ["worktree", "move", worktree.path, old.path])
      try await checked(Git(old.path), ["switch", "--detach"])
      try await checked(git, ["worktree", "add", worktree.path, "fixture-worktree"])
      let replacement = try await Git(worktree.path).hydraLandingTarget()

      XCTAssertEqual(target.reference, replacement.reference)
      XCTAssertNotEqual(target.identity, replacement.identity)
    }
  }

  func testLandingEvidenceRejectsUnrelatedDestinationChanges() async throws {
    try await withWorktree { _, worktree in
      let git = Git(worktree.path)
      let target = try await git.hydraLandingTarget()
      let before = try await git.captureTree()
      let file = worktree.appending(path: "tracked.txt")
      try Data("candidate".utf8).write(to: file)
      let patch = try await git.output(["diff", "--binary"])
      let expected = try await git.expectedHydraLandingTree(from: before, patch: patch, target: target)
      let observed = try await git.hydraLandingResult(expected: expected, target: target)
      let tree = try await git.captureTree()
      XCTAssertEqual(observed, tree)

      try Data("unrelated".utf8).write(to: worktree.appending(path: "other.txt"))
      do {
        _ = try await git.hydraLandingResult(expected: expected, target: target)
        XCTFail("Unrelated checkout changes must not become landing evidence.")
      } catch is GitLandingTarget.Rejected {}
      try FileManager.default.removeItem(at: worktree.appending(path: "other.txt"))
      try Data("candidate plus a concurrent edit".utf8).write(to: file)
      do {
        _ = try await git.hydraLandingResult(expected: expected, target: target)
        XCTFail("A concurrent change to the same path must not become landing evidence.")
      } catch is GitLandingTarget.Rejected {}
    }
  }

  func testExactRemoteLeasePreservesConcurrentBranchUpdate() async throws {
    try await withWorktree { git, worktree in
      let origin = Git(worktree.deletingLastPathComponent().appending(path: "origin.git").path)
      try await checked(git, ["init", "--bare", "--initial-branch=main", origin.directory.path])
      try await checked(git, ["remote", "add", "origin", origin.directory.path])
      try await checked(git, ["push", "origin", "main", "fixture-worktree"])
      let first = try await git.commitHash()
      let worktreeGit = Git(worktree.path)
      try await checked(worktreeGit, ["commit", "--allow-empty", "-m", "fixture remote update"])
      let moved = try await worktreeGit.commitHash()
      try await checked(worktreeGit, ["push", "origin", "fixture-worktree"])

      do {
        try await git.pushBranch("fixture-worktree", commit: first, expectingRemoteHead: first)
        XCTFail("The stale lease must reject the push.")
      } catch {
        let actual = try await origin.commitHash(of: "refs/heads/fixture-worktree")
        XCTAssertEqual(actual, moved)
      }
    }
  }

  func testOpeningRequestRequiresThePublishedBranchToRetainItsCandidate() async throws {
    try await withWorktree { git, worktree in
      let location = worktree.deletingLastPathComponent().appending(path: "origin.git").path
      try await checked(git, ["init", "--bare", "--initial-branch=main", location])
      try await checked(git, ["remote", "add", "origin", location])
      try await checked(git, ["push", "origin", "main", "fixture-worktree"])
      let head = try await git.commitHash()
      try await git.requireHydraPublicationHead("fixture-worktree", commit: head, origin: location)
      let moved = Git(worktree.path)
      try await checked(moved, ["commit", "--allow-empty", "-m", "Changed published head"])
      try await checked(moved, ["push", "origin", "fixture-worktree"])
      do {
        try await git.requireHydraPublicationHead("fixture-worktree", commit: head, origin: location)
        XCTFail("Request creation must stop if its published head changed.")
      } catch GitError.staleRemoteBranch {}
    }
  }

  func testRevokedPushAuthorizationNeverStartsTheRemoteWrite() async throws {
    try await withWorktree { git, worktree in
      let location = worktree.deletingLastPathComponent().appending(path: "origin.git").path
      try await checked(git, ["init", "--bare", "--initial-branch=main", location])
      try await checked(git, ["remote", "add", "origin", location])
      try await checked(git, ["push", "origin", "main"])
      let head = try await git.commitHash()
      let started = Mutex(false)
      do {
        try await git.pushBranch("fixture-worktree", commit: head, expectingRemoteHead: nil,
                                 authorizeEffect: { false }, didLaunchEffect: { started.withLock { $0 = true } })
        XCTFail("The remote process must not start after authorization was revoked.")
      } catch is CancellationError {
        XCTAssertFalse(started.withLock { $0 })
        let remote = try await git.remoteBranchHead("fixture-worktree", at: location)
        XCTAssertNil(remote)
      }
    }
  }

  func testPushGateRejectsRevocationAtTheProcessBoundary() async throws {
    try await withWorktree { git, worktree in
      let location = worktree.deletingLastPathComponent().appending(path: "origin.git").path
      try await checked(git, ["init", "--bare", "--initial-branch=main", location])
      try await checked(git, ["remote", "add", "origin", location])
      try await checked(git, ["push", "origin", "main"])
      let head = try await git.commitHash()
      let gate = HydraPublicationLaunchGate()
      do {
        try await git.pushBranch("fixture-worktree", commit: head, expectingRemoteHead: nil,
                                 authorizeEffect: { gate.revoke(); return true }, launchGate: gate)
        XCTFail("Earlier authorization must not let a revoked remote process start.")
      } catch is CancellationError {
        XCTAssertFalse(gate.hasLaunched)
        let remote = try await git.remoteBranchHead("fixture-worktree", at: location)
        XCTAssertNil(remote)
      }
    }
  }

  func testAutomatedPushRejectsRemoteDefaultBranch() async throws {
    try await withWorktree { git, worktree in
      let origin = Git(worktree.deletingLastPathComponent().appending(path: "origin.git").path)
      try await checked(git, ["init", "--bare", "--initial-branch=main", origin.directory.path])
      try await checked(git, ["remote", "add", "origin", origin.directory.path])
      try await checked(git, ["push", "origin", "main"])
      let first = try await git.commitHash()
      do {
        try await git.pushBranch("main", commit: first, expectingRemoteHead: first)
        XCTFail("An automated branch push must leave the default branch alone.")
      } catch {
        let actual = try await origin.commitHash(of: "refs/heads/main")
        XCTAssertEqual(actual, first)
      }
    }
  }

  func testAutomatedPushCreatesBranchOnlyWhenAbsent() async throws {
    try await withWorktree { git, worktree in
      let origin = Git(worktree.deletingLastPathComponent().appending(path: "origin.git").path)
      try await checked(git, ["init", "--bare", "--initial-branch=main", origin.directory.path])
      try await checked(git, ["remote", "add", "origin", origin.directory.path])
      try await checked(git, ["push", "origin", "main"])

      let first = try await git.commitHash()
      try await git.pushBranch("only-if-absent", commit: first, expectingRemoteHead: nil)
      let actual = try await origin.commitHash(of: "refs/heads/only-if-absent")
      XCTAssertEqual(actual, first)
    }
  }

  func testGitHubMergeUsesTheVerifiedCommit() async throws {
    try await withWorktree { git, _ in
      let remote = "https://github.com/fixture-org/fixture-repo.git"
      try await checked(git, ["remote", "add", "origin", remote])
      let link = try XCTUnwrap(
        MergeRequestLink(url: URL(string: "https://github.com/fixture-org/fixture-repo/pull/7")!))
      let forge = FixtureForge(head: "fixture-authorized-head")
      try await git.mergePullRequest(
        link, origin: remote, source: "fixture-worktree", target: "main",
        expectedHead: "fixture-authorized-head",
        runForge: { tool, args, directory, environment in
          try await forge.run(tool, args, directory, environment)
        }
      )
      let commands = await forge.commands
      XCTAssertEqual(commands.count, 2)
      XCTAssertEqual(commands.last?.suffix(2), ["--match-head-commit", "fixture-authorized-head"])
    }
  }

  func testGitHubMergeRejectsMismatchedHeadWithoutSubmitting() async throws {
    try await withWorktree { git, _ in
      let remote = "https://github.com/fixture-org/fixture-repo.git"
      try await checked(git, ["remote", "add", "origin", remote])
      let link = try XCTUnwrap(
        MergeRequestLink(url: URL(string: "https://github.com/fixture-org/fixture-repo/pull/7")!))
      let forge = FixtureForge(head: "fixture-different-head")
      do {
        try await git.mergePullRequest(
          link, origin: remote, source: "fixture-worktree", target: "main",
          expectedHead: "fixture-authorized-head",
          runForge: { tool, args, directory, environment in
            try await forge.run(tool, args, directory, environment)
          }
        )
        XCTFail("The forge must not receive a merge for a different revision.")
      } catch {
        let commands = await forge.commands
        XCTAssertEqual(commands.count, 1)
      }
    }
  }

  func testGitHubMergeRechecksAuthorizationAfterReadingExactRequest() async throws {
    try await withWorktree { git, _ in
      let remote = "https://github.com/fixture-org/fixture-repo.git"
      try await checked(git, ["remote", "add", "origin", remote])
      let link = try XCTUnwrap(
        MergeRequestLink(url: URL(string: "https://github.com/fixture-org/fixture-repo/pull/7")!))
      let forge = FixtureForge(head: "fixture-authorized-head")
      do {
        try await git.mergePullRequest(
          link, origin: remote, source: "fixture-worktree", target: "main",
          expectedHead: "fixture-authorized-head",
          authorizeEffect: { false },
          runForge: { tool, args, directory, environment in
            try await forge.run(tool, args, directory, environment)
          }
        )
        XCTFail("The forge must not receive a merge after the operation loses authorization.")
      } catch is CancellationError {
        let commands = await forge.commands
        XCTAssertEqual(commands.count, 1)
        XCTAssertEqual(commands.first?.prefix(2), ["pr", "view"])
      }
    }
  }

  private actor FixtureForge {
    let head: String
    private(set) var commands: [[String]] = []

    init(head: String) {
      self.head = head
    }

    func run(
      _ tool: String, _ arguments: [String], _ directory: URL, _ environment: [String: String]?
    ) throws -> ShellResult {
      commands.append(arguments)
      let response = """
        {"headRefOid":"\(head)","headRefName":"fixture-worktree","baseRefName":"main","isCrossRepository":false,"state":"OPEN"}
        """
      return ShellResult(status: 0, stdout: Data(response.utf8), stderr: Data())
    }
  }

  func testPublicationRequiresAnUnchangedCheckpointAndIndex() async throws {
    try await withWorktree { _, worktree in
      let head = Git(worktree.path)
      let file = worktree.appending(path: "tracked.txt")
      try Data("reported agent result".utf8).write(to: file)
      let checkpoint = try await head.captureTree(paths: ["tracked.txt"])
      let matching = try await head.hasReviewableChanges(paths: ["tracked.txt"], at: checkpoint)
      XCTAssertTrue(matching)

      try Data("later user input".utf8).write(to: file)
      let changed = try await head.hasReviewableChanges(paths: ["tracked.txt"], at: checkpoint)
      XCTAssertFalse(changed)

      try await checked(head, ["add", "--", "tracked.txt"])
      try Data("reported agent result".utf8).write(to: file)
      let staged = try await head.hasReviewableChanges(paths: ["tracked.txt"], at: checkpoint)
      XCTAssertFalse(staged)
      let stagedText = try await head.output(["show", ":tracked.txt"])
      XCTAssertEqual(stagedText, "later user input")
    }
  }

  func testCheckpointReviewKeepsTwoThousandConcurrentCandidateFiles() async throws {
    try await withWorktree { _, worktree in
      let head = Git(worktree.path)
      let paths = (0..<2_000).map { "candidate-\($0).txt" }
      try await withThrowingTaskGroup(of: Void.self) { group in
        for worker in 0..<32 {
          group.addTask {
            for index in stride(from: worker, to: paths.count, by: 32) {
              try Data("fixture".utf8).write(to: worktree.appending(path: paths[index]))
            }
          }
        }
        try await group.waitForAll()
      }
      let checkpoint = try await head.captureTree(paths: paths)
      let matching = try await head.hasReviewableChanges(paths: paths, at: checkpoint)
      XCTAssertTrue(matching)
      let latest = try XCTUnwrap(paths.last)
      try Data("later edit".utf8).write(to: worktree.appending(path: latest), options: .atomic)
      let after = try await head.hasReviewableChanges(paths: paths, at: checkpoint)
      XCTAssertFalse(after)
      XCTAssertEqual(
        try String(contentsOf: worktree.appending(path: latest), encoding: .utf8), "later edit")
    }
  }

  private func withWorktree(
    _ body: (Git, URL) async throws -> Void
  ) async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    defer { try? FileManager.default.removeItem(at: root) }
    let checkout = root.appending(path: "repo")
    let worktree = root.appending(path: "worktree")
    try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
    let git = Git(checkout.path)
    try await checked(git, ["init", "--initial-branch=main"])
    try await checked(git, ["config", "user.name", "Fixture User"])
    try await checked(git, ["config", "user.email", "fixture@example.invalid"])
    try Data("original".utf8).write(to: checkout.appending(path: "tracked.txt"))
    try await checked(git, ["add", "--", "tracked.txt"])
    try await checked(git, ["commit", "-m", "fixture"])
    try await git.addWorktree(at: worktree.path, branch: "fixture-worktree", base: nil)
    try await body(git, worktree)
  }

  private func checked(_ git: Git, _ arguments: [String]) async throws {
    let result = try await git.run(arguments)
    guard result.succeeded else { throw ShellError(result.failureMessage) }
  }
}
