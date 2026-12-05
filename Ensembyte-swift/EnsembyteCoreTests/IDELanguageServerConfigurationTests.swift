/**
 * [INPUT]: Uses isolated defaults and temporary directories and executable files.
 * [OUTPUT]: Checks approval review, persistence, revocation, and workspace and executable identity.
 * [POS]: Exercises the IDE configuration store without starting a language server.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class IDELanguageServerConfigurationTests: XCTestCase {
    @MainActor
    func testReviewDoesNotPersistAndConfirmationRestoresExactArguments() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let arguments = ["--stdio", "two words", "", "$HOME; *.swift", "  leading and trailing  "]
        let approval = try await fixture.prepare(using: store, arguments: arguments)
        XCTAssertEqual(approval.executable.arguments, arguments)
        let before = try await fixture.status(using: fixture.store())
        XCTAssertEqual(before, .unconfigured)

        try store.confirm(approval, projectID: fixture.projectID, workspacePath: fixture.workspace.path)
        let restored = fixture.store()
        let after = try await fixture.status(using: restored)
        XCTAssertEqual(after, .approved(approval.executable))
        XCTAssertTrue(restored.isApproved(approval.executable, projectID: fixture.projectID,
                                          workspacePath: fixture.workspace.path))
    }

    @MainActor
    func testApprovalIsScopedToProjectAndCanonicalWorkspace() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let approval = try await fixture.approve(using: store)
        let otherProject = UUID()
        let otherWorkspace = fixture.root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherWorkspace, withIntermediateDirectories: false)
        let alias = fixture.root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.workspace)

        let wrongProject = try await store.status(projectID: otherProject, workspacePath: fixture.workspace.path)
        let wrongWorkspace = try await store.status(projectID: fixture.projectID, workspacePath: otherWorkspace.path)
        let sameDirectory = try await store.status(projectID: fixture.projectID, workspacePath: alias.path)
        XCTAssertEqual(wrongProject, .unconfigured)
        XCTAssertEqual(wrongWorkspace, .unconfigured)
        XCTAssertEqual(sameDirectory, .approved(approval.executable))
        XCTAssertThrowsError(try store.confirm(approval, projectID: otherProject, workspacePath: fixture.workspace.path))
        XCTAssertThrowsError(try store.confirm(approval, projectID: fixture.projectID, workspacePath: otherWorkspace.path))

        let second = try await store.prepareApproval(projectID: fixture.projectID, workspacePath: otherWorkspace.path,
                                                     executableURL: fixture.executable, arguments: ["--other"])
        try store.confirm(second, projectID: fixture.projectID, workspacePath: otherWorkspace.path)
        let restored = fixture.store()
        let firstStatus = try await fixture.status(using: restored)
        let secondStatus = try await restored.status(projectID: fixture.projectID, workspacePath: otherWorkspace.path)
        XCTAssertEqual(firstStatus, .approved(approval.executable))
        XCTAssertEqual(secondStatus, .approved(second.executable))
    }

    @MainActor
    func testReplacementAtSamePathRequiresNewApproval() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let approval = try await fixture.approve(using: store)
        let retired = fixture.root.appendingPathComponent("retired", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.workspace, to: retired)
        try FileManager.default.createDirectory(at: fixture.workspace, withIntermediateDirectories: false)

        let restored = fixture.store()
        let status = try await fixture.status(using: restored)
        XCTAssertEqual(status, .workspaceChanged)
        XCTAssertFalse(restored.isApproved(approval.executable, projectID: fixture.projectID,
                                           workspacePath: fixture.workspace.path))
        XCTAssertThrowsError(try restored.confirm(approval, projectID: fixture.projectID,
                                                   workspacePath: fixture.workspace.path))
        let replacement = try await fixture.approve(using: restored)
        let replaced = try await fixture.status(using: fixture.store())
        XCTAssertEqual(replaced, .approved(replacement.executable))
    }

    @MainActor
    func testDisableEnableRemoveAndRestore() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let approval = try await fixture.approve(using: store)
        try store.setEnabled(false, projectID: fixture.projectID, workspacePath: fixture.workspace.path)
        let disabled = try await fixture.status(using: store)
        XCTAssertEqual(disabled, .disabled(approval.executable))
        XCTAssertFalse(store.isApproved(approval.executable, projectID: fixture.projectID,
                                        workspacePath: fixture.workspace.path))

        let restored = try await fixture.status(using: fixture.store())
        XCTAssertEqual(restored, .approved(approval.executable))
        try store.setEnabled(true, projectID: fixture.projectID, workspacePath: fixture.workspace.path)
        let enabled = try await fixture.status(using: store)
        XCTAssertEqual(enabled, .approved(approval.executable))

        try store.remove(projectID: fixture.projectID, workspacePath: fixture.workspace.path)
        let revoked = try await fixture.status(using: store)
        let afterRestart = try await fixture.status(using: fixture.store())
        XCTAssertEqual(revoked, .unconfigured)
        XCTAssertEqual(afterRestart, .unconfigured)
        XCTAssertFalse(store.isApproved(approval.executable, projectID: fixture.projectID,
                                        workspacePath: fixture.workspace.path))
    }

    @MainActor
    func testExecutableChangesRequireReviewAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let original = try await fixture.approve(using: store)
        try fixture.writeExecutable("replacement")

        let changed = try await fixture.status(using: fixture.store())
        XCTAssertEqual(changed, .executableChanged(original.executable))
        let updated = try await fixture.approve(using: store)
        XCTAssertNotEqual(original.executable.sha256, updated.executable.sha256)
        let approved = try await fixture.status(using: store)
        XCTAssertEqual(approved, .approved(updated.executable))
    }

    @MainActor
    func testReviewCannotSaveAfterTheExecutableChangesOrAnotherReviewIsSaved() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let first = try await fixture.prepare(using: store)
        try fixture.writeExecutable("changed during review")
        XCTAssertThrowsError(try store.confirm(first, projectID: fixture.projectID, workspacePath: fixture.workspace.path))
        let status = try await fixture.status(using: store)
        XCTAssertEqual(status, .unconfigured)

        let stale = try await fixture.prepare(using: store, arguments: ["first review"])
        let otherStore = fixture.store()
        let saved = try await fixture.approve(using: otherStore)
        XCTAssertThrowsError(try store.confirm(stale, projectID: fixture.projectID, workspacePath: fixture.workspace.path))
        let current = try await fixture.status(using: store)
        XCTAssertEqual(current, .approved(saved.executable))
    }

    @MainActor
    func testReplacingExecutableWithIdenticalBytesRequiresAnotherReview() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let approval = try await fixture.approve(using: store)
        let bytes = try Data(contentsOf: fixture.executable)
        try FileManager.default.moveItem(at: fixture.executable, to: fixture.root.appendingPathComponent("retired"))
        try bytes.write(to: fixture.executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.executable.path)

        XCTAssertFalse(store.isApproved(approval.executable, projectID: fixture.projectID,
                                        workspacePath: fixture.workspace.path))
        let status = try await fixture.status(using: fixture.store())
        XCTAssertEqual(status, .executableChanged(approval.executable))
    }

    @MainActor
    func testAuthorizationRequiresByteIdenticalArguments() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        let approval = try await fixture.prepare(using: store, arguments: ["\u{00e9}"])
        try store.confirm(approval, projectID: fixture.projectID, workspacePath: fixture.workspace.path)
        let differentBytes = try await fixture.prepare(using: store, arguments: ["e\u{0301}"])

        XCTAssertFalse(store.isApproved(differentBytes.executable, projectID: fixture.projectID,
                                        workspacePath: fixture.workspace.path))
    }

    @MainActor
    func testInvalidInputsCannotProduceAReview() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let store = fixture.store()
        for arguments in [["bad\0argument"], Array(repeating: "a", count: 65), [String(repeating: "a", count: 4_097)]] {
            do {
                _ = try await fixture.prepare(using: store, arguments: arguments)
                XCTFail("Expected invalid arguments to be rejected")
            } catch let error as IDELanguageServerConfigurationStore.Failure {
                XCTAssertEqual(error, .invalidArguments)
            }
        }
        do {
            _ = try await store.prepareApproval(projectID: fixture.projectID, workspacePath: fixture.executable.path,
                                                executableURL: fixture.executable, arguments: [])
            XCTFail("Expected a non-directory workspace to be rejected")
        } catch let error as IDELanguageServerConfigurationStore.Failure {
            XCTAssertEqual(error, .workspaceUnavailable)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.executable.path)
        do {
            _ = try await fixture.prepare(using: store)
            XCTFail("Expected a non-executable file to be rejected")
        } catch let error as IDELanguageServerConfigurationStore.Failure {
            XCTAssertEqual(error, .invalidExecutable)
        }
        let status = try await fixture.status(using: store)
        XCTAssertEqual(status, .unconfigured)
    }

    @MainActor
    func testMalformedRecordsAreIgnoredAndTheStoreCapIsEnforced() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let approval = try await fixture.approve(using: fixture.store())
        let key = IDELanguageServerConfigurationStore.defaultsKey
        let original = try XCTUnwrap(fixture.defaults.data(forKey: key))
        let records = try PropertyListDecoder().decode([Data].self, from: original)
        let malformed = Data("{}".utf8)
        let oversizedRecord = Data(repeating: 0, count: 262_145)
        fixture.defaults.set(try PropertyListEncoder().encode([malformed, oversizedRecord] + records), forKey: key)
        let surviving = try await fixture.status(using: fixture.store())
        XCTAssertEqual(surviving, .approved(approval.executable))

        for data in [malformed, Data(repeating: 0, count: 1_048_577)] {
            fixture.defaults.set(data, forKey: key)
            let ignored = try await fixture.status(using: fixture.store())
            XCTAssertEqual(ignored, .unconfigured)
        }
    }

    @MainActor
    private struct Fixture {
        let root: URL
        let workspace: URL
        let executable: URL
        let projectID = UUID()
        let suiteName: String
        let defaults: UserDefaults

        init() throws {
            let token = UUID().uuidString
            suiteName = "IDELanguageServerConfigurationTests.\(token)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            root = FileManager.default.temporaryDirectory.appendingPathComponent(token, isDirectory: true)
            workspace = root.appendingPathComponent("workspace", isDirectory: true)
            executable = root.appendingPathComponent("synthetic-language-server")
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            do {
                try writeExecutable("synthetic language server")
            } catch {
                cleanUp()
                throw error
            }
        }

        func store() -> IDELanguageServerConfigurationStore {
            IDELanguageServerConfigurationStore(defaults: defaults)
        }

        func writeExecutable(_ contents: String) throws {
            try Data(contents.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func prepare(using store: IDELanguageServerConfigurationStore, arguments: [String] = []) async throws
            -> IDELanguageServerConfigurationStore.Approval {
            try await store.prepareApproval(projectID: projectID, workspacePath: workspace.path,
                                            executableURL: executable, arguments: arguments)
        }

        func approve(using store: IDELanguageServerConfigurationStore) async throws
            -> IDELanguageServerConfigurationStore.Approval {
            let approval = try await prepare(using: store)
            try store.confirm(approval, projectID: projectID, workspacePath: workspace.path)
            return approval
        }

        func status(using store: IDELanguageServerConfigurationStore) async throws
            -> IDELanguageServerConfigurationStore.Status {
            try await store.status(projectID: projectID, workspacePath: workspace.path)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: root)
        }
    }
}
