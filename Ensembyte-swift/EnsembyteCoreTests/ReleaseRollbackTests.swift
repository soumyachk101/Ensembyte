/**
 * [INPUT]: Uses the updater handoff script with test-owned bundles and an injected move failure.
 * [OUTPUT]: Checks failure rollback, staging cleanup, and preservation of prior recovery content.
 * [POS]: Exercises the install failure path without opening any bundle or replacing any installed app.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class ReleaseRollbackTests: XCTestCase {
    @MainActor
    func testMissingStagedBundlePreservesInstalledAppWorkspaceAndExistingBackup() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let installed = root.appending(path: "Fixture.app", directoryHint: .isDirectory)
        let oldRecovery = root.appending(path: ".Fixture.app.previous", directoryHint: .isDirectory)
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        for path in [installed, oldRecovery, staging] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        }
        let installedSentinel = installed.appending(path: "current")
        let recoverySentinel = oldRecovery.appending(path: "previous")
        let workspace = root.appending(path: "workspace")
        try Data("installed bundle".utf8).write(to: installedSentinel)
        try Data("previous recovery".utf8).write(to: recoverySentinel)
        try Data("workspace data".utf8).write(to: workspace)

        let script = root.appending(path: "install.sh")
        try AppUpdater.installerScript.write(to: script, atomically: true, encoding: .utf8)
        let missing = staging.appending(path: "Missing.app")
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [script.path, "2147483647", missing.path, installed.path, installed.path]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": root.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()

        XCTAssertNotEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: installedSentinel, encoding: .utf8), "installed bundle")
        XCTAssertEqual(try String(contentsOf: recoverySentinel, encoding: .utf8), "previous recovery")
        XCTAssertEqual(try String(contentsOf: workspace, encoding: .utf8), "workspace data")
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    @MainActor
    func testIncomingMoveFailureAfterOriginalMovesRestoresInstalledAppAndCleansUp() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? files.removeItem(at: root) }

        let installed = root.appending(path: "Fixture.app", directoryHint: .isDirectory)
        let oldRecovery = root.appending(path: ".Fixture.app.previous", directoryHint: .isDirectory)
        let staging = root.appending(path: "staging", directoryHint: .isDirectory)
        let staged = staging.appending(path: "Fixture.app", directoryHint: .isDirectory)
        for path in [installed, oldRecovery, staging, staged] {
            try files.createDirectory(at: path, withIntermediateDirectories: false)
        }
        let installedSentinel = installed.appending(path: "current")
        let recoverySentinel = oldRecovery.appending(path: "previous")
        let workspace = root.appending(path: "workspace")
        try Data("installed bundle".utf8).write(to: installedSentinel)
        try Data("previous recovery".utf8).write(to: recoverySentinel)
        try Data("workspace data".utf8).write(to: workspace)
        try Data("staged update".utf8).write(to: staged.appending(path: "update"))

        let moveAttempt = root.appending(path: "move-attempt")
        let moveTool = root.appending(path: "mv")
        try #"""
        #!/bin/sh
        [ "$#" = 2 ] || exit 2
        case "$1:$2" in
            "$ENSEMBYTE_FIXTURE_DEST":*/previous.app|*/previous.app:"$ENSEMBYTE_FIXTURE_DEST")
                exec /bin/mv "$1" "$2"
                ;;
            */incoming.app:"$ENSEMBYTE_FIXTURE_DEST")
                [ ! -e "$2" ] || exit 3
                /bin/cat "${1%/*}/previous.app/current" "$1/update" > "$ENSEMBYTE_MOVE_ATTEMPT"
                exit 1
                ;;
            *) exit 2 ;;
        esac
        """#.write(to: moveTool, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: moveTool.path)

        let script = root.appending(path: "install.sh")
        try AppUpdater.installerScript.write(to: script, atomically: true, encoding: .utf8)
        let result = try await Shell.run(URL(filePath: "/bin/sh"),
            [script.path, "2147483647", staged.path, installed.path, installed.path],
            in: root, environment: [
                "PATH": "\(root.path):/usr/bin:/bin",
                "HOME": root.path,
                "ENSEMBYTE_FIXTURE_DEST": installed.path,
                "ENSEMBYTE_MOVE_ATTEMPT": moveAttempt.path,
            ], timeout: 10, outputLimit: 4_096)

        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.output.contains("Could not move the update into place"))
        XCTAssertEqual(try String(contentsOf: moveAttempt, encoding: .utf8), "installed bundlestaged update")
        XCTAssertEqual(try String(contentsOf: installedSentinel, encoding: .utf8), "installed bundle")
        XCTAssertEqual(try String(contentsOf: recoverySentinel, encoding: .utf8), "previous recovery")
        XCTAssertEqual(try String(contentsOf: workspace, encoding: .utf8), "workspace data")
        XCTAssertFalse(files.fileExists(atPath: installed.appending(path: "update").path))
        XCTAssertFalse(files.fileExists(atPath: staging.path))
        XCTAssertFalse(try files.contentsOfDirectory(atPath: root.path).contains {
            $0.hasPrefix(".ensembyte-update.")
        })
    }
}
