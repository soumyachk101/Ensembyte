/**
 * [INPUT]: Uses the marked Hydra restart profile, the library, the thread document, and editor recovery.
 * [OUTPUT]: Seeds and verifies local app recovery in two isolated Debug processes.
 * [POS]: Adds conversation, provider identity, and editor evidence to the Hydra restart timer.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Darwin
import Foundation

@MainActor
enum ApplicationRestartBenchmarkFixture {
    struct Ready: Codable, Equatable, Sendable {
        let messages: Int
        let pendingApprovals: Int
        let providerProcessRetired: Bool
        let dirtyEditorRestored: Bool
    }

    private static let draft = "Unsent editor buffer from the fixture."
    private static let approvalID = "fixture-pending-approval"
    private static let sessionID = "fixture-interrupted-session"

    static func validateStorage(in root: URL) throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false).resolvingSymlinksInPath()
        guard EnsembyteApp.isUnitTestHost, !CaptureRun.isEnabled, support.path.hasPrefix(root.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard Storage.root.resolvingSymlinksInPath().path.hasPrefix(support.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    static func prepare(root: URL, worktree: URL, projectID: UUID, leadID: UUID, messages: Int) async throws {
        var project = Project(name: "Synthetic interrupted project", path: worktree.path)
        project.id = projectID
        var thread = ChatThread(projectID: projectID, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.id = leadID
        thread.title = "Synthetic interrupted conversation"
        thread.lastStatus = .running
        thread.providerSessionID = sessionID
        thread.providerAccountID = UUID()
        thread.providerAccountPrincipal = ProviderAccountPrincipal(provider: .codex, subject: "synthetic-principal")
        var library = Library()
        library.projects = [project]
        library.threads = [thread]
        try LibraryStore(root: Storage.root).save(library)

        var turn = TurnRecord(index: 0)
        turn.providerTurnID = "synthetic-interrupted-turn"
        var metadata = proc_bsdinfo()
        let bytes = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &metadata, bytes) == bytes else {
            throw CocoaError(.fileReadUnknown)
        }
        turn.providerInterruption = ProviderInterruption(
            session: .init(thread: thread, directory: worktree.path),
            process: .init(pid: getpid(), seconds: metadata.pbi_start_tvsec, microseconds: metadata.pbi_start_tvusec),
            approvals: [.init(id: approvalID, kind: .tool)]
        )
        var document = ThreadDocument(threadID: leadID)
        document.turns = [turn]
        document.items = InteractivePerformanceFixture.messages(count: messages, thread: 0)
        try JSONEncoder.storage.encode(document).write(to: Storage.threadURL(leadID), options: .withoutOverwriting)

        let file = worktree.appending(path: "tracked.txt").path
        let editor = IDEEditorStore(stateDirectory: root.appending(path: "editor"))
        await editor.open(file, workspace: worktree.path)
        editor.updateText(draft, at: file, workspace: worktree.path)
        await editor.flushRecovery()
        guard editor.isDirty(file, workspace: worktree.path), editor.recoveryError == nil else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    static func recover(using app: AppModel, root: URL, leadID: UUID, messages: Int) async throws -> Ready {
        let worktree = root.appending(path: "owned-worktree")
        let file = worktree.appending(path: "tracked.txt").path
        let runtime = app.runtime(for: leadID)
        let editor = IDEEditorStore(stateDirectory: root.appending(path: "editor"))
        async let history: Void = runtime.ensureLoaded()
        async let drafts: Void = editor.loadState()
        _ = await (history, drafts)
        await app.autoContinue.reconcile([leadID])

        guard let turn = runtime.turns.last, turn.status == .interrupted,
              runtime.interruptedProviderTurnID == turn.id else {
            throw CheckFailed("Interrupted turn did not load.")
        }
        guard let process = turn.providerInterruption?.process,
              turn.providerInterruption?.session?.sessionID == sessionID else {
            throw CheckFailed("Saved provider identity did not load.")
        }
        guard runtime.recoveredProviderApprovals(for: turn.id).map(\.id) == [approvalID],
              runtime.approvals.isEmpty else {
            throw CheckFailed("Saved approval did not stay inspectable.")
        }
        let observedMessages = runtime.entries.filter { $0.id.hasPrefix("fixture-0-") }.count
        guard observedMessages == messages else {
            throw CheckFailed("Expected \(messages) transcript rows, observed \(observedMessages).")
        }
        guard let buffer = editor.openFile(at: file, workspace: worktree.path),
              buffer.isDirty, buffer.text == draft else {
            throw CheckFailed("The dirty editor buffer did not restore.")
        }
        switch StdioProcess.inspect(process) {
        case .unavailable, .different:
            return Ready(messages: messages, pendingApprovals: 1, providerProcessRetired: true, dirtyEditorRestored: true)
        case .matches, .notRecorded:
            throw CheckFailed("The original fixture process was not retired.")
        }
    }

    struct CheckFailed: LocalizedError {
        let errorDescription: String?

        init(_ description: String) { errorDescription = description }
    }
}
#endif
