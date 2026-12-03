/**
 * [INPUT]: Uses the Git service and temporary repositories with local Git only.
 * [OUTPUT]: Checks safe worktree cleanup and preservation of local edits.
 * [POS]: Exercises Git through the application's production command wrapper.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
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
