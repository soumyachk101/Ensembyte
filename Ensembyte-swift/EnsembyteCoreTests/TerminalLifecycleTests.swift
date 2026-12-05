/**
 * [INPUT]: Uses temporary workspaces, a recording launcher, and synthetic SwiftTerm output.
 * [OUTPUT]: Checks shell sharing, explicit script runs, reconnect ownership, and scrollback eviction.
 * [POS]: Exercises TerminalStore and its SwiftTerm view without spawning a shell.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class TerminalLifecycleTests: XCTestCase {
    func testExitedScriptSessionReconnectsAsFreshShellInTheSameTabPosition() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let thread = UUID()
        let launcher = RecordingTerminalLauncher()
        let store = TerminalStore(launch: launcher.launch)
        let script = ProjectScript(name: "Run fixture", command: "printf fixture")

        store.run(script, threadID: thread, directory: workspace)
        let ended = try XCTUnwrap(store.selected(for: thread))
        store.ensureTerminal(threadID: thread, directory: workspace)
        XCTAssertTrue(store.selected(for: thread) === ended)
        let sibling = store.open(threadID: thread, directory: workspace)
        store.selection[thread] = ended.id
        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: workspace))
        XCTAssertEqual(launcher.commands, [script.command, nil])

        ended.view.feed(text: "old terminal output")
        sendExit(to: ended)
        XCTAssertFalse(ended.isRunning)
        XCTAssertTrue(store.selected(for: thread) === ended)
        store.ensureTerminal(threadID: thread, directory: workspace)
        XCTAssertEqual(launcher.commands.count, 2)

        let fresh = try XCTUnwrap(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: workspace))
        XCTAssertTrue(fresh.isRunning)
        XCTAssertNotEqual(fresh.id, ended.id)
        XCTAssertEqual(fresh.title, script.name)
        XCTAssertEqual(fresh.directory, workspace)
        XCTAssertEqual(store.sessions(for: thread).map(\.id), [fresh.id, sibling.id])
        XCTAssertTrue(store.selected(for: thread) === fresh)
        XCTAssertEqual(launcher.commands, [script.command, nil, nil])
        let freshOutput = String(decoding: fresh.view.getTerminal().getBufferAsData(), as: UTF8.self)
        XCTAssertFalse(freshOutput.contains("old terminal output"))

        sendExit(to: fresh)
        store.close(fresh)
        XCTAssertEqual(store.sessions(for: thread).map(\.id), [sibling.id])
        XCTAssertTrue(store.selected(for: thread) === sibling)
    }

    func testDuplicateReconnectStaleCloseAndLateExitLeaveReplacementRunning() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let workspace = fixture.directory.path
        let thread = UUID()
        let launcher = RecordingTerminalLauncher()
        let store = TerminalStore(launch: launcher.launch)
        let ended = store.open(threadID: thread, directory: workspace)
        sendExit(to: ended)

        let fresh = try XCTUnwrap(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: workspace))
        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: workspace))
        store.close(ended)
        sendExit(to: ended)
        XCTAssertTrue(fresh.isRunning)
        XCTAssertEqual(store.sessions(for: thread).map(\.id), [fresh.id])
        XCTAssertTrue(store.selected(for: thread) === fresh)
        XCTAssertEqual(launcher.commands, [nil, nil])

        sendExit(to: fresh)
        store.close(fresh)
        XCTAssertNil(store.reconnect(sessionID: fresh.id, threadID: thread, authorizedDirectory: workspace))
        XCTAssertTrue(store.sessions(for: thread).isEmpty)
        XCTAssertEqual(launcher.commands.count, 2)
    }

    func testReconnectRejectsChangedThreadWorkspaceAndReplacedDirectory() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let original = fixture.directory.appending(path: "original", directoryHint: .isDirectory)
        let other = fixture.directory.appending(path: "other", directoryHint: .isDirectory)
        for workspace in [original, other] {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        }
        let thread = UUID()
        let otherThread = UUID()
        let launcher = RecordingTerminalLauncher()
        let store = TerminalStore(launch: launcher.launch)
        let ended = store.open(threadID: thread, directory: original.path)
        let active = store.open(threadID: otherThread, directory: other.path)
        sendExit(to: ended)

        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: otherThread, authorizedDirectory: other.path))
        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: other.path))
        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: nil))

        let moved = fixture.directory.appending(path: "moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        XCTAssertNil(store.reconnect(sessionID: ended.id, threadID: thread, authorizedDirectory: original.path))
        XCTAssertEqual(launcher.commands.count, 2)
        XCTAssertTrue(store.selected(for: thread) === ended)
        XCTAssertTrue(store.selected(for: otherThread) === active)
        XCTAssertTrue(active.isRunning)
    }

    func testFailedLaunchLeavesAnEndedSession() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let launcher = RecordingTerminalLauncher()
        launcher.starts = false
        let store = TerminalStore(launch: launcher.launch)
        let thread = UUID()

        let ended = store.open(threadID: thread, directory: fixture.directory.path)

        XCTAssertFalse(ended.isRunning)
        XCTAssertTrue(store.selected(for: thread) === ended)
        XCTAssertEqual(launcher.commands, [nil])
    }

    func testMissingWorkspaceCannotLaunchAShell() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let launcher = RecordingTerminalLauncher()
        let store = TerminalStore(launch: launcher.launch)
        let missing = fixture.directory.appending(path: "missing").path
        let session = store.open(threadID: UUID(), directory: missing)
        XCTAssertFalse(session.isRunning)
        XCTAssertTrue(launcher.commands.isEmpty)
    }

    func testLargeOutputKeepsLatestLinesWithinConfiguredScrollbackLimit() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let launcher = RecordingTerminalLauncher()
        let store = TerminalStore(launch: launcher.launch)
        let session = store.open(threadID: UUID(), directory: fixture.directory.path)
        let limit = TerminalSession.scrollbackLineLimit
        let terminal = session.view.getTerminal()
        let count = (limit + terminal.rows) * 4

        let output = (0..<count).map { "fixture-\($0)" }.joined(separator: "\r\n")
        session.view.feed(text: output)

        let retained = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
        let lines = retained.split(separator: "\n")
        XCTAssertEqual(terminal.options.scrollback, limit)
        XCTAssertLessThanOrEqual(lines.count, limit + terminal.rows)
        XCTAssertGreaterThan(lines.count, terminal.rows)
        XCTAssertFalse(lines.contains("fixture-0"))
        XCTAssertEqual(lines.last, "fixture-\(count - 1)")
    }

    private func sendExit(to session: TerminalSession) {
        session.view.processDelegate?.processTerminated(source: session.view, exitCode: 0)
    }

    @MainActor
    private final class RecordingTerminalLauncher {
        var commands: [String?] = []
        var starts = true

        func launch(_ session: TerminalSession, command: String?) -> Bool {
            commands.append(command)
            return starts
        }
    }
}
