/**
 * [INPUT]: Uses the provider account probe, ChatThread coding, and synthetic CLI fixtures.
 * [OUTPUT]: Exercises principal equality, exact account scoping, and legacy metadata.
 * [POS]: Tests continuation identity without live providers or credential files.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ProviderAccountPrincipalTests: XCTestCase {
    @MainActor
    func testSameLoginSurvivesRefreshAndDifferentLoginChangesPrincipalInSameSlot() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let executable = try workspace.writeCLI(Self.cli)
        let account = ProviderAccount(provider: .codex, home: workspace.directory.path)
        let environment = workspace.environment.merging(["CODEX_HOME": workspace.directory.path]) { _, scoped in scoped }

        try Self.writeAccount(
            #"{"account":{"type":"chatgpt","email":"before@example.test","planType":"plus"},"userId":"fixture-subject-a"}"#,
            in: workspace
        )
        let before = await ProviderRegistry.probeContinuationPrincipal(
            for: account, executable: executable, environment: environment, directory: workspace.directory
        )
        let original = try XCTUnwrap(before)

        try Self.writeAccount(
            #"{"account":{"type":"chatgpt","email":"after@example.test","planType":"pro"},"userId":"fixture-subject-a"}"#,
            in: workspace
        )
        let refreshed = await ProviderRegistry.probeContinuationPrincipal(
            for: account, executable: executable, environment: environment, directory: workspace.directory
        )
        XCTAssertEqual(refreshed, original)

        try Self.writeAccount(
            #"{"account":{"type":"chatgpt","email":"after@example.test","planType":"pro"},"userId":"fixture-subject-b"}"#,
            in: workspace
        )
        let replaced = await ProviderRegistry.probeContinuationPrincipal(
            for: account, executable: executable, environment: environment, directory: workspace.directory
        )
        XCTAssertNotEqual(try XCTUnwrap(replaced), original)

        var thread = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.providerAccountID = account.id
        thread.providerAccountPrincipal = original
        let encoded = try JSONEncoder().encode(thread)
        let persisted = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(persisted.contains("fixture-subject-a"))
        XCTAssertFalse(persisted.contains("before@example.test"))
        XCTAssertFalse(persisted.contains(workspace.directory.path))
        XCTAssertEqual(try JSONDecoder().decode(ChatThread.self, from: encoded).providerAccountPrincipal, original)
    }

    @MainActor
    func testUnavailableIdentityAndUnscopedProbeAreUnverifiable() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let executable = try workspace.writeCLI(Self.cli)
        let account = ProviderAccount(provider: .codex, home: workspace.directory.path)
        let environment = workspace.environment.merging(["CODEX_HOME": workspace.directory.path]) { _, scoped in scoped }

        for metadata in [
            #"{"account":{"type":"chatgpt","email":"fixture@example.test"}}"#,
            #"{"account":{"type":"chatgpt"},"userId":" "}"#,
            #"{"account":null,"userId":"fixture-subject-a"}"#,
            #"{"account":{"type":"apiKey"},"userId":"fixture-subject-a"}"#,
        ] {
            try Self.writeAccount(metadata, in: workspace)
            let principal = await ProviderRegistry.probeContinuationPrincipal(
                for: account, executable: executable, environment: environment, directory: workspace.directory
            )
            XCTAssertNil(principal)
        }

        try Self.writeAccount(#"{"account":{"type":"chatgpt"},"userId":"fixture-subject-a"}"#, in: workspace)
        let otherAccount = ProviderAccount(provider: .codex, home: workspace.directory.appending(path: "other").path)
        let wrongHome = await ProviderRegistry.probeContinuationPrincipal(
            for: otherAccount, executable: executable, environment: environment, directory: workspace.directory
        )
        XCTAssertNil(wrongHome)

        let grok = ProviderAccount(provider: .grok, home: workspace.directory.path)
        let grokEnvironment = environment.merging(["GROK_HOME": workspace.directory.path]) { _, scoped in scoped }
        let unsupported = await ProviderRegistry.probeContinuationPrincipal(
            for: grok, executable: executable, environment: grokEnvironment, directory: workspace.directory
        )
        XCTAssertNil(unsupported)
    }

    func testLegacyThreadKeepsAccountSlotAndSessionWithoutPrincipal() throws {
        let data = Data("""
            {"id":"00000000-0000-0000-0000-000000000001",
             "projectID":"00000000-0000-0000-0000-000000000002",
             "providerAccountID":"00000000-0000-0000-0000-000000000003",
             "providerSessionID":"fixture-session"}
            """.utf8)
        let thread = try JSONDecoder().decode(ChatThread.self, from: data)
        XCTAssertEqual(thread.providerAccountID, UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        XCTAssertEqual(thread.providerSessionID, "fixture-session")
        XCTAssertNil(thread.providerAccountPrincipal)

        var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        metadata["providerAccountPrincipal"] = "invalid"
        let invalid = try JSONSerialization.data(withJSONObject: metadata)
        XCTAssertNil(try JSONDecoder().decode(ChatThread.self, from: invalid).providerAccountPrincipal)
    }

    private static func writeAccount(_ metadata: String, in workspace: TemporaryTestWorkspace) throws {
        try Data(metadata.utf8).write(to: workspace.directory.appending(path: "fixture-account.json"), options: .atomic)
    }

    private static let cli = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        while IFS= read -r request; do
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"account/read"'*)
                    case "$request" in *'"refreshToken":false'*) ;; *) exit 3 ;; esac
                    result=$(/bin/cat "${CODEX_HOME:?}/fixture-account.json") || exit 3
                    ;;
                *) exit 4 ;;
            esac
            id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$id" ] || exit 5
            printf '{"id":%s,"result":%s}\n' "$id" "$result"
        done
        """#
}
