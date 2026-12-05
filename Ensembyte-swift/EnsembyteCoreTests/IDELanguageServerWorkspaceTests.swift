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
        await Task.yield()
        XCTAssertEqual(server.diagnostic(for: file.path, in: scope)?.diagnostics.first?.message, "Fixture diagnostic")
        server.keepOnly(.init(projectID: UUID(), path: scope.path))
        XCTAssertNil(server.session(for: scope))
        XCTAssertNil(server.diagnostic(for: file.path, in: scope))
        XCTAssertEqual(transport.closes, 1)
    }

    private final class Transport: LanguageServerTransport {
        var onNotification: ((String, JSONValue) -> Void)?
        var onRequest: ((RPCID, String, JSONValue) -> Void)?
        var onClose: ((String) -> Void)?
        var closes = 0
        func start() throws {}
        func request(_ method: String, _ params: JSONValue, timeout: Duration?) async throws -> JSONValue {
            ["capabilities": ["textDocumentSync": 1]]
        }
        func notify(_ method: String, _ params: JSONValue) {}
        func reject(_ id: RPCID) {}
        func waitForProcessExit(timeout: TimeInterval) async {}
        func close(reason: String?) { closes += 1 }
    }
}
