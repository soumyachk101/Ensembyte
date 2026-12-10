/**
 * [INPUT]: Uses SidebarRunningProminence, SidebarWorkingTicker, SidebarItemCache, ThreadPlacement, SidebarKeyboardNavigation, SidebarFocusableRow, AppSettings, WorkingWords, ChatThread, and HydraHeadInfo from Ensembyte.
 * [OUTPUT]: Verifies Running section membership for running Hydra heads and parent threads, SidebarItemCache.Key invalidation on running set changes, shared ticker lifecycle without task leaks, keyboard navigation, and 2,500-thread scaling.
 * [POS]: Covers Step 5 sidebar running prominence, shared working ticker cleanup, and cache key correctness.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class SidebarRunningProminenceTests: XCTestCase {
    func testRunningEntriesIncludeRunningHeadsAndParentsWhileExcludingSettledOrFinished() {
        let projectID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_000)

        var parent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        parent.title = "Lead task"
        parent.foldsHelpers = true
        parent.createdAt = baseDate
        parent.updatedAt = baseDate

        var runningHead = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        runningHead.title = "Build UI"
        runningHead.parentThreadID = parent.id
        runningHead.isInPanel = true
        runningHead.createdAt = baseDate.addingTimeInterval(10)
        runningHead.updatedAt = baseDate.addingTimeInterval(10)
        var runningInfo = HydraHeadInfo(index: 0, task: "Build UI", kind: .ensembyte, origin: .delegated)
        runningInfo.status = .running
        runningHead.hydra = runningInfo

        var finishedHead = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        finishedHead.title = "Old check"
        finishedHead.parentThreadID = parent.id
        finishedHead.createdAt = baseDate.addingTimeInterval(20)
        finishedHead.updatedAt = baseDate.addingTimeInterval(20)
        var finishedInfo = HydraHeadInfo(index: 1, task: "Old check", kind: .ensembyte, origin: .delegated)
        finishedInfo.status = .completed
        finishedHead.hydra = finishedInfo

        var standaloneRunning = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        standaloneRunning.title = "Direct run"
        standaloneRunning.createdAt = baseDate.addingTimeInterval(30)
        standaloneRunning.updatedAt = baseDate.addingTimeInterval(30)

        var settledIdle = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        settledIdle.title = "Settled"
        settledIdle.isSettled = true

        var orphanRunningHead = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        orphanRunningHead.title = "Orphan head"
        orphanRunningHead.parentThreadID = UUID()
        var orphanInfo = HydraHeadInfo(index: 2, task: "Orphan", kind: .ensembyte, origin: .delegated)
        orphanInfo.status = .running
        orphanRunningHead.hydra = orphanInfo

        let threads = [parent, runningHead, finishedHead, standaloneRunning, settledIdle, orphanRunningHead]
        let entries = SidebarRunningProminence.entries(threads: threads) { id in
            id == standaloneRunning.id || id == settledIdle.id
        }

        XCTAssertEqual(entries.map(\.thread.id), [standaloneRunning.id, parent.id, runningHead.id, orphanRunningHead.id])
        XCTAssertFalse(entries[0].isNestedUnderParent)
        XCTAssertEqual(entries[0].runningChildCount, 0)
        XCTAssertFalse(entries[1].isNestedUnderParent)
        XCTAssertEqual(entries[1].runningChildCount, 1)
        XCTAssertTrue(entries[2].isNestedUnderParent)
        XCTAssertFalse(entries[3].isNestedUnderParent)

        let idleEntries = SidebarRunningProminence.entries(threads: [finishedHead, settledIdle]) { _ in false }
        XCTAssertTrue(idleEntries.isEmpty)
    }

    func testSharedWorkingTickerStartsOnceForMultipleSubscribersAndStopsWhenAllRelease() async {
        let ticker = SidebarWorkingTicker()
        XCTAssertEqual(ticker.activeSubscriberCount, 0)
        XCTAssertFalse(ticker.isTicking)

        let first = ticker.acquire()
        XCTAssertEqual(ticker.activeSubscriberCount, 1)
        XCTAssertTrue(ticker.isTicking)

        let second = ticker.acquire()
        XCTAssertEqual(ticker.activeSubscriberCount, 2)
        XCTAssertTrue(ticker.isTicking)

        ticker.release(first)
        XCTAssertEqual(ticker.activeSubscriberCount, 1)
        XCTAssertTrue(ticker.isTicking)

        ticker.release(second)
        XCTAssertEqual(ticker.activeSubscriberCount, 0)
        XCTAssertFalse(ticker.isTicking)

        // Cancelled SwiftUI-style structured task always cleans up its token via defer.
        let task = Task { @MainActor in
            let token = ticker.acquire()
            defer { ticker.release(token) }
            try? await Task.sleep(for: .seconds(60))
        }
        await Task.yield()
        XCTAssertEqual(ticker.activeSubscriberCount, 1)
        XCTAssertTrue(ticker.isTicking)
        task.cancel()
        await task.value
        XCTAssertEqual(ticker.activeSubscriberCount, 0)
        XCTAssertFalse(ticker.isTicking)
    }

    func testSidebarItemCacheKeyInvalidatesOnRunningSetAndCollapseChanges() {
        let projectID = UUID()
        let thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        let placements = [ThreadPlacement(thread)]

        let base = SidebarItemCache.Key(
            placements: placements,
            projects: [],
            sidebarGroups: [],
            attention: [],
            running: [],
            runningCollapsed: false,
            activityView: false,
            activityThreadStyle: .icon,
            settledCollapsed: true,
            collapsedHeadGroups: [],
            autoHidesIdleHeads: false,
            parentsShowingHeads: []
        )
        var withRunning = base
        withRunning.running = [thread.id]
        XCTAssertNotEqual(base, withRunning)

        var collapsedRunning = withRunning
        collapsedRunning.runningCollapsed = true
        XCTAssertNotEqual(withRunning, collapsedRunning)

        let cache = SidebarItemCache()
        var builds = 0
        _ = cache.items(for: base) {
            builds += 1
            return []
        }
        _ = cache.items(for: base) {
            builds += 1
            return []
        }
        _ = cache.items(for: withRunning) {
            builds += 1
            return []
        }
        XCTAssertEqual(builds, 2)
    }

    func testRunningHeaderCollapsePersistsAndSupportsKeyboardNavigation() {
        let suite = "SidebarRunningProminenceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        XCTAssertFalse(settings.runningSectionCollapsed)
        settings.runningSectionCollapsed = true
        XCTAssertTrue(AppSettings(defaults: defaults).runningSectionCollapsed)

        let threadID = UUID()
        let headerRow = SidebarFocusableRow.runningHeader(itemID: SidebarRunningProminence.headerItemID, isCollapsed: false)
        let threadRow = SidebarFocusableRow.runningThread(
            id: threadID,
            itemID: SidebarRunningProminence.itemID(for: threadID),
            parentItemID: SidebarRunningProminence.headerItemID
        )

        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: headerRow, direction: .left), .toggleRunning)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: headerRow, direction: .right), .focusFirstChild)
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: headerRow), .toggleRunning)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: threadRow, direction: .left), .focusParent(SidebarRunningProminence.headerItemID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: threadRow), .openThread(threadID))
    }

    func testIntegrationWithAppModelAndAnimationTriggerReflectsLiveRunningTransitions() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let app = AppModel()
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let parent = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let head = ChatThread(projectID: project.id, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        var headThread = head
        headThread.parentThreadID = parent.id
        var info = HydraHeadInfo(index: 0, task: "Verify UI", kind: .ensembyte, origin: .delegated)
        info.status = .running
        headThread.hydra = info
        app.insertThread(headThread)

        let runningEntries = SidebarRunningProminence.entries(threads: app.threads) { id in
            guard let runtime = app.existingRuntime(for: id) else { return false }
            return runtime.isRunning || runtime.isHydraMerging || runtime.hasWorkingHelpers || !runtime.backgroundTasks.isEmpty
        }
        let runningIDs = SidebarRunningProminence.runningSet(from: runningEntries)
        XCTAssertEqual(runningIDs, Set([parent.id, headThread.id]))

        let triggerBefore = SidebarAnimationTrigger(
            threads: app.threads,
            projectExpanded: [true],
            groups: [],
            settledCollapsed: true,
            collapsedHeadGroups: [],
            runningIDs: []
        )
        let triggerActive = SidebarAnimationTrigger(
            threads: app.threads,
            projectExpanded: [true],
            groups: [],
            settledCollapsed: true,
            collapsedHeadGroups: [],
            runningIDs: runningIDs
        )
        XCTAssertNotEqual(triggerBefore, triggerActive)

        app.updateThread(headThread.id) { $0.hydra?.status = .completed }
        let stoppedEntries = SidebarRunningProminence.entries(threads: app.threads) { id in
            guard let runtime = app.existingRuntime(for: id) else { return false }
            return runtime.isRunning || runtime.isHydraMerging || runtime.hasWorkingHelpers || !runtime.backgroundTasks.isEmpty
        }
        XCTAssertTrue(stoppedEntries.isEmpty)
    }

    func testRunningProminenceScalesToTwoThousandFiveHundredThreads() {
        let projectID = UUID()
        var threads: [ChatThread] = []
        threads.reserveCapacity(2_500)
        var runningStandaloneIDs: Set<UUID> = []

        for index in 0..<2_500 {
            var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.updatedAt = Date(timeIntervalSince1970: TimeInterval(index))
            if index % 250 == 0 {
                runningStandaloneIDs.insert(thread.id)
            } else if index % 500 == 1, let parent = threads.last {
                thread.parentThreadID = parent.id
                var info = HydraHeadInfo(index: 0, task: "Head \(index)", kind: .ensembyte, origin: .delegated)
                info.status = .running
                thread.hydra = info
            }
            threads.append(thread)
        }

        let entries = SidebarRunningProminence.entries(threads: threads) { runningStandaloneIDs.contains($0) }
        XCTAssertEqual(entries.count, 15)
        XCTAssertEqual(SidebarRunningProminence.runningSet(from: entries).count, 15)
    }

    func testMirroredPopoverResolutionScopesSingleRowAndPlainHelperGetsHelperAccessibilityLabel() {
        let projectID = UUID()
        let parent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)

        var plainHelper = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        plainHelper.title = "Inspect build"
        plainHelper.parentThreadID = parent.id

        var hydraHelper = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        hydraHelper.title = "Write tests"
        hydraHelper.parentThreadID = parent.id
        hydraHelper.hydra = HydraHeadInfo(index: 0, task: "Write tests", kind: .ensembyte, origin: .delegated)

        var standalone = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        standalone.title = "Main thread"

        XCTAssertEqual(
            SidebarAccessibility.runningRowLabel(thread: plainHelper, projectName: "App"),
            "Inspect build, helper"
        )
        XCTAssertEqual(
            SidebarAccessibility.runningRowLabel(thread: hydraHelper, projectName: "App"),
            SidebarAccessibility.helperLabel(thread: hydraHelper)
        )
        XCTAssertEqual(
            SidebarAccessibility.runningRowLabel(thread: standalone, projectName: "App"),
            "Main thread, App, Codex"
        )

        let id = standalone.id
        let runningID = SidebarRunningProminence.itemID(for: id)
        let canonicalID = id.uuidString

        // Explicit source row always wins so only that single popover host opens
        XCTAssertEqual(
            SidebarRunningProminence.resolvePopoverItemID(
                threadID: id,
                explicitItemID: runningID,
                focusedItemID: canonicalID,
                visibleItemIDs: [runningID, canonicalID]
            ),
            runningID
        )
        XCTAssertEqual(
            SidebarRunningProminence.resolvePopoverItemID(
                threadID: id,
                explicitItemID: canonicalID,
                focusedItemID: runningID,
                visibleItemIDs: [runningID, canonicalID]
            ),
            canonicalID
        )

        // Unscoped requests prefer focused visible item, then visible canonical row, then visible running mirror
        XCTAssertEqual(
            SidebarRunningProminence.resolvePopoverItemID(
                threadID: id,
                explicitItemID: nil,
                focusedItemID: runningID,
                visibleItemIDs: [runningID, canonicalID]
            ),
            runningID
        )
        XCTAssertEqual(
            SidebarRunningProminence.resolvePopoverItemID(
                threadID: id,
                explicitItemID: nil,
                focusedItemID: nil,
                visibleItemIDs: [runningID]
            ),
            runningID
        )
    }
}
