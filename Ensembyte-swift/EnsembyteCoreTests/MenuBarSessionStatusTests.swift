/**
 * [INPUT]: AppSettings with disposable defaults and MenuBarSessionStatus session flags.
 * [OUTPUT]: Tests of the opt-in preference and aggregate status.
 * [POS]: Exercises menu-bar policy without opening a status panel or starting a session.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import XCTest
@testable import Ensembyte

final class MenuBarSessionStatusTests: XCTestCase {
    @MainActor
    func testSettingDefaultsToOff() throws {
        try withSettingsSuite { _, defaults in
            XCTAssertFalse(AppSettings(defaults: defaults).showsMenuBarSessionStatus)
        }
    }

    @MainActor
    func testSettingPersistsWhenEnabledAndDisabled() throws {
        try withSettingsSuite { suiteName, defaults in
            let settings = AppSettings(defaults: defaults)
            settings.showsMenuBarSessionStatus = true

            let reopened = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
            XCTAssertTrue(reopened.showsMenuBarSessionStatus)

            reopened.showsMenuBarSessionStatus = false
            XCTAssertFalse(AppSettings(defaults: defaults).showsMenuBarSessionStatus)
        }
    }

    func testIdleWithNoActiveSessionsOrApprovals() {
        let idleCases: [[(isActive: Bool, needsApproval: Bool)]] = [[], [(false, false)]]
        for sessions in idleCases {
            let status = MenuBarSessionStatus(sessions: sessions)
            XCTAssertEqual(status.state, .idle)
            XCTAssertEqual(status.activeSessions, 0)
            XCTAssertEqual(status.sessionsNeedingApproval, 0)
        }
    }

    func testActiveCountsOnlyRunningSessions() {
        let status = MenuBarSessionStatus(sessions: [(true, false), (false, false), (true, false)])

        XCTAssertEqual(status.state, .active)
        XCTAssertEqual(status.activeSessions, 2)
        XCTAssertEqual(status.sessionsNeedingApproval, 0)
    }

    func testApprovalTakesPrecedenceAndCountsIndependentlyOfActivity() {
        let status = MenuBarSessionStatus(sessions: [(true, true), (true, false), (false, true)])

        XCTAssertEqual(status.state, .approvalNeeded)
        XCTAssertEqual(status.activeSessions, 2)
        XCTAssertEqual(status.sessionsNeedingApproval, 2)
    }

    func testVoiceOverLabelReflectsSessionStateAndUnavailableFallback() {
        XCTAssertEqual(
            MenuBarSessionStatus.accessibilityLabel(for: MenuBarSessionStatus(sessions: [])),
            "Ensembyte session status: Idle"
        )
        XCTAssertEqual(
            MenuBarSessionStatus.accessibilityLabel(for: MenuBarSessionStatus(sessions: [(true, false), (true, false)])),
            "Ensembyte session status: Active, 2 active"
        )
        XCTAssertEqual(
            MenuBarSessionStatus.accessibilityLabel(for: MenuBarSessionStatus(sessions: [(true, true)])),
            "Ensembyte session status: Approval needed, 1 awaiting approval"
        )
        XCTAssertEqual(
            MenuBarSessionStatus.accessibilityLabel(for: nil),
            "Ensembyte session status: Unavailable"
        )
    }

    @MainActor
    func testOpenEnsembyteDismissesSettingsBeforeShowingMainWindow() {
        SettingsNavigation.shared.present(page: .general)
        defer { SettingsNavigation.shared.dismiss() }
        XCTAssertTrue(SettingsNavigation.shared.isPresented)

        var events: [String] = []
        MenuBarSessionStatusPanel.openEnsembyte(
            hideSettings: {
                events.append("hideSettings")
                SettingsNavigation.shared.dismiss()
            },
            showMain: {
                events.append("showMain")
            }
        )

        XCTAssertEqual(events, ["hideSettings", "showMain"])
        XCTAssertFalse(SettingsNavigation.shared.isPresented)
    }

    @MainActor
    private func withSettingsSuite(_ body: (String, UserDefaults) throws -> Void) throws {
        let suiteName = "Ensembyte.MenuBarSessionStatusTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let previousTheme = ThemeManager.current
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            ThemeManager.current = previousTheme
        }
        try body(suiteName, defaults)
    }
}
