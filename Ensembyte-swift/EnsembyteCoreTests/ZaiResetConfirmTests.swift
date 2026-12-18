/**
 * [INPUT]: Z.ai-এর কৃত্রিম মিটার আর নির্বাচিত কার্ডের সময়সীমা।
 * [OUTPUT]: শুধু সঠিক সময়সীমা খালি হলেই reset নিশ্চিত হয়।
 * [POS]: কোটার JSON থেকে নিশ্চিতকরণের সিদ্ধান্ত পর্যন্ত পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import XCTest
@testable import Ensembyte

/// The pure part of ZaiAPI's post-reset confirm: the decision "did a meter reflect the
/// cleared window" that a re-read-and-confirm loop makes on each pass. The loop itself
/// (`confirmReset`) is network lifecycle and is not unit-tested here.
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
}
