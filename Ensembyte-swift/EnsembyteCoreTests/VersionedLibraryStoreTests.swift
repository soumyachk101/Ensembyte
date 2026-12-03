/**
 * [INPUT]: Uses LibraryStore and the bounded attachment sweep with temporary roots.
 * [OUTPUT]: Checks typed recovery, rotation, interrupted writes, and attachment retention.
 * [POS]: Integrates the storage services using private temporary roots.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class VersionedLibraryStoreTests: XCTestCase {
    func testFirstLaunchRequiresNoExistingPersistenceEvidence() throws {
        try withRoot { root in
            let store = LibraryStore(root: root)
            guard case .firstLaunch = store.load() else {
                return XCTFail("An unused workspace should start empty.")
            }

            let threads = root.appendingPathComponent("threads", isDirectory: true)
            try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: false)
            let intactThreadID = UUID()
            let document = ThreadDocument(threadID: intactThreadID)
            let documentURL = threads.appendingPathComponent(intactThreadID.uuidString + ".json")
            try JSONEncoder.storage.encode(document).write(to: documentURL)

            guard case .recoveryRequired = store.load() else {
                return XCTFail("Persisted conversation history survives a missing library.")
            }
        }
    }

    func testUnreadableLibraryRejectsAnOrdinarySave() throws {
        try withRoot { root in
            let file = root.appendingPathComponent("library.json")
            let damaged = Data(#"{"threads":["#.utf8)
            try damaged.write(to: file)
            let store = LibraryStore(root: root)

            guard case .recoveryRequired = store.load() else {
                return XCTFail("A damaged file must enter recovery.")
            }
            XCTAssertThrowsError(try store.save(Library()))
            XCTAssertEqual(try Data(contentsOf: file), damaged)
        }
    }

    func testRecoveryChoosesLatestValidBackupAndPreservesDamagedOriginal() throws {
        try withRoot { root in
            let store = LibraryStore(root: root, backupLimit: 2)
            for revision in 1...5 {
                try store.save(library(named: "Revision \(revision)"))
            }
            let backups = try FileManager.default.contentsOfDirectory(
                at: store.backupDirectory, includingPropertiesForKeys: nil
            )
            XCTAssertEqual(backups.count, 2)
            let file = root.appendingPathComponent("library.json")
            let damaged = Data("damaged primary".utf8)
            try damaged.write(to: file)

            guard case .recoveryRequired(let recovery) = store.load() else {
                return XCTFail("A backup is a recovery candidate and requires confirmation.")
            }
            XCTAssertEqual(recovery.candidate?.projects.first?.name, "Revision 4")
            XCTAssertEqual(try Data(contentsOf: file), damaged)

            let quarantineURL = try XCTUnwrap(store.restore(recovery))
            XCTAssertEqual(try Data(contentsOf: quarantineURL), damaged)
            guard case .loaded(let library) = store.load() else {
                return XCTFail("A confirmed restore should be a normal readable revision.")
            }
            XCTAssertEqual(library.projects.first?.name, "Revision 4")
        }
    }

    func testDiskFullDuringFirstLegacyMigrationPreservesOriginalBytes() throws {
        try withRoot { root in
            let file = root.appendingPathComponent("library.json")
            let legacy = try JSONEncoder.storage.encode(library(named: "Legacy"))
            try legacy.write(to: file)
            let store = LibraryStore(root: root, atomicWrite: { data, destination in
                if destination.lastPathComponent == "library.json" {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try data.write(to: destination, options: .atomic)
            })

            guard case .loaded(let previous) = store.load() else {
                return XCTFail("Legacy data must load before a migration attempts to write.")
            }
            XCTAssertEqual(previous.projects.first?.name, "Legacy")
            XCTAssertThrowsError(try store.save(library(named: "Uncommitted"))) { error in
                XCTAssertEqual((error as? CocoaError)?.code, .fileWriteOutOfSpace)
            }
            XCTAssertEqual(try Data(contentsOf: file), legacy)
            guard case .loaded(let afterFailure) = LibraryStore(root: root).load() else {
                return XCTFail("A fresh process should still load the prior revision.")
            }
            XCTAssertEqual(afterFailure.projects.first?.name, "Legacy")
        }
    }

    func testIntegrityFailureUsesValidatedBackup() throws {
        try withRoot { root in
            let store = LibraryStore(root: root)
            try store.save(library(named: "Previous revision"))
            try store.save(library(named: "Current revision"))
            let primary = root.appendingPathComponent("library.json")
            let current = try String(contentsOf: primary, encoding: .utf8)
            let damaged = Data(current.replacingOccurrences(of: "Current revision", with: "Unvalidated revision").utf8)
            try damaged.write(to: primary)

            guard case .recoveryRequired(let recovery) = store.load() else {
                return XCTFail("The integrity check should detect a changed payload.")
            }
            XCTAssertEqual(recovery.reason, .damagedLibrary)
            XCTAssertEqual(recovery.candidate?.projects.first?.name, "Previous revision")
            XCTAssertEqual(try Data(contentsOf: primary), damaged)
        }
    }

    func testFutureSchemaRefusesSaveAndRestore() throws {
        try withRoot { root in
            let store = LibraryStore(root: root)
            try store.save(library(named: "Previous revision"))
            try store.save(library(named: "Current revision"))
            let primary = root.appendingPathComponent("library.json")
            let unsupported = Data(#"{"schemaVersion":999,"projects":[],"threads":[]}"#.utf8)
            try unsupported.write(to: primary)

            guard case .recoveryRequired(let recovery) = store.load() else {
                return XCTFail("An unrecognized schema must require a compatible app.")
            }
            XCTAssertEqual(recovery.reason, .unsupportedVersion(999))
            XCTAssertFalse(recovery.canRestore)
            XCTAssertThrowsError(try store.restore(recovery))
            XCTAssertThrowsError(try store.save(Library()))
            XCTAssertEqual(try Data(contentsOf: primary), unsupported)
        }
    }

    func testRecoveryDecisionExpiresWhenPrimaryChanges() throws {
        try withRoot { root in
            let store = LibraryStore(root: root)
            try store.save(library(named: "Previous revision"))
            try store.save(library(named: "Current revision"))
            let primary = root.appendingPathComponent("library.json")
            try Data("original damage".utf8).write(to: primary)
            guard case .recoveryRequired(let recovery) = store.load() else {
                return XCTFail("The damaged primary should require recovery.")
            }

            let changed = Data("updated by another writer".utf8)
            try changed.write(to: primary)
            XCTAssertThrowsError(try store.restore(recovery))
            XCTAssertEqual(try Data(contentsOf: primary), changed)
        }
    }

    func testAttachmentSweepKeepsOldFileWhenAnyHistoryIsUnreadable() throws {
        try withRoot { root in
            let threads = root.appendingPathComponent("threads", isDirectory: true)
            let attachments = root.appendingPathComponent("attachments", isDirectory: true)
            for folder in [threads, attachments] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            let oldAttachment = attachments.appendingPathComponent(UUID().uuidString + ".txt")
            let bytes = Data("synthetic attachment".utf8)
            try bytes.write(to: oldAttachment)
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: oldAttachment.path)
            let file = threads.appendingPathComponent(UUID().uuidString + ".json")
            try Data("unreadable fixture".utf8).write(to: file)

            Storage.sweepOrphanedAttachments(in: attachments, referencedBy: threads, olderThan: date.addingTimeInterval(10))
            XCTAssertEqual(try Data(contentsOf: oldAttachment), bytes)
        }
    }

    func testTurnRecoveryRetainsValidOlderAndNewerTurnsBesideDamage() throws {
        try withRoot { root in
            let threadID = UUID()
            let early = TurnRecord(index: 1)
            let late = TurnRecord(index: 3)
            let damaged = UUID()
            let references = [
                ThreadTurnReference(id: early.id, revision: 1),
                ThreadTurnReference(id: damaged, revision: 1),
                ThreadTurnReference(id: late.id, revision: 2),
            ]
            for (turn, revision) in [(early, "1"), (late, "2")] {
                let snapshot = StoredTurn(turn: turn, items: [], itemPositions: [:])
                let url = root.appendingPathComponent(turn.id.uuidString + ".json")
                try JSONEncoder.storage.encode(TurnFixture(revisions: [revision: snapshot])).write(to: url)
            }
            let damagedURL = root.appendingPathComponent(damaged.uuidString + ".json")
            let damagedBytes = Data("truncated turn".utf8)
            try damagedBytes.write(to: damagedURL)

            let recovered = Storage.readTurns(threadID, from: root, references: references).document

            XCTAssertEqual(recovered.turns.map(\.id), [early.id, late.id])
            XCTAssertEqual(recovered.turnIndex, [references[0], references[2]])
            XCTAssertEqual(try Data(contentsOf: damagedURL), damagedBytes)
        }
    }

    func testThreadQuarantinePreservesOriginalsIfStagingFails() throws {
        try withRoot { root in
            let threadID = UUID()
            let head = root.appendingPathComponent("head.json")
            let turns = root.appendingPathComponent("turns", isDirectory: true)
            let archivePath = root.appendingPathComponent("blocked")
            try FileManager.default.createDirectory(at: turns, withIntermediateDirectories: false)
            let turn = turns.appendingPathComponent("intact-turn.json")
            let headBytes = Data("damaged head".utf8)
            let turnBytes = Data("intact turn".utf8)
            try headBytes.write(to: head)
            try turnBytes.write(to: turn)
            try Data("obstacle".utf8).write(to: archivePath)

            XCTAssertNil(Storage.preserveThreadFiles(threadID, head: head, turns: turns, under: archivePath))
            XCTAssertEqual(try Data(contentsOf: head), headBytes)
            XCTAssertEqual(try Data(contentsOf: turn), turnBytes)
        }
    }

    private struct TurnFixture: Encodable {
        let revisions: [String: StoredTurn]
    }

    private func library(named name: String) -> Library {
        var library = Library()
        library.projects = [Project(name: name, path: "/fixture/project")]
        return library
    }

    private func withRoot(_ operation: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ensembyte-versioned-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try operation(root)
    }
}
