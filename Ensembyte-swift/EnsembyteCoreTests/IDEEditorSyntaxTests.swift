/**
 * [INPUT]: Uses an isolated AppKit text view and synthetic source.
 * [OUTPUT]: Checks exact navigation and non-mutating syntax presentation.
 * [POS]: Tests AppKit integration without opening a workspace or a window.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import XCTest
@testable import Ensembyte

@MainActor
final class IDEEditorSyntaxTests: XCTestCase {
    func testNavigationRejectsStaleOutlineAndSurrogateSplits() {
        let text = "// 💻\r\nstruct Demo {}"
        let stale = IDEEditorSyntax.Destination.symbol(revision: 1, range: NSRange(location: 0, length: 1))
        XCTAssertNil(stale.resolve(in: text, revision: 2))
        let split = IDEEditorSyntax.Destination.symbol(revision: 2, range: NSRange(location: 4, length: 1))
        XCTAssertNil(split.resolve(in: text, revision: 2))
        let current = IDEEditorSyntax.Destination.symbol(revision: 2, range: NSRange(location: 14, length: 4))
        XCTAssertEqual(current.resolve(in: text, revision: 2), NSRange(location: 14, length: 4))
        XCTAssertEqual(IDEEditorSyntax.Destination.line(2).resolve(in: text, revision: 2)?.location, 7)
    }

    func testApplyingSyntaxPreservesTextSelectionAndUndo() async throws {
        let view = NSTextView(frame: .zero)
        view.allowsUndo = true
        view.string = "struct Café {}"
        view.setSelectedRange(NSRange(location: 7, length: 4))
        let selection = view.selectedRange()
        let expectedUndo = view.undoManager?.canUndo
        let layout = try XCTUnwrap(view.layoutManager)
        let analysis = try XCTUnwrap(IDECodeAnalysis.analyze(view.string, language: .swift))
        await IDEEditorSyntax.paint(analysis, on: layout, length: view.string.utf16.count, isCurrent: { true })
        XCTAssertNotNil(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil))
        XCTAssertEqual(view.string, "struct Café {}")
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.undoManager?.canUndo, expectedUndo)
    }
}
