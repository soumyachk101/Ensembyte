/**
 * [INPUT]: Uses synthetic file paths, review states, and Reduce Motion preferences.
 * [OUTPUT]: Checks file control names, announced states, and the inspector motion policy.
 * [POS]: Exercises the presentation shared by the native diff inspector and its file cards.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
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

    func testSplitCellAccessibilityLabelsAndInlineCommentActions() {
        let added = DiffSplitCellAccessibility(
            line: DiffLine(id: 1, kind: .addition, text: "let x = 1", oldNumber: nil, newNumber: 12),
            side: .right,
            isCommentActive: false
        )
        XCTAssertEqual(added.lineNumber, 12)
        XCTAssertEqual(added.label, "Added line 12: let x = 1")
        XCTAssertEqual(added.commentActionTitle, "Leave inline comment on line 12")

        let removed = DiffSplitCellAccessibility(
            line: DiffLine(id: 2, kind: .deletion, text: "", oldNumber: 7, newNumber: nil),
            side: .left,
            isCommentActive: true
        )
        XCTAssertEqual(removed.lineNumber, 7)
        XCTAssertEqual(removed.label, "Removed line 7: blank")
        XCTAssertEqual(removed.commentActionTitle, "Close comment on line 7")

        let context = DiffSplitCellAccessibility(
            line: DiffLine(id: 3, kind: .context, text: "return true", oldNumber: 3, newNumber: 3),
            side: .left,
            isCommentActive: false
        )
        XCTAssertEqual(context.label, "Line 3: return true")
    }

    @MainActor
    func testTerminalFocusRestorerRestoresPreviousResponderUnlessFocusMovedElsewhere() {
        final class FocusableView: NSView {
            override var acceptsFirstResponder: Bool { true }
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let composer = FocusableView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        let terminal = FocusableView(frame: NSRect(x: 0, y: 40, width: 100, height: 40))
        let other = FocusableView(frame: NSRect(x: 0, y: 80, width: 100, height: 40))
        root.addSubview(composer)
        root.addSubview(terminal)
        root.addSubview(other)
        window.contentView = root

        let restorer = TerminalFocusRestorer()
        XCTAssertTrue(window.makeFirstResponder(composer))
        restorer.captureIfNeeded(from: window, excluding: terminal)
        XCTAssertTrue(window.makeFirstResponder(terminal))

        restorer.restoreIfNeeded(in: window, terminalView: terminal)
        XCTAssertTrue(window.firstResponder === composer)

        // When focus is explicitly moved elsewhere before closing, do not steal it back.
        restorer.captureIfNeeded(from: window, excluding: terminal)
        XCTAssertTrue(window.makeFirstResponder(other))
        restorer.restoreIfNeeded(in: window, terminalView: terminal)
        XCTAssertTrue(window.firstResponder === other)

        // When the terminal view was removed from the window, window.firstResponder resets to window.
        XCTAssertTrue(window.makeFirstResponder(composer))
        restorer.captureIfNeeded(from: window, excluding: terminal)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        terminal.removeFromSuperview()
        restorer.restoreIfNeeded(in: window, terminalView: terminal)
        XCTAssertTrue(window.firstResponder === composer)

        // Switching terminal tabs keeps the panel visible: do not steal focus back to composer.
        root.addSubview(terminal)
        XCTAssertTrue(window.makeFirstResponder(composer))
        restorer.captureIfNeeded(from: window, excluding: terminal)
        XCTAssertTrue(window.makeFirstResponder(terminal))
        restorer.restoreIfNeeded(in: window, terminalView: terminal, isTerminalVisible: true)
        XCTAssertTrue(window.firstResponder === terminal)
        restorer.restoreIfNeeded(in: window, terminalView: terminal, isTerminalVisible: false)
        XCTAssertTrue(window.firstResponder === composer)
    }

    func testIDEAccessibilityValuesAndLabels() {
        XCTAssertEqual(IDEAccessibility.directoryValue(isExpanded: true), "Expanded")
        XCTAssertEqual(IDEAccessibility.directoryValue(isExpanded: false), "Collapsed")
        XCTAssertEqual(IDEAccessibility.fileValue(isDirty: true), "Unsaved changes")
        XCTAssertEqual(IDEAccessibility.fileValue(isDirty: false), "")
        XCTAssertEqual(
            IDEAccessibility.diffLineLabel(DiffLine(id: 1, kind: .addition, text: "let a = 1", oldNumber: nil, newNumber: 1)),
            "Added: let a = 1"
        )
        XCTAssertEqual(
            IDEAccessibility.diffLineLabel(DiffLine(id: 2, kind: .deletion, text: "let a = 0", oldNumber: 1, newNumber: nil)),
            "Removed: let a = 0"
        )
        XCTAssertEqual(
            IDEAccessibility.diffLineLabel(DiffLine(id: 3, kind: .context, text: "", oldNumber: 2, newNumber: 2)),
            "blank"
        )
    }
}
