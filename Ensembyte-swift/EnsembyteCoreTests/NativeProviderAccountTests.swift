/**
 * [INPUT]: অস্থায়ী CLI, স্থানীয় HTTP উত্তর আর কৃত্রিম ব্যালান্স।
 * [OUTPUT]: API লগইন, কোটা, রিসেট আর ত্রুটির বার্তা যাচাই করে।
 * [POS]: লাইভ অ্যাকাউন্ট ছাড়াই নেটিভ প্রোভাইডারের ফল পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class NativeProviderAccountTests: XCTestCase {
    func testNativeKeyChecksRequireEvidenceAndNeverTreatOutagesAsSignOut() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProviderAuthFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for (key, expected): (String, ProviderStatus.Auth) in [
            (" ", .signedOut), ("fixture-valid", .signedIn(nil)), ("fixture-rejected", .signedOut),
            ("fixture-forbidden", .unknown), ("fixture-invalid", .signedOut), ("fixture-429", .unknown),
            ("fixture-transient", .unknown), ("fixture-offline", .unknown),
            ("fixture-malformed", .unknown), ("fixture-error", .unknown)
        ] {
            let deepSeek = await DeepSeekAPI.validate(apiKey: key, session: session)
            let meta = await MetaAPI.validate(apiKey: key, session: session)
            let zai = await ZaiAPI.validate(apiKey: key, session: session)
            XCTAssertEqual(deepSeek, expected, "DeepSeek \(key)")
            XCTAssertEqual(meta, expected, "Meta \(key)")
            XCTAssertEqual(zai, expected, "Z.ai \(key)")
        }
    }

    func testCommandCodeKeyOverrideDoesNotBorrowPriorNameOrTrustFailedStatus() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI("""
            #!/bin/sh
            printf '%s\\n' "$ANSWER"
            exit "$RESULT"
            """)
        let home = workspace.directory.appending(path: ".commandcode")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let login = home.appending(path: "auth.json")
        try Data(#"{"apiKey":"fixture-stored","userName":"old-user"}"#.utf8).write(to: login)
        var env = workspace.environment
        env["HOME"] = workspace.directory.path
        env["COMMAND_CODE_API_KEY"] = "fixture-override"
        for (reply, status, expected): (String, Int, ProviderStatus.Auth) in [
            ("Authentication verified", 0, .signedIn(nil)),
            ("Authenticated as new-user", 0, .signedIn("new-user")),
            ("Not authenticated", 3, .signedOut),
            ("Not authenticated", 0, .signedOut),
            ("Could not tell whether authenticated as new-user", 0, .unknown),
            ("Authenticated as old-user", 1, .unknown),
            ("Connection failed", 3, .unknown),
            ("", 0, .unknown)
        ] {
            env["ANSWER"] = reply
            env["RESULT"] = String(status)
            let result = await CommandCodeAPI.authStatus(executable: cli, environment: env)
            XCTAssertEqual(result, expected, reply)
        }
        env["COMMAND_CODE_API_KEY"] = nil
        env["ANSWER"] = "Authentication verified"
        let stored = await CommandCodeAPI.authStatus(executable: cli, environment: env)
        XCTAssertEqual(stored, .signedIn("old-user"))
        try Data("incomplete".utf8).write(to: login)
        let unreadable = await CommandCodeAPI.authStatus(executable: cli, environment: env)
        XCTAssertEqual(unreadable, .unknown)
    }

    func testDeepSeekReportsActualAvailableCurrencyAndRejectsInvalidBalances() throws {
        let balance = try XCTUnwrap(DeepSeekAPI.credits(from: [
            "is_available": true, "balance_infos": [
                ["total_balance": "0", "currency": "USD"],
                ["total_balance": 5.5, "currency": "CNY", "granted_balance": "0.5", "topped_up_balance": 5]
            ]
        ]))
        XCTAssertEqual(balance.total, 5.5)
        XCTAssertEqual(balance.currency, "CNY")
        XCTAssertEqual(balance.granted, 0.5)
        XCTAssertEqual(balance.toppedUp, 5)
        XCTAssertFalse(balance.isDepleted)
        XCTAssertEqual(DeepSeekAPI.credits(from: ["balance_infos": [["total_balance": "0"]]])?.isDepleted, true)
        XCTAssertEqual(DeepSeekAPI.credits(from: ["is_available": false, "balance_infos": [["total_balance": "1"]]])?.isDepleted, true)
        for invalid: JSONValue in ["NaN", "-inf", "1e500", .null, false] {
            XCTAssertNil(DeepSeekAPI.credits(from: ["balance_infos": [["total_balance": invalid]]]))
        }
    }

    func testCommandCodeIncompleteBalancesAndWindowsAreUnknown() throws {
        for invalid: JSONValue in [[:], ["monthlyCredits": "NaN"], ["freeCredits": .null], ["purchasedCredits": false],
                                   ["monthlyCredits": 1, "freeCredits": "bad"]] {
            XCTAssertNil(CommandCodeAPI.credits(from: ["credits": invalid]))
        }
        let zero = try XCTUnwrap(CommandCodeAPI.credits(from: ["credits": ["freeCredits": 0]]))
        XCTAssertEqual(zero.total, 0)
        XCTAssertNil(zero.monthly)
        XCTAssertTrue(zero.isDepleted)
        let balance = try XCTUnwrap(CommandCodeAPI.credits(from: [
            "credits": ["monthlyCredits": "2.50", "purchasedCredits": 1, "freeCredits": 0.5, "belowThreshold": true]
        ]))
        XCTAssertEqual(balance.total, 4)
        XCTAssertFalse(balance.isUsable)
        let report: JSONValue = ["windowLimits": [
            "fiveHour": ["cap": 12], "weekly": ["cap": "40", "used": "10", "resetAt": 2000000000000]
        ]]
        let limits = try XCTUnwrap(CommandCodeAPI.planLimits(from: report, subscription: ["data": ["planId": "individual-go"]]))
        XCTAssertEqual(limits.planName, "Go")
        XCTAssertEqual(limits.windows.map(\.id), ["weekly"])
        XCTAssertEqual(limits.windows.first?.percent, 25)
        XCTAssertEqual(limits.windows.first?.resetsAt, Date(timeIntervalSince1970: 2000000000))
        XCTAssertNil(CommandCodeAPI.planLimits(from: ["windowLimits": ["weekly": ["cap": 1, "used": -2]]], subscription: nil))
    }

    func testZaiIncompleteQuotaCannotConfirmAResetOrClaimZeroUsage() throws {
        for missing: JSONValue in [
            ["type": "TOKENS_LIMIT"], ["type": "CREDIT_LIMIT", "usage": 100],
            ["type": "CREDIT_LIMIT", "percentage": -1], ["type": "TIME_LIMIT", "percentage": "NaN"]
        ] {
            XCTAssertNil(ZaiAPI.limits(from: ["data": ["limits": [missing]]]))
        }
        let snapshot = try XCTUnwrap(ZaiAPI.limits(from: ["data": ["limits": [
            ["type": "CREDIT_LIMIT", "percentage": "80", "number": "5", "unit": 3],
            ["type": "TIME_LIMIT", "usage": "12", "currentValue": 3, "nextResetTime": 0]
        ]]]))
        XCTAssertEqual(snapshot.windows.map(\.percent), [80, 25])
        XCTAssertNil(snapshot.windows[0].detail)
        XCTAssertNil(snapshot.windows[1].resetsAt)
        XCTAssertFalse(ZaiAPI.isWindowCleared(snapshot))
        XCTAssertFalse(ZaiAPI.isCleared(-1))
        let zero = try XCTUnwrap(ZaiAPI.limits(from: ["data": ["limits": [
            ["type": "CREDIT_LIMIT", "usage": 8, "currentValue": 0, "unit": 6, "number": "1e30"]
        ]]]))
        XCTAssertTrue(ZaiAPI.isWindowCleared(zero))
    }

    func testNativeSessionPreservesBillingReasonAndRedactsEchoedKey() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        func configuration(_ provider: ProviderKind) -> SessionConfiguration {
            SessionConfiguration(provider: provider, executable: nil, workingDirectory: workspace.directory,
                                 environment: [:], resumeID: nil, resumeAt: nil, model: nil, effort: nil,
                                 runtimeMode: .supervised, interactionMode: .build, apiKey: "fixture-echo", hydra: nil)
        }
        let deepSeek = DeepSeekSession(configuration: configuration(.deepseek))
        let meta = MetaSession(configuration: configuration(.meta))
        let zai = ZaiSession(configuration: configuration(.zai))
        for session: OpenAICompatibleSession in [deepSeek, meta, zai] {
            let error = session.errorMessage(fromBody: #"{"error":{"message":"Details fixture-echo"}}"#, statusCode: 400)
            XCTAssertFalse(error.contains("fixture-echo"))
            XCTAssertTrue(session.friendlyError("Unauthorized", statusCode: 401).contains("API key"))
            XCTAssertFalse(session.friendlyError("Incorrect response format", statusCode: 400).contains("API key"))
            XCTAssertFalse(session.friendlyError("Insufficient permissions", statusCode: 403).contains("balance"))
        }
        XCTAssertTrue(deepSeek.friendlyError("Payment required", statusCode: 402).contains("balance"))
        let refusal = meta.errorMessage(fromBody: #"{"error":{"code":"insufficient_quota","message":"Unavailable"}}"#, statusCode: 429)
        XCTAssertTrue(meta.friendlyError(refusal, statusCode: 429).contains("balance"))
        XCTAssertTrue(meta.friendlyError("Please retry", statusCode: 429).contains("rate-limited"))
        let window = zai.errorMessage(fromBody: #"{"error":{"code":1308,"message":"Unavailable"}}"#, statusCode: 429)
        XCTAssertTrue(zai.friendlyError(window, statusCode: 429).contains("usage limit"))
        XCTAssertFalse(zai.friendlyError("Too many requests", statusCode: 429).contains("usage limit"))
    }
}

private final class ProviderAuthFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/models"),
              request.cachePolicy == .reloadIgnoringLocalCacheData else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let result: (Int, String)
        switch request.value(forHTTPHeaderField: "Authorization") {
        case "Bearer fixture-valid": result = (200, #"{"data":[{"id":"fixture-model"}]}"#)
        case "Bearer fixture-rejected": result = (401, "{}")
        case "Bearer fixture-invalid": result = (403, #"{"error":{"code":"invalid_api_key"}}"#)
        case "Bearer fixture-forbidden": result = (403, #"{"error":{"message":"No access to the model"}}"#)
        case "Bearer fixture-429": result = (429, #"{"error":{"code":"insufficient_quota"}}"#)
        case "Bearer fixture-transient": result = (503, "maintenance")
        case "Bearer fixture-malformed": result = (200, "<html>Sign in</html>")
        case "Bearer fixture-error": result = (200, #"{"error":{"message":"Maintenance"}}"#)
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: result.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(result.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
