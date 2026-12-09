/**
 * [INPUT]: Uses Library, SidebarGroup, ChatThread, AppModel, SidebarHeadGrouping, SidebarGroupDropTarget, and ThreadActions from Ensembyte.
 * [OUTPUT]: Verifies lenient decoding, AppModel group CRUD and persistence, member ungrouping on deletion, drag-to-group resolution, built-in provider grouping compatibility, and 2,500-item scaling.
 * [POS]: Covers Step 2 user-defined sidebar groups across models, runtime state, menus, and drag targets.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class SidebarUserGroupsTests: XCTestCase {
    func testLibraryAndThreadLenientlyDecodeLegacyAndGroupedPayloads() throws {
        let projectID = UUID()
        let threadID = UUID()
        let legacyLibraryJSON = """
        {
          "projects": [
            { "id": "\(projectID.uuidString)", "path": "/tmp/demo" }
          ],
          "threads": [
            { "id": "\(threadID.uuidString)", "projectID": "\(projectID.uuidString)", "title": "Legacy" }
          ]
        }
        """
        let legacy = try JSONDecoder().decode(Library.self, from: Data(legacyLibraryJSON.utf8))
        XCTAssertTrue(legacy.sidebarGroups.isEmpty)
        XCTAssertNil(legacy.threads.first?.groupID)

        let groupID = UUID()
        var groupedLibrary = Library()
        groupedLibrary.sidebarGroups = [SidebarGroup(id: groupID, name: "Backend", order: 2, collapsed: true)]
        var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.groupID = groupID
        groupedLibrary.threads = [thread]

        let roundTripped = try JSONDecoder().decode(Library.self, from: try JSONEncoder().encode(groupedLibrary))
        XCTAssertEqual(roundTripped.sidebarGroups.count, 1)
        XCTAssertEqual(roundTripped.sidebarGroups.first?.id, groupID)
        XCTAssertEqual(roundTripped.sidebarGroups.first?.name, "Backend")
        XCTAssertEqual(roundTripped.sidebarGroups.first?.order, 2)
        XCTAssertEqual(roundTripped.sidebarGroups.first?.collapsed, true)
        XCTAssertEqual(roundTripped.threads.first?.groupID, groupID)
    }

    @MainActor
    func testAppModelGroupLifecycleReorderingCollapseAndRelaunchPersistence() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }

        let env = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let home = env["CFFIXED_USER_HOME"], env["HOME"] == home else {
            throw XCTSkip("Group persistence tests require the isolated Swift test home.")
        }
        try LibraryStore(root: Storage.root).save(Library())

        let app = AppModel()
        let loaded = await app.loadLocalLibrary()
        XCTAssertTrue(loaded)
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let first = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let second = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let third = try XCTUnwrap(app.newThread(in: project, workspace: .local))

        // Whitespace-only names are rejected.
        XCTAssertNil(app.createSidebarGroup(named: "   "))

        let backend = try XCTUnwrap(app.createSidebarGroup(named: "  Backend  ", assigningThread: first.id))
        XCTAssertEqual(backend.name, "Backend")
        XCTAssertEqual(app.thread(first.id)?.groupID, backend.id)
        XCTAssertTrue(app.moveThread(second.id, toSidebarGroup: backend.id))
        XCTAssertEqual(app.threads(inSidebarGroup: backend.id).map(\.id).count, 2)
        // Grouped open threads move out of ungrouped project list while ungrouped remain there.
        XCTAssertEqual(app.threads(in: project, excludingGrouped: true).map(\.id), [third.id])

        // Reorder within group preserves group membership and updates member ordering.
        let beforeOrder = app.threads(inSidebarGroup: backend.id).map(\.id)
        XCTAssertEqual(beforeOrder.count, 2)
        XCTAssertTrue(app.moveThread(beforeOrder[1], to: beforeOrder[0], placeAfter: false))
        let afterOrder = app.threads(inSidebarGroup: backend.id).map(\.id)
        XCTAssertEqual(afterOrder, [beforeOrder[1], beforeOrder[0]])
        XCTAssertEqual(app.thread(beforeOrder[1])?.groupID, backend.id)

        // Rename & collapse toggle persist across relaunch.
        app.renameSidebarGroup(backend.id, to: "Platform")
        app.toggleSidebarGroupCollapsed(backend.id)
        XCTAssertEqual(app.sidebarGroup(backend.id)?.name, "Platform")
        XCTAssertEqual(app.sidebarGroup(backend.id)?.collapsed, true)
        XCTAssertFalse(app.sidebarThreads.contains { $0.groupID == backend.id })
        app.saveBeforeQuit()

        let relaunched = AppModel()
        let relaunchLoaded = await relaunched.loadLocalLibrary()
        XCTAssertTrue(relaunchLoaded)
        XCTAssertEqual(relaunched.sidebarGroup(backend.id)?.name, "Platform")
        XCTAssertEqual(relaunched.sidebarGroup(backend.id)?.collapsed, true)
        XCTAssertEqual(relaunched.threads(inSidebarGroup: backend.id).map(\.id), afterOrder)

        // Built-in provider grouping on a Hydra head under a grouped parent continues to work.
        relaunched.toggleSidebarGroupCollapsed(backend.id)
        var headA = ChatThread(projectID: project.id, provider: .claude, model: nil, effort: nil, runtimeMode: .supervised)
        headA.parentThreadID = first.id
        headA.hydra = HydraHeadInfo(index: 0, task: "Audit", kind: .ensembyte, origin: .delegated)
        relaunched.insertThread(headA)
        let headRows = SidebarHeadGrouping.threadModeRows(plain: [], heads: [headA], isCollapsed: { _ in false })
        XCTAssertEqual(headRows, [.group(provider: .claude, count: 1, endsConnector: false), .head(headA.id, isLast: true)])

        // Deleting a group returns all members to ungrouped without deleting them.
        relaunched.deleteSidebarGroup(backend.id)
        XCTAssertNil(relaunched.sidebarGroup(backend.id))
        XCTAssertNotNil(relaunched.thread(first.id))
        XCTAssertNotNil(relaunched.thread(second.id))
        XCTAssertNil(relaunched.thread(first.id)?.groupID)
        XCTAssertNil(relaunched.thread(second.id)?.groupID)
    }

    @MainActor
    func testThreadMenusExposeMoveToGroupNewGroupAndRemoveFromGroup() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let app = AppModel()
        let project = app.addProject(at: workspace.directory)
        defer { app.removeProject(project) }

        let group = try XCTUnwrap(app.createSidebarGroup(named: "Release"))
        let ungrouped = try XCTUnwrap(app.newThread(in: project, workspace: .local))
        let requests = SidebarMenuRequests()

        let menuOut = ThreadActions.makeContextMenu(model: app, thread: ungrouped, settleFirst: true, requests: requests)
        let moveMenuOut = try XCTUnwrap(menuOut.first { $0.title == "Move to group" })
        XCTAssertTrue(moveMenuOut.children.contains { $0.title == "Release" })
        XCTAssertTrue(moveMenuOut.children.contains { $0.title == "New group…" })
        XCTAssertFalse(moveMenuOut.children.contains { $0.title == "Remove from group" })

        XCTAssertTrue(app.moveThread(ungrouped.id, toSidebarGroup: group.id))
        let grouped = try XCTUnwrap(app.thread(ungrouped.id))
        let menuIn = ThreadActions.make(model: app, thread: grouped, onRename: {}, onDelete: {})
        let moveMenuIn = try XCTUnwrap(menuIn.first { $0.title == "Move to group" })
        XCTAssertTrue(moveMenuIn.children.contains { $0.title == "Remove from group" })
    }

    func testSidebarGroupDropTargetResolvesHeadersMembersOutsideAndScale() {
        let g1 = UUID()
        let g2 = UUID()
        let headerFrames: [UUID: CGRect] = [
            g1: CGRect(x: 0, y: 20, width: 220, height: 28),
            g2: CGRect(x: 0, y: 200, width: 220, height: 28),
        ]
        let sectionBands: [UUID: ClosedRange<CGFloat>] = [
            g1: 20...140,
            g2: 200...280,
        ]

        // Dropping onto another group's header or member rows targets that group.
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 32, headerFrames: headerFrames, sectionBands: sectionBands, currentGroupID: nil),
            .moveInto(g1)
        )
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 250, headerFrames: headerFrames, sectionBands: sectionBands, currentGroupID: g1),
            .moveInto(g2)
        )
        // Staying in the same group's band keeps current membership unchanged.
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 110, headerFrames: headerFrames, sectionBands: sectionBands, currentGroupID: g1),
            .unchanged
        )
        // Dropping outside all groups removes a grouped thread from its group.
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 350, headerFrames: headerFrames, sectionBands: sectionBands, currentGroupID: g1),
            .removeFromGroup
        )
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 350, headerFrames: headerFrames, sectionBands: sectionBands, currentGroupID: nil),
            .unchanged
        )

        // 2,500 group lookups stay deterministic.
        var manyHeaders: [UUID: CGRect] = [:]
        var manyBands: [UUID: ClosedRange<CGFloat>] = [:]
        var ids: [UUID] = []
        for idx in 0..<2_500 {
            let id = UUID()
            ids.append(id)
            let top = CGFloat(idx) * 60
            manyHeaders[id] = CGRect(x: 0, y: top, width: 220, height: 28)
            manyBands[id] = top...(top + 52)
        }
        XCTAssertEqual(
            SidebarGroupDropTarget.resolve(pointY: 60 * 1_999 + 30, headerFrames: manyHeaders, sectionBands: manyBands, currentGroupID: nil),
            .moveInto(ids[1_999])
        )
    }
}
