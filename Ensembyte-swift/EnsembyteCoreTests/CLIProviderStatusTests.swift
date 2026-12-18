/**
 * [INPUT]: অস্থায়ী হোম, কৃত্রিম CLI আর Copilot-এর JSON-RPC উত্তর।
 * [OUTPUT]: Pi, omp, Antigravity আর Copilot-এর লগইন এবং Claude-সহ পাঁচটি প্রোভাইডারের কোটা ও রিসেটের পরীক্ষা।
 * [POS]: লাইভ অ্যাকাউন্ট ছাড়াই CLI থেকে রেজিস্ট্রির ফল পর্যন্ত যাচাই করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

@MainActor
final class CLIProviderStatusTests: XCTestCase {
    func testPiDistinguishesMissingEmptyAndUnreadableLoginFilesAndHonorsEnvironment() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        var env = fixture.environment
        env["PI_CODING_AGENT_DIR"] = fixture.directory.path
        let file = fixture.directory.appending(path: "auth.json")
        func check(_ expected: ProviderStatus.Auth) async {
            let result = await ProviderRegistry.auth(.pi, fixture.directory, env)
            XCTAssertEqual(result, expected)
        }
        await check(.signedOut)
        try Data("{}".utf8).write(to: file)
        await check(.signedOut)
        try Data(#"{"openai":{"type":"oauth"},"anthropic":{"type":"api_key"}}"#.utf8).write(to: file)
        await check(.signedIn("anthropic, openai"))
        for response in ["", "{", "[]", "null", #"{"openai":null}"#] {
            try Data(response.utf8).write(to: file)
            await check(.unknown)
        }
        env["OPENAI_API_KEY"] = "fixture"
        await check(.signedIn(nil))
        env["OPENAI_API_KEY"] = nil
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await check(.unknown)
    }

    func testOmpRequiresAnEmptyListForSignOutAndAUsableModelForSignIn() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(Self.modelsCLI)
        for (payload, expected): (String, ProviderStatus.Auth) in [
            (#"{"models":[]}"#, .signedOut),
            (#"{"models":[null,{}]}"#, .unknown),
            (#"{"models":[{"provider":" ","id":"orphan"}]}"#, .unknown),
            (#"{"models":[{"provider":"fixture","id":""}]}"#, .unknown),
            (#"{"models":[{"provider":"fixture"}]}"#, .unknown),
            (#"{"models":[{},{"provider":"fixture","id":"a"},{"provider":"fixture","id":"b"}]}"#, .signedIn("fixture")),
            ("unavailable", .unknown),
        ] {
            var env = fixture.environment
            env["ANSWER"] = payload
            let result = await ProviderRegistry.auth(.omp, cli, env)
            XCTAssertEqual(result, expected, payload)
        }
    }

    func testAntigravityDistinguishesModelRowsFromLoginHelperOutages() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(Self.modelsCLI)
        for (stdout, stderr, code, expected): (String, String, String, ProviderStatus.Auth) in [
            ("", "", "0", .unknown),
            ("", "Loading", "0", .unknown),
            ("", "agy login helper unavailable", "1", .unknown),
            ("", "Sign in service timeout", "1", .unknown),
            ("", "You are not signed in. Run agy login.", "1", .signedOut),
            ("Authentication required", "", "1", .signedOut),
            ("", "Please sign in to continue", "1", .signedOut),
            ("gemini-high\tGemini High", "Loading", "0", .signedIn(nil)),
            ("gemini-high\tGemini High", "retry later", "1", .unknown),
        ] {
            var env = fixture.environment
            env["ANSWER"] = stdout
            env["DIAGNOSTIC"] = stderr
            env["RESULT"] = code
            let result = await ProviderRegistry.auth(.antigravity, cli, env)
            XCTAssertEqual(result, expected, stderr)
        }
    }

    func testCopilotDistinguishesExplicitNullFromMissingAndMalformedAuth() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(Self.copilotCLI)
        for (answer, expected): (JSONValue, ProviderStatus.Auth) in [
            ([:], .unknown), (["authInfo": .null], .signedOut),
            (["authInfo": false], .unknown), (["authInfo": [:]], .unknown),
            (["authInfo": ["login": "  "]], .unknown),
            (["authInfo": ["login": "fixture"]], .signedIn("fixture")),
            (["authInfo": ["login": "fixture", "copilotUser": ["access_type_sku": "no_access"]]],
             .signedIn("fixture · no Copilot access")),
        ] {
            var env = fixture.environment
            env["AUTH"] = answer.compactString
            let result = await ProviderRegistry.auth(.copilot, cli, env)
            XCTAssertEqual(result, expected)
        }
    }

    func testCopilotSkipsMissingAndInvalidCountersWhilePreservingRealZeroAndFallback() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(Self.copilotCLI)
        var env = fixture.environment
        env["AUTH"] = #"{"authInfo":{"login":"fixture","copilotUser":{"copilot_plan":"pro"}}}"#
        let invalid: JSONValue = ["quotaSnapshots": [
            "premium_interactions": ["entitlementRequests": 100],
            "chat": ["entitlementRequests": 100, "usedRequests": -1, "remainingPercentage": 101],
            "completions": ["entitlementRequests": 100, "remainingPercentage": -1, "usedRequests": "bad"]
        ]]
        env["QUOTA"] = invalid.compactString
        let missing = try await CopilotSession.readPlanLimits(executable: cli, environment: env)
        XCTAssertNil(missing)
        let valid: JSONValue = ["quotaSnapshots": [
            "premium_interactions": ["entitlementRequests": 20, "usedRequests": 5, "remainingPercentage": 130],
            "chat": ["entitlementRequests": 100, "usedRequests": 0],
            "completions": ["entitlementRequests": 100, "remainingPercentage": 65, "usedRequests": 5]
        ]]
        env["QUOTA"] = valid.compactString
        let limits = try await CopilotSession.readPlanLimits(executable: cli, environment: env)
        XCTAssertEqual(limits?.windows.map(\.percent), [25, 0, 35])
        XCTAssertEqual(limits?.planName, "Copilot Pro")
    }

    func testClaudeUsageFiltersInvalidRowsBeforeChoosingFallbackAndKeepsOverage() {
        let invalid: [JSONValue] = [-1, .double(.infinity), .double(.nan), .double(.greatestFiniteMagnitude), "bad"]
        let fallback: JSONValue = [
            "five_hour": ["utilization": 0, "resets_at": "2027-01-15T08:00:00.123456Z"],
            "seven_day": ["utilization": -5],
            "extra_usage": ["is_enabled": true, "utilization": 125]
        ]
        let rows: [JSONValue] = invalid.map { ["kind": "session", "percent": $0] }
        let limits = PlanLimitsReader.parseClaudeUsage(fallback, limits: rows, planName: nil, titlePrefix: "Claude")
        XCTAssertEqual(limits?.windows.map(\.percent), [0, 125])
        XCTAssertEqual(limits?.windows.first?.resetsAt, Date(timeIntervalSince1970: 1_800_000_000))
        let root: JSONValue = ["extra_usage": ["is_enabled": true, "utilization": -1]]
        let valid = PlanLimitsReader.parseClaudeUsage(root, limits: rows + [["percent": 110]], planName: nil)
        XCTAssertEqual(valid?.windows.map(\.percent), [110])
    }

    func testPiSeparatesAccountsAndNormalizesAbsoluteAndRelativeResetTimes() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let payload: JSONValue = ["rate_limit": [
            "primary_window": ["used_percent": 0, "limit_window_seconds": 18000, "reset_at": 1_800_000_060_000],
            "secondary_window": ["used_percent": 114, "limit_window_seconds": 604800,
                                 "reset_at": -1, "reset_after_seconds": 90]
        ]]
        let first = try XCTUnwrap(PiPlanLimits.codexLimits(payload, provider: "openai", now: now))
        let second = try XCTUnwrap(PiPlanLimits.codexLimits(payload, provider: "openai-codex", now: now))
        XCTAssertEqual(Set((first.windows + second.windows).map(\.id)).count, 4)
        XCTAssertEqual(first.windows.map(\.percent), [0, 114])
        XCTAssertEqual(first.windows.map(\.title), ["Codex · 5-hour limit", "Codex · Weekly"])
        XCTAssertEqual(first.windows.map(\.resetsAt), [now.addingTimeInterval(60), now.addingTimeInterval(90)])
        let valid: JSONValue = ["used_percent": 42, "limit_window_seconds": 18000, "reset_at": 1_800_000_060]
        let single = PiPlanLimits.codexLimits(["primary_window": valid], provider: "openai", now: now)
        XCTAssertEqual(single?.windows.first?.resetsAt, now.addingTimeInterval(60))
        for bad: JSONValue in [-1, .double(.infinity), .double(.nan), .double(.greatestFiniteMagnitude)] {
            let invalid: JSONValue = [
                "primary_window": ["used_percent": bad, "limit_window_seconds": 18000],
                "secondary_window": ["used_percent": 6, "limit_window_seconds": 18000,
                                     "reset_at": bad, "reset_after_seconds": bad]
            ]
            let parsed = PiPlanLimits.codexLimits(invalid, provider: "openai", now: now)
            XCTAssertEqual(parsed?.windows.map(\.percent), [6])
            XCTAssertNil(parsed?.windows.first?.resetsAt)
        }
    }

    func testOmpFiltersMalformedAmountsWithoutHidingExhaustionOrCrashingOnOversizedDurations() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let limits: [JSONValue] = [
            ["id": "negative", "amount": ["used": -3, "limit": 10]],
            ["id": "nan", "amount": ["usedFraction": .double(.nan)]],
            ["id": "invalid", "amount": ["remainingFraction": 1.1]],
            ["id": "infinity", "amount": ["used": .double(.infinity), "limit": 10]],
            ["id": "huge", "amount": ["used": .double(.greatestFiniteMagnitude), "limit": 10, "unit": "requests"]],
            ["id": "empty", "amount": ["usedFraction": 0], "label": "Daily",
             "window": ["durationMs": .double(.greatestFiniteMagnitude), "resetsAt": .double(.infinity)]],
            ["id": "over", "amount": ["used": 12, "limit": 10, "unit": "requests"]],
            ["id": "exhausted", "status": "exhausted", "amount": ["usedFraction": -1]],
            ["id": "fallback", "amount": ["usedFraction": -1, "used": 2, "limit": 8],
             "window": ["durationMs": 18_000_000, "resetsAt": 1_800_000_060_000]]
        ]
        let report: JSONValue = ["provider": "anthropic", "fetchedAt": 1_800_000_000_000, "limits": .array(limits)]
        let windows = OmpPlanLimits.windows(from: ["reports": [report]], now: now)?.windows
        XCTAssertEqual(windows?.map(\.percent), [0, 100, 100, 25])
        XCTAssertEqual(windows?.first?.title, "Claude · Daily")
        XCTAssertNil(windows?.first?.resetsAt)
        XCTAssertEqual(windows?.last?.title, "Claude · 5-hour limit")
        XCTAssertEqual(windows?.last?.resetsAt, now.addingTimeInterval(60))
    }

    func testOmpReadDropsStaleReportsAndInvalidTimes() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let cli = try fixture.writeCLI(Self.modelsCLI)
        var env = fixture.environment
        env["ANSWER"] = #"""
        {"reports":[
          {"provider":"anthropic","fetchedAt":1000,"limits":[{"id":"old","amount":{"usedFraction":1}}]},
          {"provider":"anthropic","fetchedAt":"bad","limits":[{"id":"bad","amount":{"usedFraction":1}}]},
          {"provider":"anthropic","limits":[{"id":"current","amount":{"remainingFraction":0.75}}]}
        ]}
        """#
        let limits = await OmpPlanLimits.read(executable: cli, environment: env)
        XCTAssertEqual(limits?.windows.map(\.percent), [25])
    }

    func testAntigravityValidatesRemainingFractionsPercentagesAndCreditBalances() {
        let buckets: [JSONValue] = [
            ["remaining_fraction": -1], ["remaining_fraction": 1.2], ["remaining_fraction": .double(.nan)],
            ["remaining_fraction": 1, "reset_time": "2027-01-15T08:00:00.123Z"], ["remaining_fraction": 0]
        ]
        let data: JSONValue = ["groups": [["name": "Models", "buckets": .array(buckets)]]]
        let windows = AntigravitySession.parseUsage(data, fallback: nil)
        XCTAssertEqual(windows.map(\.percent), [0, 100])
        XCTAssertEqual(windows.first?.resetsAt, Date(timeIntervalSince1970: 1_800_000_000))
        let text = ["-1%", "110%", "NaN", "1%5%", "25%", "0%"].map { "Models\tWeekly\t\($0)" }.joined(separator: "\n")
        XCTAssertEqual(AntigravitySession.parseUsage(nil, fallback: text).map(\.percent), [75, 100])
        for bad: JSONValue in [-1, .double(-0.5), .double(0.5), .double(.infinity), .double(.greatestFiniteMagnitude)] {
            XCTAssertNil(AntigravitySession.parseCredits(["remaining_credits": bad], fallback: "Credits\t-2"))
        }
        XCTAssertEqual(AntigravitySession.parseCredits(["remaining_credits": 0], fallback: nil)?.percent, 100)
        XCTAssertEqual(AntigravitySession.parseCredits(nil, fallback: "AI credits\t2")?.percent, 0)
    }

    private static let modelsCLI = #"""
    #!/bin/sh
    printf '%s\n' "$ANSWER"
    printf '%s\n' "$DIAGNOSTIC" >&2
    exit "${RESULT:-0}"
    """#

    private static let copilotCLI = #"""
    #!/bin/sh
    while IFS= read -r header; do
        bytes=$(printf '%s' "$header" | tr -cd '0-9')
        IFS= read -r blank || exit 1
        request=$(dd bs=1 count="$bytes" 2>/dev/null)
        id=$(printf '%s\n' "$request" | sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
        case "$request" in
            *'"method":"ping"'*) result='{"protocolVersion":1}' ;;
            *'"method":"account.getCurrentAuth"'*) result="$AUTH" ;;
            *'"method":"account.getQuota"'*) result="$QUOTA" ;;
            *) exit 2 ;;
        esac
        reply=$(printf '{"jsonrpc":"2.0","id":%s,"result":%s}' "$id" "$result")
        printf 'Content-Length: %s\r\n\r\n%s' "${#reply}" "$reply"
    done
    """#
}
