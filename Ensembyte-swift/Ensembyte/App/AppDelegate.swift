/**
 * [INPUT]: Uses AppKit application events, the window model, editor recovery, and MCP tool approval requests.
 * [OUTPUT]: Coordinates launch, account continuation after wake, recovery flush before quit, notifications, and secure MCP confirmation.
 * [POS]: Connects operating-system events and approval presentation to the app.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
/**
 * [INPUT]: Uses AppKit lifecycle events, the window manager, and app services.
 * [OUTPUT]: Starts and stops interactive window, notification, and background services.
 * [POS]: Keeps lifecycle side effects out of the isolated XCTest app host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !EnsembyteApp.isUnitTestHost else { return }
        // Nothing the app fetches is worth keeping on disk (API calls, the MCP proxy's
        // streams, link titles), and the shared cache wrote a SQLite commit for every
        // response: a third of the app's disk writes while a team ran. Memory only.
        URLCache.shared = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0)
        UNUserNotificationCenter.current().delegate = self
        let windows = WindowManager.shared
        model = windows.model
        if WebsiteCaptures.isEnabled {
            Task { await WebsiteCaptures.run(model: windows.model) }
            return
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(reconcileContinuationsAfterWake(_:)),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        MCPProxy.shared.setToolConfirmation { server, tool, preview in
            await Self.confirmMCPTool(server: server, tool: tool, preview: preview)
        }
        windows.showMain()
        windows.model.openThreadOnLaunch()
        windows.model.requestNotificationPermission()
        if !windows.model.settings.hasSeenTour {
            Task { @MainActor in try? await Task.sleep(for: .milliseconds(700)); Tour.present(model: windows.model) }
        }
        Task { await windows.model.bootstrap() }
        UpdateChecker.shared.startBackgroundChecks()
        // The relaunch after an install: the update story finishes on About, where it began.
        if AppUpdater.shared.consumeRelaunchMarker() {
            UpdateInstallProgress.shared.armCelebration()
            windows.showSettings(page: .about)
        }
    }

    @objc private func reconcileContinuationsAfterWake(_ notification: Notification) {
        guard let model, model.isLibraryLoaded else { return }
        Task { await model.autoContinue.reconcile(model.threads.map(\.id), afterWake: true) }
    }

    private static func confirmMCPTool(server: String, tool: String, preview: String?) async -> Bool {
        guard !Task.isCancelled, let window = NSApp.keyWindow, window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Allow this MCP tool?"
        alert.informativeText = ["\(server) · \(tool)", preview].compactMap { $0 }.joined(separator: "\n\n")
        alert.addButton(withTitle: "Allow Once").keyEquivalent = ""
        alert.addButton(withTitle: "Decline").keyEquivalent = "\r"
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !EnsembyteApp.isUnitTestHost else { return false }
        if !flag { WindowManager.shared.showMain() }
        return true
    }

    /// A quit while the team's work is going out waits for it: the merge is a minute or
    /// two of git and one model call, and losing it half-way leaves the work unmerged
    /// until the user's next message. Capped, so a stuck merge never holds the quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, model.isAnyHydraMergeRunning || model.ideEditor.hasPendingRecovery else {
            return .terminateNow
        }
        Task { @MainActor in
            let deadline = Date.now.addingTimeInterval(4 * 60)
            while model.isAnyHydraMergeRunning, Date.now < deadline {
                try? await Task.sleep(for: .milliseconds(250))
            }
            await model.ideEditor.flushRecovery()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !EnsembyteApp.isUnitTestHost else { return }
        model?.saveBeforeQuit()
        TokenLedger.shared.flushLiveSpend()
        // The MCP servers the hub started go with the app.
        MCPProxy.shared.stop()
        MCPHub.terminateAll()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let userInfo = response.notification.request.content.userInfo
        let identifier = userInfo["threadID"] as? String
        let isUpdate = userInfo["update"] != nil
        await MainActor.run {
            if !isUpdate { WindowManager.shared.showMain() }
            if let identifier, let threadID = UUID(uuidString: identifier) {
                WindowManager.shared.hideSettings()
                self.model?.selectedThreadID = threadID
            }
            NSApp.activate()
            if isUpdate { WindowManager.shared.showSettings(page: .about) }
        }
    }
}
