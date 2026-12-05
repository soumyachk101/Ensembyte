/**
 * [INPUT]: Uses AppKit lifecycle events, the window model, editor recovery, MCP approval requests, and isolated Debug benchmark requests.
 * [OUTPUT]: Coordinates app lifecycle events and Debug host fixtures, with process RSS samples and Mach failure codes.
 * [POS]: Connects operating-system events to interactive services and isolates the XCTest host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Darwin
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    var model: AppModel?
    var onWakeReconcile: (([UUID], Bool) -> Void)?
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if EnsembyteApp.isUnitTestHost {
            #if DEBUG
            if HydraProcessRestartFixture.runIfRequested() { return }
            if ProcessInfo.processInfo.environment[InteractiveBenchmarkProfile.environmentKey] != nil {
                Task { await InteractivePerformanceFixture.run() }
                return
            }
            if let request = ProcessInfo.processInfo.environment[PersistenceRestartBenchmark.environmentKey] {
                Task { await PersistenceRestartBenchmark.run(request) }
                return
            }
            Self.recordBenchmarkHostIfRequested()
            #endif
            return
        }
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
        wakeObserver = observeWakeNotifications(in: NSWorkspace.shared.notificationCenter)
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

    #if DEBUG
    struct BenchmarkHostSample: Codable {
        let readyUptime: Double
        let idleCPUPercent: Double
        let idleResidentBytes: UInt64
    }

    struct BenchmarkResidentMemoryError: Error {
        let code: kern_return_t
    }

    private static func recordBenchmarkHostIfRequested() {
        guard ProcessInfo.processInfo.environment["ENSEMBYTE_NATIVE_BENCHMARK_CHILD"] == "1" else { return }
        let ready = ProcessInfo.processInfo.systemUptime
        Task {
            do {
                // Let the startup run loop settle before sampling the process at idle.
                try await Task.sleep(for: .milliseconds(250))
                let sample = try await sampleBenchmarkIdle(readyUptime: ready)
                try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(sample))
                exit(EXIT_SUCCESS)
            } catch {
                exit(EXIT_FAILURE)
            }
        }
    }

    static func sampleBenchmarkIdle(readyUptime: Double) async throws -> BenchmarkHostSample {
        let startedAt = ProcessInfo.processInfo.systemUptime
        let cpuStart = try cpuSeconds()
        try await Task.sleep(for: .seconds(1))
        let cpu = try cpuSeconds() - cpuStart
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        return BenchmarkHostSample(readyUptime: readyUptime, idleCPUPercent: cpu / elapsed * 100,
                                   idleResidentBytes: try benchmarkResidentBytes())
    }

    private static func cpuSeconds() throws -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.fileReadUnknown) }
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
    }

    static func benchmarkResidentBytes() throws -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw BenchmarkResidentMemoryError(code: result) }
        return info.resident_size
    }
    #endif

    @discardableResult
    func observeWakeNotifications(in center: NotificationCenter = NSWorkspace.shared.notificationCenter) -> NSObjectProtocol {
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileContinuationsAfterWake()
            }
        }
    }

    private func reconcileContinuationsAfterWake() {
        guard let model, model.isLibraryLoaded else { return }
        let threadIDs = model.threads.map(\.id)
        if let onWakeReconcile {
            onWakeReconcile(threadIDs, true)
            return
        }
        Task { await model.autoContinue.reconcile(threadIDs, afterWake: true) }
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
        StdioProcess.terminateRunningImmediately()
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
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let userInfo = response.notification.request.content.userInfo
        let threadID = (userInfo["threadID"] as? String).flatMap(UUID.init(uuidString:))
        let isUpdate = userInfo["update"] != nil
        await MainActor.run {
            if isUpdate {
                WindowManager.shared.showSettings(page: .about)
            } else {
                WindowManager.shared.showMain()
                if let threadID {
                    (model ?? WindowManager.shared.model).navigateFromThreadNotification(threadID)
                }
            }
            NSApp.activate()
        }
    }
}
