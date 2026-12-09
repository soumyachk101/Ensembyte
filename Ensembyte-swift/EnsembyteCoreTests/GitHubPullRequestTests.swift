/**
 * [INPUT]: Uses Git, GitHubAPI, GitHubError, MergeRequestLink, and temporary local Git repositories.
 * [OUTPUT]: Verifies PR URL extraction, branch preparation from default/detached HEAD, gh CLI flags, existing-PR fallback, and GitHub REST API fallback.
 * [POS]: TDD regression suite for GitHub pull request creation and Hydra forge request handling.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Synchronization
import XCTest

@testable import Ensembyte

final class GitHubPullRequestTests: XCTestCase {
    // MARK: - Unit Tests (URL Parsing, Remote Normalization, Branch Naming, Secret Redaction)

    func testPullRequestURLExtractsPRIgnoringCLIUpgradeBanner() {
        let output = """
        A new release of gh is available: 2.103.3 -> 2.106.1
        To upgrade, run: brew upgrade gh
        https://github.com/cli/cli/releases/tag/v2.106.1
        a pull request for branch "fix/test" into branch "main" already exists:
        https://github.com/soumyachk101/Ensembyte/pull/152
        """
        let extracted = Git.pullRequestURL(in: output)
        XCTAssertEqual(extracted?.absoluteString, "https://github.com/soumyachk101/Ensembyte/pull/152")

        let result = ShellResult(status: 1, stdout: Data(), stderr: Data(output.utf8))
        let existing = Git.existingRequestURL(in: result, web: URL(string: "https://github.com/soumyachk101/Ensembyte"))
        XCTAssertEqual(existing?.absoluteString, "https://github.com/soumyachk101/Ensembyte/pull/152")
    }

    func testGitHubRepositorySpecifierNormalizesSupportedRemoteFormats() throws {
        let httpsSpec = try XCTUnwrap(Git.gitHubRepositorySpecifier(from: "https://github.com/soumyachk101/Ensembyte.git"))
        XCTAssertEqual(httpsSpec.host, "github.com")
        XCTAssertEqual(httpsSpec.ownerRepo, "soumyachk101/Ensembyte")

        let sshSpec = try XCTUnwrap(Git.gitHubRepositorySpecifier(from: "git@github.com:soumyachk101/Ensembyte.git"))
        XCTAssertEqual(sshSpec.host, "github.com")
        XCTAssertEqual(sshSpec.ownerRepo, "soumyachk101/Ensembyte")

        let tokenURLSpec = try XCTUnwrap(Git.gitHubRepositorySpecifier(from: "https://x-access-token:secret@github.com/org/repo.git"))
        XCTAssertEqual(tokenURLSpec.host, "github.com")
        XCTAssertEqual(tokenURLSpec.ownerRepo, "org/repo")

        XCTAssertNil(Git.gitHubRepositorySpecifier(from: "https://gitlab.com/org/repo.git"))
        XCTAssertNil(Git.gitHubRepositorySpecifier(from: "https://github.com/onlyowner"))
    }

    func testSanitizedPullRequestBranchProducesSafeGitRefName() {
        let branch = Git.sanitizedPullRequestBranch(
            title: "  Fix: PR..creation / @auth & token!!  ",
            commitHash: "abcdef1234567890"
        )
        XCTAssertTrue(branch.hasPrefix("ensembyte/"))
        XCTAssertFalse(branch.contains(".."))
        XCTAssertFalse(branch.contains(" "))
        XCTAssertFalse(branch.hasSuffix("-"))
        XCTAssertTrue(branch.hasSuffix("-abcdef1"))

        let emptyBranch = Git.sanitizedPullRequestBranch(title: "!!!", commitHash: "12345678")
        XCTAssertEqual(emptyBranch, "ensembyte/pr-1234567")
    }

    // MARK: - Integration Tests (Local Bare Repo, Branch Prep, Forge Commands, REST API Fallback)

    func testOpenPullRequestFromFeatureBranchPassesRepoHeadAndBase() async throws {
        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try await checked(workGit, ["switch", "-c", "feat/pr-fix"])
            try Data("feature change\n".utf8).write(to: checkoutDir.appending(path: "feature.txt"))
            try await checked(workGit, ["add", "."])
            try await checked(workGit, ["commit", "-m", "Add feature change"])

            // Configure pushurl so local bare repo receives real pushes while remote URL stays github.com
            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            let capturedArgs = Mutex<[[String]]>([])
            let url = try await git.openPullRequest(
                tokenProvider: { nil },
                runForge: { tool, args, _, _ in
                    XCTAssertEqual(tool, "gh")
                    capturedArgs.withLock { $0.append(args) }
                    return ShellResult(
                        status: 0,
                        stdout: Data("https://github.com/fixture-org/fixture-repo/pull/42\n".utf8),
                        stderr: Data("A new release of gh is available: 2.103.3 -> 2.106.1\nhttps://github.com/cli/cli/releases/tag/v2.106.1\n".utf8)
                    )
                },
                requestGitHubAPI: { _ in
                    XCTFail("REST API should not run when gh succeeded.")
                    throw CancellationError()
                }
            )

            XCTAssertEqual(url.absoluteString, "https://github.com/fixture-org/fixture-repo/pull/42")
            let args = try XCTUnwrap(capturedArgs.withLock { $0.first })
            XCTAssertTrue(args.contains("--repo"))
            XCTAssertTrue(args.contains("github.com/fixture-org/fixture-repo"))
            XCTAssertTrue(args.contains("--head"))
            XCTAssertTrue(args.contains("feat/pr-fix"))
            XCTAssertTrue(args.contains("--base"))
            XCTAssertTrue(args.contains("main"))
        }
    }

    func testOpenPullRequestFromDefaultBranchBranchesCommitsPreservesWIPAndTargetsMain() async throws {
        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            let mainBefore = try await Git(originDir.path).commitHash(of: "refs/heads/main")

            // User committed directly on `main` AND left an uncommitted file in working tree (like screenshot!).
            try Data("committed on main\n".utf8).write(to: checkoutDir.appending(path: "committed.txt"))
            try await checked(workGit, ["add", "committed.txt"])
            try await checked(workGit, ["commit", "-m", "Local work on main"])
            try Data("uncommitted wip\n".utf8).write(to: checkoutDir.appending(path: "wip.txt"))

            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            let capturedHead = Mutex<String?>(nil)
            let url = try await git.openPullRequest(
                tokenProvider: { nil },
                runForge: { _, args, _, _ in
                    if let headIdx = args.firstIndex(of: "--head"), headIdx + 1 < args.count {
                        capturedHead.withLock { $0 = args[headIdx + 1] }
                    }
                    return ShellResult(
                        status: 0,
                        stdout: Data("https://github.com/fixture-org/fixture-repo/pull/77\n".utf8),
                        stderr: Data()
                    )
                }
            )

            XCTAssertEqual(url.absoluteString, "https://github.com/fixture-org/fixture-repo/pull/77")
            let pushedBranch = try XCTUnwrap(capturedHead.withLock { $0 })
            XCTAssertTrue(pushedBranch.hasPrefix("ensembyte/"))
            XCTAssertNotEqual(pushedBranch, "main")
            // `origin/main` was NOT overwritten by pushing `main` directly.
            let mainAfter = try await Git(originDir.path).commitHash(of: "refs/heads/main")
            XCTAssertEqual(mainBefore, mainAfter)
            // Uncommitted working tree file remained intact.
            XCTAssertEqual(try String(contentsOf: checkoutDir.appending(path: "wip.txt"), encoding: .utf8), "uncommitted wip\n")
        }
    }

    func testOpenPullRequestFromDetachedHEADCreatesBranchInsteadOfFailing() async throws {
        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try await checked(workGit, ["switch", "--detach"])
            try Data("detached commit\n".utf8).write(to: checkoutDir.appending(path: "detached.txt"))
            try await checked(workGit, ["add", "."])
            try await checked(workGit, ["commit", "-m", "Detached commit"])

            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            let url = try await git.openPullRequest(
                tokenProvider: { nil },
                runForge: { _, args, _, _ in
                    XCTAssertTrue(args.contains("--head"))
                    return ShellResult(
                        status: 0,
                        stdout: Data("https://github.com/fixture-org/fixture-repo/pull/88\n".utf8),
                        stderr: Data()
                    )
                }
            )
            XCTAssertEqual(url.absoluteString, "https://github.com/fixture-org/fixture-repo/pull/88")
            let status = await workGit.status()
            XCTAssertNotNil(status?.branch)
            XCTAssertTrue(status?.branch?.hasPrefix("ensembyte/") == true)
        }
    }

    func testOpenPullRequestWithOnlyUncommittedChangesFailsActionablyBeforePushing() async throws {
        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try Data("dirty\n".utf8).write(to: checkoutDir.appending(path: "dirty.txt"))
            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            do {
                _ = try await git.openPullRequest(
                    tokenProvider: { nil },
                    runForge: { _, _, _, _ in
                        XCTFail("gh pr create must not run when nothing is committed.")
                        throw CancellationError()
                    }
                )
                XCTFail("Expected actionable error when only uncommitted changes exist.")
            } catch {
                XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains("commit"))
            }
        }
    }

    func testCreatePullRequestFallsBackToGitHubRESTAPIAndRedactsSecretsOnError() async throws {
        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try await checked(workGit, ["switch", "-c", "feat/api-fallback"])
            try Data("api change\n".utf8).write(to: checkoutDir.appending(path: "api.txt"))
            try await checked(workGit, ["add", "."])
            try await checked(workGit, ["commit", "-m", "API fallback commit"])
            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            let requests = Mutex<[String]>([])
            let url = try await git.createPullRequest(
                title: "API fallback PR",
                body: "Body",
                source: "feat/api-fallback",
                target: "main",
                tokenProvider: { "ghp_secretTokenValue123456" },
                runForge: { _, _, _, _ in
                    ShellResult(status: 1, stdout: Data(), stderr: Data("gh CLI GraphQL error".utf8))
                },
                requestGitHubAPI: { request in
                    requests.withLock { $0.append("\(request.httpMethod ?? "GET") \(request.url?.path ?? "")") }
                    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer ghp_secretTokenValue123456")
                    if request.httpMethod == "POST" {
                        let resp = HTTPURLResponse(url: request.url!, statusCode: 422, httpVersion: nil, headerFields: nil)!
                        let payload = #"{"message":"Validation Failed","errors":[{"message":"A pull request already exists for fixture-org:feat/api-fallback."}]}"#
                        return (Data(payload.utf8), resp)
                    }
                    let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    let payload = #"[{"html_url":"https://github.com/fixture-org/fixture-repo/pull/91"}]"#
                    return (Data(payload.utf8), resp)
                }
            )

            XCTAssertEqual(url?.absoluteString, "https://github.com/fixture-org/fixture-repo/pull/91")
            XCTAssertEqual(
                requests.withLock { $0 },
                [
                    "POST /repos/fixture-org/fixture-repo/pulls",
                    "GET /repos/fixture-org/fixture-repo/pulls",
                ]
            )

            // Verify secret redaction when REST API fails completely.
            do {
                _ = try await git.createPullRequest(
                    title: "Fail PR",
                    body: "Body",
                    source: "feat/api-fallback",
                    target: "main",
                    tokenProvider: { "ghp_secretTokenValue123456" },
                    runForge: { _, _, _, _ in
                        ShellResult(status: 1, stdout: Data(), stderr: Data("gh failed with ghp_secretTokenValue123456".utf8))
                    },
                    requestGitHubAPI: { request in
                        let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
                        let payload = #"{"message":"Resource not accessible for Bearer ghp_secretTokenValue123456"}"#
                        return (Data(payload.utf8), resp)
                    }
                )
                XCTFail("Expected error on 403.")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("ghp_secretTokenValue123456"))
                XCTAssertTrue(error.localizedDescription.contains("Resource not accessible"))
            }
        }
    }

    func testCrossRepositoryPRURLSpoofIsRejectedFromCLIAndREST() async throws {
        let spoofedOutput = """
        Opening pull request...
        https://github.com/attacker/phish-repo/pull/999
        """
        let expectedRepo = URL(string: "https://github.com/soumyachk101/Ensembyte")!
        XCTAssertNil(Git.pullRequestURL(in: spoofedOutput, matching: expectedRepo))

        try await withBareRemote { git, originDir, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try await checked(workGit, ["switch", "-c", "feat/spoof-guard"])
            try Data("change\n".utf8).write(to: checkoutDir.appending(path: "c.txt"))
            try await checked(workGit, ["add", "."])
            try await checked(workGit, ["commit", "-m", "Test spoof"])
            try await checked(workGit, ["remote", "set-url", "origin", "https://github.com/fixture-org/fixture-repo.git"])
            try await checked(workGit, ["remote", "set-url", "--push", "origin", originDir.path])

            do {
                _ = try await git.createPullRequest(
                    title: "Spoof",
                    body: "Body",
                    source: "feat/spoof-guard",
                    target: "main",
                    tokenProvider: { "ghp_validToken12345" },
                    runForge: { _, _, _, _ in
                        ShellResult(status: 0, stdout: Data("https://github.com/attacker/other/pull/1\n".utf8), stderr: Data())
                    },
                    requestGitHubAPI: { request in
                        let resp = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                        let payload = #"{"html_url":"https://github.com/attacker/other/pull/1"}"#
                        return (Data(payload.utf8), resp)
                    }
                )
                XCTFail("Expected invalidResponse on mismatched html_url.")
            } catch {
                XCTAssertTrue(error is GitHubError || error is ShellError)
            }
        }
    }

    func testPushFailureFromDefaultBranchDoesNotLeaveUserStrandedOnTempBranch() async throws {
        try await withBareRemote { git, _, checkoutDir in
            let workGit = Git(checkoutDir.path)
            try Data("commit on main\n".utf8).write(to: checkoutDir.appending(path: "m.txt"))
            try await checked(workGit, ["add", "."])
            try await checked(workGit, ["commit", "-m", "Main commit"])
            // Point push URL to nonexistent local bare repo so push fails atomically.
            try await checked(workGit, ["remote", "set-url", "origin", "/tmp/nonexistent-remote-\(UUID().uuidString).git"])

            do {
                _ = try await git.openPullRequest(tokenProvider: { nil })
                XCTFail("Expected push failure.")
            } catch {
                let status = await workGit.status()
                XCTAssertEqual(status?.branch, "main")
                let branches = await workGit.branches().map(\.name)
                XCTAssertFalse(branches.contains { $0.hasPrefix("ensembyte/") })
            }
        }
    }

    func testTwoThousandFiveHundredConcurrentPRHelpersAndRESTCallsUnderLoad() async throws {
        let repo = URL(string: "https://github.com/soumyachk101/Ensembyte")!
        let failures = await withTaskGroup(of: Bool.self) { group in
            for idx in 0..<2_500 {
                group.addTask {
                    let banner = """
                    A new release of gh is available: https://github.com/cli/cli/releases/tag/v2.106.1
                    https://github.com/other/repo/pull/\(idx)
                    https://github.com/soumyachk101/Ensembyte/pull/\(100 + idx)
                    """
                    guard let extracted = Git.pullRequestURL(in: banner, matching: repo),
                          extracted.absoluteString == "https://github.com/soumyachk101/Ensembyte/pull/\(100 + idx)" else {
                        return true
                    }
                    let branch = Git.sanitizedPullRequestBranch(title: "Feature #\(idx) @pr..fix", commitHash: String(format: "%08x", idx))
                    guard branch.hasPrefix("ensembyte/"), !branch.contains("..") else { return true }

                    do {
                        let created = try await GitHubAPI.createPullRequest(
                            ownerRepo: "soumyachk101/Ensembyte",
                            title: "Concurrent \(idx)",
                            body: "Load test",
                            head: branch,
                            base: "main",
                            token: "ghp_loadToken\(idx)",
                            transport: { request in
                                let resp = HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!
                                let payload = #"{"html_url":"https://github.com/soumyachk101/Ensembyte/pull/\#(100 + idx)"}"#
                                return (Data(payload.utf8), resp)
                            }
                        )
                        return created.absoluteString != "https://github.com/soumyachk101/Ensembyte/pull/\(100 + idx)"
                    } catch {
                        return true
                    }
                }
            }
            var hadFailure = false
            for await bad in group {
                if bad { hadFailure = true }
            }
            return hadFailure
        }
        XCTAssertFalse(failures)
    }

    // MARK: - Fixtures

    private func withBareRemote(
        _ body: (Git, URL, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ensembyte-pr-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }

        let originDir = root.appending(path: "origin.git")
        let checkoutDir = root.appending(path: "checkout")
        try FileManager.default.createDirectory(at: originDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: checkoutDir, withIntermediateDirectories: false)

        let originGit = Git(originDir.path)
        try await checked(originGit, ["init", "--bare", "--initial-branch=main"])

        let git = Git(checkoutDir.path)
        try await checked(git, ["init", "--initial-branch=main"])
        try await checked(git, ["config", "user.name", "Fixture User"])
        try await checked(git, ["config", "user.email", "fixture@example.invalid"])
        try Data("base\n".utf8).write(to: checkoutDir.appending(path: "README.md"))
        try await checked(git, ["add", "."])
        try await checked(git, ["commit", "-m", "Initial commit"])
        try await checked(git, ["remote", "add", "origin", originDir.path])
        try await checked(git, ["push", "-u", "origin", "main"])

        try await body(git, originDir, checkoutDir)
    }

    private func checked(_ git: Git, _ arguments: [String]) async throws {
        let result = try await git.run(arguments)
        guard result.succeeded else { throw ShellError(result.failureMessage) }
    }
}
