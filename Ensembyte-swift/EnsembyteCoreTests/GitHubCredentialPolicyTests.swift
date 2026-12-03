/**
 * [INPUT]: Uses the GitHub credential overlay, installation token store, and error descriptions from Ensembyte.
 * [OUTPUT]: Tests the app's bundle policy, local Git credential selection, token expiry, and diagnostic redaction.
 * [POS]: Runs in EnsembyteCoreTests with synthetic credentials and an isolated Git configuration.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class GitHubCredentialPolicyTests: XCTestCase {
    private let credentialName = "GitHubAppPrivateKey"
    private let projectDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    func testAppAuthenticationDoesNotLookUpBundledCredential() throws {
        let source = projectDirectory.appendingPathComponent("Ensembyte/Services/Git/GitHubAppAuth.swift")
        let implementation = try String(contentsOf: source, encoding: .utf8)
        XCTAssertFalse(implementation.contains("\"\(credentialName)\""),
                       "GitHub App authentication must not look up the bundled key.")
    }

    func testAppSourceDoesNotOfferBundledCredentialForPackaging() async throws {
        let resourcePath = "Ensembyte/Resources/\(credentialName).pem"
        let indexed = try await Shell.run(
            URL(fileURLWithPath: "/usr/bin/git"), ["-c", "core.fsmonitor=false", "ls-files", "--", resourcePath],
            in: projectDirectory, environment: gitEnvironment(home: projectDirectory), input: Data(), timeout: 15
        )
        guard indexed.succeeded else {
            return XCTFail("Git could not list the app's resource path (exit \(indexed.status)).")
        }
        // The synchronized app group includes files on disk. The index also
        // identifies the resource when a sparse checkout omits it on purpose.
        let exists = FileManager.default.fileExists(atPath: projectDirectory.appendingPathComponent(resourcePath).path)
        XCTAssertTrue(indexed.trimmedOutput.isEmpty && !exists,
                      "The synchronized app source group must not contain the credential resource.")
    }

    func testHostedAppBundleDoesNotContainBundledCredential() throws {
        XCTAssertEqual(Bundle.main.bundleURL.pathExtension, "app")
        let resources = try XCTUnwrap(Bundle.main.resourceURL)
        let paths = try FileManager.default.subpathsOfDirectory(atPath: resources.path)
        XCTAssertFalse(paths.contains { ($0 as NSString).lastPathComponent == "\(credentialName).pem" },
                       "The hosted app must not contain the credential resource.")
    }

    func testUserTokenOverridesGitHelperOnlyForGitHub() async throws {
        let token = "fixture-user-token"
        let overlay = GitHubCredentials.humanOverlay(token: token)

        let github = try await credentialFill(host: "github.com", overlay: overlay)
        XCTAssertTrue(github.succeeded, "GitHub credential fill failed.")
        XCTAssertTrue(github.output.split(whereSeparator: \.isNewline).contains { $0 == "password=\(token)" },
                      "GitHub did not receive the configured user token.")

        let other = try await credentialFill(host: "example.invalid", overlay: overlay)
        XCTAssertTrue(other.succeeded, "Credential fill for an unrelated host failed.")
        XCTAssertTrue(other.output.split(whereSeparator: \.isNewline).contains("password=fixture-helper-token"),
                      "The ordinary Git helper did not supply the unrelated host's credential.")
    }

    func testGitHelperSuppliesCredentialWhenAppTokenIsAbsent() async throws {
        let result = try await credentialFill(host: "github.com", overlay: [:])
        XCTAssertTrue(result.succeeded, "Credential fill without an app token failed.")
        XCTAssertTrue(result.output.split(whereSeparator: \.isNewline).contains("password=fixture-helper-token"),
                      "The ordinary Git helper did not supply a credential.")
    }

    func testInstallationTokenIsUnavailableWhenMissingOrAtRefreshBoundary() {
        let expiresAt: TimeInterval = 2_000
        var store = GitHubAppAuth.BotTokenStore()
        store.upsert(.init(token: "fixture-installation-token", expiresAt: expiresAt), id: 7)

        XCTAssertNotNil(store.activeEntry(id: 7, now: expiresAt - 301))
        XCTAssertNil(store.activeEntry(id: 8, now: expiresAt - 301))
        XCTAssertNil(store.activeEntry(id: 7, now: expiresAt - 300))
        XCTAssertNil(store.activeEntry(id: 7, now: expiresAt))
    }

    func testGitHubErrorDescriptionRedactsBearerCredential() throws {
        let token = "fixture-bearer-token"
        let error = GitHubError.http(502, "Upstream error. Authorization: Bearer \(token)")
        let description = try XCTUnwrap(error.errorDescription)
        XCTAssertTrue(description.contains("502"))
        XCTAssertFalse(description.contains(token), "GitHub diagnostics exposed an authorization credential.")
    }

    func testCloneErrorDescriptionRedactsRemoteCredential() throws {
        let token = "fixture-url-token"
        let error = GitHubError.cloneFailed("fatal: unable to access https://fixture-user:\(token)@github.com/example/repo")
        let description = try XCTUnwrap(error.errorDescription)
        XCTAssertTrue(description.contains("fatal:"))
        XCTAssertFalse(description.contains(token), "Clone diagnostics exposed a remote credential.")
    }

    private func credentialFill(host: String, overlay: [String: String]) async throws -> ShellResult {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let config = home.appendingPathComponent("gitconfig")
        try """
        [credential]
            helper = "!f() { echo username=fixture-user; echo password=fixture-helper-token; }; f"
        """.write(to: config, atomically: true, encoding: .utf8)

        var environment = gitEnvironment(home: home)
        environment["GIT_CONFIG_GLOBAL"] = config.path
        environment.merge(overlay) { _, credential in credential }
        return try await Shell.run(
            URL(fileURLWithPath: "/usr/bin/git"), ["credential", "fill"], in: home,
            environment: environment, input: Data("protocol=https\nhost=\(host)\n\n".utf8), timeout: 5
        )
    }

    private func gitEnvironment(home: URL) -> [String: String] {
        [
            "HOME": home.path,
            "PATH": "/usr/bin:/bin",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
        ]
    }
}
