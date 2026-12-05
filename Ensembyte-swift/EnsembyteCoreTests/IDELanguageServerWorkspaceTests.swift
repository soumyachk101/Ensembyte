/**
 * [INPUT]: Uses isolated approvals, workspace files, and a synthetic language server transport.
 * [OUTPUT]: Checks explicit startup, diagnostic routing, and cleanup on workspace change.
 * [POS]: Exercises the integration between workspace approval and native editor session ownership.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class IDELanguageServerWorkspaceTests: XCTestCase {
    func testStartedSessionRoutesDiagnosticsAndStopsWhenWorkspaceChanges() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let suite = "Ensembyte.LSPWorkspace.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let server = IDELanguageServerWorkspace(defaults: defaults)
        let scope = IDELanguageServerWorkspace.Scope(projectID: UUID(), path: fixture.directory.path)
        let file = fixture.directory.appending(path: "file.swift")
        try Data("let value = 1\n".utf8).write(to: file)
        let executable = try fixture.writeCLI("#!/bin/sh\nexit 0\n")
        let approval = try await server.approvals.prepareApproval(
            projectID: scope.projectID, workspacePath: scope.path, executableURL: executable, arguments: []
        )
        try server.approvals.confirm(approval, projectID: scope.projectID, workspacePath: scope.path)
        let transport = Transport()
        XCTAssertNil(server.session(for: scope))
        try await server.start(approval.executable, in: scope, isCurrent: { true },
                               makeTransport: { _, _, _, _ in transport })

        let session = try XCTUnwrap(server.session(for: scope))
        let document = try session.openDocument(path: file.path, languageID: "swift", text: "let value = 1\n")
        transport.onNotification?("textDocument/publishDiagnostics", [
            "uri": .string(document.url.absoluteString), "version": .int(document.version),
            "diagnostics": [["message": "Fixture diagnostic", "range": [
                "start": ["line": 0, "character": 0], "end": ["line": 0, "character": 3]
            ]]],
        ])
        for _ in 0..<20 {
            if server.diagnostic(for: file.path, in: scope) != nil { break }
            await Task.yield()
        }
        XCTAssertEqual(server.diagnostic(for: file.path, in: scope)?.diagnostics.first?.message, "Fixture diagnostic")
        XCTAssertEqual(server.definitionPath(document.url, in: scope, from: session), file.path)
        XCTAssertNil(server.definitionPath(fixture.directory.deletingLastPathComponent(), in: scope, from: session))
        XCTAssertNil(server.definitionPath(file, in: scope, from: LanguageServerSession()))
        server.keepOnly(.init(projectID: UUID(), path: scope.path))
        XCTAssertNil(server.session(for: scope))
        XCTAssertNil(server.definitionPath(file, in: scope, from: session))
        XCTAssertNil(server.diagnostic(for: file.path, in: scope))
        XCTAssertEqual(transport.closes, 1)

        let unsupported = Transport(syncKind: 0)
        do {
            try await server.start(approval.executable, in: scope, isCurrent: { true },
                                   makeTransport: { _, _, _, _ in unsupported })
            XCTFail("Expected an unsupported synchronization error")
        } catch IDELanguageServerWorkspace.Failure.unsupportedSynchronization {
            XCTAssertNil(server.session(for: scope))
            XCTAssertEqual(unsupported.closes, 1)
        }
    }

    func testDefinitionSelectionRequiresExactUnchangedTextAndScalarBoundaries() throws {
        let text = "🧪 hello\r\n"
        let url = URL(fileURLWithPath: "/fixture.swift")
        let range = LanguageServerSession.TextRange(start: .init(line: 0, character: 3),
                                                   end: .init(line: 0, character: 8))
        let target = LanguageServerSession.Definition(url: url, range: range)
        let jump = try XCTUnwrap(IDETextEditor.DefinitionJump(target: target, diskText: text, bufferText: text))
        XCTAssertEqual(jump.selection(in: text), NSRange(location: 3, length: 5))
        XCTAssertNil(jump.selection(in: "🧪 world\r\n"))
        XCTAssertNil(IDETextEditor.DefinitionJump(target: target, diskText: text, bufferText: "🧪 world\r\n"))
        let splitScalar = LanguageServerSession.TextRange(start: .init(line: 0, character: 1), end: range.end)
        XCTAssertNil(IDETextEditor.DefinitionJump(target: .init(url: url, range: splitScalar), diskText: text, bufferText: text))
    }

    private final class Transport: LanguageServerTransport {
        var onNotification: ((String, JSONValue) -> Void)?
        var onRequest: ((RPCID, String, JSONValue) -> Void)?
        var onClose: ((String) -> Void)?
        var closes = 0
        let syncKind: Int

        init(syncKind: Int = 1) { self.syncKind = syncKind }

        func start() throws {}
        func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue {
            ["capabilities": ["textDocumentSync": .int(syncKind)]]
        }
        func notify(_ method: String, _ params: JSONValue) {}
        func reject(_ id: RPCID) {}
        func waitForProcessExit(timeout: TimeInterval) async {}
        func close(reason: String?) { closes += 1 }
    }
}
