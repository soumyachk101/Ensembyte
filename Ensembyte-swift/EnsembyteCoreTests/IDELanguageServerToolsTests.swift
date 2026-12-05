/**
 * [INPUT]: Uses native text views and a scripted LanguageServerSession transport.
 * [OUTPUT]: Checks UTF-16 boundaries, request retirement, and explicit completion acceptance.
 * [POS]: Exercises the editor controller without launching a server.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import XCTest
@testable import Ensembyte

@MainActor
final class IDELanguageServerToolsTests: XCTestCase {
    func testUTF16PositionsAndRangesRejectInvalidBoundaries() {
        let buffer = IDELanguageServerTools.UTF16Ranges("a👋\r\nb\rc\n")
        XCTAssertEqual(buffer.position(at: 3), .init(line: 0, character: 3))
        XCTAssertEqual(buffer.position(at: 5), .init(line: 1, character: 0))
        XCTAssertEqual(buffer.position(at: 9), .init(line: 3, character: 0))
        XCTAssertNil(buffer.position(at: 2))
        XCTAssertNil(buffer.position(at: 4))
        XCTAssertNil(buffer.position(at: NSNotFound))
        XCTAssertEqual(buffer.range(from: .init(line: 0, character: 1), to: .init(line: 1, character: 1)),
                       NSRange(location: 1, length: 5))
        XCTAssertNil(buffer.range(from: .init(line: 0, character: 2), to: .init(line: 0, character: 3)))
        XCTAssertNil(buffer.range(from: .init(line: 0, character: 4), to: .init(line: 1, character: 0)))
        XCTAssertNil(buffer.range(from: .init(line: 1, character: 0), to: .init(line: 0, character: 3)))
        XCTAssertNil(buffer.range(from: .init(line: 4, character: 0), to: .init(line: 4, character: Int.max)))
        XCTAssertNil(buffer.range(from: .init(line: 0, character: 0), to: .init(line: 0, character: Int.max)))
        let emptyLines = IDELanguageServerTools.UTF16Ranges("\n\n")
        XCTAssertEqual(emptyLines.position(at: 0), .init(line: 0, character: 0))
        XCTAssertEqual(emptyLines.position(at: 1), .init(line: 1, character: 0))
        XCTAssertEqual(emptyLines.position(at: 2), .init(line: 2, character: 0))
    }

    func testSelectionChangeAndSessionReplacementRetireInFlightReplies() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.start()
        var queries = fixture.transport.queries.makeAsyncIterator()
        let first = try XCTUnwrap(fixture.tools.request(.hover))
        _ = await queries.next(isolation: #isolation)
        fixture.textView.setSelectedRange(NSRange(location: 1, length: 0))
        fixture.tools.selectionDidChange()
        fixture.textView.setSelectedRange(NSRange(location: 3, length: 0))
        fixture.tools.selectionDidChange()
        XCTAssertTrue(first.isCancelled)

        let second = try XCTUnwrap(fixture.tools.request(.hover))
        _ = await queries.next(isolation: #isolation)
        fixture.transport.reply(["contents": "late first hover"])
        await first.value
        guard case .loading? = fixture.tools.presentation else { return XCTFail("Expected the second request") }

        fixture.attach(session: nil)
        XCTAssertTrue(second.isCancelled)
        fixture.transport.reply(["contents": "late second hover"])
        await second.value
        XCTAssertNil(fixture.tools.presentation)
    }

    func testCompletionRequiresExplicitPreviewAndUsesNativeUndo() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.start()
        let item = try await fixture.completion()
        fixture.tools.acceptCompletion()
        XCTAssertEqual(fixture.textView.string, "old")

        fixture.tools.previewCompletion(item)
        guard case .completionPreview(let preview)? = fixture.tools.presentation else {
            return XCTFail("Expected a completion preview")
        }
        XCTAssertEqual(preview.range, NSRange(location: 0, length: 3))
        XCTAssertEqual(preview.original, "old")
        XCTAssertEqual(fixture.textView.string, "old")
        fixture.tools.acceptCompletion()
        XCTAssertEqual(fixture.textView.string, "new")
        XCTAssertTrue(fixture.textView.history.canUndo)
        fixture.textView.history.undo()
        XCTAssertEqual(fixture.textView.string, "old")
    }

    func testAdditionalAndOutOfRangeEditsStayInPreview() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await fixture.start()
        for (end, additionalEdits) in [(3, [Fixture.edit(end: 0, text: "import A\n")]), (4, [])] {
            let current = try await fixture.completion(end: end, additionalEdits: additionalEdits)
            fixture.tools.previewCompletion(current)
            guard case .completionPreview(let preview)? = fixture.tools.presentation else {
                return XCTFail("Expected an unappliable preview")
            }
            XCTAssertNil(preview.range)
            fixture.tools.acceptCompletion()
            XCTAssertEqual(fixture.textView.string, "old")
        }
    }

    func testEditRetiresPreviewAndAcceptanceRechecksExactBuffer() async throws {
        let fixture = try Fixture(text: "caf\u{00E9}")
        defer { fixture.cleanUp() }
        try await fixture.start()
        let item = try await fixture.completion(end: 4)
        fixture.tools.previewCompletion(item)
        fixture.textView.string = "cafe\u{0301}"
        fixture.textView.setSelectedRange(NSRange(location: 4, length: 0))
        fixture.tools.acceptCompletion()
        XCTAssertEqual(Array(fixture.textView.string.utf16), Array("cafe\u{0301}".utf16))

        fixture.tools.bufferDidChange()
        XCTAssertNil(fixture.tools.presentation)
        let current = try await fixture.completion(end: 4)
        fixture.tools.previewCompletion(current)
        fixture.textView.string = "next"
        fixture.tools.bufferDidChange()
        XCTAssertNil(fixture.tools.presentation)
        fixture.tools.acceptCompletion()
        XCTAssertEqual(fixture.textView.string, "next")
    }

    private final class UndoTextView: NSTextView {
        let history = UndoManager()
        override var undoManager: UndoManager? { history }
    }

    @MainActor
    private final class Fixture {
        let workspace: TemporaryTestWorkspace
        let root: String
        let file: URL
        let executable: LanguageServerSession.ExecutableIdentity
        let session = LanguageServerSession()
        let transport = Transport()
        let tools = IDELanguageServerTools()
        let textView = UndoTextView(frame: .zero)

        init(text: String = "old") throws {
            workspace = try TemporaryTestWorkspace()
            root = try WorkspaceDirectory(selectedRoot: workspace.directory.path).path
            file = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("fixture.swift")
            try Data(text.utf8).write(to: file)
            executable = try .inspect(at: workspace.writeCLI("#!/bin/sh\nexit 0\n"), arguments: [])
            textView.isRichText = false
            textView.allowsUndo = true
            textView.history.groupsByEvent = false
            textView.string = text
            textView.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        }

        func start() async throws {
            _ = try await session.start(approvedExecutable: executable, workspace: root,
                                        isAuthorized: { _ in true }, makeTransport: { _, _, _, _ in self.transport })
            attach(session: session)
        }

        func attach(session: LanguageServerSession?) {
            tools.update(editor: textView, path: file.path, workspace: root,
                         session: session, diagnostics: nil, onDefinition: nil)
        }

        func completion(end: Int = 3, additionalEdits: [JSONValue] = []) async throws -> LanguageServerSession.CompletionItem {
            var queries = transport.queries.makeAsyncIterator()
            let task = try XCTUnwrap(tools.request(.completion))
            _ = await queries.next(isolation: #isolation)
            transport.reply([["label": "new", "textEdit": Self.edit(end: end, text: "new"),
                              "additionalTextEdits": .array(additionalEdits)]])
            await task.value
            guard case .completions(let items)? = tools.presentation else {
                throw LanguageServerSession.Failure.invalidResponse
            }
            return try XCTUnwrap(items.first)
        }

        static func edit(end: Int, text: String) -> JSONValue {
            ["range": ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": .int(end)]],
             "newText": .string(text)]
        }

        func cleanUp() {
            tools.detach()
            session.stop()
            workspace.cleanUp()
        }
    }

    private final class Transport: LanguageServerTransport {
        var onNotification: ((String, JSONValue) -> Void)?
        var onRequest: ((RPCID, String, JSONValue) -> Void)?
        var onClose: ((String) -> Void)?
        private let events = AsyncStream<Void>.makeStream()
        private var pending: [CheckedContinuation<JSONValue, Error>] = []
        var queries: AsyncStream<Void> { events.stream }

        func start() throws {}

        func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue {
            if method == "initialize" {
                return ["capabilities": ["textDocumentSync": 1, "hoverProvider": true, "completionProvider": [:]]]
            }
            return try await withCheckedThrowingContinuation { continuation in
                pending.append(continuation)
                events.continuation.yield(())
            }
        }

        func reply(_ value: JSONValue) { pending.removeFirst().resume(returning: value) }
        func notify(_ method: String, _ params: JSONValue) {}
        func reject(_ id: RPCID) {}
        func waitForProcessExit(timeout: TimeInterval) async {}

        func close(reason: String?) {
            for continuation in pending { continuation.resume(throwing: CancellationError()) }
            pending.removeAll()
            events.continuation.finish()
        }
    }
}
