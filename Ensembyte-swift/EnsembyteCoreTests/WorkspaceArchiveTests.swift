/**
 * [INPUT]: Uses workspace archive serialization with synthetic conversations.
 * [OUTPUT]: Covers redaction, bounded archive admission, and import identity isolation.
 * [POS]: Tests portable workspace data without touching the application's library.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class WorkspaceArchiveTests: XCTestCase {
    func testRoundTripImportsHistoryWithNewIdentityAndNoProviderState() throws {
        let project = Project(name: "Fixture", path: "/fixture/local-source")
        var source = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        source.title = "Design notes"
        source.providerSessionID = "fixture-remote-session"
        source.worktreePath = "/fixture/private-worktree"
        var history = ThreadDocument(threadID: source.id)
        history.items = [
            TimelineItem(turnID: nil, content: .user(UserMessage(text: "Keep this text."))),
            TimelineItem(turnID: nil, content: .assistant(AssistantMessage(text: "See /fixture/local-source."))),
        ]

        let data = try WorkspaceArchive.encode(project: project, threads: [(source, history)])
        let serialized = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(serialized.contains("fixture-remote-session"))
        XCTAssertFalse(serialized.contains("private-worktree"))
        XCTAssertFalse(serialized.contains("local-source"))
        let destination = Project(name: "Imported project", path: "/fixture/selected-destination")
        let imported = try XCTUnwrap(WorkspaceArchive.decode(data, into: destination).first)
        XCTAssertEqual(imported.thread.projectID, destination.id)
        XCTAssertNotEqual(imported.thread.id, source.id)
        XCTAssertEqual(imported.document.threadID, imported.thread.id)
        XCTAssertEqual(imported.document.items.count, 2)
        XCTAssertNil(imported.thread.providerSessionID)
        XCTAssertNil(imported.thread.worktreePath)
        XCTAssertTrue(imported.document.followUps.isEmpty)
    }

    func testUnknownSchemaIsRejectedBeforeImport() throws {
        let project = Project(name: "Fixture", path: "/fixture/local-destination")
        let unknown = Data(#"{"schemaVersion":999,"title":"Fixture","threads":[]}"#.utf8)
        XCTAssertThrowsError(try WorkspaceArchive.decode(unknown, into: project))
    }

    func testInterruptedImportRemovesOnlyItsUnpublishedMatchingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = WorkspaceImportJournal(root: root)
        let published = ThreadDocument(threadID: UUID())
        let abandoned = ThreadDocument(threadID: UUID())
        let modified = ThreadDocument(threadID: UUID())
        _ = try journal.prepare([published, abandoned, modified])
        try Data("external edit".utf8).write(to: journal.threadURL(modified.threadID), options: .atomic)

        try journal.reconcile(knownThreads: [published.threadID])

        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.threadURL(published.threadID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.threadURL(abandoned.threadID).path))
        XCTAssertEqual(try String(contentsOf: journal.threadURL(modified.threadID), encoding: .utf8), "external edit")
    }
    func testInterruptedImportPreservesAnExistingIdenticalDocument() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = WorkspaceImportJournal(root: root)
        let document = ThreadDocument(threadID: UUID())
        let destination = journal.threadURL(document.threadID)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: false)
        let original = try JSONEncoder.storage.encode(document)
        try original.write(to: destination)

        XCTAssertThrowsError(try journal.prepare([document]))
        try journal.reconcile(knownThreads: [])

        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    nonisolated func testConcurrentImportsDecodeIndependentIdentities() async throws {
        let source = Project(name: "Fixture", path: "/fixture/source")
        let destination = Project(name: "Destination", path: "/fixture/destination")
        let thread = ChatThread(projectID: source.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        let document = ThreadDocument(threadID: thread.id)
        let data = try WorkspaceArchive.encode(project: source, threads: [(thread, document)])
        let importedIDs = try await withThrowingTaskGroup(of: UUID.self, returning: Set<UUID>.self) { group in
            for _ in 0..<2_000 {
                group.addTask {
                    let imported = try XCTUnwrap(WorkspaceArchive.decode(data, into: destination).first)
                    XCTAssertEqual(imported.thread.projectID, destination.id)
                    XCTAssertEqual(imported.document.threadID, imported.thread.id)
                    return imported.thread.id
                }
            }
            var ids = Set<UUID>()
            for try await id in group { ids.insert(id) }
            return ids
        }
        XCTAssertEqual(importedIDs.count, 2_000)
        XCTAssertFalse(importedIDs.contains(thread.id))
    }

}
