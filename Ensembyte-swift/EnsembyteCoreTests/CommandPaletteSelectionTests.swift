/**
 * [INPUT]: Uses synthetic command palette result identities, enablement, and AppKit window responders.
 * [OUTPUT]: Checks paged keyboard navigation, stable selection, stale activation, and focus restoration.
 * [POS]: Exercises result reachability, workspace scope, and focus restoration in the command palette.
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

    func testPagingReachesEveryMixedResult() {
        let actions = ["new-thread", "review-thread", "archive-thread"]
        let projects = (1...10).map { "project-\($0)" }
        let threads = (1...14).map { "thread-\($0)" }
        let matches = actions + projects + threads
        var page = CommandPalettePage()

        XCTAssertEqual(page.count(for: matches.count), 3)
        XCTAssertFalse(page.move(-1, resultCount: matches.count))
        var visited = Array(page.visible(in: matches))
        XCTAssertEqual(visited.count, 12)
        XCTAssertTrue(page.move(1, resultCount: matches.count))
        visited += page.visible(in: matches)
        XCTAssertTrue(page.move(1, resultCount: matches.count))
        XCTAssertTrue(page.visible(in: matches).contains("thread-14"))
        visited += page.visible(in: matches)
        XCTAssertEqual(visited, matches)
        XCTAssertFalse(page.move(1, resultCount: matches.count))
        XCTAssertTrue(page.move(-1, resultCount: matches.count))
        XCTAssertEqual(page.visible(in: matches).first, "project-10")
    }

    func testRefreshFollowsEnabledSelectionAcrossPagesAndQueryChangeResetsPage() {
        var matches = (0..<13).map { "thread-\($0)" }
        var page = CommandPalettePage()
        var selection = CommandPaletteSelection()
        selection.select("thread-11")
        matches.insert("new-thread", at: 0)

        page.refresh(resultCount: matches.count, selectedIndex: matches.firstIndex(of: "thread-11"), reset: false)
        selection.update(Array(page.visible(in: matches)), reset: false)
        XCTAssertEqual(page.index, 1)
        XCTAssertEqual(selection.id, "thread-11")

        page.refresh(resultCount: matches.count, selectedIndex: matches.firstIndex(of: "thread-11"), reset: true)
        selection.update(Array(page.visible(in: matches)), reset: true)
        XCTAssertEqual(page.index, 0)
        XCTAssertEqual(selection.id, "new-thread")
    }

    func testDeletionClampsLastPageWithoutActivatingAReplacement() {
        var matches = (0..<13).map { "thread-\($0)" }
        var page = CommandPalettePage()
        var selection = CommandPaletteSelection()
        XCTAssertTrue(page.move(1, resultCount: matches.count))
        selection.update(Array(page.visible(in: matches)), reset: true)
        XCTAssertEqual(selection.id, "thread-12")

        matches.removeLast()
        page.refresh(resultCount: matches.count, selectedIndex: nil, reset: false)
        let visible = Array(page.visible(in: matches))
        selection.update(visible, reset: false)
        XCTAssertEqual(page.index, 0)
        XCTAssertNil(selection.id)
        selection.move(1, through: visible)
        XCTAssertEqual(selection.id, "thread-0")

        page.refresh(resultCount: 0, selectedIndex: nil, reset: false)
        XCTAssertEqual(page.index, 0)
        XCTAssertTrue(page.visible(in: [String]()).isEmpty)
    }

    func testPageWithOnlyDisabledRowsLeavesSelectionEmpty() {
        let matches = (0..<14).map { "thread-\($0)" }
        let disabled = Set(["thread-12", "thread-13"])
        var page = CommandPalettePage()
        var selection = CommandPaletteSelection()
        selection.update(Array(page.visible(in: matches)), reset: true)
        XCTAssertTrue(page.move(1, resultCount: matches.count))
        let enabled = page.visible(in: matches).filter { !disabled.contains($0) }
        selection.update(enabled, reset: true)
        selection.move(1, through: enabled)
        XCTAssertNil(selection.id)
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
    func testVisiblePaletteRestoresComposerFocusOnEscapeAndToggle() async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_COMMAND_PALETTE"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        let manager = WindowManager.shared
        let model = manager.model
        if !model.isLibraryLoaded { _ = await model.loadLocalLibrary() }
        let workspace = try TemporaryTestWorkspace()
        let oldSelection = model.selectedThreadID
        let oldProject = model.settings.lastProjectID
        let project = model.addProject(at: workspace.directory)
        let thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        model.navigateToWorkspaceThread(thread.id, in: project.id)

        NSApp.setActivationPolicy(.regular)
        let window = manager.makeBenchmarkWindow()
        manager.presentBenchmarkWindow(window)
        defer {
            model.isCommandPalettePresented = false
            window.orderOut(nil)
            model.removeProject(project)
            model.selectedThreadID = oldSelection
            model.settings.lastProjectID = oldProject
            workspace.cleanUp()
        }

        let clock = ContinuousClock()
        let keyDeadline = clock.now + .seconds(2)
        repeat {
            NSApp.activate()
            window.makeKey()
            try await Task.sleep(for: .milliseconds(40))
        } while !window.isKeyWindow && clock.now < keyDeadline
        try XCTSkipUnless(window.isKeyWindow, "AppKit did not give the isolated test host the key window.")

        let composerDeadline = clock.now + .seconds(2)
        while !(window.firstResponder is ComposerNSTextView) && clock.now < composerDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let composer = try XCTUnwrap(window.firstResponder as? ComposerNSTextView,
            "Composer did not become first responder: \(String(describing: window.firstResponder))")

        model.isCommandPalettePresented = true
        let paletteDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < paletteDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(window.firstResponder === composer)

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        window.sendEvent(escape)
        let restoreDeadline = clock.now + .seconds(1)
        while (model.isCommandPalettePresented || window.firstResponder !== composer) && clock.now < restoreDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isCommandPalettePresented)
        XCTAssertTrue(window.firstResponder === composer,
            "Escape should restore focus to composer, got \(String(describing: window.firstResponder))")

        // Let SwiftUI complete the overlay unmount before reopening the palette.
        try await Task.sleep(for: .milliseconds(80))
        model.isCommandPalettePresented = true
        let reopenDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < reopenDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(window.firstResponder === composer)

        // Simulate Command-K toggling the palette off without calling CommandPalette.close().
        model.isCommandPalettePresented.toggle()
        let toggleDeadline = clock.now + .seconds(1)
        while (model.isCommandPalettePresented || window.firstResponder !== composer) && clock.now < toggleDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isCommandPalettePresented)
        XCTAssertTrue(window.firstResponder === composer,
            "Toggle off should restore focus to composer, got \(String(describing: window.firstResponder))")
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
        var existing = ChatThread(projectID: destination.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        existing.title = "Quasar oldest"
        model.insertThread(existing)
        for index in 1...12 {
            var thread = ChatThread(projectID: destination.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.title = "Quasar recent \(index)"
            thread.updatedAt = existing.updatedAt.addingTimeInterval(Double(index))
            model.insertThread(thread)
        }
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
        let keyDeadline = clock.now + .seconds(2)
        repeat {
            NSApp.activate()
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
        try send("\u{f72d}", keyCode: 121)
        try send("\u{f72c}", keyCode: 116)
        try send("\u{f72d}", keyCode: 121)
        let stale = try XCTUnwrap(model.threads.first { $0.projectID == destination.id && $0.title == "Quasar recent 2" })
        model.updateThread(stale.id) { $0.isArchived = true }
        try await Task.sleep(for: .milliseconds(120))
        try send("\r", keyCode: 36)
        XCTAssertTrue(model.isCommandPalettePresented)
        XCTAssertNil(model.selectedThreadID)

        try send("\u{f701}", keyCode: 125)
        try send("\u{f701}", keyCode: 125)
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

    @MainActor
    func testFocusRestorerCapturesTextAndFieldEditorsAndRestoresOrDiscards() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let composer = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let searchField = NSTextField(frame: NSRect(x: 0, y: 60, width: 200, height: 24))
        let paletteField = NSTextField(frame: NSRect(x: 0, y: 100, width: 200, height: 24))
        container.addSubview(composer)
        container.addSubview(searchField)
        container.addSubview(paletteField)
        window.contentView = container

        // Direct NSTextView (e.g. ComposerNSTextView) capture & restore.
        XCTAssertTrue(window.makeFirstResponder(composer))
        let restorer = CommandPaletteFocusRestorer()
        restorer.captureIfNeeded(from: window)
        XCTAssertTrue(restorer.target === composer)
        XCTAssertTrue(window.makeFirstResponder(paletteField))
        XCTAssertFalse(window.firstResponder === composer)
        // Re-capturing after palette takes focus must not overwrite the original target.
        restorer.captureIfNeeded(from: window)
        XCTAssertTrue(restorer.target === composer)
        restorer.restoreIfNeeded()
        XCTAssertTrue(window.firstResponder === composer)
        // Second restore is idempotent and does not override subsequent focus changes.
        XCTAssertTrue(window.makeFirstResponder(paletteField))
        restorer.restoreIfNeeded()
        XCTAssertFalse(window.firstResponder === composer)

        // Field editor normalization (e.g. SwiftUI TextField / NSTextField) & discard on navigation.
        XCTAssertTrue(window.makeFirstResponder(searchField))
        let fieldRestorer = CommandPaletteFocusRestorer()
        fieldRestorer.captureIfNeeded(from: window)
        XCTAssertTrue(fieldRestorer.target === searchField)
        XCTAssertTrue(window.makeFirstResponder(paletteField))
        fieldRestorer.restoreIfNeeded()
        let restoredEditor = window.firstResponder as? NSTextView
        XCTAssertTrue(restoredEditor?.delegate as AnyObject === searchField || window.firstResponder === searchField)

        let discarded = CommandPaletteFocusRestorer()
        discarded.captureIfNeeded(from: window)
        discarded.discard()
        XCTAssertTrue(window.makeFirstResponder(paletteField))
        discarded.restoreIfNeeded()
        let currentEditor = window.firstResponder as? NSTextView
        XCTAssertTrue(currentEditor?.delegate as AnyObject === paletteField || window.firstResponder === paletteField)
    }

    @MainActor
    func testFocusRestorerDeferReassertRecoversFromTeardownResetWithoutOverridingNewFocus() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let composer = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let otherField = NSTextField(frame: NSRect(x: 0, y: 60, width: 200, height: 24))
        container.addSubview(composer)
        container.addSubview(otherField)
        window.contentView = container

        // Simulate SwiftUI teardown clearing firstResponder back to the window right after onDisappear.
        XCTAssertTrue(window.makeFirstResponder(composer))
        let restorer = CommandPaletteFocusRestorer()
        restorer.captureIfNeeded(from: window)
        XCTAssertTrue(window.makeFirstResponder(otherField))
        restorer.restoreIfNeeded(deferReassert: true)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.firstResponder === window)
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(300)
        while window.firstResponder !== composer && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(window.firstResponder === composer)

        // If another control intentionally took focus during teardown, deferReassert must not steal it.
        let keepNewFocus = CommandPaletteFocusRestorer()
        keepNewFocus.captureIfNeeded(from: window)
        keepNewFocus.restoreIfNeeded(deferReassert: true)
        XCTAssertTrue(window.makeFirstResponder(otherField))
        try await Task.sleep(for: .milliseconds(30))
        let activeEditor = window.firstResponder as? NSTextView
        XCTAssertTrue(activeEditor?.delegate as AnyObject === otherField || window.firstResponder === otherField)
    }

    @MainActor
    func testFocusRestorerIgnoresDetachedOrHiddenTargets() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let hiddenTarget = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let removedTarget = ComposerNSTextView(frame: NSRect(x: 0, y: 50, width: 200, height: 40))
        let otherField = NSTextField(frame: NSRect(x: 0, y: 100, width: 200, height: 24))
        container.addSubview(hiddenTarget)
        container.addSubview(removedTarget)
        container.addSubview(otherField)
        window.contentView = container

        XCTAssertTrue(window.makeFirstResponder(hiddenTarget))
        let hiddenRestorer = CommandPaletteFocusRestorer()
        hiddenRestorer.captureIfNeeded(from: window)
        XCTAssertTrue(window.makeFirstResponder(otherField))
        hiddenTarget.isHidden = true
        hiddenRestorer.restoreIfNeeded()
        XCTAssertFalse(window.firstResponder === hiddenTarget)

        XCTAssertTrue(window.makeFirstResponder(removedTarget))
        let removedRestorer = CommandPaletteFocusRestorer()
        removedRestorer.captureIfNeeded(from: window)
        XCTAssertTrue(window.makeFirstResponder(otherField))
        removedTarget.removeFromSuperview()
        removedRestorer.restoreIfNeeded()
        XCTAssertFalse(window.firstResponder === removedTarget)
    }

    @MainActor
    func testVisiblePalettePreservesFocusAcrossConversationSearchToggle() async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_COMMAND_PALETTE"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        let manager = WindowManager.shared
        let model = manager.model
        if !model.isLibraryLoaded { _ = await model.loadLocalLibrary() }
        let workspace = try TemporaryTestWorkspace()
        let oldSelection = model.selectedThreadID
        let oldProject = model.settings.lastProjectID
        let project = model.addProject(at: workspace.directory)
        let thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        model.navigateToWorkspaceThread(thread.id, in: project.id)

        NSApp.setActivationPolicy(.regular)
        let window = manager.makeBenchmarkWindow()
        manager.presentBenchmarkWindow(window)
        defer {
            model.isCommandPalettePresented = false
            window.orderOut(nil)
            model.removeProject(project)
            model.selectedThreadID = oldSelection
            model.settings.lastProjectID = oldProject
            workspace.cleanUp()
        }

        let clock = ContinuousClock()
        let keyDeadline = clock.now + .seconds(2)
        repeat {
            NSApp.activate()
            window.makeKey()
            try await Task.sleep(for: .milliseconds(40))
        } while !window.isKeyWindow && clock.now < keyDeadline
        try XCTSkipUnless(window.isKeyWindow, "AppKit did not give the isolated test host the key window.")

        let composerDeadline = clock.now + .seconds(2)
        while !(window.firstResponder is ComposerNSTextView) && clock.now < composerDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        let composer = try XCTUnwrap(window.firstResponder as? ComposerNSTextView)

        model.isCommandPalettePresented = true
        let paletteDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < paletteDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)

        func pressButton(titled title: String, in root: NSObject) -> Bool {
            if let button = root as? NSButton, button.title == title {
                button.performClick(nil)
                return true
            }
            let titleSel = NSSelectorFromString("accessibilityTitle")
            let labelSel = NSSelectorFromString("accessibilityLabel")
            let roleSel = NSSelectorFromString("accessibilityRole")
            let pressSel = NSSelectorFromString("accessibilityPerformPress")
            let childrenSel = NSSelectorFromString("accessibilityChildren")
            let role = root.responds(to: roleSel) ? (root.perform(roleSel)?.takeUnretainedValue() as? NSAccessibility.Role) : nil
            let axTitle = root.responds(to: titleSel) ? (root.perform(titleSel)?.takeUnretainedValue() as? String) : nil
            let axLabel = root.responds(to: labelSel) ? (root.perform(labelSel)?.takeUnretainedValue() as? String) : nil
            if role == .button, (axTitle == title || axLabel == title), root.responds(to: pressSel) {
                _ = root.perform(pressSel)
                return true
            }
            if root.responds(to: childrenSel),
               let children = root.perform(childrenSel)?.takeUnretainedValue() as? [NSObject] {
                for child in children where pressButton(titled: title, in: child) {
                    return true
                }
            }
            if let view = root as? NSView {
                for subview in view.subviews where pressButton(titled: title, in: subview) {
                    return true
                }
            }
            return false
        }

        // Toggle CommandPalette -> ConversationSearchView -> CommandPalette -> ConversationSearchView -> Escape.
        let contentView = try XCTUnwrap(window.contentView)
        XCTAssertTrue(pressButton(titled: "Search Content", in: contentView))
        let searchFocusDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < searchFocusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)

        XCTAssertTrue(pressButton(titled: "Commands", in: contentView))
        let commandsFocusDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < commandsFocusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)

        XCTAssertTrue(pressButton(titled: "Search Content", in: contentView))
        let secondSearchFocusDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView && !(window.firstResponder is ComposerNSTextView)) && clock.now < secondSearchFocusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        window.sendEvent(escape)
        let restoreDeadline = clock.now + .seconds(1)
        while (model.isCommandPalettePresented || window.firstResponder !== composer) && clock.now < restoreDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertFalse(model.isCommandPalettePresented)
        XCTAssertTrue(window.firstResponder === composer)
    }
}
