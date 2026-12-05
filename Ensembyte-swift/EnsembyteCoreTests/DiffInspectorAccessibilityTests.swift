/**
 * [INPUT]: Uses synthetic file paths, review states, and Reduce Motion preferences.
 * [OUTPUT]: Checks file control names, announced states, and the inspector motion policy.
 * [POS]: Exercises the presentation shared by the native diff inspector and its file cards.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI
import XCTest
@testable import Ensembyte

final class DiffInspectorAccessibilityTests: XCTestCase {
    func testFileRowAnnouncesExpansionAndReviewIndependently() {
        let cases = [
            (collapsed: true, reviewed: false, expansion: "Collapsed", review: "Not reviewed"),
            (collapsed: false, reviewed: false, expansion: "Expanded", review: "Not reviewed"),
            (collapsed: true, reviewed: true, expansion: "Collapsed", review: "Reviewed"),
            (collapsed: false, reviewed: true, expansion: "Expanded", review: "Reviewed")
        ]

        for state in cases {
            let row = DiffFileAccessibility(
                path: "Sources/Feature.swift",
                isCollapsed: state.collapsed,
                isReviewed: state.reviewed
            )

            XCTAssertEqual(row.expansionLabel, "Changes for Sources/Feature.swift")
            XCTAssertEqual(row.expansionValue, state.expansion)
            XCTAssertEqual(row.copyLabel, "Copy file path for Sources/Feature.swift")
            XCTAssertEqual(row.revertLabel, "Revert changes in Sources/Feature.swift")
            XCTAssertEqual(row.reviewLabel, "Review status for Sources/Feature.swift")
            XCTAssertEqual(row.reviewValue, state.review)
        }
    }

    func testFileControlNamesDistinguishMatchingBasenames() {
        let source = DiffFileAccessibility(path: "Sources/Feature.swift", isCollapsed: false, isReviewed: false)
        let fixture = DiffFileAccessibility(path: "Fixtures/Feature.swift", isCollapsed: false, isReviewed: false)

        XCTAssertNotEqual(source.expansionLabel, fixture.expansionLabel)
        XCTAssertNotEqual(source.copyLabel, fixture.copyLabel)
        XCTAssertNotEqual(source.revertLabel, fixture.revertLabel)
        XCTAssertNotEqual(source.reviewLabel, fixture.reviewLabel)
    }

    func testReduceMotionSuppressesScrollAndTransitions() {
        let standard = DiffInspectorMotion(reduceMotion: false)
        let reduced = DiffInspectorMotion(reduceMotion: true)

        XCTAssertTrue(standard.allowsMotion)
        XCTAssertNotNil(standard.animation(.smooth(duration: 0.25)))
        XCTAssertNotNil(standard.animation())

        XCTAssertFalse(reduced.allowsMotion)
        XCTAssertNil(reduced.animation(.smooth(duration: 0.25)))
        XCTAssertNil(reduced.animation())
    }
}
