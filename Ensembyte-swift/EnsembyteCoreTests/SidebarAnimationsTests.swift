/**
 * [INPUT]: Uses SidebarMotion, SidebarAnimationTrigger, SidebarGroup, ChatThread, and AppModel from Ensembyte.
 * [OUTPUT]: Verifies Reduce Motion fallback behavior, drag layout-loop prevention, synchronized chevron angles, structural animation triggers across fork/group/settle transitions, and 2,500-thread scaling.
 * [POS]: Covers Step 3 sidebar animation policy, Reduce Motion compliance, and structural trigger invariants.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import SwiftUI
import XCTest
@testable import Ensembyte

final class SidebarAnimationsTests: XCTestCase {
    func testSidebarMotionRespectsReduceMotionAndDragLockout() {
        XCTAssertNotNil(SidebarMotion.slide(reduceMotion: false, isDragging: false))
        XCTAssertNil(SidebarMotion.slide(reduceMotion: true, isDragging: false))
        XCTAssertNil(SidebarMotion.slide(reduceMotion: false, isDragging: true))
        XCTAssertNil(SidebarMotion.slide(reduceMotion: true, isDragging: true))

        XCTAssertNotNil(SidebarMotion.hover(reduceMotion: false))
        XCTAssertNil(SidebarMotion.hover(reduceMotion: true))

        XCTAssertNotNil(SidebarMotion.dragSlide(reduceMotion: false))
        XCTAssertNil(SidebarMotion.dragSlide(reduceMotion: true))

        XCTAssertNotNil(SidebarMotion.dragRelease(reduceMotion: false))
        XCTAssertNil(SidebarMotion.dragRelease(reduceMotion: true))

        XCTAssertEqual(SidebarMotion.chevronAngle(collapsed: true), .degrees(0))
        XCTAssertEqual(SidebarMotion.chevronAngle(collapsed: false), .degrees(90))
    }

    func testSidebarAnimationTriggerTracksStructuralChangesWithoutSelectionOrProgressChurn() {
        let projectID = UUID()
        let groupA = SidebarGroup(id: UUID(), name: "A", order: 0, collapsed: false)
        let t1 = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        var t2 = ChatThread(projectID: projectID, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        t2.forkedFromThreadID = t1.id

        let base = SidebarAnimationTrigger(
            threads: [t1, t2],
            projectExpanded: [true],
            groups: [groupA],
            settledCollapsed: false,
            collapsedHeadGroups: []
        )

        // Unrelated title/unread edit does not trigger structural list animation.
        var renamed = t1
        renamed.title = "Renamed"
        renamed.hasUnread = true
        let afterTitle = SidebarAnimationTrigger(
            threads: [renamed, t2],
            projectExpanded: [true],
            groups: [groupA],
            settledCollapsed: false,
            collapsedHeadGroups: []
        )
        XCTAssertEqual(base, afterTitle)

        // Moving into a group, folding forks, collapsing groups, settling, or inserting a fork triggers animation.
        var moved = t2
        moved.groupID = groupA.id
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, moved], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var folded = t1
        folded.foldsForks = true
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [folded, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var collapsedGroup = groupA
        collapsedGroup.collapsed = true
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, t2], projectExpanded: [true], groups: [collapsedGroup], settledCollapsed: false, collapsedHeadGroups: []))

        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: true, collapsedHeadGroups: []))

        var settled = t2
        settled.isSettled = true
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, settled], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var archived = t1
        archived.isArchived = true
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [archived, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var inPanel = t1
        inPanel.isInPanel = true
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [inPanel, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var movedProject = t1
        movedProject.projectID = UUID()
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [movedProject, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var reordered = t1
        reordered.sortOrder = 4
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [reordered, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var activityReordered = t1
        activityReordered.activityOrder = 2
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [activityReordered, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var reparented = t2
        reparented.parentThreadID = t1.id
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, reparented], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        var reforked = t2
        reforked.forkedFromThreadID = nil
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, reforked], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: []))

        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: [], sidebarActivityView: true))
        XCTAssertNotEqual(base, SidebarAnimationTrigger(threads: [t1, t2], projectExpanded: [true], groups: [groupA], settledCollapsed: false, collapsedHeadGroups: [], hydraAutoHidesIdleHeads: true))
    }

    @MainActor
    func testStructuralTriggerAndRapidSidebarTransitionsAtScaleStayConsistent() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let app = AppModel()
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let parent = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let forked = try XCTUnwrap(app.fork(parent.id))
        let group = try XCTUnwrap(app.createSidebarGroup(named: "Perf"))

        XCTAssertTrue(app.moveThread(parent.id, toSidebarGroup: group.id))
        app.toggleSidebarGroupCollapsed(group.id)
        XCTAssertFalse(app.sidebarThreads.contains { $0.id == parent.id || $0.id == forked.id })
        app.toggleSidebarGroupCollapsed(group.id)
        XCTAssertTrue(app.sidebarThreads.contains { $0.id == parent.id })
        app.toggleForksFold(parent.id)
        XCTAssertFalse(app.sidebarThreads.contains { $0.id == forked.id })
        app.toggleForksFold(parent.id)
        XCTAssertTrue(app.sidebarThreads.contains { $0.id == forked.id })

        app.delete(parent.id)
        XCTAssertTrue(app.sidebarThreads.contains { $0.id == forked.id })

        // 2,500-thread structural trigger comparison completes quickly and stays deterministic.
        var many: [ChatThread] = []
        many.reserveCapacity(2_500)
        for _ in 0..<2_500 {
            many.append(ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised))
        }
        let lhs = SidebarAnimationTrigger(threads: many, projectExpanded: [true], groups: [group], settledCollapsed: false, collapsedHeadGroups: [])
        let rhs = SidebarAnimationTrigger(threads: many, projectExpanded: [true], groups: [group], settledCollapsed: false, collapsedHeadGroups: [])
        XCTAssertEqual(lhs, rhs)
    }
}
