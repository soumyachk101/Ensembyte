/**
 * [INPUT]: Uses SwiftTerm for bounded PTY views and WorkspaceDirectory for reconnect authorization.
 * [OUTPUT]: Provides shared in-memory terminal sessions, explicit script launches, and fresh-shell reconnect.
 * [POS]: Owns terminal process lifetimes for the chat drawer and IDE.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftTerm

/// A shell running in a pseudo terminal, kept alive while its thread is open.
@MainActor
@Observable
final class TerminalSession: Identifiable {
    typealias Launcher = @MainActor (TerminalSession, String?) -> Bool

    static let scrollbackLineLimit = 500

    let id = UUID()
    let threadID: UUID
    let directory: String
    var title: String
    private(set) var isRunning = true

    @ObservationIgnored let view: LocalProcessTerminalView
    @ObservationIgnored private let workspace: WorkspaceDirectory?
    @ObservationIgnored private var bridge: TerminalBridge?

    fileprivate init(threadID: UUID, directory: String, title: String, workspace: WorkspaceDirectory? = nil) {
        self.threadID = threadID
        self.directory = directory
        self.title = title
        self.workspace = workspace ?? (try? WorkspaceDirectory(selectedRoot: directory))
        view = LocalProcessTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 240),
            font: TerminalFont.preferred(),
            options: TerminalOptions(scrollback: Self.scrollbackLineLimit)
        )
        view.optionAsMetaKey = true
        let bridge = TerminalBridge(session: self)
        self.bridge = bridge
        view.processDelegate = bridge
    }

    fileprivate func start(command: String?, launch: Launcher) {
        guard let workspace, (try? workspace.withDirectory([]) { _ in true }) == true else {
            isRunning = false
            return
        }
        if !launch(self, command) { isRunning = false }
    }

    fileprivate static func startShell(_ session: TerminalSession, command: String?) -> Bool {
        let directory = session.directory
        let shell = LoginEnvironment.userShell()
        var environment = LoginEnvironment.current
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment["TERM_PROGRAM"] = "Ensembyte"
        environment["ENSEMBYTE_PROJECT_ROOT"] = directory
        environment["SWARM_CODE_PROJECT_ROOT"] = directory
        let pairs = environment.map { "\($0.key)=\($0.value)" }
        let shellName = "-" + (shell as NSString).lastPathComponent
        var arguments: [String] = []
        if let command {
            arguments = ["-l", "-i", "-c", "\(command); exec \(shell) -l"]
        }
        session.view.startProcess(
            executable: shell, args: arguments, environment: pairs, execName: shellName,
            currentDirectory: session.workspace?.path
        )
        return session.view.process.running
    }

    fileprivate func reconnectWorkspace(for authorizedDirectory: String?) -> WorkspaceDirectory? {
        guard let authorizedDirectory, authorizedDirectory == directory, let workspace,
              let authorizedWorkspace = try? WorkspaceDirectory(selectedRoot: authorizedDirectory),
              authorizedWorkspace.path == workspace.path,
              (try? workspace.withDirectory([]) { _ in true }) == true else { return nil }
        return workspace
    }

    /// The appearance last applied: setting the colours again clears SwiftTerm's attribute
    /// caches and redraws the whole screen, so the host applies them only on a change.
    private var appliedDark: Bool?

    func applyAppearance(isDark: Bool) {
        guard appliedDark != isDark else { return }
        appliedDark = isDark
        view.nativeBackgroundColor = isDark ? NSColor(white: 0.08, alpha: 1) : NSColor(white: 0.985, alpha: 1)
        view.nativeForegroundColor = isDark ? NSColor(white: 0.9, alpha: 1) : NSColor(white: 0.12, alpha: 1)
        // The caret and the selection follow the theme's accent, like every other
        // insertion point in the app.
        let accent = Chrome.accentNSColor
        view.caretColor = accent
        view.selectedTextBackgroundColor = accent.withAlphaComponent(0.3)
    }

    func terminate() {
        guard isRunning else { return }
        isRunning = false
        view.terminate()
    }

    /// Whether the shell owns the foreground of its terminal: true at the prompt, false while
    /// a job it started (vim, claude, less) has the terminal. Read from the kernel's view of
    /// the shell, since the pty's master side answers no `tcgetpgrp` to a process it is not
    /// the controlling terminal of.
    nonisolated static func foregroundJobIsTheShell(_ shell: pid_t) -> Bool {
        guard shell > 0 else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, shell]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return info.kp_eproc.e_tpgid == info.kp_eproc.e_pgid
    }

    fileprivate func processEnded() {
        isRunning = false
    }
}

/// Receives SwiftTerm callbacks, which arrive on the main thread.
@MainActor
private final class TerminalBridge: NSObject, LocalProcessTerminalViewDelegate {
    weak var session: TerminalSession?

    init(session: TerminalSession) {
        self.session = session
    }

    nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard Thread.isMainThread else {
            Task { @MainActor [weak self] in self?.session?.processEnded() }
            return
        }
        MainActor.assumeIsolated {
            session?.processEnded()
        }
    }
}

@MainActor
@Observable
final class TerminalStore {
    private(set) var sessions: [UUID: [TerminalSession]] = [:]
    var selection: [UUID: UUID] = [:]
    @ObservationIgnored private let launch: TerminalSession.Launcher

    init(launch: @escaping TerminalSession.Launcher = TerminalSession.startShell) {
        self.launch = launch
    }

    func sessions(for threadID: UUID) -> [TerminalSession] {
        sessions[threadID] ?? []
    }

    func selected(for threadID: UUID) -> TerminalSession? {
        let list = sessions(for: threadID)
        return list.first { $0.id == selection[threadID] } ?? list.last
    }

    @discardableResult
    func open(threadID: UUID, directory: String, title: String? = nil, command: String? = nil) -> TerminalSession {
        let number = sessions(for: threadID).count + 1
        let session = TerminalSession(threadID: threadID, directory: directory, title: title ?? "Terminal \(number)")
        sessions[threadID, default: []].append(session)
        selection[threadID] = session.id
        session.start(command: command, launch: launch)
        return session
    }

    func run(_ script: ProjectScript, threadID: UUID, directory: String) {
        open(threadID: threadID, directory: directory, title: script.name, command: script.command)
    }

    func ensureTerminal(threadID: UUID, directory: String) {
        if sessions(for: threadID).isEmpty {
            open(threadID: threadID, directory: directory)
        }
    }

    @discardableResult
    func reconnect(sessionID: UUID, threadID: UUID, authorizedDirectory: String?) -> TerminalSession? {
        let list = sessions(for: threadID)
        guard let index = list.firstIndex(where: { $0.id == sessionID }) else { return nil }
        let session = list[index]
        guard !session.isRunning,
              let workspace = session.reconnectWorkspace(for: authorizedDirectory) else { return nil }

        let fresh = TerminalSession(
            threadID: threadID, directory: session.directory, title: session.title, workspace: workspace
        )
        sessions[threadID]?[index] = fresh
        selection[threadID] = fresh.id
        fresh.start(command: nil, launch: launch)
        return fresh
    }

    func close(_ session: TerminalSession) {
        guard let index = sessions[session.threadID]?.firstIndex(where: { $0.id == session.id }) else { return }
        session.terminate()
        sessions[session.threadID]?.remove(at: index)
        if selection[session.threadID] == session.id {
            selection[session.threadID] = sessions[session.threadID]?.last?.id
        }
    }

    func closeAll(for threadID: UUID) {
        for session in sessions(for: threadID) { session.terminate() }
        sessions[threadID] = nil
        selection[threadID] = nil
    }

    func terminateAll() {
        for list in sessions.values {
            for session in list { session.terminate() }
        }
    }
}
