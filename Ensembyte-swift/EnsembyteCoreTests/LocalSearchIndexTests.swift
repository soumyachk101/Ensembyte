/**
 * [INPUT]: Uses a disposable directory and synthetic conversations.
 * [OUTPUT]: Checks literal Unicode search, stable pagination, replacement, deletion, and rebuild.
 * [POS]: Exercises the real system SQLite index without opening a user profile.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class LocalSearchIndexTests: XCTestCase {
    func testLiteralUnicodeSearchReturnsOnlyScopedIdentifiers() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        let allowed = UUID()
        let hidden = UUID()
        try await index.replaceThread(allowed, entries: [.init(id: "a", text: "Cafe\u{301} Склад and OR")])
        try await index.replaceThread(hidden, entries: [.init(id: "b", text: "Café Склад and OR")])
        let matches = try await index.search(#""CAFE" (Склад) OR*"#, within: [allowed])
        XCTAssertEqual(matches, [.init(threadID: allowed, entryID: "a")])
        let punctuation = try await index.search(") * : - \"", within: [allowed])
        XCTAssertTrue(punctuation.isEmpty)
        let absent = try await index.search("CAFE", within: [])
        XCTAssertTrue(absent.isEmpty)
    }

    func testCorpusKeepsOnlyRedactedUserAndCompletedAssistantProse() throws {
        let rows: [TimelineItem] = [
            .init(id: "user", turnID: nil, content: .user(UserMessage(text: "Search /workspace/fixture and token: private-example"))),
            .init(id: "assistant", turnID: nil, content: .assistant(AssistantMessage(text: "Completed inventory"))),
            .init(id: "stream", turnID: nil, content: .assistant(AssistantMessage(text: "Still streaming", isStreaming: true))),
            .init(id: "notice", turnID: nil, content: .notice(Notice(level: .info, message: "Private operational metadata"))),
        ]
        let entries = try LocalSearchCorpus.entries(rows, roots: ["/workspace/fixture"])
        XCTAssertEqual(entries.map(\.id), ["user", "assistant"])
        XCTAssertEqual(entries.first?.text, "Search [workspace path] and [credential redacted]")
        XCTAssertEqual(entries.last?.text, "Completed inventory")
    }

    func testFailedReplacementAndDeletionPreserveUnrelatedRows() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        let first = UUID()
        let second = UUID()
        try await index.replaceThread(first, entries: [.init(id: "old", text: "Inventory")])
        try await index.replaceThread(second, entries: [.init(id: "other", text: "Inventory")])
        do {
            try await index.replaceThread(first, entries: [
                .init(id: "duplicate", text: "Replaced"),
                .init(id: "duplicate", text: "Replaced"),
            ])
            XCTFail("Duplicate thread entries must fail atomically.")
        } catch {}
        let stillPresent = try await index.search("inventory", within: [first])
        XCTAssertEqual(stillPresent.map(\.entryID), ["old"])
        try await index.replaceThread(first, entries: [.init(id: "new", text: "Replaced")])
        let new = try await index.search("replaced", within: [first])
        XCTAssertEqual(new.map(\.entryID), ["new"])
        try await index.removeThreads([first])
        let deleted = try await index.search("replaced", within: [first, second])
        let retained = try await index.search("inventory", within: [first, second])
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(retained.map(\.entryID), ["other"])
    }

    func testSearchRefusesAnIndexFileThatAliasesAuthoritativeData() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let source = fixture.directory.appending(path: "authoritative.json")
        let original = Data("fixture stays intact".utf8)
        try original.write(to: source)
        let directory = fixture.directory.appending(path: "search-index")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.linkItem(at: source, to: directory.appending(path: "local.sqlite3"))
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        do {
            try await index.replaceThread(UUID(), entries: [.init(id: "entry", text: "Inventory")])
            XCTFail("An alias to authoritative storage must not be opened as an index.")
        } catch LocalSearchIndex.Failure.indexUnavailable {}
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testLargeHistoryHasDeterministicPagesAfterCorruptIndexRebuild() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        let thread = UUID()
        let source = fixture.directory.appending(path: "authoritative.json")
        let original = Data("fixture stays intact".utf8)
        try original.write(to: source)
        let entries = (0..<10_000).map { LocalSearchIndex.Entry(id: "row-\($0)", text: "Synthetic inventory") }
        try await index.replaceThread(thread, entries: entries)
        let first = try await index.search("inventory", within: [thread], page: 0)
        let second = try await index.search("inventory", within: [thread], page: 1)
        XCTAssertEqual(first.map(\.entryID), (0..<20).map { "row-\($0)" })
        XCTAssertEqual(second.map(\.entryID), (20..<40).map { "row-\($0)" })
        try Data("broken SQLite fixture".utf8).write(to: fixture.directory.appending(path: "search-index/local.sqlite3"),
                                                   options: .atomic)
        do {
            _ = try await index.search("inventory", within: [thread])
            XCTFail("Corrupt index must report a rebuildable error.")
        } catch {}
        try await index.reset()
        try await index.replaceThread(thread, entries: entries)
        let rebuilt = try await index.search("inventory", within: [thread], page: 1)
        XCTAssertEqual(rebuilt, second)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }
}
