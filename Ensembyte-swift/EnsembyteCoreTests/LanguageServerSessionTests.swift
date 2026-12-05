/**
 * [INPUT]: Uses temporary workspaces and scripted Content-Length language server messages.
 * [OUTPUT]: Checks LSP authorization, protocol lifetimes, admission, and editor preview boundaries.
 * [POS]: Exercises LanguageServerSession without spawning a process.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class LanguageServerSessionTests: XCTestCase {
    @MainActor
    func testNegotiatesUTF16AndReplacesIncrementalTextInUTF16() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let capabilities = try await fixture.start()
        XCTAssertEqual(capabilities.change, .incremental)
        XCTAssertTrue(capabilities.hover)
        XCTAssertTrue(capabilities.definition)
        XCTAssertTrue(capabilities.completion)
        let initialize = try XCTUnwrap(fixture.transport.requests.first)
        XCTAssertEqual(initialize.method, "initialize")
        XCTAssertEqual(initialize.params["rootUri"]?.string, fixture.root.absoluteString)
        XCTAssertEqual(initialize.params["capabilities"]?["general"]?["positionEncodings"], ["utf-16"])
        XCTAssertGreaterThan(initialize.timeout, .zero)
        XCTAssertEqual(fixture.transport.events, ["initialize", "initialized"])

        let opened = try fixture.open(text: "a\r\n👋")
        let changed = try fixture.session.changeDocument(opened, text: "new")
        try fixture.session.closeDocument(changed)
        XCTAssertGreaterThan(changed.version, opened.version)
        XCTAssertEqual(Array(fixture.transport.events.suffix(3)), [
            "textDocument/didOpen", "textDocument/didChange", "textDocument/didClose",
        ])
        let change = try XCTUnwrap(fixture.transport.notifications.dropLast().last?.params["contentChanges"]?[0])
        XCTAssertEqual(change["range"]?["end"], ["line": 1, "character": 2])
        XCTAssertEqual(change["text"], "new")
    }

    @MainActor
    func testRejectsUnsupportedPositionEncodingAndDisablesUnavailableFeatures() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.transport.capabilities = ["positionEncoding": "utf-8"]
        do {
            _ = try await fixture.start()
            XCTFail("Expected unsupported encoding")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .unsupportedPositionEncoding)
        }
        XCTAssertEqual(fixture.transport.closeCount, 1)
        XCTAssertEqual(fixture.transport.events, ["initialize", "close"])

        let limited = FakeLanguageServerTransport()
        limited.capabilities = ["textDocumentSync": 1]
        _ = try await fixture.start(using: limited)
        let document = try fixture.open()
        do {
            _ = try await fixture.session.hover(for: document, at: .init(line: 0, character: 0))
            XCTFail("Expected unavailable hover")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .unsupportedFeature)
        }
        XCTAssertEqual(limited.requests.map(\.method), ["initialize"])
    }

    @MainActor
    func testWorkspaceRevocationAndExecutableReplacementPreventLaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.authorized = false
        do {
            _ = try await fixture.start()
            XCTFail("Expected workspace rejection")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .unauthorizedWorkspace)
        }
        fixture.authorized = true
        try Data("changed contents".utf8).write(to: URL(fileURLWithPath: fixture.identity.path))
        do {
            _ = try await fixture.start()
            XCTFail("Expected changed executable rejection")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .invalidExecutable)
        }
        XCTAssertEqual(fixture.transport.startCount, 0)
    }

    @MainActor
    func testMalformedOversizedAndBackloggedInputRetiresTheSession() async throws {
        let oversized = Data("Content-Length: \(StdioFramer.sizeLimit + 1)\r\n\r\n".utf8)
        let malformed = Data("Content-Length: 1\r\n\r\n{".utf8)
        for input in [oversized, malformed] {
            let fixture = try Fixture()
            defer { fixture.cleanUp() }
            _ = try await fixture.start()
            let document = try fixture.open()
            fixture.transport.receive(input)
            XCTAssertFalse(fixture.session.isCurrent(document))
            XCTAssertEqual(fixture.transport.closeCount, 1)
        }

        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let limited = FakeLanguageServerTransport(budget: .init(bytes: 1024, messages: 1))
        _ = try await fixture.start(using: limited)
        let one = FakeLanguageServerTransport.frame(["jsonrpc": "2.0", "method": "window/logMessage"])
        limited.receive(one + one)
        XCTAssertEqual(limited.closeCount, 1)
        XCTAssertNil(fixture.session.capabilities)
    }

    @MainActor
    func testDiagnosticsRequireCurrentVersionEvenAfterReopen() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        var updates: [LanguageServerSession.DiagnosticUpdate] = []
        fixture.session.onDiagnostics = { updates.append($0) }
        let opened = try fixture.open()
        fixture.diagnostics(for: opened, version: nil)
        fixture.diagnostics(for: opened, version: opened.version)
        XCTAssertEqual(updates.flatMap(\.diagnostics).map(\.message), ["fixture diagnostic"])

        let changed = try fixture.session.changeDocument(opened, text: "new")
        fixture.diagnostics(for: opened, version: opened.version)
        fixture.diagnostics(for: changed, version: changed.version)
        try fixture.session.closeDocument(changed)
        let reopened = try fixture.open()
        fixture.diagnostics(for: changed, version: changed.version)
        fixture.diagnostics(for: reopened, version: reopened.version)
        XCTAssertEqual(updates.filter { !$0.diagnostics.isEmpty }.map(\.document), [opened, changed, reopened])
    }

    @MainActor
    func testEditedDocumentRetiresPendingReplyAndTaskCancellationRetiresRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        let opened = try fixture.open()
        let stale = Task { try await fixture.session.hover(for: opened, at: .init(line: 0, character: 0)) }
        let staleRequest = await fixture.transport.nextRequest()
        let changed = try fixture.session.changeDocument(opened, text: "new")
        do {
            _ = try await stale.value
            XCTFail("Expected stale document")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .staleDocument)
        }
        XCTAssertEqual(fixture.transport.cancelled, [staleRequest.id])
        fixture.transport.reply(to: staleRequest, with: ["contents": "stale"])

        let cancelled = Task { try await fixture.session.hover(for: changed, at: .init(line: 0, character: 0)) }
        let cancelledRequest = await fixture.transport.nextRequest()
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(fixture.transport.cancelled, [staleRequest.id, cancelledRequest.id])
        fixture.transport.reply(to: cancelledRequest, with: ["contents": "late"])
        XCTAssertTrue(fixture.session.isCurrent(changed))
    }

    @MainActor
    func testHoverDecodesUTF16ReplyAndDropsReplyAfterWorkspaceRevocation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        let document = try fixture.open(text: "👋text")
        let position = LanguageServerSession.Position(line: 0, character: 2)
        let hover = Task { try await fixture.session.hover(for: document, at: position) }
        let request = await fixture.transport.nextRequest()
        XCTAssertEqual(request.params["position"], ["line": 0, "character": 2])
        XCTAssertGreaterThan(request.timeout, .zero)
        fixture.transport.reply(to: request, with: [
            "contents": ["kind": "plaintext", "value": "fixture hover"],
            "range": ["start": ["line": 0, "character": 2], "end": ["line": 0, "character": 6]],
        ])
        let result = try await hover.value
        XCTAssertEqual(result?.contents, ["fixture hover"])
        XCTAssertEqual(result?.range?.start, position)

        let revoked = Task { try await fixture.session.hover(for: document, at: position) }
        let pending = await fixture.transport.nextRequest()
        fixture.authorized = false
        fixture.transport.reply(to: pending, with: ["contents": "old workspace"])
        do {
            _ = try await revoked.value
            XCTFail("Expected revoked workspace")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .unauthorizedWorkspace)
        }
        XCTAssertEqual(fixture.transport.closeCount, 1)
    }

    @MainActor
    func testCrashClosesOwnedTransportAndLateCallbacksCannotTouchNextGeneration() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        let opened = try fixture.open()
        let pending = Task { try await fixture.session.hover(for: opened, at: .init(line: 0, character: 0)) }
        _ = await fixture.transport.nextRequest()
        let lateClose = fixture.transport.onClose
        let lateNotification = fixture.transport.onNotification
        fixture.transport.crash()
        do {
            _ = try await pending.value
            XCTFail("Expected failure after crash")
        } catch let error as LanguageServerSession.Failure {
            XCTAssertEqual(error, .notRunning)
        }
        XCTAssertEqual(fixture.transport.closeCount, 1)

        let next = FakeLanguageServerTransport()
        _ = try await fixture.start(using: next)
        let active = try fixture.open()
        var updates = 0
        fixture.session.onDiagnostics = { _ in updates += 1 }
        lateNotification?("textDocument/publishDiagnostics", fixture.diagnosticParams(for: active, version: active.version))
        lateClose?("late")
        XCTAssertEqual(updates, 0)
        XCTAssertFalse(fixture.session.isCurrent(opened))
        XCTAssertTrue(fixture.session.isCurrent(active))
        XCTAssertEqual(next.closeCount, 0)
    }

    @MainActor
    func testDefinitionsAreLocalAndCompletionEditsAreData() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        let outside = fixture.temporary.directory.appendingPathComponent("outside.swift")
        try Data().write(to: outside)
        let link = fixture.root.appendingPathComponent("link.swift")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let document = try fixture.open()
        let position = LanguageServerSession.Position(line: 0, character: 0)
        let definition = Task { try await fixture.session.definition(for: document, at: position) }
        let definitionRequest = await fixture.transport.nextRequest()
        let remote = "file://example.invalid" + document.url.path
        fixture.transport.reply(to: definitionRequest, with: [
            ["uri": .string(outside.absoluteString), "range": Fixture.range],
            ["uri": .string(link.absoluteString), "range": Fixture.range],
            ["uri": .string(remote), "range": Fixture.range],
            ["uri": "https://example.invalid/code.swift", "range": Fixture.range],
            ["targetUri": .string(document.url.absoluteString), "targetSelectionRange": Fixture.range],
        ])
        let targets = try await definition.value
        XCTAssertEqual(targets.map(\.url), [document.url])

        let completion = Task { try await fixture.session.completion(for: document, at: position) }
        let completionRequest = await fixture.transport.nextRequest()
        fixture.transport.reply(to: completionRequest, with: [
            "isIncomplete": true,
            "items": [[
                "label": "replacement",
                "textEdit": ["range": Fixture.range, "newText": "preview"],
                "additionalTextEdits": [["range": Fixture.range, "newText": "also preview"]],
                "command": ["command": "fixture.unsupported"],
            ]],
        ])
        let result = try await completion.value
        XCTAssertTrue(result.isIncomplete)
        XCTAssertEqual(result.items.first?.replacement?.newText, "preview")
        XCTAssertEqual(result.items.first?.additionalEdits.map(\.newText), ["also preview"])
        let contents = try String(contentsOf: document.url, encoding: .utf8)
        XCTAssertEqual(contents, "fixture")
    }

    @MainActor
    func testUnsolicitedRequestsRejectedAndShutdownWaitsBeforeOwnedClose() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.start()
        let document = try fixture.open()
        for method in ["workspace/applyEdit", "workspace/executeCommand", "window/showDocument"] {
            fixture.transport.receive(FakeLanguageServerTransport.frame([
                "jsonrpc": "2.0", "id": .string(method), "method": .string(method), "params": [:],
            ]))
        }
        XCTAssertEqual(fixture.transport.rejected, [
            .string("workspace/applyEdit"), .string("workspace/executeCommand"), .string("window/showDocument"),
        ])
        await fixture.session.shutdown()
        await fixture.session.shutdown()
        fixture.session.stop()
        XCTAssertFalse(fixture.session.isCurrent(document))
        XCTAssertEqual(Array(fixture.transport.events.suffix(4)), ["shutdown", "exit", "wait", "close"])
        XCTAssertEqual(fixture.transport.closeCount, 1)
    }

    @MainActor
    private final class Fixture {
        static let range: JSONValue = ["start": ["line": 0, "character": 0], "end": ["line": 0, "character": 1]]
        let temporary: TemporaryTestWorkspace
        let root: URL
        let file: URL
        let identity: LanguageServerSession.ExecutableIdentity
        let transport = FakeLanguageServerTransport()
        let session = LanguageServerSession()
        var authorized = true

        init() throws {
            temporary = try TemporaryTestWorkspace()
            let folder = temporary.directory.appendingPathComponent("workspace", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                root = URL(fileURLWithPath: try WorkspaceDirectory(selectedRoot: folder.path).path, isDirectory: true)
                file = root.appendingPathComponent("test.swift")
                try Data("fixture".utf8).write(to: file)
                let executable = try temporary.writeCLI("#!/bin/sh\nexit 0\n")
                identity = try .inspect(at: executable, arguments: ["--stdio"])
            } catch {
                temporary.cleanUp()
                throw error
            }
        }

        func start(using override: FakeLanguageServerTransport? = nil) async throws -> LanguageServerSession.Capabilities {
            let wire = override ?? transport
            return try await session.start(
                approvedExecutable: identity, workspace: root.path,
                isAuthorized: { [weak self] _ in self?.authorized == true },
                makeTransport: { executable, directory, arguments, environment in
                    XCTAssertEqual(executable.path, self.identity.path)
                    XCTAssertEqual(directory, self.root)
                    XCTAssertEqual(arguments, ["--stdio"])
                    XCTAssertEqual(Set(environment.keys), ["PATH", "LANG", "HOME", "TMPDIR"])
                    XCTAssertNotEqual(environment["HOME"], self.root.path)
                    return wire
                }
            )
        }

        func open(text: String = "fixture") throws -> LanguageServerSession.Document {
            try session.openDocument(path: file.path, languageID: "swift", text: text)
        }

        func diagnosticParams(for document: LanguageServerSession.Document, version: Int?) -> JSONValue {
            var params: [String: JSONValue] = [
                "uri": .string(document.url.absoluteString),
                "diagnostics": [["range": Self.range, "message": "fixture diagnostic", "severity": 1]],
            ]
            if let version { params["version"] = .int(version) }
            return .object(params)
        }

        func diagnostics(for document: LanguageServerSession.Document, version: Int?) {
            transport.receive(FakeLanguageServerTransport.frame([
                "jsonrpc": "2.0", "method": "textDocument/publishDiagnostics",
                "params": diagnosticParams(for: document, version: version),
            ]))
        }

        func cleanUp() {
            session.stop()
            temporary.cleanUp()
        }
    }
}

@MainActor
private final class FakeLanguageServerTransport: LanguageServerTransport {
    struct Request: Sendable {
        let id: Int
        let method: String
        let params: JSONValue
        let timeout: Duration
    }

    var onNotification: ((String, JSONValue) -> Void)?
    var onClose: ((String) -> Void)?
    var onRequest: ((RPCID, String, JSONValue) -> Void)?
    var capabilities: JSONValue = [
        "positionEncoding": "utf-16",
        "textDocumentSync": ["openClose": true, "change": 2],
        "hoverProvider": true, "definitionProvider": true, "completionProvider": [:],
    ]
    private(set) var startCount = 0
    private(set) var closeCount = 0
    private(set) var events: [String] = []
    private(set) var notifications: [(method: String, params: JSONValue)] = []
    private(set) var requests: [Request] = []
    private(set) var rejected: [RPCID] = []
    private(set) var cancelled: [Int] = []
    private var framer = StdioFramer(framing: .contentLength)
    private let budget: StdioProcess.OutputBudget
    private var pending: [Int: CheckedContinuation<JSONValue, any Error>] = [:]
    private var queued: [Request] = []
    private var requestWaiter: CheckedContinuation<Request, Never>?

    init(budget: StdioProcess.OutputBudget = .init(bytes: 1024 * 1024, messages: 32)) {
        self.budget = budget
    }

    func start() throws { startCount += 1 }

    func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue {
        let request = Request(id: requests.count + 1, method: method, params: params, timeout: timeout ?? .zero)
        events.append(method)
        requests.append(request)
        switch method {
        case "initialize": return ["capabilities": capabilities]
        case "shutdown": return .null
        default: break
        }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending[request.id] = continuation
                if let requestWaiter {
                    self.requestWaiter = nil
                    requestWaiter.resume(returning: request)
                } else {
                    queued.append(request)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let requestContinuation = pending.removeValue(forKey: request.id) else { return }
                cancelled.append(request.id)
                requestContinuation.resume(throwing: CancellationError())
            }
        }
    }

    func nextRequest() async -> Request {
        if !queued.isEmpty { return queued.removeFirst() }
        return await withCheckedContinuation { requestWaiter = $0 }
    }

    func notify(_ method: String, _ params: JSONValue) {
        events.append(method)
        notifications.append((method, params))
    }

    func reject(_ id: RPCID) { rejected.append(id) }

    func waitForProcessExit(timeout: TimeInterval) async { events.append("wait") }

    func close(reason: String?) {
        closeCount += 1
        events.append("close")
        for continuation in pending.values {
            continuation.resume(throwing: LanguageServerSession.Failure.notRunning)
        }
        pending.removeAll()
    }

    func crash() { onClose?("fixture crash") }

    static func frame(_ message: JSONValue) -> Data {
        let body = message.data()
        return Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
    }

    func reply(to request: Request, with value: JSONValue) {
        receive(Self.frame(["jsonrpc": "2.0", "id": .int(request.id), "result": value]))
    }

    func receive(_ bytes: Data) {
        var admitted: [(JSONValue, Int)] = []
        defer { for (_, size) in admitted { budget.release(size) } }
        guard let frames = try? framer.append(bytes) else { crash(); return }
        for frame in frames {
            guard budget.acquire(frame.count) else { crash(); return }
            guard let message = JSONValue.parse(frame) else {
                budget.release(frame.count)
                crash()
                return
            }
            admitted.append((message, frame.count))
        }
        for (message, _) in admitted {
            if let method = message["method"]?.string {
                let params = message["params"] ?? .null
                if let rawID = message["id"], let id = RPCID(rawID) {
                    onRequest?(id, method, params)
                } else {
                    onNotification?(method, params)
                }
            } else if case .int(let id) = message["id"], let result = message["result"] {
                pending.removeValue(forKey: id)?.resume(returning: result)
            }
        }
    }
}
