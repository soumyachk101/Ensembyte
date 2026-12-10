/**
 * [INPUT]: Uses SidebarAccessibility, SidebarKeyboardNavigation, SidebarFocusableRow, SidebarItem, AppShortcut, ShortcutStore, AppModel, SidebarGroup, and ChatThread from Ensembyte.
 * [OUTPUT]: Verifies VoiceOver labels/values/traits, accessibility action metadata and reordering, keyboard navigation (Up/Down, Left/Right, Return, thread-mode head -> fork parenting, shortcut group creation + Settings guard), and 2,500-row scaling.
 * [POS]: Covers Step 4 sidebar VoiceOver accessibility and full keyboard navigation invariants.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import AppKit
import SwiftUI
import XCTest
@testable import Ensembyte

final class SidebarAccessibilityTests: XCTestCase {
    func testVoiceOverLabelsValuesAndTraitsCoverAllSidebarRows() {
        let projectID = UUID()

        XCTAssertEqual(SidebarAccessibility.projectLabel(name: "Ensembyte", count: 0, isActive: true), "Ensembyte, 0 threads")
        XCTAssertEqual(SidebarAccessibility.projectLabel(name: "Ensembyte", count: 1, isActive: true), "Ensembyte, 1 thread")
        XCTAssertEqual(SidebarAccessibility.projectLabel(name: "Ensembyte", count: 3, isActive: false), "Ensembyte, 3 threads, inactive")
        XCTAssertEqual(SidebarAccessibility.projectValue(togglesExpansion: true, isExpanded: true), "Expanded")
        XCTAssertEqual(SidebarAccessibility.projectValue(togglesExpansion: true, isExpanded: false), "Collapsed")
        XCTAssertEqual(SidebarAccessibility.projectValue(togglesExpansion: false, isExpanded: true), "")

        XCTAssertEqual(SidebarAccessibility.groupLabel(name: "Backend", count: 1), "Backend, 1 thread")
        XCTAssertEqual(SidebarAccessibility.groupLabel(name: "Backend", count: 4), "Backend, 4 threads")
        XCTAssertEqual(SidebarAccessibility.settledLabel(count: 1), "Settled, 1 thread")
        XCTAssertEqual(SidebarAccessibility.settledLabel(count: 5), "Settled, 5 threads")
        XCTAssertEqual(SidebarAccessibility.headGroupLabel(providerName: "Codex", count: 1), "Codex, 1 head")
        XCTAssertEqual(SidebarAccessibility.headGroupLabel(providerName: "Claude", count: 2), "Claude, 2 heads")
        XCTAssertEqual(SidebarAccessibility.collapseValue(collapsed: true), "Collapsed")
        XCTAssertEqual(SidebarAccessibility.collapseValue(collapsed: false), "Expanded")
        XCTAssertEqual(SidebarAccessibility.foldActionTitle(collapsed: true), "Expand")
        XCTAssertEqual(SidebarAccessibility.foldActionTitle(collapsed: false), "Collapse")

        XCTAssertTrue(SidebarAccessibility.headerTraits(interactive: true).contains(.isHeader))
        XCTAssertTrue(SidebarAccessibility.headerTraits(interactive: true).contains(.isButton))
        XCTAssertTrue(SidebarAccessibility.headerTraits(interactive: false).contains(.isHeader))
        XCTAssertFalse(SidebarAccessibility.headerTraits(interactive: false).contains(.isButton))

        XCTAssertTrue(SidebarAccessibility.rowTraits(isSelected: true).contains(.isSelected))
        XCTAssertTrue(SidebarAccessibility.rowTraits(isSelected: true).contains(.isButton))
        XCTAssertFalse(SidebarAccessibility.rowTraits(isSelected: false).contains(.isSelected))
        XCTAssertTrue(SidebarAccessibility.rowTraits(isSelected: false).contains(.isButton))

        var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.title = "Fix auth"
        thread.isPinned = true
        thread.hasUnread = true
        XCTAssertEqual(SidebarAccessibility.threadLabel(thread: thread, projectName: "Core"), "Fix auth, Core, Codex")
        XCTAssertEqual(SidebarAccessibility.threadLabel(thread: thread, projectName: nil), "Fix auth, Codex")
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: thread,
                needsInput: false,
                isRunning: true,
                mergeStage: nil,
                hasChildren: true,
                childrenCollapsed: true
            ),
            "Pinned, Working, Collapsed"
        )
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: thread,
                needsInput: true,
                isRunning: false,
                mergeStage: nil,
                hasChildren: true,
                childrenCollapsed: false
            ),
            "Pinned, Needs attention, Expanded"
        )
        thread.isSettled = true
        XCTAssertEqual(
            SidebarAccessibility.threadValue(
                thread: thread,
                needsInput: false,
                isRunning: false,
                mergeStage: nil,
                hasChildren: false,
                childrenCollapsed: false
            ),
            "Settled"
        )

        var fork = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        fork.title = "Experiment"
        fork.forkedFromThreadID = thread.id
        fork.foldsForks = true
        XCTAssertEqual(SidebarAccessibility.forkLabel(thread: fork), "Experiment, forked thread, Claude")
        XCTAssertEqual(
            SidebarAccessibility.forkValue(thread: fork, needsInput: false, isRunning: false, mergeStage: nil, hasSubforks: true),
            "Collapsed"
        )

        var head = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        head.title = "Audit diff"
        var headInfo = HydraHeadInfo(index: 0, task: "Audit diff", kind: .ensembyte, origin: .delegated)
        headInfo.status = .running
        head.hydra = headInfo
        XCTAssertEqual(SidebarAccessibility.helperLabel(thread: head), "\(HydraRoster.personas[0].name), Audit diff")
        XCTAssertEqual(SidebarAccessibility.helperValue(hydraStatus: .running, needsInput: false, isRunning: true, hasUnread: false), "Working")
        XCTAssertEqual(SidebarAccessibility.helperValue(hydraStatus: .completed, needsInput: false, isRunning: false, hasUnread: false), "Done")
        XCTAssertEqual(SidebarAccessibility.headCardValue(status: .failed), "Failed")
        XCTAssertEqual(SidebarAccessibility.headCardValue(status: .stopped), "Stopped")
    }

    func testMoveTargetsAndGroupActionsReflectPeerOrderAndMembership() {
        let projectID = UUID()
        let first = UUID()
        let second = UUID()
        let third = UUID()
        let peers = [first, second, third]

        XCTAssertEqual(SidebarAccessibility.moveTargets(for: first, among: peers).up, nil)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: first, among: peers).down, second)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: second, among: peers).up, first)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: second, among: peers).down, third)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: third, among: peers).up, second)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: third, among: peers).down, nil)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: UUID(), among: peers).up, nil)
        XCTAssertEqual(SidebarAccessibility.moveTargets(for: first, among: [first]).down, nil)

        let groupA = SidebarGroup(id: UUID(), name: "Alpha", order: 0, collapsed: false)
        let groupB = SidebarGroup(id: UUID(), name: "Beta", order: 1, collapsed: false)
        var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.groupID = groupA.id

        let targets = SidebarAccessibility.moveToGroupTargets(for: thread, groups: [groupA, groupB])
        XCTAssertEqual(targets.map(\.group.id), [groupB.id])
        XCTAssertEqual(targets.map(\.actionTitle), ["Move to group: Beta"])
    }

    func testKeyboardNavigationHandlesUpDownLeftRightReturnAndEmptyBoundaries() {
        XCTAssertNil(SidebarKeyboardNavigation.moveFocus(in: [], currentItemID: nil, selectedThreadID: nil, delta: 1))
        XCTAssertNil(SidebarKeyboardNavigation.moveFocus(in: [], currentItemID: nil, selectedThreadID: nil, delta: -1))

        let groupID = UUID()
        let projectID = UUID()
        let parentID = UUID()
        let forkID = UUID()
        let helperID = UUID()
        let settledID = UUID()

        let rows: [SidebarFocusableRow] = [
            .userGroup(id: groupID, itemID: "user-group-\(groupID)", isCollapsed: true),
            .project(id: projectID, itemID: "project-\(projectID)", isExpanded: true, togglesExpansion: true),
            .thread(id: parentID, itemID: parentID.uuidString, parentItemID: "project-\(projectID)", isCollapsible: true, isCollapsed: false),
            .helper(id: helperID, itemID: helperID.uuidString, parentItemID: parentID.uuidString, isCollapsible: false, isCollapsed: false),
            .fork(id: forkID, itemID: forkID.uuidString, parentItemID: parentID.uuidString, isCollapsible: true, isCollapsed: true),
            .settledHeader(itemID: "settled-header-\(projectID)", isCollapsed: false),
            .thread(id: settledID, itemID: "settled-\(settledID.uuidString)", parentItemID: "settled-header-\(projectID)", isCollapsible: false, isCollapsed: false)
        ]

        // Initial focus resolves from selectedThreadID when currentItemID is nil, then clamps at edges.
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: nil, selectedThreadID: parentID, delta: 1),
            helperID.uuidString
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: nil, selectedThreadID: nil, delta: 1),
            "user-group-\(groupID)"
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: nil, selectedThreadID: nil, delta: -1),
            "settled-\(settledID.uuidString)"
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: "user-group-\(groupID)", selectedThreadID: nil, delta: -1),
            "user-group-\(groupID)"
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: "settled-\(settledID.uuidString)", selectedThreadID: nil, delta: 1),
            "settled-\(settledID.uuidString)"
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: "deleted-row", selectedThreadID: nil, delta: 1),
            "user-group-\(groupID)"
        )

        // Left / Right expand & collapse and parent jump.
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[0], direction: .right), .toggleUserGroup(groupID))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[0], direction: .left), .none)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[1], direction: .left), .toggleProject(projectID))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[1], direction: .right), .focusFirstChild)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[2], direction: .left), .collapseHelpersAndForks(parentID))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[3], direction: .left), .focusParent(parentID.uuidString))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[4], direction: .right), .expandForks(forkID))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[4], direction: .left), .focusParent(parentID.uuidString))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: rows[5], direction: .left), .toggleSettled)
        XCTAssertEqual(SidebarKeyboardNavigation.firstChildItemID(in: rows, fromIndex: 1), parentID.uuidString)
        XCTAssertNil(SidebarKeyboardNavigation.firstChildItemID(in: rows, fromIndex: 0))

        let headGroupRow = SidebarFocusableRow.headGroup(parentID: parentID, provider: .codex, itemID: "hg", isCollapsed: true)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: headGroupRow, direction: .right), .toggleHeadGroup(parentID: parentID, provider: .codex))
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: headGroupRow, direction: .left), .focusParent(parentID.uuidString))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: headGroupRow), .toggleHeadGroup(parentID: parentID, provider: .codex))

        // Return activates threads and toggles headers/stubs.
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[0]), .toggleUserGroup(groupID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[1]), .toggleProject(projectID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[2]), .openThread(parentID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[3]), .openThread(helperID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[4]), .openThread(forkID))
        XCTAssertEqual(SidebarKeyboardNavigation.activateAction(for: rows[5]), .toggleSettled)
        XCTAssertEqual(
            SidebarKeyboardNavigation.activateAction(for: .helperStub(parentID: parentID, itemID: "helpers-\(parentID)")),
            .expandHelpers(parentID)
        )
        XCTAssertEqual(
            SidebarKeyboardNavigation.activateAction(for: .forkStub(sourceID: parentID, itemID: "forks-\(parentID)")),
            .expandForks(parentID)
        )

        // Thread-mode Hydra head -> nested fork preserves exact parentItemID chain.
        var parentThread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        parentThread.hydraThreadMode = true
        var head = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        head.parentThreadID = parentThread.id
        var info = HydraHeadInfo(index: 0, task: "Head", kind: .ensembyte, origin: .delegated)
        info.status = .running
        head.hydra = info
        var nestedFork = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        nestedFork.forkedFromThreadID = head.id

        let items: [SidebarItem] = [
            SidebarItem(id: parentThread.id.uuidString, kind: .thread(parentThread, projectName: nil, projectIcon: nil, peers: nil, movesInActivity: false, hasHelpers: true, hasForks: false)),
            SidebarItem(id: "head-group-\(parentThread.id.uuidString)-codex", kind: .headGroup(parent: parentThread.id, provider: .codex, count: 1, endsConnector: false)),
            SidebarItem(id: head.id.uuidString, kind: .helper(head, isLast: true)),
            SidebarItem(id: nestedFork.id.uuidString, kind: .fork(nestedFork, rootParentID: parentThread.id, depth: 1, isLast: true, hasSubforks: false))
        ]
        let builtFocusRows = SidebarKeyboardNavigation.focusableRows(
            from: items,
            isSettledCollapsed: false,
            isGroupCollapsed: { _, _ in false },
            threadLookup: { id in [parentThread, head, nestedFork].first { $0.id == id } },
            forksLookup: { $0 == head.id ? [nestedFork] : [] }
        )
        XCTAssertEqual(builtFocusRows.count, 4)
        XCTAssertEqual(builtFocusRows[2].parentItemID, "head-group-\(parentThread.id.uuidString)-codex")
        XCTAssertEqual(builtFocusRows[3].parentItemID, head.id.uuidString)
        XCTAssertEqual(SidebarKeyboardNavigation.firstChildItemID(in: builtFocusRows, fromIndex: 2), nestedFork.id.uuidString)
        XCTAssertEqual(SidebarKeyboardNavigation.horizontalAction(for: builtFocusRows[3], direction: .left), .focusParent(head.id.uuidString))
    }

    @MainActor
    func testNewSidebarGroupShortcutAndRequestIntegrateWithModel() throws {
        let shortcut = AppShortcut.newSidebarGroup
        XCTAssertEqual(shortcut.section, .threads)
        XCTAssertEqual(shortcut.defaultChord?.keyCode, 45)
        XCTAssertEqual(shortcut.defaultChord?.modifierFlags, [.option, .command])
        XCTAssertNotNil(shortcut.defaultChord?.keyboardShortcut)

        let shortcuts = ShortcutStore.shared
        let saved = shortcuts.chord(for: shortcut)
        defer { shortcuts.set(saved, for: shortcut) }
        shortcuts.reset(shortcut)
        XCTAssertEqual(shortcuts.chord(for: shortcut), shortcut.defaultChord)
        XCTAssertNotNil(shortcuts.refusal(for: try XCTUnwrap(shortcut.defaultChord), replacing: .newThread))
        let defaultChords = AppShortcut.allCases.compactMap(\.defaultChord)
        XCTAssertEqual(Set(defaultChords).count, defaultChords.count)

        let app = AppModel()
        if app.sidebar.isVisible { app.sidebar.toggle() }
        XCTAssertFalse(app.sidebar.isVisible)
        XCTAssertFalse(app.createSidebarGroupRequest)
        app.requestCreateSidebarGroup(isSettingsPresented: true)
        XCTAssertFalse(app.createSidebarGroupRequest)
        XCTAssertFalse(app.sidebar.isVisible)

        app.requestCreateSidebarGroup(isSettingsPresented: false)
        XCTAssertTrue(app.createSidebarGroupRequest)
        XCTAssertTrue(app.sidebar.isVisible)
    }

    @MainActor
    func testIntegrationReorderAndLargeScaleKeyboardTraversal() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let app = AppModel()
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let t1 = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let t2 = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let orderBefore = app.threads(in: project, excludingGrouped: true).map(\.id)
        XCTAssertEqual(orderBefore, [t2.id, t1.id])

        // Accessibility Move down on t2 moves it after t1.
        let targets = SidebarAccessibility.moveTargets(for: t2.id, among: orderBefore)
        let downTarget = try XCTUnwrap(targets.down)
        XCTAssertTrue(app.moveThread(t2.id, to: downTarget, placeAfter: true))
        XCTAssertEqual(app.threads(in: project, excludingGrouped: true).map(\.id), [t1.id, t2.id])

        // Activity-mode Move up swaps order cleanly.
        let activityTargets = SidebarAccessibility.moveTargets(for: t2.id, among: [t1.id, t2.id])
        XCTAssertTrue(app.moveInActivity(t2.id, to: try XCTUnwrap(activityTargets.up), placeAfter: false, among: [t1.id, t2.id]))

        // 2,500 visible rows keyboard navigation remains deterministic and clamps cleanly.
        let rows: [SidebarFocusableRow] = (0..<2_500).map { _ in
            let id = UUID()
            return .thread(id: id, itemID: id.uuidString, parentItemID: "project-\(project.id)", isCollapsible: false, isCollapsed: false)
        }
        let next = SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: rows[1_250].itemID, selectedThreadID: nil, delta: 1)
        XCTAssertEqual(next, rows[1_251].itemID)
        let clampedEnd = SidebarKeyboardNavigation.moveFocus(in: rows, currentItemID: rows[2_499].itemID, selectedThreadID: nil, delta: 1)
        XCTAssertEqual(clampedEnd, rows[2_499].itemID)
    }
}
