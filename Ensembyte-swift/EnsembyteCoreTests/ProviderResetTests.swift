/**
 * [INPUT]: অস্থায়ী CLI থেকে Codex-এর কৃত্রিম কোটা, পরিচয় আর খরচের অনুরোধ।
 * [OUTPUT]: মালিক, workspace বা কার্ড বদলালে আর workspace ক্রেডিট ফুরোলে reset থামে কি না যাচাই করে।
 * [POS]: নেটওয়ার্ক বা ব্যক্তিগত লগইন ছাড়াই CodexSession-এর JSON-RPC ক্রম পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class ProviderResetTests: XCTestCase {
    private let account = #"{"account":{"type":"chatgpt"},"userId":"owner-a"}"#
    private let owner = ProviderAccountPrincipal(provider: .codex, subject: "owner-a")
    private let team = ProviderAccountPrincipal(provider: .codex, subject: "team-a")
    private let bank = #"{"availableCount":1,"credits":[{"id":"card-a","status":"available"}]}"#

    private func environment(_ workspace: TemporaryTestWorkspace, credits: String, identity: String) -> [String: String] {
        var env = workspace.environment
        env["IDENTITY"] = identity
        env["LIMITS"] = #"{"accountId":"team-a","rateLimits":{"primary":{"usedPercent":47}},"rateLimitResetCredits":\#(credits)}"#
        return env
    }

    private func trace(_ workspace: TemporaryTestWorkspace) throws -> String {
        try String(contentsOf: workspace.directory.appending(path: "calls"), encoding: .utf8)
    }

    func testCodexReadsOwnerOnlyForBankedResetsAndPreservesUsageIfUnverified() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI(Self.server)
        let empty = environment(workspace, credits: #"{"availableCount":0}"#, identity: account)
        let basic = try await CodexSession.readPlanLimits(executable: cli, environment: empty)
        XCTAssertNil(basic?.resetOwner)
        XCTAssertEqual(try trace(workspace), "connect limits ")

        let available = environment(workspace, credits: bank, identity: account)
        let verified = try await CodexSession.readPlanLimits(executable: cli, environment: available)
        XCTAssertEqual(verified?.resetOwner, try XCTUnwrap(owner))
        XCTAssertEqual(verified?.workspace, try XCTUnwrap(team))
        XCTAssertEqual(try trace(workspace), "connect limits connect limits owner ")

        let anonymous = environment(workspace, credits: bank, identity: "{}")
        let unverified = try await CodexSession.readPlanLimits(executable: cli, environment: anonymous)
        XCTAssertNil(unverified?.resetOwner)
        XCTAssertEqual(unverified?.windows.first?.percent, 47)
        XCTAssertEqual(unverified?.resetCredits?.availableCount, 1)
    }

    func testCodexRechecksSelectedCreditAndIdentityOnTheConnectionThatSpendsIt() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI(Self.server)
        let result = try await CodexSession.consumeResetCredit(
            executable: cli, environment: environment(workspace, credits: bank, identity: account),
            creditID: "card-a", expectedOwner: owner, expectedWorkspace: team
        )
        XCTAssertEqual(result, .reset)
        XCTAssertEqual(try trace(workspace), "connect limits owner card-a ")

        let unnamed = try await CodexSession.consumeResetCredit(
            executable: cli, environment: environment(workspace, credits: #"{"availableCount":1}"#, identity: account),
            creditID: nil, expectedOwner: owner, expectedWorkspace: team
        )
        XCTAssertEqual(unnamed, .reset)
        XCTAssertEqual(try trace(workspace), "connect limits owner card-a connect limits owner default ")
    }

    func testCodexWorkspaceBlockAtLastReadCannotSpendBankedReset() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI(Self.server)
        var env = environment(workspace, credits: bank, identity: account)
        env["LIMITS"] = #"{"accountId":"team-a","rateLimitReachedType":"workspace_owner_credits_depleted","rateLimits":{"primary":{"usedPercent":0}},"rateLimitResetCredits":\#(bank)}"#
        do {
            _ = try await CodexSession.consumeResetCredit(
                executable: cli, environment: env, creditID: "card-a", expectedOwner: owner, expectedWorkspace: team
            )
            XCTFail("Workspace credit exhaustion must not spend a usage reset.")
        } catch ResetCreditError.rejected { }
        let calls = try trace(workspace).split(separator: " ")
        XCTAssertTrue(calls.contains("limits"))
        XCTAssertTrue(calls.allSatisfy { ["connect", "limits", "owner"].contains(String($0)) })
    }

    func testOlderCodexWithoutWorkspaceRequiresSameNamedCardAndOwner() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI(Self.server)
        var env = environment(workspace, credits: bank, identity: account)
        env["LIMITS"] = #"{"rateLimitResetCredits":\#(bank)}"#
        let observed = try await CodexSession.readPlanLimits(executable: cli, environment: env)
        XCTAssertNil(observed?.workspace)
        XCTAssertEqual(observed?.resetOwner, try XCTUnwrap(owner))
        let result = try await CodexSession.consumeResetCredit(
            executable: cli, environment: env, creditID: "card-a", expectedOwner: owner, expectedWorkspace: nil
        )
        XCTAssertEqual(result, .reset)
        do {
            _ = try await CodexSession.consumeResetCredit(
                executable: cli, environment: env, creditID: "card-a", expectedOwner: owner, expectedWorkspace: team
            )
            XCTFail("Workspace disappeared before confirmation")
        } catch ResetCreditError.rejected { }
        env["LIMITS"] = #"{"rateLimitResetCredits":{"availableCount":1}}"#
        do {
            _ = try await CodexSession.consumeResetCredit(
                executable: cli, environment: env, creditID: nil, expectedOwner: owner, expectedWorkspace: nil
            )
            XCTFail("Anonymous reset without a workspace")
        } catch ResetCreditError.rejected { }
        let calls = try trace(workspace).split(separator: " ")
        XCTAssertEqual(calls.filter { $0 == "card-a" }.count, 1)
        XCTAssertFalse(calls.contains("default"))
    }

    func testCodexCannotSpendWithMissingOrChangedIdentityWorkspaceOrCredit() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI(Self.server)
        let other = ProviderAccountPrincipal(provider: .codex, subject: "different")
        let expired = #"{"availableCount":1,"credits":[{"id":"card-a","status":"available","expiresAt":12345}]}"#
        let cases: [(ProviderAccountPrincipal?, ProviderAccountPrincipal?, String, String, String?)] = [
            (other, team, account, bank, "card-a"),
            (owner, other, account, bank, "card-a"),
            (nil, team, account, bank, "card-a"),
            (owner, nil, account, bank, "card-a"),
            (owner, team, "{}", bank, "card-a"),
            (owner, team, #"{"account":{"type":"chatgpt"},"userId":"owner-a","accountId":"team-b"}"#, bank, "card-a"),
            (owner, team, account, #"{"availableCount":0}"#, "card-a"),
            (owner, team, account, expired, "card-a"),
            (owner, team, account, bank, "card-b"),
            (owner, team, account, bank, nil),
        ]
        for (index, item) in cases.enumerated() {
            let (expectedOwner, expectedWorkspace, identity, credits, id) = item
            do {
                _ = try await CodexSession.consumeResetCredit(
                    executable: cli, environment: environment(workspace, credits: credits, identity: identity),
                    creditID: id, expectedOwner: expectedOwner, expectedWorkspace: expectedWorkspace
                )
                XCTFail("Unexpected reset in case \(index)")
            } catch ResetCreditError.rejected { }
        }
        let methods = try trace(workspace).split(separator: " ")
        XCTAssertTrue(methods.allSatisfy { ["connect", "limits", "owner"].contains(String($0)) })
    }

    private static let server = #"""
    #!/bin/sh
    [ "$1" = app-server ] || exit 2
    while IFS= read -r request; do
        case "$request" in
            *'"method":"initialize"'*) call=connect; result='{}' ;;
            *'"method":"initialized"'*) continue ;;
            *'"method":"account/rateLimits/read"'*) call=limits; result="$LIMITS" ;;
            *'"method":"account/read"'*) call=owner; result="$IDENTITY" ;;
            *'"method":"account/rateLimitResetCredit/consume"'*)
                case "$request" in
                    *'"creditId":"card-a"'*) call=card-a ;;
                    *'"creditId":'*) call=unexpected ;;
                    *) call=default ;;
                esac
                result='{"outcome":"reset"}' ;;
            *) exit 3 ;;
        esac
        printf '%s ' "$call" >> "$HOME/calls"
        id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
        printf '{"id":%s,"result":%s}\n' "$id" "$result"
    done
    """#
}
