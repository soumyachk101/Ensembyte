/**
 * [INPUT]: স্থানীয় URLSession দিয়ে Z.ai-এর কৃত্রিম মিটার, কার্ড আর চাবির অবস্থা।
 * [OUTPUT]: শুধু সঠিক সময়সীমা খালি হলেই reset নিশ্চিত হয়।
 * [POS]: খালি মিটারে খরচ আটকায়। চাবি বদলালে বা বাতিল করলে পুরোনো ফল আর আসে না।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Synchronization
import XCTest
@testable import Ensembyte

final class ZaiResetConfirmTests: XCTestCase {
    private func limits(_ windows: [(id: String, percent: Double)]) -> PlanLimits {
        PlanLimits(
            planName: nil,
            windows: windows.map { PlanLimits.Window(id: $0.id, title: $0.id, percent: $0.percent, resetsAt: nil) }
        )
    }

    // MARK: - isCleared

    func testClearedAtZero() {
        XCTAssertTrue(ZaiAPI.isCleared(0))
        XCTAssertTrue(ZaiAPI.isCleared(0.01))
    }

    func testNotClearedAboveThreshold() {
        XCTAssertFalse(ZaiAPI.isCleared(0.02))
        XCTAssertFalse(ZaiAPI.isCleared(50))
    }

    // MARK: - isWindowCleared

    func testCreditWindowCleared() {
        let l = limits([("credit-0", 0), ("credit-1", 0), ("tools-0", 80)])
        XCTAssertTrue(ZaiAPI.isWindowCleared(l))
    }

    func testAnyCreditWindowClearingConfirms() {
        // নির্দিষ্ট কার্ড বাছাইয়ের আগের সাধারণ মিটার পরীক্ষা।
        let l = limits([("credit-0", 60), ("credit-1", 0), ("tools-0", 80)])
        XCTAssertTrue(ZaiAPI.isWindowCleared(l))
    }

    func testNothingClearedYet() {
        let l = limits([("credit-0", 60), ("credit-1", 40), ("tools-0", 80)])
        XCTAssertFalse(ZaiAPI.isWindowCleared(l))
    }

    func testToolWindowsDoNotConfirm() {
        // A reset card clears the credit windows, not the MCP tool-call windows.
        let l = limits([("tools-0", 0)])
        XCTAssertFalse(ZaiAPI.isWindowCleared(l))
    }

    func testEmptyWindows() {
        XCTAssertFalse(ZaiAPI.isWindowCleared(limits([])))
    }

    func testOnlySelectedPeriodConfirmsEvenIfMetersAreReordered() throws {
        let meters = try XCTUnwrap(ZaiAPI.limits(from: ["data": ["limits": [
            ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": 0],
            ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 72],
            ["type": "TIME_LIMIT", "percentage": 0],
        ]]]))
        XCTAssertTrue(ZaiAPI.isWindowCleared(meters, resetType: "WEEK"))
        XCTAssertFalse(ZaiAPI.isWindowCleared(meters, resetType: "FIVE_HOUR"))
        XCTAssertFalse(ZaiAPI.isWindowCleared(meters, resetType: "OTHER"))

        let short = try XCTUnwrap(ZaiAPI.limits(from: ["data": ["limits": [
            ["type": "TOKENS_LIMIT", "unit": 3, "number": 5, "percentage": 0],
            ["type": "CREDIT_LIMIT", "unit": 4, "number": 7, "percentage": 80],
        ]]]))
        XCTAssertTrue(ZaiAPI.isWindowCleared(short, resetType: "FIVE_HOUR"))
        XCTAssertFalse(ZaiAPI.isWindowCleared(short, resetType: "WEEK"))
    }

    func testAmbiguousOrUnspecifiedPeriodCannotConfirmReset() throws {
        let meters = try XCTUnwrap(ZaiAPI.limits(from: ["data": ["limits": [
            ["type": "CREDIT_LIMIT", "percentage": 0],
            ["type": "CREDIT_LIMIT", "unit": 6, "number": 1, "percentage": 0],
            ["type": "CREDIT_LIMIT", "unit": 4, "number": 7, "percentage": 65],
            ["type": "TIME_LIMIT", "unit": 3, "number": 5, "percentage": 0],
        ]]]))
        XCTAssertFalse(ZaiAPI.isWindowCleared(meters, resetType: "FIVE_HOUR"))
        XCTAssertFalse(ZaiAPI.isWindowCleared(meters, resetType: "WEEK"))
    }

    @MainActor
    func testResetChecksSelectedCardAndPeriodAgainBeforeSingleSpend() async throws {
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        for (key, card) in [("valid", "FIVE_HOUR:7"), ("weekly", "WEEK:7"),
                            ("other-cleared", "FIVE_HOUR:7"), ("above-threshold", "FIVE_HOUR:7")] {
            ZaiResetFixture.clear(key)
            let result = try await ZaiAPI.consumeResetCredit(
                apiKey: key, creditID: card, session: session, isCurrent: { true }
            )
            XCTAssertEqual(result, .reset)
            let calls = ZaiResetFixture.calls(key)
            XCTAssertEqual(calls.filter { $0 == "use" }.count, 1)
            let before = calls.prefix { $0 != "use" }
            XCTAssertTrue(before.contains("quota"))
            XCTAssertTrue(before.contains("cards"))
            XCTAssertTrue(calls.dropFirst(before.count + 1).contains("quota"))
        }
    }

    @MainActor
    func testAlreadyClearedSelectedMeterDoesNotSpendEvenIfAnotherPeriodIsUsed() async throws {
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        for key in ["cleared", "cleared-threshold"] {
            ZaiResetFixture.clear(key)
            let outcome = try await ZaiAPI.consumeResetCredit(
                apiKey: key, creditID: "FIVE_HOUR:7", session: session, isCurrent: { true }
            )
            XCTAssertEqual(outcome, .nothingToReset)
            let calls = ZaiResetFixture.calls(key)
            XCTAssertTrue(calls.contains("quota"))
            XCTAssertFalse(calls.contains("use"))
        }
    }

    @MainActor
    func testKeyChangesBeforeOrDuringConfirmationStopOldKeyPollingAndSuccess() async throws {
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        for key in ["before-confirm", "during-confirm", "during-pending"] {
            ZaiResetFixture.clear(key)
            let outcome = try await ZaiAPI.consumeResetCredit(
                apiKey: key, creditID: "FIVE_HOUR:7", session: session, isCurrent: {
                    let calls = ZaiResetFixture.calls(key)
                    if key == "before-confirm" { return !calls.contains("use") }
                    return calls.filter { $0 == "quota" }.count < 2
                }
            )
            XCTAssertEqual(outcome, .pending, key)
            let calls = ZaiResetFixture.calls(key)
            XCTAssertEqual(calls.filter { $0 == "use" }.count, 1, key)
            XCTAssertEqual(calls.filter { $0 == "quota" }.count, key == "before-confirm" ? 1 : 2, key)
        }
    }

    @MainActor
    func testCancellationAfterRedemptionStopsFurtherRequestsAndStaleConfirmation() async throws {
        let key = "cancel-confirm"
        ZaiResetFixture.clear(key)
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        let task = Task { @MainActor in
            try await ZaiAPI.consumeResetCredit(
                apiKey: key, creditID: "FIVE_HOUR:7", session: session, isCurrent: {
                    if ZaiResetFixture.calls(key).filter({ $0 == "quota" }).count == 2 {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    return true
                }
            )
        }
        let outcome = try await task.value
        XCTAssertTrue(task.isCancelled)
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(ZaiResetFixture.calls(key), ["quota", "cards", "use", "quota"])
    }

    @MainActor
    func testResetRejectsChangedCardOrInsufficientLiveEvidenceBeforeAnySpend() async throws {
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        for key in ["expired", "invalid-date", "invalid-type", "no-availability", "unavailable", "replaced",
                    "wrong-period", "missing-period", "fractional-record", "empty", "duplicate", "offline"] {
            ZaiResetFixture.clear(key)
            do {
                _ = try await ZaiAPI.consumeResetCredit(
                    apiKey: key, creditID: "FIVE_HOUR:7", session: session, isCurrent: { true }
                )
                XCTFail("Accepted \(key)")
            } catch ResetCreditError.rejected { }
            XCTAssertFalse(ZaiResetFixture.calls(key).contains("use"), key)
        }
    }

    @MainActor
    func testResetStopsWhenKeyIsAlreadyObsoleteOrChangesDuringPreflight() async throws {
        let session = ZaiResetFixture.session()
        defer { session.invalidateAndCancel() }
        for key in ["obsolete", "rotated"] {
            ZaiResetFixture.clear(key)
            do {
                _ = try await ZaiAPI.consumeResetCredit(
                    apiKey: key, creditID: "FIVE_HOUR:7", session: session,
                    isCurrent: { key != "obsolete" && !ZaiResetFixture.calls(key).contains("cards") }
                )
                XCTFail("Accepted \(key) credential")
            } catch ResetCreditError.rejected { }
            let calls = ZaiResetFixture.calls(key)
            XCTAssertFalse(calls.contains("use"))
            if key == "obsolete" { XCTAssertTrue(calls.isEmpty) }
            if key == "rotated" { XCTAssertTrue(calls.contains("cards")) }
        }
    }
}

private final class ZaiResetFixture: URLProtocol, @unchecked Sendable {
    private static let log = Mutex<[String: [String]]>([:])

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ZaiResetFixture.self]
        return URLSession(configuration: configuration)
    }

    static func clear(_ key: String) {
        log.withLock { $0[key] = [] }
    }

    static func calls(_ key: String) -> [String] {
        log.withLock { $0[key] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let auth = request.value(forHTTPHeaderField: "Authorization"),
              auth.hasPrefix("Bearer ") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let key = String(auth.dropFirst(7))
        let method: String
        let payload: JSONValue
        switch url {
        case ZaiAPI.quotaURL:
            method = "quota"
            let calls = Self.calls(key)
            let lagging = key == "during-pending" && calls.filter { $0 == "quota" }.count == 1
            let used = (calls.contains("use") && !lagging) || key == "cleared" ? 0 : 90
            var meter: JSONValue = ["type": "CREDIT_LIMIT", "percentage": .int(used), "unit": 3, "number": 5]
            if key == "weekly" { meter = ["type": "TOKENS_LIMIT", "percentage": .int(used), "unit": 6, "number": 1] }
            if key == "missing-period" { meter = ["type": "CREDIT_LIMIT", "percentage": 90] }
            if key == "above-threshold", !calls.contains("use") {
                meter = ["type": "CREDIT_LIMIT", "percentage": 0.02, "unit": 3, "number": 5]
            }
            if key == "cleared-threshold" {
                meter = ["type": "CREDIT_LIMIT", "percentage": 0.01, "unit": 3, "number": 5]
            }
            if ["cleared", "cleared-threshold", "other-cleared"].contains(key) {
                let other: JSONValue = ["type": "CREDIT_LIMIT", "percentage": .int(key == "other-cleared" ? 0 : 45),
                                        "unit": 6, "number": 1]
                payload = ["limits": [other, meter]]
            } else {
                payload = ["limits": [meter]]
            }
        case ZaiAPI.resetListURL:
            method = "cards"
            let card: JSONValue = switch key {
            case "expired": ["recordId": 7, "available": true, "expireTime": "2001-01-01 10:20:30"]
            case "invalid-date": ["recordId": 7, "available": true, "expireTime": "invalid"]
            case "invalid-type": ["recordId": 7, "available": true, "expireTime": false]
            case "no-availability": ["recordId": 7]
            case "unavailable": ["recordId": 7, "available": false]
            case "replaced": ["recordId": 8, "available": true]
            case "fractional-record": ["recordId": 7.5, "available": true]
            case "weekly": ["recordId": "7", "available": true]
            default: ["recordId": 7, "available": true, "expireTime": "2099-01-01 10:20:30"]
            }
            switch key {
            case "wrong-period", "weekly": payload = ["weekResets": [card]]
            case "duplicate": payload = ["fiveHourResets": [card, card]]
            case "empty": payload = ["fiveHourResets": []]
            default: payload = ["fiveHourResets": [card]]
            }
        case ZaiAPI.resetUseURL:
            method = "use"
            payload = [:]
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.log.withLock { $0[key, default: []].append(method) }
        if key == "offline" && method == "cards" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let result: JSONValue = ["code": 200, "success": true, "data": payload]
        let body = result.data()
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
