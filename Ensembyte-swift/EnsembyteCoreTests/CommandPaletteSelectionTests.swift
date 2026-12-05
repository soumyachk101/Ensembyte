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
    func testProjectCommandRejectsChangedSelectionAndChangedWorkspacePath() async throws {
        let model = AppModel()
        _ = await model.loadLocalLibrary()
        let first = try TemporaryTestWorkspace()
        let second = try TemporaryTestWorkspace()
        let previousProject = model.settings.lastProjectID
        defer {
            model.settings.lastProjectID = previousProject
            first.cleanUp()
            second.cleanUp()
        }
        let left = model.addProject(at: first.directory)
        let right = model.addProject(at: second.directory)
        model.navigateToWorkspaceProject(left.id)
        XCTAssertEqual(model.workspaceNavigationProject(matching: left, requireCurrent: true)?.id, left.id)

        model.navigateToWorkspaceProject(right.id)
        XCTAssertNil(model.workspaceNavigationProject(matching: left, requireCurrent: true))
        XCTAssertEqual(model.workspaceNavigationProject(matching: left)?.id, left.id)

        model.updateProject(left.id) { $0.path = right.path }
        XCTAssertNil(model.workspaceNavigationProject(matching: left))
        XCTAssertNil(model.selectedThreadID)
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

    @MainActor
    func testVisiblePaletteSwitchesProjectWithKeyboard() async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_COMMAND_PALETTE"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        let manager = WindowManager.shared
        let model = manager.model
        if !model.isLibraryLoaded { _ = await model.loadLocalLibrary() }
        XCTAssertTrue(model.isLibraryLoaded)
        let first = try TemporaryTestWorkspace()
        let second = try TemporaryTestWorkspace()
        let oldSelection = model.selectedThreadID
        let oldProject = model.settings.lastProjectID
        let source = model.addProject(at: first.directory)
        let destination = model.addProject(at: second.directory)
        model.updateProject(destination.id) { $0.name = "Quasar Inventory" }
        let existing = ChatThread(projectID: destination.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(existing)
        model.navigateToWorkspaceProject(source.id)
        XCTAssertNil(model.selectedThreadID)
        let threadCount = model.threads.count

        NSApp.setActivationPolicy(.regular)
        let window = manager.makeBenchmarkWindow()
        manager.presentBenchmarkWindow(window)
        defer {
            model.isCommandPalettePresented = false
            window.orderOut(nil)
            model.removeProject(source)
            model.removeProject(destination)
            model.selectedThreadID = oldSelection
            model.settings.lastProjectID = oldProject
            first.cleanUp()
            second.cleanUp()
        }

        func send(_ characters: String, keyCode: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode
            ))
            window.sendEvent(event)
        }

        let clock = ContinuousClock()
        let keyDeadline = clock.now + .seconds(1)
        repeat {
            window.makeKey()
            try await Task.sleep(for: .milliseconds(40))
        } while !window.isKeyWindow && clock.now < keyDeadline
        try XCTSkipUnless(window.isKeyWindow, "AppKit did not give the isolated test host the key window.")
        model.isCommandPalettePresented = true
        let focusDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView) && clock.now < focusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let fieldEditor = try XCTUnwrap(window.firstResponder as? NSTextView,
            "Palette focus stayed on \(String(describing: window.firstResponder)).")
        let queryKeys: [(String, UInt16)] = [("q", 12), ("u", 32), ("a", 0), ("s", 1), ("a", 0), ("r", 15)]
        for (character, keyCode) in queryKeys {
            try send(character, keyCode: keyCode)
            await Task.yield()
        }
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(fieldEditor.string, "quasar")
        try send("\u{f701}", keyCode: 125)
        try send("\u{f700}", keyCode: 126)
        try send("\r", keyCode: 36)
        let deadline = clock.now + .seconds(1)
        while model.isCommandPalettePresented && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isCommandPalettePresented)
        XCTAssertEqual(model.selectedThreadID, existing.id)
        XCTAssertEqual(model.currentProject?.id, destination.id)
        XCTAssertEqual(model.threads.count, threadCount)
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
