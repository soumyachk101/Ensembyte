/**
 * [INPUT]: Supplies exact entry versions and synthetic timeline rows.
 * [OUTPUT]: Checks runtime identity, in-place summary changes, append paths, view options, and idle eviction observation.
 * [POS]: Protects the warm grouping cache against stale transcript structure.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Observation
import Synchronization
import XCTest
@testable import Ensembyte

@MainActor
final class TimelineBlockCacheTests: XCTestCase {
    func testViewportSnapshotKeepsExactPositionsAcrossInsertionAndRepeatedIDs() {
        let ids = ["first", "repeated", "second", "repeated", "last"]
        let snapshot = TimelineBlockPositions(ids)
        for start in 0...ids.count {
            for id in ids + ["missing"] {
                XCTAssertEqual(snapshot.firstIndex(of: id, atOrAfter: start), ids[start...].firstIndex(of: id))
            }
        }
        let inserted = TimelineBlockPositions(["incoming"] + ids)
        XCTAssertEqual(snapshot.firstIndex(of: "last"), 4)
        XCTAssertEqual(inserted.firstIndex(of: "last"), 5)
        XCTAssertNil(snapshot.firstIndex(of: "first", atOrAfter: 1))
    }

    func testReleasingAnIdleRuntimeReleasesItsGroupedEntries() async throws {
        let model = AppModel()
        let thread = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        var document = ThreadDocument(threadID: thread.id)
        document.items = (0..<1_000).map { index in
            TimelineItem(id: "fixture-\(index)", turnID: nil, content: .assistant(.init(text: "Synthetic reply")))
        }
        try JSONEncoder.storage.encode(document).write(to: Storage.threadURL(thread.id), options: .withoutOverwriting)
        let revision = model.runtimeEvictionRevision
        let evictionNotifications = Mutex(0)
        withObservationTracking {
            _ = model.runtimeEvictionRevision
        } onChange: {
            evictionNotifications.withLock { $0 += 1 }
        }
        weak var firstEntry: TimelineEntry?
        do {
            let runtime = model.runtime(for: thread.id)
            await runtime.ensureLoaded()
            XCTAssertEqual(runtime.entries.count, 1_000)
            firstEntry = runtime.entries.first
            let cache = TimelineBlockCache.cache(for: thread.id)
            let blocks = render(cache, runtime.entries, version: runtime.timelineEntriesVersion)
            XCTAssertEqual(blocks.count, 1_000)
            XCTAssertTrue(runtime.holdsOnlyPersistedState)

            model.selectedThreadID = thread.id
            XCTAssertFalse(model.releaseIdleRuntime(thread.id))
            XCTAssertTrue(model.existingRuntime(for: thread.id) === runtime)
            XCTAssertEqual(model.runtimeEvictionRevision, revision)
            XCTAssertEqual(evictionNotifications.withLock { $0 }, 0)

            model.selectedThreadID = nil
            runtime.draft.text = "Unsent draft"
            XCTAssertFalse(model.releaseIdleRuntime(thread.id))
            XCTAssertTrue(model.existingRuntime(for: thread.id) === runtime)
            XCTAssertEqual(model.runtimeEvictionRevision, revision)
            XCTAssertEqual(evictionNotifications.withLock { $0 }, 0)
            runtime.draft.text = ""
        }
        XCTAssertNotNil(firstEntry)
        XCTAssertTrue(model.releaseIdleRuntime(thread.id))
        XCTAssertNil(model.existingRuntime(for: thread.id))
        XCTAssertEqual(model.runtimeEvictionRevision, revision &+ 1)
        XCTAssertEqual(evictionNotifications.withLock { $0 }, 1)
        XCTAssertFalse(model.releaseIdleRuntime(thread.id))
        XCTAssertEqual(model.runtimeEvictionRevision, revision &+ 1)
        XCTAssertNil(firstEntry, "The timeline cache retained entries after the runtime was released.")
        await Storage.deleteDocuments([thread.id])
    }

    func testReplacementRuntimeAndDisplayOptionsRebuildGrouping() {
        let cache = TimelineBlockCache()
        let first = TimelineEntry(.init(id: "same-id", turnID: nil, content: .assistant(.init(text: "First"))))
        let second = TimelineEntry(.init(id: "same-id", turnID: nil, content: .assistant(.init(text: "Replacement"))))
        let original = TimelineEntriesVersion(runtimeID: UUID(), revision: 1, summaryRevision: 0)
        let replacement = TimelineEntriesVersion(runtimeID: UUID(), revision: 1, summaryRevision: 0)
        XCTAssertNotEqual(render(cache, [first], version: original), render(cache, [second], version: replacement))
        let running = cache.blocks(for: [second], showReasoning: true, isRunning: true,
                                   hydraMergeID: "fixture-merge", version: replacement)
        XCTAssertTrue(running.contains { $0.id == "fixture-merge" })
        XCTAssertFalse(render(cache, [second], version: replacement).contains { $0.id == "fixture-merge" })
    }

    func testSameObjectTurnSummaryChangeIsVisibleEvenWithAnAppend() {
        let cache = TimelineBlockCache()
        let runtime = UUID()
        let turn = UUID()
        let first = TimelineEntry(.init(id: "reply", turnID: turn, content: .assistant(.init(text: "Fixture"))))
        func summary(_ count: Int) -> TimelineItem {
            .init(id: "end", turnID: turn, content: .turnEnd(.init(
                turnID: turn, status: .completed, duration: 1, filesChanged: count, additions: 0, deletions: 0
            )))
        }
        let marker = TimelineEntry(summary(1))
        let original = render(cache, [first, marker], version: .init(runtimeID: runtime, revision: 1, summaryRevision: 0))
        marker.item = summary(2)
        let extra = TimelineEntry(.init(id: "other", turnID: nil, content: .assistant(.init(text: "Extra"))))
        let snapshot = [first, marker, extra]
        let updated = render(cache, snapshot, version: .init(runtimeID: runtime, revision: 3, summaryRevision: 1))
        XCTAssertNotEqual(updated.first, original.first)
        let cold = TimelineBlockCache().blocks(for: snapshot, showReasoning: true, isRunning: false, hydraMergeID: nil)
        XCTAssertEqual(updated, cold)
    }

    private func render(_ cache: TimelineBlockCache, _ entries: [TimelineEntry],
                        version: TimelineEntriesVersion) -> [DisplayBlock] {
        cache.blocks(for: entries, showReasoning: true, isRunning: false, hydraMergeID: nil, version: version)
    }
}
