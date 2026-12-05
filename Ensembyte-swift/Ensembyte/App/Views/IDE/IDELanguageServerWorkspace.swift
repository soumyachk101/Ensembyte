/**
 * [INPUT]: Uses approved executable and workspace identities and the active IDE scope.
 * [OUTPUT]: Starts one explicitly requested language server and routes diagnostics by file.
 * [POS]: Retires the owned session when the IDE closes or the active workspace changes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Observation

@MainActor
@Observable
final class IDELanguageServerWorkspace {
    enum Failure: LocalizedError {
        case unsupportedSynchronization

        var errorDescription: String? {
            "The language server cannot synchronize this editor. Built-in highlighting and navigation are still available."
        }
    }

    struct Scope: Equatable, Hashable, Identifiable {
        let projectID: UUID
        let path: String
        var id: Self { self }
    }

    @MainActor
    private final class Lease {
        let scope: Scope
        let session = LanguageServerSession()

        init(scope: Scope) { self.scope = scope }
    }

    let approvals: IDELanguageServerConfigurationStore
    private var lease: Lease?
    private var ready = false
    private var diagnostics: [String: LanguageServerSession.DiagnosticUpdate] = [:]
    private(set) var failure: String?

    init(defaults: UserDefaults = CaptureRun.defaults ?? .standard) {
        approvals = IDELanguageServerConfigurationStore(defaults: defaults)
    }

    func session(for scope: Scope) -> LanguageServerSession? {
        guard ready, let lease, lease.scope == scope else { return nil }
        return lease.session
    }

    func diagnostic(for path: String, in scope: Scope) -> LanguageServerSession.DiagnosticUpdate? {
        guard session(for: scope) != nil, !diagnostics.isEmpty,
              let url = try? WorkspaceFileAccess(root: scope.path).authorize(path, operation: .read) else { return nil }
        return diagnostics[url.path]
    }

    func definitionPath(_ url: URL, in scope: Scope, from session: LanguageServerSession) -> String? {
        guard self.session(for: scope) === session, url.isFileURL else { return nil }
        let access = WorkspaceFileAccess(root: scope.path)
        guard let target = try? access.authorize(url.path, operation: .read),
              let root = try? access.authorize(".", operation: .list),
              let relative = TouchedPaths.relative(target.path, root: root.path), !relative.isEmpty else { return nil }
        return (scope.path as NSString).appendingPathComponent(relative)
    }

    func start(_ executable: LanguageServerSession.ExecutableIdentity, in scope: Scope,
               isCurrent: @escaping @MainActor () -> Bool,
               makeTransport: LanguageServerSession.TransportFactory = LanguageServerSession.stdioTransport) async throws {
        guard lease == nil else { throw LanguageServerSession.Failure.alreadyRunning }
        let lease = Lease(scope: scope)
        self.lease = lease
        failure = nil
        lease.session.onDiagnostics = { [weak self, weak lease] update in
            Task { @MainActor in
                guard let self, let lease, self.lease === lease else { return }
                let path = update.document.url.path
                if update.diagnostics.isEmpty {
                    if self.diagnostics[path]?.document == update.document { self.diagnostics[path] = nil }
                } else if lease.session.isCurrent(update.document) {
                    self.diagnostics[path] = update
                }
            }
        }
        lease.session.onClose = { [weak self, weak lease] error in
            guard let self, let lease, self.lease === lease else { return }
            self.failure = error.localizedDescription
            self.stop()
        }
        do {
            let capabilities = try await lease.session.start(approvedExecutable: executable, workspace: scope.path, isAuthorized: {
                [weak self, weak lease] path in
                guard let self, let lease, self.lease === lease, scope.path == path, isCurrent() else { return false }
                return self.approvals.isApproved(executable, projectID: scope.projectID, workspacePath: path)
            }, makeTransport: makeTransport)
            try Task.checkCancellation()
            guard self.lease === lease else { throw CancellationError() }
            guard IDELanguageServerTools.supportsDocumentSync(capabilities) else {
                throw Failure.unsupportedSynchronization
            }
            ready = true
        } catch {
            if self.lease === lease { stop() }
            throw error
        }
    }

    func shutdown(in scope: Scope) async {
        guard let lease, lease.scope == scope else { return }
        ready = false
        await lease.session.shutdown()
        if self.lease === lease { stop() }
    }

    func keepOnly(_ scope: Scope?) {
        if lease?.scope != scope { stop() }
        failure = nil
    }

    func stop() {
        let retiring = lease
        lease = nil
        ready = false
        diagnostics.removeAll()
        retiring?.session.stop()
    }
}
