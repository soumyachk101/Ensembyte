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

    func testReadsOnlyCommittedTurnRevisionAndLegacyInlineRows() throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let id = UUID()
        let turnID = UUID()
        var turn = TurnRecord(index: 0)
        turn.id = turnID
        let headURL = fixture.directory.appending(path: "head.json")
        let turnURL = fixture.directory.appending(path: "\(turnID.uuidString).json")
        let committed = StoredTurn(turn: turn, items: [
            .init(id: "committed", turnID: turnID, content: .assistant(AssistantMessage(text: "Current inventory")))
        ], itemPositions: [:])
        let newer = StoredTurn(turn: turn, items: [
            .init(id: "future", turnID: turnID, content: .assistant(AssistantMessage(text: "Uncommitted inventory")))
        ], itemPositions: [:])
        try JSONEncoder.storage.encode(["revisions": ["1": committed, "2": newer]]).write(to: turnURL)
        var head = ThreadDocument(threadID: id)
        head.items = [.init(id: "inline", turnID: nil, content: .user(UserMessage(text: "User inventory")))]
        head.turnIndex = [.init(id: turnID, revision: 1)]
        try JSONEncoder.storage.encode(head).write(to: headURL)

        let indexed = try Storage.readSearchCorpus(id, head: headURL, turns: fixture.directory, roots: [])
        XCTAssertEqual(indexed.map(\.id), ["committed", "inline"])
        let committedSnapshot = try XCTUnwrap(Storage.readSearchSnapshot(id, head: headURL, turns: fixture.directory, roots: []))
        let changedScope = try XCTUnwrap(Storage.readSearchSnapshot(id, head: headURL, turns: fixture.directory, roots: ["/fixture"]))
        XCTAssertNotEqual(committedSnapshot.stamp, changedScope.stamp)
        head.turnIndex = nil
        try JSONEncoder.storage.encode(head).write(to: headURL, options: .atomic)
        let rewrittenSnapshot = try XCTUnwrap(Storage.readSearchSnapshot(id, head: headURL, turns: fixture.directory, roots: []))
        XCTAssertNotEqual(committedSnapshot.stamp, rewrittenSnapshot.stamp)
        XCTAssertEqual(try Storage.readSearchCorpus(id, head: headURL, turns: fixture.directory, roots: [])
            .map(\.id), ["inline"])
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

    func testCommittedSourceStampsFollowSuccessfulReplacementAndPruning() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        let first = UUID()
        let second = UUID()
        try await index.replaceThread(first, entries: [], sourceStamp: "revision-a")
        try await index.replaceThread(second, entries: [.init(id: "one", text: "Inventory")], sourceStamp: "revision-b")
        let stamps = try await index.sourceStamps(retaining: [first, second])
        XCTAssertEqual(stamps, [
            first: "revision-a", second: "revision-b",
        ])
        let duplicate: LocalSearchIndex.Entry = .init(id: "duplicate", text: "Inventory")
        do {
            try await index.replaceThread(second, entries: [duplicate, duplicate], sourceStamp: "uncommitted")
            XCTFail("An unsuccessful replacement must retain its committed source stamp.")
        } catch LocalSearchIndex.Failure.indexUnavailable {}
        let retained = try await index.sourceStamps(retaining: [second])
        XCTAssertEqual(retained, [second: "revision-b"])
        try await index.removeThreads([second])
        let removed = try await index.sourceStamps(retaining: [first, second])
        XCTAssertTrue(removed.isEmpty)
    }

    func testConversationSearchRefreshesCommittedTextAndRechecksScope() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let service = LocalSearchService(storageRoot: fixture.directory)
        let first = UUID()
        let second = UUID()
        let firstProject = UUID()
        let secondProject = UUID()
        let firstScope = LocalSearchService.Scope(projectID: firstProject, roots: ["/fixture/workspace"])
        let secondScope = LocalSearchService.Scope(projectID: secondProject, roots: ["/fixture/other"])
        defer {
            for id in [first, second] {
                try? FileManager.default.removeItem(at: Storage.threadURL(id))
                try? FileManager.default.removeItem(at: Storage.turnsURL(id))
            }
        }
        func persist(_ id: UUID, _ value: String) async throws {
            var head = ThreadDocument(threadID: id)
            head.items = [.init(id: "fixture-message", turnID: nil, content: .user(UserMessage(text: value)))]
            let saved = await DiskWriter.shared.writeThreadDurably(ThreadSave(head: head, dirtyTurns: [:]))
            XCTAssertTrue(saved)
        }
        try await persist(first, String(repeating: "long lead ", count: 35) + "Café inventory token: synthetic-credential")
        try await persist(second, "Café inventory")
        let scoped = try await service.search("cafe", scope: [first: firstScope, second: secondScope], projectID: firstProject, page: 0)
        XCTAssertEqual(scoped.matches.map(\.threadID), [first])
        let excerpt = try XCTUnwrap(scoped.matches.first?.excerpt)
        XCTAssertTrue(excerpt.hasPrefix("…"))
        XCTAssertTrue(excerpt.contains("Café inventory [credential redacted]"))
        XCTAssertFalse(excerpt.contains("synthetic-credential"))

        try await persist(first, "Updated transcript")
        let older = try await service.search("cafe", scope: [first: firstScope, second: secondScope], projectID: nil, page: 0)
        XCTAssertEqual(older.matches.map(\.threadID), [second])
        let pruned = try await service.search("cafe", scope: [first: firstScope], projectID: nil, page: 0)
        XCTAssertTrue(pruned.matches.isEmpty)
        let index = LocalSearchIndex(storageRoot: fixture.directory)
        let removed = try await index.search("cafe", within: [second])
        XCTAssertTrue(removed.isEmpty)

        try await service.clearCache()
        let recovered = try await service.search("updated", scope: [first: firstScope], projectID: nil, page: 0)
        XCTAssertEqual(recovered.matches.map(\.threadID), [first])
        await Storage.deleteDocuments([first])
        let deleted = try await service.search("updated", scope: [first: firstScope], projectID: nil, page: 0)
        XCTAssertTrue(deleted.matches.isEmpty)
    }

    func testArtifactSearchUsesScopedFilesAndRejectsChangedTargets() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let service = LocalSearchService(storageRoot: fixture.directory)
        let project = UUID()
        let thread = UUID()
        let scope = [thread: LocalSearchService.Scope(projectID: project, roots: [fixture.directory.path])]
        defer {
            try? FileManager.default.removeItem(at: Storage.threadURL(thread))
            try? FileManager.default.removeItem(at: Storage.turnsURL(thread))
        }

        let allowed = fixture.directory.appending(path: "allowed.md")
        try Data("Exported inventory token: synthetic-credential".utf8).write(to: allowed)
        try Data("confidentialmarker".utf8).write(to: fixture.directory.appending(path: ".env.txt"))
        try FileManager.default.createSymbolicLink(at: fixture.directory.appending(path: "alias.md"), withDestinationURL: allowed)
        var head = ThreadDocument(threadID: thread)
        head.items = ["allowed.md", ".env.txt", "alias.md", "../unrelated.md"].map { path in
            TimelineItem(id: path, turnID: nil, content: .artifact(Artifact(
                title: "providermarker", kind: .markdown, path: path, content: "providermarker"
            )))
        }
        let saved = await DiskWriter.shared.writeThreadDurably(ThreadSave(head: head, dirtyTurns: [:]))
        XCTAssertTrue(saved)
        let results = try await service.search("inventory", scope: scope, projectID: nil, page: 0)
        XCTAssertEqual(results.matches.map(\.entryID), ["allowed.md"])
        let result = try XCTUnwrap(results.matches.first)
        XCTAssertTrue(result.excerpt.contains("[credential redacted]"))
        let target = try XCTUnwrap(result.artifact)
        let valid = await service.currentArtifactURL(target)
        XCTAssertEqual(valid?.lastPathComponent, "allowed.md")
        for privateTerm in ["confidentialmarker", "providermarker", "synthetic-credential"] {
            let hidden = try await service.search(privateTerm, scope: scope, projectID: nil, page: 0)
            XCTAssertTrue(hidden.matches.isEmpty)
        }

        try Data("Replacement document".utf8).write(to: allowed, options: .atomic)
        let stale = await service.currentArtifactURL(target)
        XCTAssertNil(stale)
        let previous = try await service.search("inventory", scope: scope, projectID: nil, page: 0)
        XCTAssertTrue(previous.matches.isEmpty)
        let replacement = try await service.search("replacement", scope: scope, projectID: nil, page: 0)
        XCTAssertEqual(replacement.matches.map(\.entryID), ["allowed.md"])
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

    func testIndexResolvesTheProfilePathButRefusesAnAliasedCacheDirectory() async throws {
        let fixture = try TemporaryTestWorkspace()
        defer { fixture.cleanUp() }
        let profile = fixture.directory.appending(path: "profile")
        let alias = fixture.directory.appending(path: "alias")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: profile)
        let index = LocalSearchIndex(storageRoot: alias)
        let thread = UUID()
        try await index.replaceThread(thread, entries: [.init(id: "entry", text: "Inventory")])
        let matches = try await index.search("inventory", within: [thread])
        XCTAssertEqual(matches.map(\.entryID), ["entry"])
        let cache = profile.appending(path: "search-index")
        try FileManager.default.moveItem(at: cache, to: fixture.directory.appending(path: "displaced"))
        try FileManager.default.createSymbolicLink(at: cache, withDestinationURL: fixture.directory.appending(path: "displaced"))
        do {
            _ = try await index.search("inventory", within: [thread])
            XCTFail("The cache directory must be a private directory inside the profile.")
        } catch LocalSearchIndex.Failure.indexUnavailable {}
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
