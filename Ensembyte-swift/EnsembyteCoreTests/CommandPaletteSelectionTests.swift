/**
 * [INPUT]: Uses synthetic command palette result identities and enablement.
 * [OUTPUT]: Checks stable selection, bounded keyboard movement, and stale activation.
 * [POS]: Protects the palette from activating a different command after a result refresh.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import XCTest
@testable import Ensembyte

final class CommandPaletteSelectionTests: XCTestCase {
    func testReorderingPreservesTheSelectedIdentity() {
        var selection = CommandPaletteSelection()
        selection.update(["edit", "review", "settings"], reset: true)
        selection.move(1, through: ["edit", "review", "settings"])
        selection.update(["review", "settings", "edit"], reset: false)
        XCTAssertEqual(selection.id, "review")
    }

    func testRemovedSelectionCannotActivateItsFormerPosition() {
        var selection = CommandPaletteSelection()
        selection.update(["edit", "review"], reset: true)
        selection.move(1, through: ["edit", "review"])
        selection.update(["edit", "delete"], reset: false)
        XCTAssertNil(selection.id)
        selection.move(1, through: ["edit", "delete"])
        XCTAssertEqual(selection.id, "edit")
    }

    @MainActor
    func testWorkspaceTargetRejectsArchivedRemovedAndMismatchedThreads() throws {
        let model = AppModel()
        let first = try TemporaryTestWorkspace()
        let second = try TemporaryTestWorkspace()
        defer { first.cleanUp(); second.cleanUp() }
        let left = model.addProject(at: first.directory)
        let right = model.addProject(at: second.directory)
        var thread = ChatThread(projectID: left.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        XCTAssertEqual(model.workspaceNavigationThread(thread.id, in: left.id)?.id, thread.id)
        XCTAssertNil(model.workspaceNavigationThread(thread.id, in: right.id))
        XCTAssertNil(model.workspaceNavigationThread(UUID()))
        model.updateThread(thread.id) { $0.isArchived = true }
        XCTAssertNil(model.workspaceNavigationThread(thread.id, in: left.id))

        thread.id = UUID()
        thread.projectID = UUID()
        model.insertThread(thread)
        XCTAssertNil(model.workspaceNavigationThread(thread.id))
    }

    @MainActor
    func testVisiblePaletteClosesWithEscape() async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_COMMAND_PALETTE"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        let manager = WindowManager.shared
        let model = manager.model
        NSApp.setActivationPolicy(.regular)
        let window = manager.makeBenchmarkWindow()
        manager.presentBenchmarkWindow(window)
        defer {
            model.isCommandPalettePresented = false
            window.orderOut(nil)
        }
        model.isCommandPalettePresented = true
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(model.isCommandPalettePresented)

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        NSApp.sendEvent(escape)
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(1)
        while model.isCommandPalettePresented && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isCommandPalettePresented)
    }

    func testMovementSkipsDisabledRowsAndClampsAtTheEnd() {
        let enabled = (0..<64).filter { $0.isMultiple(of: 2) }.map(String.init)
        var selection = CommandPaletteSelection()
        selection.update(enabled, reset: true)
        XCTAssertEqual(selection.id, "0")
        for _ in 0..<100 { selection.move(1, through: enabled) }
        XCTAssertEqual(selection.id, "62")
        selection.move(-1, through: enabled)
        XCTAssertEqual(selection.id, "60")
        selection.update([], reset: true)
        XCTAssertNil(selection.id)
    }
}
