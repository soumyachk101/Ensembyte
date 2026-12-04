/**
 * [INPUT]: Uses synthetic Swift, TypeScript, Python, and JSON buffers.
 * [OUTPUT]: Checks bounded analysis, incremental equivalence, and UTF-16 navigation.
 * [POS]: Exercises the pure editor analysis before AppKit integration.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class IDECodeAnalysisTests: XCTestCase {
    func testOutlineAndLineRangesUseUTF16AcrossCRLF() throws {
        let input = "// 💻\r\nstruct Inventory {\r\n    func Réunion() {}\r\n}\r\n"
        let result = try XCTUnwrap(IDECodeAnalysis.analyze(input, language: .swift))
        XCTAssertEqual(result.outline.map(\.name), ["Inventory", "Réunion"])
        XCTAssertEqual(result.outline.map(\.line), [2, 3])
        for symbol in result.outline {
            XCTAssertEqual((input as NSString).substring(with: symbol.range), symbol.name)
        }
        XCTAssertEqual(result.lines.count, 5)
        let line = try XCTUnwrap(IDECodeAnalysis.lineRange(in: input, line: 3))
        XCTAssertEqual((input as NSString).substring(with: line), "    func Réunion() {}")
        XCTAssertNil(IDECodeAnalysis.lineRange(in: input, line: 6))
    }

    func testIncrementalAnalysisMatchesColdResultsAcrossLanguages() throws {
        let fixtures: [(IDECodeLanguage, String, String, [String])] = [
            (.swift, "/* open\nstruct Hidden {}\n*/\nstruct Visible {}\nfunc next() {}", "// open", ["Hidden", "Visible", "next"]),
            (.typeScript, "/* open\nfunction hidden() {}\n*/\ninterface Visible {}\nfunction next() {}", "// open", ["hidden", "Visible", "next"]),
            (.python, "''' open\ndef hidden():\n'''\nclass Visible:\n    def next(self): pass", "# open", ["hidden", "Visible", "next"]),
            (.json, "{\n  \"nested\": {\n    \"key\": 20\n  },\n  \"visible\": true\n}", "{\n  \"nested\": 0,", ["nested", "visible"]),
        ]
        for (language, old, newFirstLine, expected) in fixtures {
            let remainder = old.split(separator: "\n", omittingEmptySubsequences: false).dropFirst()
                .filter { language != .python || $0 != "'''" }
            let changed = language == .json
                ? newFirstLine + "\n  \"visible\": false\n}"
                : ([newFirstLine] + remainder.map(String.init)).joined(separator: "\n")
            let baseline = try XCTUnwrap(IDECodeAnalysis.analyze(old, language: language))
            let incremental = try XCTUnwrap(IDECodeAnalysis.analyze(changed, language: language, previous: baseline))
            let cold = try XCTUnwrap(IDECodeAnalysis.analyze(changed, language: language))
            XCTAssertEqual(incremental, cold, "\(language)")
            XCTAssertEqual(incremental.outline.map(\.name), expected)
        }
    }

    func testTextChangePreservesExactCombiningMarksAndExistingSuffix() throws {
        let old = "func Café() {}\n// same suffix"
        let new = "func Cafe\u{301}() {}\n// same suffix"
        let first = try XCTUnwrap(IDECodeAnalysis.analyze(old, language: .swift))
        let second = try XCTUnwrap(IDECodeAnalysis.analyze(new, language: .swift, previous: first))
        let symbol = try XCTUnwrap(second.outline.first)
        XCTAssertEqual(symbol.range.length, 5)
        XCTAssertEqual(Array(symbol.name.utf16), Array("Cafe\u{301}".utf16))
        XCTAssertEqual(second.lines.last?.runs, first.lines.last?.runs)
    }

    func testUnsupportedAndOversizeBuffersKeepGoToLine() {
        XCTAssertNil(IDECodeLanguage(path: "notes.txt"))
        XCTAssertEqual(IDECodeLanguage(path: "File.TSX"), .typeScript)
        let oversized = String(repeating: "x", count: IDECodeAnalysis.maximumUTF16 + 1) + "\nnext"
        XCTAssertNil(IDECodeAnalysis.analyze(oversized, language: .swift))
        XCTAssertEqual(IDECodeAnalysis.lineRange(in: oversized, line: 2)?.length, 4)
    }
}
