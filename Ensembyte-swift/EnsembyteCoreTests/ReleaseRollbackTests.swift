/**
 * [INPUT]: Uses the updater handoff script with test-owned directories and a missing staged bundle.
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
}
