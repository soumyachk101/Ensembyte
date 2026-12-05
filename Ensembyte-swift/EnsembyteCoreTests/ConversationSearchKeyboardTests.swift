/**
 * [INPUT]: Uses synthetic conversation search counts, page flags, and the isolated command palette host.
 * [OUTPUT]: Checks bounded selection movement, keyboard page transitions, and safe empty-list boundaries.
 * [POS]: Verifies keyboard navigation parity between ConversationSearchView and CommandPalette.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI
import XCTest
@testable import Ensembyte

final class ConversationSearchKeyboardTests: XCTestCase {
    func testSelectionMovesAndClampsWithoutOverrunningBounds() {
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(0, step: -1, count: 0), 0)
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(0, step: 1, count: 0), 0)
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(0, step: 1, count: 5), 1)
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(4, step: 1, count: 5), 4)
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(4, step: -1, count: 5), 3)
        XCTAssertEqual(ConversationSearchNavigation.moveSelection(0, step: -1, count: 5), 0)
    }

    func testPageNavigationRespectsLowerAndUpperAvailability() {
        XCTAssertNil(ConversationSearchNavigation.nextPage(from: 0, delta: -1, hasNextPage: true))
        XCTAssertNil(ConversationSearchNavigation.nextPage(from: 0, delta: 1, hasNextPage: false))
        XCTAssertNil(ConversationSearchNavigation.nextPage(from: 1, delta: 0, hasNextPage: true))
        XCTAssertEqual(ConversationSearchNavigation.nextPage(from: 0, delta: 1, hasNextPage: true), 1)
        XCTAssertEqual(ConversationSearchNavigation.nextPage(from: 2, delta: -1, hasNextPage: false), 1)
    }

    @MainActor
    func testVisibleConversationSearchHandlesEscape() async throws {
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && ProcessInfo.processInfo.environment["ENSEMBYTE_VISIBLE_COMMAND_PALETTE"] == "1",
            "Run only in the opt-in isolated visible test host."
        )
        let manager = WindowManager.shared
        let model = manager.model
        var query = ""
        var closed = false
        NSApp.setActivationPolicy(.regular)
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 620, height: 480),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        let host = NSHostingView(rootView: ConversationSearchView(
            query: Binding(get: { query }, set: { query = $0 }),
            showCommands: {},
            close: { closed = true }
        ).environment(model))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let clock = ContinuousClock()
        let keyDeadline = clock.now + .seconds(1)
        while !window.isKeyWindow && clock.now < keyDeadline {
            window.makeKey()
            try await Task.sleep(for: .milliseconds(40))
        }
        try XCTSkipUnless(window.isKeyWindow, "AppKit did not give the isolated test host the key window.")

        let focusDeadline = clock.now + .seconds(1)
        while !(window.firstResponder is NSTextView) && clock.now < focusDeadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(window.firstResponder is NSTextView)

        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        ))
        window.sendEvent(escape)
        let deadline = clock.now + .seconds(1)
        while !closed && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(closed)
    }
}
