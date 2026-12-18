/**
 * [INPUT]: Supplies exact entry versions and synthetic timeline rows.
 * [OUTPUT]: Checks grouping and outline reuse, minimap fallback markers, exact invalidation, idle eviction observation, and nonnegative memory growth of a synthetic long transcript.
 * [POS]: Protects the timeline cache and its scroll tracking consumer against stale transcript structure.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Darwin
import Foundation
import Observation
import SwiftUI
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

    func testOutlineReusesItsSnapshotAcrossEvaluationsOfTheSameBlocks() {
        let cache = TimelineBlockCache()
        let entries = [TimelineEntry(.init(id: "prompt", turnID: nil, content: .user(.init(text: "Question"))))]
        let runtimeID = UUID()
        let version = TimelineEntriesVersion(runtimeID: runtimeID, revision: 1, summaryRevision: 0)
        let first = renderOutline(cache, entries, version: version)
        let repeated = renderOutline(cache, entries, version: version)
        let laterVersion = TimelineEntriesVersion(runtimeID: runtimeID, revision: 2, summaryRevision: 0)
        let sameBlocks = renderOutline(cache, entries, version: laterVersion)

        XCTAssertTrue(first === repeated)
        XCTAssertTrue(first === sameBlocks)
        XCTAssertEqual(first.ids, ["prompt"])
        XCTAssertEqual(first.userBlockIDs, ["prompt"])
        XCTAssertEqual(first.lastUserBlockID, "prompt")
    }

    func testOutlineRefreshesWhenABlockIsInsertedOrRemoved() {
        let cache = TimelineBlockCache()
        let tracking = TimelineScrollTracking()
        let runtimeID = UUID()
        let prompt = TimelineEntry(.init(id: "prompt", turnID: nil, content: .user(.init(text: "Question"))))
        let reply = TimelineEntry(.init(id: "reply", turnID: nil, content: .assistant(.init(text: "Answer"))))

        let first = renderOutline(cache, [reply], version: .init(runtimeID: runtimeID, revision: 1, summaryRevision: 0))
        XCTAssertEqual(first.ids, ["reply"])
        XCTAssertNil(first.lastUserBlockID)
        XCTAssertTrue(tracking.setOutline(first))
        XCTAssertFalse(tracking.setOutline(first))

        let inserted = renderOutline(cache, [prompt, reply], version: .init(runtimeID: runtimeID, revision: 2, summaryRevision: 0))
        XCTAssertFalse(first === inserted)
        XCTAssertEqual(inserted.ids, ["prompt", "reply"])
        XCTAssertEqual(inserted.userBlockIDs, ["prompt"])
        XCTAssertEqual(inserted.lastUserBlockID, "prompt")
        XCTAssertTrue(tracking.setOutline(inserted))

        let removed = renderOutline(cache, [reply], version: .init(runtimeID: runtimeID, revision: 3, summaryRevision: 0))
        XCTAssertFalse(inserted === removed)
        XCTAssertEqual(removed.ids, ["reply"])
        XCTAssertTrue(removed.userBlockIDs.isEmpty)
        XCTAssertNil(removed.lastUserBlockID)
        XCTAssertTrue(tracking.setOutline(removed))
    }

    func testOutlineRefreshesUserClassificationWhenTheMergeMarkerKeepsItsID() {
        let cache = TimelineBlockCache()
        let tracking = TimelineScrollTracking()
        let runtimeID = UUID()
        tracking.setVisible("merge", true)
        let merging = renderOutline(cache, [], version: .init(runtimeID: runtimeID, revision: 1, summaryRevision: 0),
                                    hydraMergeID: "merge")
        XCTAssertNil(merging.lastUserBlockID)
        XCTAssertTrue(tracking.setOutline(merging))
        XCTAssertNil(tracking.activeBlockID)

        let note = TimelineEntry(.init(id: "merge", turnID: nil, content: .user(.init(text: "Hydra finished", hydraHeads: []))))
        let outcome = renderOutline(cache, [note], version: .init(runtimeID: runtimeID, revision: 2, summaryRevision: 0),
                                    hydraMergeID: "merge")
        XCTAssertFalse(merging === outcome)
        XCTAssertEqual(outcome.ids, merging.ids)
        XCTAssertEqual(outcome.userBlockIDs, ["merge"])
        XCTAssertEqual(outcome.lastUserBlockID, "merge")
        XCTAssertFalse(tracking.setOutline(outcome))
        XCTAssertEqual(tracking.activeBlockID, "merge")
    }

    func testOutlineIsolatesReplacementRuntimeWithRepeatedBlockIDs() {
        let cache = TimelineBlockCache()
        let tracking = TimelineScrollTracking()
        let prompt = TimelineEntry(.init(id: "same-id", turnID: nil, content: .user(.init(text: "Question"))))
        let reply = TimelineEntry(.init(id: "same-id", turnID: nil, content: .assistant(.init(text: "Answer"))))
        let replacementReply = TimelineEntry(.init(id: "same-id", turnID: nil, content: .assistant(.init(text: "Replacement"))))
        tracking.setVisible("same-id", true)
        let original = renderOutline(cache, [prompt, reply], version: .init(runtimeID: UUID(), revision: 1, summaryRevision: 0))
        XCTAssertTrue(tracking.setOutline(original))
        XCTAssertEqual(tracking.activeBlockID, "same-id")
        XCTAssertEqual(original.userBlockCount, 1)

        let replacement = renderOutline(cache, [replacementReply, reply], version: .init(runtimeID: UUID(), revision: 1, summaryRevision: 0))
        XCTAssertFalse(original === replacement)
        XCTAssertEqual(replacement.ids, ["same-id", "same-id"])
        XCTAssertTrue(replacement.userBlockIDs.isEmpty)
        XCTAssertEqual(original.userBlockIDs, ["same-id"])
        XCTAssertFalse(tracking.setOutline(replacement))
        XCTAssertNil(tracking.activeBlockID)
    }

    func testOutlineCountsRepeatedUserBlockIDsForTheMinimap() {
        let cache = TimelineBlockCache()
        let entries = ["First", "Second"].map {
            TimelineEntry(.init(id: "same-id", turnID: nil, content: .user(.init(text: $0))))
        }
        let outline = renderOutline(cache, entries, version: .init(runtimeID: UUID(), revision: 1, summaryRevision: 0))
        XCTAssertEqual(outline.ids, ["same-id", "same-id"])
        XCTAssertEqual(outline.userBlockIDs, ["same-id"])
        XCTAssertEqual(outline.userBlockCount, 2)
        XCTAssertEqual(outline.lastUserBlockID, "same-id")
    }

    func testOutlineFallbackUsesTheLastUserRowEvenWhenATrailingAssistantRepeatsAUserID() {
        let entries = [
            TimelineEntry(.init(id: "repeated", turnID: nil, content: .user(.init(text: "First")))),
            TimelineEntry(.init(id: "latest", turnID: nil, content: .user(.init(text: "Second")))),
            TimelineEntry(.init(id: "repeated", turnID: nil, content: .assistant(.init(text: "Answer")))),
            TimelineEntry(.init(id: "tail", turnID: nil, content: .assistant(.init(text: "More"))))
        ]
        let outline = renderOutline(TimelineBlockCache(), entries,
                                    version: .init(runtimeID: UUID(), revision: 1, summaryRevision: 0))

        XCTAssertEqual(outline.ids, ["repeated", "latest", "repeated", "tail"])
        XCTAssertEqual(outline.lastUserBlockID, "latest")
    }

    func testMeasureWarmMinimapFallback() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ENSEMBYTE_MINIMAP_BENCHMARK"] == "1")
        let entries = (0..<10_000).map { index in
            let content: TimelineItem.Content = index < 100
                ? .user(.init(text: "Fixture prompt")) : .assistant(.init(text: "Fixture reply"))
            return TimelineEntry(.init(id: "minimap-\(index)", turnID: nil, content: content))
        }
        let cache = TimelineBlockCache()
        let version = TimelineEntriesVersion(runtimeID: UUID(), revision: 1, summaryRevision: 0)
        let blocks = render(cache, entries, version: version)
        let outline = cache.outline()
        XCTAssertEqual(blocks.count, 10_000)
        XCTAssertEqual(outline.lastUserBlockID, "minimap-99")
        var projectedTimes: [Duration] = []
        var cachedTimes: [Duration] = []
        let clock = ContinuousClock()

        for _ in 0..<20 {
            let projectedStart = clock.now
            let markers = blocks.map { (id: $0.id, hasUserMessage: $0.hasUserMessage) }
            let projected = markers.last(where: \.hasUserMessage)?.id
            projectedTimes.append(projectedStart.duration(to: clock.now))

            let cachedStart = clock.now
            let warm = cache.outline()
            let cached = warm.lastUserBlockID
            cachedTimes.append(cachedStart.duration(to: clock.now))
            XCTAssertTrue(warm === outline)
            XCTAssertEqual(projected, cached)
        }

        func receipt(_ samples: [Duration]) -> String {
            let sorted = samples.sorted()
            return "median \((sorted[9] + sorted[10]) / 2), p95 \(sorted[18])"
        }
        print("Minimap fallback, 10,000 blocks, 20 samples: projection \(receipt(projectedTimes)); snapshot \(receipt(cachedTimes))")
    }

    func testOutlineFollowsDisplayOptionsAndTheUncachedBackgroundMarker() {
        let cache = TimelineBlockCache()
        let version = TimelineEntriesVersion(runtimeID: UUID(), revision: 1, summaryRevision: 0)
        let entries = [TimelineEntry(.init(id: "reasoning", turnID: nil, content: .reasoning(.init(text: "Thinking"))))]
        let shown = renderOutline(cache, entries, version: version, pills: .init(later: [1]))
        XCTAssertEqual(shown.ids, ["work-reasoning", "hydra-heads-working"])

        let hidden = renderOutline(cache, entries, version: version, showReasoning: false, pills: .init(later: [1]))
        XCTAssertEqual(hidden.ids, ["hydra-heads-working"])
        let withoutHeads = renderOutline(cache, entries, version: version, showReasoning: false)
        XCTAssertTrue(withoutHeads.ids.isEmpty)

        let background = cache.outline(includingBackgroundTasks: true)
        XCTAssertEqual(background.ids, ["background-tasks"])
        XCTAssertTrue(background === cache.outline(includingBackgroundTasks: true))
        XCTAssertTrue(cache.outline().ids.isEmpty)
    }

    func testTimelinePrebuildAdmitsOnlyExistingChatsWithRuntimes() throws {
        let model = AppModel()
        let projectID = UUID()
        let cold = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        let opened = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        let deleted = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        let archived = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        for thread in [cold, opened, deleted, archived] { model.insertThread(thread) }
        let openedRuntime = model.runtime(for: opened.id)
        openedRuntime.draft.text = "Unsent draft"
        _ = model.runtime(for: deleted.id)
        model.delete(deleted.id)
        let archivedRuntime = model.runtime(for: archived.id)
        model.archive(archived.id)

        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let liveResize = WindowLiveResize(window: window)
        let pane = NSView()
        let columns = ThreadColumns.Coordinator()
        let candidates = [cold.id, opened.id, deleted.id, archived.id]

        columns.prebuild(candidates, in: pane, model: model, liveResize: liveResize)
        XCTAssertNil(model.existingRuntime(for: cold.id))
        XCTAssertNil(model.existingRuntime(for: deleted.id))
        XCTAssertTrue(model.existingRuntime(for: archived.id) === archivedRuntime)
        XCTAssertTrue(model.existingRuntime(for: opened.id) === openedRuntime)
        XCTAssertEqual(pane.subviews.count, 1)
        let openedHost = try XCTUnwrap(pane.subviews.first)
        XCTAssertTrue(openedHost.isHidden)

        model.selectedThreadID = cold.id
        columns.show(cold.id, in: pane, model: model, liveResize: liveResize)
        XCTAssertNotNil(model.existingRuntime(for: cold.id))
        columns.prebuild(candidates, in: pane, model: model, liveResize: liveResize)
        XCTAssertEqual(pane.subviews.count, 2)
        XCTAssertEqual(pane.subviews.filter { !$0.isHidden }.count, 1)

        model.selectedThreadID = opened.id
        columns.show(opened.id, in: pane, model: model, liveResize: liveResize)
        XCTAssertTrue(pane.subviews.first(where: { !$0.isHidden }) === openedHost)
        XCTAssertEqual(openedRuntime.draft.text, "Unsent draft")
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

    func testResidentGrowthDoesNotWrapWhenTheOSReclaimsMemory() {
        XCTAssertEqual(Self.residentGrowth(from: 98_304, to: 49_152), 0)
        XCTAssertEqual(Self.residentGrowth(from: 1, to: 1), 0)
        XCTAssertEqual(Self.residentGrowth(from: 1, to: 49_153), 49_152)
        XCTAssertEqual(Self.residentGrowth(from: 0, to: .max), UInt64.max)
    }

    /// The displayed 10,000-message RSS is hundreds of mebibytes. The decoded rows, grouped
    /// blocks, and minimap values are not that cost: this holds them without a SwiftUI host.
    func testSyntheticTranscriptModelStaysUnderTheRowBudget() {
        let before = Self.residentBytes()
        let entries = InteractivePerformanceFixture.messages(count: 10_000, thread: 0).map(TimelineEntry.init)
        let blocks = DisplayBlock.build(
            entries, meta: TimelineMeta.build(entries), showReasoning: false, isRunning: false, hydraMergeID: nil
        )
        let ticks = TimelineMinimap.entries(for: blocks)
        let growth = Self.residentGrowth(from: before, to: Self.residentBytes())
        print("synthetic-transcript-model-growth-bytes=\(growth)")
        let hostBefore = Self.residentBytes()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 900),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        let rail = TimelineMinimapRail(
            entries: ticks, centerHeight: 900, selectedID: ticks.last?.id, onNavigate: { _, _ in }
        )
        .environment(WindowLiveResize(window: window))
        let host = NSHostingView(rootView: rail)
        host.frame = window.contentRect(forFrameRect: window.frame)
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let hostGrowth = Self.residentGrowth(from: hostBefore, to: Self.residentBytes())
        window.orderOut(nil)
        print("synthetic-minimap-host-growth-bytes=\(hostGrowth) ticks=\(ticks.count)")
        XCTAssertEqual(entries.count, 10_000)
        XCTAssertEqual(blocks.count, 10_000)
        XCTAssertEqual(ticks.count, 5_000)
        XCTAssertLessThan(
            growth, 48 * 1_024 * 1_024,
            "Model retention grew by \(growth) bytes; the displayed RSS gap is outside this object graph."
        )
        withExtendedLifetime((entries, blocks, ticks, host)) {}
    }

    func testMinimapVisibleRangeAndAccessibilityStep() {
        let entries = (0..<5_000).map { index in
            TimelineMinimapEntry(id: "prompt-\(index)", title: "Prompt \(index)", snippet: "", weight: 0.4)
        }
        let metrics = MinimapRailMetrics(centeringHeight: 900, count: entries.count)
        let visible = metrics.visibleRange(in: 900, count: entries.count)
        XCTAssertFalse(visible.isEmpty)
        XCTAssertLessThan(visible.count, 240)
        XCTAssertEqual(metrics.entryID(at: metrics.centerY(for: visible.lowerBound), entries: entries), entries[visible.lowerBound].id)
        XCTAssertEqual(metrics.entryID(at: metrics.centerY(for: visible.upperBound - 1), entries: entries), entries[visible.upperBound - 1].id)
        XCTAssertTrue(MinimapRailMetrics(centeringHeight: 900, count: 0).visibleRange(in: 900, count: 0).isEmpty)
        XCTAssertTrue(metrics.visibleRange(in: 0, count: entries.count).isEmpty)

        XCTAssertEqual(TimelineMinimap.adjacentEntryID(from: nil, in: entries, step: 1), "prompt-0")
        XCTAssertEqual(TimelineMinimap.adjacentEntryID(from: nil, in: entries, step: -1), "prompt-4999")
        XCTAssertEqual(TimelineMinimap.adjacentEntryID(from: "prompt-0", in: entries, step: 1), "prompt-1")
        XCTAssertNil(TimelineMinimap.adjacentEntryID(from: "prompt-0", in: entries, step: -1))
        XCTAssertEqual(TimelineMinimap.adjacentEntryID(from: "prompt-4999", in: entries, step: -1), "prompt-4998")
        XCTAssertNil(TimelineMinimap.adjacentEntryID(from: "prompt-4999", in: entries, step: 1))
        XCTAssertNil(TimelineMinimap.adjacentEntryID(from: "missing", in: [], step: 1))
    }

    func testMinimapRailHostStaysUnderMemoryBudget() {
        let entries = InteractivePerformanceFixture.messages(count: 10_000, thread: 0).map(TimelineEntry.init)
        let blocks = DisplayBlock.build(
            entries, meta: TimelineMeta.build(entries), showReasoning: false, isRunning: false, hydraMergeID: nil
        )
        let ticks = TimelineMinimap.entries(for: blocks)
        let hostBefore = Self.residentBytes()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 900),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        let rail = TimelineMinimapRail(
            entries: ticks, centerHeight: 900, selectedID: ticks.last?.id, onNavigate: { _, _ in }
        )
        .environment(WindowLiveResize(window: window))
        let host = NSHostingView(rootView: rail)
        host.frame = window.contentRect(forFrameRect: window.frame)
        window.contentView = host
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        let hostGrowth = Self.residentGrowth(from: hostBefore, to: Self.residentBytes())
        window.orderOut(nil)
        print("minimap-rail-host-growth-bytes=\(hostGrowth) ticks=\(ticks.count)")
        XCTAssertEqual(ticks.count, 5_000)
        XCTAssertLessThan(
            hostGrowth, 16 * 1_024 * 1_024,
            "Minimap rail host grew by \(hostGrowth) bytes for \(ticks.count) ticks."
        )
        withExtendedLifetime((entries, blocks, ticks, host)) {}
    }

    private static func residentGrowth(from before: UInt64, to after: UInt64) -> UInt64 {
        after > before ? after - before : 0
    }

    private static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        precondition(result == KERN_SUCCESS)
        return info.resident_size
    }

    private func render(_ cache: TimelineBlockCache, _ entries: [TimelineEntry],
                        version: TimelineEntriesVersion) -> [DisplayBlock] {
        cache.blocks(for: entries, showReasoning: true, isRunning: false, hydraMergeID: nil, version: version)
    }

    private func renderOutline(_ cache: TimelineBlockCache, _ entries: [TimelineEntry],
                               version: TimelineEntriesVersion, showReasoning: Bool = true,
                               hydraMergeID: String? = nil, pills: HeadPills = HeadPills()) -> TimelineOutlineSnapshot {
        _ = cache.blocks(for: entries, showReasoning: showReasoning, isRunning: false,
                         hydraMergeID: hydraMergeID, pills: pills, version: version)
        return cache.outline()
    }
}
