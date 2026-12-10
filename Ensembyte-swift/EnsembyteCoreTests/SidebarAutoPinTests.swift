/**
 * [INPUT]: Uses AppSettings, SidebarAutoPinMode, SidebarAutoPin, SidebarItemCache, ThreadPlacement, SidebarAnimationTrigger, SidebarAccessibility, SidebarForkLayout, SettingsPage, AppModel, ChatThread, HydraHeadInfo, and TemporaryTestWorkspace from Ensembyte.
 * [OUTPUT]: Verifies default-off auto-pin settings persistence and window clamping, transient running/recent selection without mutating ChatThread.isPinned, ordering, SidebarItemCache.Key and SidebarAnimationTrigger invalidation, distinct visual pin metadata and VoiceOver "Auto-pinned" copy, AppModel integration, and 2,500-thread scaling.
 * [POS]: Covers Step 6 sidebar transient auto-pinning behavior, accessibility, settings wiring, and scale bounds.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class SidebarAutoPinTests: XCTestCase {
    func testAutoPinSettingsDefaultOffWithFifteenMinuteWindowAndClampedPersistence() {
        let suite = "SidebarAutoPinTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = AppSettings(defaults: defaults)
        XCTAssertEqual(initial.sidebarAutoPinMode, .off)
        XCTAssertEqual(initial.sidebarAutoPinWindowMinutes, 15)

        initial.sidebarAutoPinMode = .runningOrRecent
        initial.sidebarAutoPinWindowMinutes = 30
        XCTAssertEqual(AppSettings(defaults: defaults).sidebarAutoPinMode, .runningOrRecent)
        XCTAssertEqual(AppSettings(defaults: defaults).sidebarAutoPinWindowMinutes, 30)

        // Clamping invalid minute values (too low / too high / negative)
        initial.sidebarAutoPinWindowMinutes = 0
        XCTAssertEqual(initial.sidebarAutoPinWindowMinutes, AppSettings.sidebarAutoPinWindowRange.lowerBound)
        initial.sidebarAutoPinWindowMinutes = 999
        XCTAssertEqual(initial.sidebarAutoPinWindowMinutes, AppSettings.sidebarAutoPinWindowRange.upperBound)

        defaults.set("invalid-mode", forKey: "sidebarAutoPinMode")
        defaults.set(-12, forKey: "sidebarAutoPinWindowMinutes")
        let recovered = AppSettings(defaults: defaults)
        XCTAssertEqual(recovered.sidebarAutoPinMode, .off)
        XCTAssertEqual(recovered.sidebarAutoPinWindowMinutes, AppSettings.sidebarAutoPinWindowRange.lowerBound)

        XCTAssertTrue(SettingsPage.hydra.keywords.contains("auto-pin"))
        XCTAssertTrue(SettingsPage.hydra.keywords.contains("pin"))
    }

    func testAutoPinSelectionHandlesOffRunningRecentBoundariesWithoutMutatingManualIsPinned() {
        let projectID = UUID()
        let now = Date(timeIntervalSince1970: 10_000)

        var standaloneRunning = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        standaloneRunning.title = "Running standalone"
        standaloneRunning.updatedAt = now.addingTimeInterval(-3_600)

        var parentWithRunningHead = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        parentWithRunningHead.title = "Lead with active head"
        parentWithRunningHead.updatedAt = now.addingTimeInterval(-3_600)

        var runningHead = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        runningHead.parentThreadID = parentWithRunningHead.id
        runningHead.isInPanel = true
        runningHead.updatedAt = now
        var headInfo = HydraHeadInfo(index: 0, task: "Helper", kind: .ensembyte, origin: .delegated)
        headInfo.status = .running
        runningHead.hydra = headInfo

        var exactBoundaryRecent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        exactBoundaryRecent.title = "At 15m boundary"
        exactBoundaryRecent.updatedAt = now.addingTimeInterval(-15 * 60)

        var expiredRecent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        expiredRecent.title = "Expired 15m+1s"
        expiredRecent.updatedAt = now.addingTimeInterval(-(15 * 60 + 1))

        var settledRecent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        settledRecent.isSettled = true
        settledRecent.updatedAt = now

        var archivedRecent = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        archivedRecent.isArchived = true
        archivedRecent.updatedAt = now

        let threads = [
            standaloneRunning,
            parentWithRunningHead,
            runningHead,
            exactBoundaryRecent,
            expiredRecent,
            settledRecent,
            archivedRecent,
        ]

        // Mode .off never auto-pins anything
        XCTAssertTrue(
            SidebarAutoPin.autoPinnedIDs(
                threads: threads,
                isRuntimeRunning: { $0 == standaloneRunning.id },
                mode: .off,
                windowMinutes: 15,
                now: now
            ).isEmpty
        )

        // Mode .running includes direct running thread + parent with running child head, ignores recent/settled/archived/helper
        let runningOnly = SidebarAutoPin.autoPinnedIDs(
            threads: threads,
            isRuntimeRunning: { $0 == standaloneRunning.id || $0 == settledRecent.id || $0 == archivedRecent.id },
            mode: .running,
            windowMinutes: 15,
            now: now
        )
        XCTAssertEqual(runningOnly, Set([standaloneRunning.id, parentWithRunningHead.id]))

        // Mode .runningOrRecent includes running + exact 15m boundary, excludes expired / settled / archived / panel helper
        let runningOrRecent = SidebarAutoPin.autoPinnedIDs(
            threads: threads,
            isRuntimeRunning: { $0 == standaloneRunning.id },
            mode: .runningOrRecent,
            windowMinutes: 15,
            now: now
        )
        XCTAssertEqual(runningOrRecent, Set([standaloneRunning.id, parentWithRunningHead.id, exactBoundaryRecent.id]))

        // Persisted manual pin flag MUST remain untouched on every thread
        XCTAssertTrue(threads.allSatisfy { !$0.isPinned })
    }

    func testOrderingAndForkUnnestingKeepManualPinsAheadOfAutoPinsWithoutMutatingIsPinned() {
        let projectID = UUID()
        let base = Date(timeIntervalSince1970: 5_000)

        var manualPin = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        manualPin.title = "Manual"
        manualPin.isPinned = true
        manualPin.createdAt = base

        var normalTop = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        normalTop.title = "Normal newest"
        normalTop.createdAt = base.addingTimeInterval(30)

        var autoPinnedFork = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        autoPinnedFork.title = "Active fork"
        autoPinnedFork.forkedFromThreadID = normalTop.id
        autoPinnedFork.createdAt = base.addingTimeInterval(20)

        var normalOlder = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        normalOlder.title = "Normal older"
        normalOlder.createdAt = base.addingTimeInterval(10)

        let autoSet: Set<UUID> = [manualPin.id, autoPinnedFork.id]
        let ordered = SidebarAutoPin.orderedOpenThreads(
            [normalTop, manualPin, normalOlder, autoPinnedFork],
            autoPinnedIDs: autoSet
        )
        XCTAssertEqual(ordered.map(\.id), [manualPin.id, autoPinnedFork.id, normalTop.id, normalOlder.id])

        // Manually pinned stays false on the auto-pinned fork
        XCTAssertFalse(autoPinnedFork.isPinned)
        XCTAssertTrue(SidebarAutoPin.isRowAutoPinned(autoPinnedFork, autoPinnedIDs: autoSet))
        XCTAssertFalse(SidebarAutoPin.isRowAutoPinned(manualPin, autoPinnedIDs: autoSet))

        // Auto-pinned fork can un-nest cleanly while auto-pinned, and re-nests when autoSet clears
        let visibleSources: Set<UUID> = [normalTop.id]
        XCTAssertFalse(SidebarForkLayout.isNested(autoPinnedFork, visibleSources: visibleSources, extraUnnestedIDs: autoSet))
        XCTAssertTrue(SidebarForkLayout.isNested(autoPinnedFork, visibleSources: visibleSources, extraUnnestedIDs: []))
    }

    func testDistinctVisualPinAndVoiceOverAutoPinnedMetadata() {
        let projectID = UUID()
        var manual = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        manual.isPinned = true

        var autoOnly = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        autoOnly.isPinned = false

        var plain = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        plain.isPinned = false

        // Distinct symbol names and help labels
        XCTAssertEqual(SidebarAutoPin.pinSymbolName(isPinned: true, isAutoPinned: false), "pin.fill")
        XCTAssertEqual(SidebarAutoPin.pinSymbolName(isPinned: true, isAutoPinned: true), "pin.fill")
        XCTAssertEqual(SidebarAutoPin.pinSymbolName(isPinned: false, isAutoPinned: true), "pin")
        XCTAssertNil(SidebarAutoPin.pinSymbolName(isPinned: false, isAutoPinned: false))

        XCTAssertEqual(SidebarAccessibility.pinHelpText(isPinned: true, isAutoPinned: true), "Pinned")
        XCTAssertEqual(SidebarAccessibility.pinHelpText(isPinned: false, isAutoPinned: true), "Auto-pinned")
        XCTAssertNil(SidebarAccessibility.pinHelpText(isPinned: false, isAutoPinned: false))

        // VoiceOver values
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: autoOnly,
                isAutoPinned: true,
                needsInput: false,
                isRunning: true,
                mergeStage: nil,
                hasChildren: false,
                childrenCollapsed: false
            ),
            "Auto-pinned, Working"
        )
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: manual,
                isAutoPinned: true,
                needsInput: false,
                isRunning: false,
                mergeStage: nil,
                hasChildren: false,
                childrenCollapsed: false
            ),
            "Pinned"
        )
        XCTAssertEqual(
            SidebarAccessibility.forkValue(
                thread: autoOnly,
                isAutoPinned: true,
                needsInput: false,
                isRunning: false,
                mergeStage: nil,
                hasSubforks: false
            ),
            "Auto-pinned"
        )
        XCTAssertEqual(
            SidebarAccessibility.runningRowValue(
                workingWord: "Thinking",
                runningChildCount: 0,
                isPinned: false,
                isAutoPinned: true
            ),
            "Auto-pinned, Working, Thinking"
        )
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: plain,
                isAutoPinned: false,
                needsInput: false,
                isRunning: false,
                mergeStage: nil,
                hasChildren: false,
                childrenCollapsed: false
            ),
            ""
        )
    }

    func testSidebarItemCacheKeyAndAnimationTriggerInvalidateWhenAutoPinChanges() {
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
            parentsShowingHeads: [],
            autoPinMode: .off,
            autoPinWindowMinutes: 15,
            autoPinned: []
        )

        var modeChanged = base
        modeChanged.autoPinMode = .runningOrRecent
        XCTAssertNotEqual(base, modeChanged)

        var windowChanged = modeChanged
        windowChanged.autoPinWindowMinutes = 30
        XCTAssertNotEqual(modeChanged, windowChanged)

        var setChanged = windowChanged
        setChanged.autoPinned = [thread.id]
        XCTAssertNotEqual(windowChanged, setChanged)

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
        _ = cache.items(for: setChanged) {
            builds += 1
            return []
        }
        XCTAssertEqual(builds, 2)

        let triggerOff = SidebarAnimationTrigger(
            threads: [thread],
            projectExpanded: [true],
            groups: [],
            settledCollapsed: true,
            collapsedHeadGroups: [],
            autoPinnedIDs: []
        )
        let triggerOn = SidebarAnimationTrigger(
            threads: [thread],
            projectExpanded: [true],
            groups: [],
            settledCollapsed: true,
            collapsedHeadGroups: [],
            autoPinnedIDs: [thread.id]
        )
        XCTAssertNotEqual(triggerOff, triggerOn)
    }

    func testIntegrationWithAppModelAndAppSettingsPreservesManualPinsAcrossTransitions() throws {
        let suite = "SidebarAutoPinTests.Integration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let settings = AppSettings(defaults: defaults)
        let app = AppModel(settings: settings)
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let older = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let manual = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        app.updateThread(manual.id) { $0.isPinned = true }

        let baseNow = Date(timeIntervalSince1970: 50_000)
        app.updateThread(older.id) { $0.updatedAt = baseNow.addingTimeInterval(-120) }
        app.updateThread(manual.id) { $0.updatedAt = baseNow.addingTimeInterval(-3_600) }

        settings.sidebarAutoPinMode = .runningOrRecent
        settings.sidebarAutoPinWindowMinutes = 5

        let activeAuto = SidebarAutoPin.autoPinnedIDs(
            threads: app.threads,
            isRuntimeRunning: { _ in false },
            mode: settings.sidebarAutoPinMode,
            windowMinutes: settings.sidebarAutoPinWindowMinutes,
            now: baseNow
        )
        XCTAssertEqual(activeAuto, Set([older.id]))

        let ordered = app.threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: activeAuto)
        XCTAssertEqual(ordered.map(\.id), [manual.id, older.id])
        XCTAssertFalse(try XCTUnwrap(app.thread(older.id)).isPinned)
        XCTAssertTrue(try XCTUnwrap(app.thread(manual.id)).isPinned)

        // Window expires without touching persisted manual pin flag
        let afterWindow = baseNow.addingTimeInterval(6 * 60)
        let expiredAuto = SidebarAutoPin.autoPinnedIDs(
            threads: app.threads,
            isRuntimeRunning: { _ in false },
            mode: settings.sidebarAutoPinMode,
            windowMinutes: settings.sidebarAutoPinWindowMinutes,
            now: afterWindow
        )
        XCTAssertTrue(expiredAuto.isEmpty)
        XCTAssertFalse(try XCTUnwrap(app.thread(older.id)).isPinned)
        XCTAssertTrue(try XCTUnwrap(app.thread(manual.id)).isPinned)
    }

    func testAutoPinSelectionAndOrderingScaleToTwoThousandFiveHundredThreads() {
        let projectID = UUID()
        let now = Date(timeIntervalSince1970: 20_000)
        var threads: [ChatThread] = []
        threads.reserveCapacity(2_500)
        var runningIDs: Set<UUID> = []

        for index in 0..<2_500 {
            var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.createdAt = now.addingTimeInterval(TimeInterval(-index))
            thread.updatedAt = index < 40 ? now.addingTimeInterval(-60) : now.addingTimeInterval(-7_200)
            if index % 500 == 0 {
                runningIDs.insert(thread.id)
            }
            if index == 1_200 {
                thread.isPinned = true
            }
            threads.append(thread)
        }

        let autoIDs = SidebarAutoPin.autoPinnedIDs(
            threads: threads,
            isRuntimeRunning: { runningIDs.contains($0) },
            mode: .runningOrRecent,
            windowMinutes: 15,
            now: now
        )
        XCTAssertEqual(autoIDs.count, 44) // 40 recent + 4 extra running multiples of 500 above index 40

        let ordered = SidebarAutoPin.orderedOpenThreads(threads, autoPinnedIDs: autoIDs)
        XCTAssertEqual(ordered.count, 2_500)
        XCTAssertTrue(ordered.first?.isPinned == true)
        XCTAssertTrue(autoIDs.contains(ordered[1].id))
    }

    func testCrossTierMoveThreadRejectsAutoPinnedBoundaryWhileTierPeersIsolateManualAutoAndNormal() throws {
        let suite = "SidebarAutoPinTests.Move.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let settings = AppSettings(defaults: defaults)
        let app = AppModel(settings: settings)
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let manual = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        app.updateThread(manual.id) { $0.isPinned = true }
        let autoA = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let autoB = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let normal = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let autoIDs: Set<UUID> = [autoA.id, autoB.id]

        let ordered = app.threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: autoIDs)
        let manualPinned = try XCTUnwrap(app.thread(manual.id))
        XCTAssertEqual(SidebarAutoPin.reorderPeers(for: manualPinned, in: ordered, autoPinnedIDs: autoIDs), [manual.id])
        XCTAssertEqual(SidebarAutoPin.reorderPeers(for: autoA, in: ordered, autoPinnedIDs: autoIDs), [autoB.id, autoA.id])
        XCTAssertEqual(SidebarAutoPin.reorderPeers(for: normal, in: ordered, autoPinnedIDs: autoIDs), [normal.id])

        // Moving across unpinned autoPinned <-> normal boundaries returns false without mutating sortOrder or isPinned
        XCTAssertFalse(app.moveThread(normal.id, to: autoA.id, placeAfter: false, extraAutoPinnedIDs: autoIDs))
        XCTAssertFalse(app.moveThread(autoA.id, to: normal.id, placeAfter: true, extraAutoPinnedIDs: autoIDs))
        XCTAssertNil(app.thread(normal.id)?.sortOrder)
        XCTAssertNil(app.thread(autoA.id)?.sortOrder)
        XCTAssertFalse(try XCTUnwrap(app.thread(autoA.id)).isPinned)

        // Intra-tier reordering between two auto-pinned threads succeeds cleanly without mutating isPinned
        XCTAssertTrue(app.moveThread(autoA.id, to: autoB.id, placeAfter: false, extraAutoPinnedIDs: autoIDs))
        let afterSwap = app.threads(in: project, excludingGrouped: true, extraAutoPinnedIDs: autoIDs)
        XCTAssertEqual(afterSwap.map(\.id), [manual.id, autoA.id, autoB.id, normal.id])
        XCTAssertFalse(try XCTUnwrap(app.thread(autoA.id)).isPinned)
        XCTAssertFalse(try XCTUnwrap(app.thread(autoB.id)).isPinned)
    }
}
