/**
 * [INPUT]: Uses AppDelegate, SwiftUI scenes, and the application runtime.
 * [OUTPUT]: Starts the interactive app, optional aggregate session status, or an isolated Debug host.
 * [POS]: Owns the app scenes. The test host skips persistent state and background services.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

@main
struct EnsembyteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    nonisolated static var isUnitTestHost: Bool {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return environment["ENSEMBYTE_UNIT_TEST_HOST"] == "1"
            || environment[InteractiveBenchmarkProfile.environmentKey] != nil
        #else
        false
        #endif
    }

    init() {
        // Permanently disallow interactive Keychain UI prompts across the entire app process.
        SecKeychainSetUserInteractionAllowed(false)
        // Before anything posts a notification: a framework observer that raises while one is posted
        // (the popover window ordering on macOS 27) then costs a log line, not the app.
        DCInstallNotificationGuard()
        // Provider processes can exit while we write to them; report EPIPE instead of crashing.
        signal(SIGPIPE, SIG_IGN)
        guard !Self.isUnitTestHost else { return }
        // Before anything reads settings or the library.
        WebsiteCaptures.prepare()
        LegacyMigration.run()
        // A frozen main thread gets its stacks written to ~/Library/Logs/Ensembyte.
        HangWatchdog.start()
        SwitchLatency.start()
    }

    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                if !Self.isUnitTestHost {
                    AppCommands(model: WindowManager.shared.model)
                }
            }

        MenuBarExtra(isInserted: menuBarStatusPreference) {
            MenuBarSessionStatusPanel(model: WindowManager.shared.model)
        } label: {
            Label("Ensembyte session status", systemImage: "waveform")
                .accessibilityLabel(menuBarAccessibilityLabel)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarAccessibilityLabel: String {
        let model = WindowManager.shared.model
        guard model.isLibraryLoaded else { return MenuBarSessionStatus.accessibilityLabel(for: nil) }
        let status = MenuBarSessionStatus(sessions: model.liveRuntimes.map {
            (isActive: $0.isRunning, needsApproval: !$0.approvals.isEmpty)
        })
        return MenuBarSessionStatus.accessibilityLabel(for: status)
    }

    private var menuBarStatusPreference: Binding<Bool> {
        guard !Self.isUnitTestHost, !CaptureRun.isEnabled,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return .constant(false) }
        @Bindable var settings = WindowManager.shared.model.settings
        return $settings.showsMenuBarSessionStatus
    }
}

struct MenuBarSessionStatus {
    enum State: Equatable {
        case idle
        case active
        case approvalNeeded

        var title: LocalizedStringKey {
            switch self {
            case .idle: "Idle"
            case .active: "Active"
            case .approvalNeeded: "Approval needed"
            }
        }
    }

    let activeSessions: Int
    let sessionsNeedingApproval: Int

    var state: State {
        if sessionsNeedingApproval > 0 { return .approvalNeeded }
        return activeSessions > 0 ? .active : .idle
    }

    init(sessions: [(isActive: Bool, needsApproval: Bool)]) {
        var active = 0
        var awaitingApproval = 0
        for session in sessions {
            if session.isActive { active += 1 }
            if session.needsApproval { awaitingApproval += 1 }
        }
        activeSessions = active
        sessionsNeedingApproval = awaitingApproval
    }

    nonisolated static func accessibilityLabel(for status: MenuBarSessionStatus?) -> String {
        guard let status else { return "Ensembyte session status: Unavailable" }
        switch status.state {
        case .idle:
            return "Ensembyte session status: Idle"
        case .active:
            return "Ensembyte session status: Active, \(status.activeSessions) active"
        case .approvalNeeded:
            return "Ensembyte session status: Approval needed, \(status.sessionsNeedingApproval) awaiting approval"
        }
    }
}

struct MenuBarSessionStatusPanel: View {
    let model: AppModel

    static func openEnsembyte(hideSettings: () -> Void, showMain: () -> Void) {
        hideSettings()
        showMain()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Runtime membership changes outside Observation, so sample the registry while the panel is open.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if model.isLibraryLoaded {
                    let status = MenuBarSessionStatus(sessions: model.liveRuntimes.map {
                        (isActive: $0.isRunning, needsApproval: !$0.approvals.isEmpty)
                    })
                    VStack(alignment: .leading, spacing: 6) {
                        Text(status.state.title).font(.headline)
                        LabeledContent("Active sessions", value: status.activeSessions.formatted())
                        LabeledContent("Sessions awaiting approval", value: status.sessionsNeedingApproval.formatted())
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(MenuBarSessionStatus.accessibilityLabel(for: status))
                } else {
                    Text("Session status unavailable").font(.headline)
                        .accessibilityLabel(MenuBarSessionStatus.accessibilityLabel(for: nil))
                }
            }

            Divider()
            Button("Open Ensembyte") {
                Self.openEnsembyte(
                    hideSettings: { WindowManager.shared.hideSettings() },
                    showMain: { WindowManager.shared.showMain() }
                )
            }
        }
        .padding(12)
        .frame(minWidth: 240)
    }
}
