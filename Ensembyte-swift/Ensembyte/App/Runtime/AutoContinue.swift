/**
 * [INPUT]: Uses account-bound limit events, persisted thread checkpoints, and a clock.
 * [OUTPUT]: Schedules, cancels, and reconciles continuation without replaying an uncertain send.
 * [POS]: Owns continuation timers and handoff consent in the app runtime.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation

@MainActor
@Observable
final class AutoContinue {
    static let continueMessage = "The usage limit has reset. Continue exactly where you left off and finish the task."
    static let margin: TimeInterval = 60
    private static let claimWindow: TimeInterval = 24 * 60 * 60

    enum LimitOutcome: Equatable, Sendable {
        case cancelled
        case handedOff(UUID)
        case resumed
        case recoveryRequired
    }

    private(set) var resumesAt: [UUID: Date] = [:]
    private(set) var outcomes: [UUID: LimitOutcome] = [:]

    private struct LimitSignal {
        let owner: ContinuationCheckpoint.Owner
        let sourceTurnID: UUID
        let reset: Date?
    }

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private var noted: [UUID: LimitSignal] = [:]
    @ObservationIgnored private var waits: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var waitTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var reconciling = false

    init(app: AppModel, now: @escaping () -> Date = Date.init,
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.app = app
        self.now = now
        self.sleep = sleep
    }

    func noteLimit(_ threadID: UUID, resetsAt: Date?) {
        guard let runtime = app?.existingRuntime(for: threadID), let owner = runtime.continuationOwner,
              let turnID = runtime.continuationSourceTurnID else { return }
        let reset = resetsAt.flatMap { $0 > now() ? $0 : nil }
        if let existing = noted[threadID], existing.owner == owner, existing.sourceTurnID == turnID,
           existing.reset != nil, reset == nil { return }
        noted[threadID] = LimitSignal(owner: owner, sourceTurnID: turnID, reset: reset)
    }

    func turnFinished(_ threadID: UUID, status: TurnStatus, continues: Bool) -> Bool {
        guard let note = noted.removeValue(forKey: threadID), let app, app.settings.autoContinueAfterLimit,
              status == .failed, !continues, let thread = app.thread(threadID),
              !thread.isHydraHead, !thread.isArchived, let runtime = app.existingRuntime(for: threadID),
              runtime.turns.last?.id == note.sourceTurnID, note.owner == runtime.continuationOwner else { return false }
        if case .claimed = runtime.continuationCheckpoint?.state { return false }
        outcomes[threadID] = nil
        begin(threadID) { [weak self, weak runtime] token in
            guard let self, let runtime else { return }
            let reset: Date?
            if let reported = note.reset { reset = reported } else { reset = await self.readResetTime(note.owner) }
            guard self.isCurrent(threadID, token), runtime.continuationOwner == note.owner,
                  runtime.turns.last?.id == note.sourceTurnID, !runtime.isRunning else { return }
            let supportsResume = note.owner.accountID != nil && note.owner.principal != nil && note.owner.provider == .codex
            let deadline = supportsResume ? reset.map { max($0.addingTimeInterval(Self.margin), self.now().addingTimeInterval(5)) } : nil
            let checkpoint = ContinuationCheckpoint(
                id: UUID(), sourceTurnID: note.sourceTurnID, provider: note.owner.provider, accountID: note.owner.accountID,
                providerSessionID: note.owner.providerSessionID, waitDeadline: deadline,
                expiresAt: deadline?.addingTimeInterval(Self.claimWindow), principal: note.owner.principal
            )
            let written = await runtime.writeContinuation(checkpoint, replacing: runtime.continuationCheckpoint)
            guard self.isCurrent(threadID, token) else { return }
            guard written else {
                self.showRecovery(threadID, checkpoint: checkpoint, message: "The continuation wait could not be saved.")
                return
            }
            let message = deadline.map { "Usage limit reached. Continuing automatically at \(Self.format($0))." }
                ?? "Usage limit reached. This session needs manual continuation."
            self.notice(threadID, deadline == nil ? .warning : .info, message, checkpoint: checkpoint)
            self.notify(threadID, message)
            if let committed = runtime.continuationCheckpoint, committed.id == checkpoint.id {
                await self.run(runtime, checkpoint: committed, token: token)
            }
        }
        return true
    }

    /// Stops scheduled work immediately when the source thread is being deleted.
    func cancel(_ threadID: UUID) {
        stop(threadID)
        noted[threadID] = nil
        outcomes[threadID] = nil
    }

    func cancelWait(_ threadID: UUID, checkpointID: UUID? = nil) async -> Bool {
        guard let runtime = app?.existingRuntime(for: threadID),
              let previous = runtime.continuationCheckpoint, checkpointID == nil || previous.id == checkpointID else { return false }
        var cancelled = previous
        guard cancelled.cancel(expectedOwner: previous.owner) else { return false }
        stop(threadID)
        let committed = await runtime.writeContinuation(cancelled, replacing: previous)
        outcomes[threadID] = committed ? .cancelled : .recoveryRequired
        return committed
    }

    func previewHandoff(_ threadID: UUID, checkpointID: UUID) async -> LimitHandoff? {
        guard let app, let thread = app.thread(threadID), let project = app.project(thread.projectID),
              let runtime = app.existingRuntime(for: threadID), let checkpoint = runtime.continuationCheckpoint,
              !runtime.isRunning, checkpoint.id == checkpointID, checkpoint.state == .waiting else { return nil }
        let git = Git(thread.worktreePath ?? project.path)
        let gitStatus = await git.status()
        let revision = (try? await git.output(["rev-parse", "--verify", "HEAD"]))?.trimmed
        let shortRevision = revision.flatMap { value in
            value.range(of: #"^[0-9a-f]{40,64}$"#, options: .regularExpression) == nil ? nil : String(value.prefix(12))
        }
        guard runtime.continuationCheckpoint == checkpoint, app.thread(threadID)?.projectID == thread.projectID else { return nil }
        let gitState = gitStatus.map { "HEAD \(shortRevision ?? "unavailable"), \($0.changedFiles) changed paths." }
            ?? "Git status is unavailable."
        let completedTools = runtime.entries.count { entry in
            guard entry.turnID == checkpoint.sourceTurnID, case .tool(let call) = entry.item.content else { return false }
            return call.status == .completed
        }
        return LimitHandoff(sourceThreadID: threadID, checkpointID: checkpointID, provider: checkpoint.provider,
                            sourceAccountID: checkpoint.accountID, completedTools: completedTools, gitState: gitState)
    }

    func approveHandoff(_ handoff: LimitHandoff, to accountID: UUID, objective: String, remaining: String) async -> UUID? {
        guard let app, !objective.trimmed.isEmpty, accountID != handoff.sourceAccountID,
              let destination = app.providers.accounts.account(accountID), destination.provider == handoff.provider,
              app.providers.isLiveAccount(destination),
              app.providers.accountState(accountID).auth != .signedOut,
              let source = app.thread(handoff.sourceThreadID),
              let runtime = app.existingRuntime(for: source.id), !runtime.isRunning,
              let previous = runtime.continuationCheckpoint, previous.id == handoff.checkpointID else { return nil }
        let paths = app.providers.accounts.accounts(for: handoff.provider).compactMap(\.home)
        guard let proposed = handoff.intent(to: accountID, destinationThreadID: UUID(), objective: objective,
                                            remaining: remaining, sourceProviderSessionID: previous.providerSessionID,
                                            accountHomePaths: paths) else { return nil }
        var approved = previous
        guard let intent = approved.approveHandoff(proposed, expectedOwner: previous.owner) else { return nil }
        if approved != previous, !(await runtime.writeContinuation(approved, replacing: previous)) { return nil }
        stop(source.id)
        guard let committed = runtime.continuationCheckpoint, committed.approvedHandoff == intent,
              await recoverHandoff(runtime, checkpoint: committed, intent: intent, projectID: source.projectID)
        else { return nil }
        app.selectedThreadID = intent.destinationThreadID
        await app.runtime(for: intent.destinationThreadID).ensureLoaded()
        return intent.destinationThreadID
    }

    private func recoverHandoff(_ runtime: ThreadRuntime, checkpoint: ContinuationCheckpoint,
                                intent: ContinuationHandoffIntent, projectID: UUID) async -> Bool {
        guard let app, intent.sourceThreadID == runtime.threadID, checkpoint.approvedHandoff == intent else { return false }
        if checkpoint.pendingHandoff == nil { return app.thread(intent.destinationThreadID) != nil }
        guard await app.ensureHandoffDestination(intent, projectID: projectID) else { return false }
        var completed = checkpoint
        guard completed.markHandoffDraftCreated(destinationThreadID: intent.destinationThreadID) else { return false }
        let recorded = await runtime.writeContinuation(completed, replacing: checkpoint)
        if recorded { outcomes[runtime.threadID] = .handedOff(intent.destinationThreadID) }
        return recorded
    }

    func reconcile(_ threadIDs: [UUID], afterWake: Bool = false) async {
        guard !reconciling, let app, !CaptureRun.isEnabled else { return }
        reconciling = true
        defer { reconciling = false }
        for id in threadIDs {
            guard !Task.isCancelled, app.thread(id)?.isArchived == false else { continue }
            if waitTokens[id] != nil {
                guard afterWake, resumesAt[id] != nil,
                      app.existingRuntime(for: id)?.continuationCheckpoint?.state == .waiting else { continue }
                stop(id)
            }
            guard let restored = await Storage.readContinuation(id),
                  waitTokens[id] == nil, let source = app.thread(id), !source.isArchived else { continue }
            if let intent = restored.pendingHandoff {
                let runtime = app.runtime(for: id)
                await runtime.ensureLoaded()
                guard runtime.continuationCheckpoint == restored else { continue }
                _ = await recoverHandoff(runtime, checkpoint: restored, intent: intent, projectID: source.projectID)
                continue
            }
            switch restored.state {
            case .cancelled, .completed: continue
            case .waiting, .claimed: break
            }
            let runtime = app.runtime(for: id)
            await runtime.ensureLoaded()
            guard waitTokens[id] == nil, runtime.continuationCheckpoint == restored else { continue }
            begin(id) { [weak self, weak runtime] token in
                guard let self, let runtime else { return }
                var checkpoint = restored
                if restored.state == .waiting, restored.waitDeadline == nil,
                   runtime.continuationOwner == restored.owner, app.settings.autoContinueAfterLimit,
                   restored.principal != nil, restored.provider == .codex,
                   let reset = await self.readResetTime(restored.owner) {
                    guard self.isCurrent(id, token), runtime.continuationOwner == restored.owner,
                          runtime.turns.last?.id == restored.sourceTurnID else { return }
                    let deadline = max(reset.addingTimeInterval(Self.margin), self.now().addingTimeInterval(5))
                    checkpoint = ContinuationCheckpoint(id: restored.id, sourceTurnID: restored.sourceTurnID,
                        provider: restored.provider, accountID: restored.accountID, providerSessionID: restored.providerSessionID,
                        waitDeadline: deadline, expiresAt: deadline.addingTimeInterval(Self.claimWindow),
                        principal: restored.principal)
                    guard await runtime.writeContinuation(checkpoint, replacing: restored) else { return }
                    checkpoint = runtime.continuationCheckpoint ?? checkpoint
                }
                await self.run(runtime, checkpoint: checkpoint, token: token)
            }
        }
    }

    private func begin(_ id: UUID, work: @escaping @MainActor (UUID) async -> Void) {
        stop(id)
        let token = UUID()
        waitTokens[id] = token
        waits[id] = Task { [weak self] in
            await work(token)
            guard let self, self.waitTokens[id] == token else { return }
            self.waits[id] = nil
            self.waitTokens[id] = nil
            self.resumesAt[id] = nil
        }
    }

    private func stop(_ id: UUID) {
        waits.removeValue(forKey: id)?.cancel()
        waitTokens[id] = nil
        resumesAt[id] = nil
    }

    private func isCurrent(_ id: UUID, _ token: UUID) -> Bool {
        !Task.isCancelled && waitTokens[id] == token
    }

    private func run(_ runtime: ThreadRuntime, checkpoint: ContinuationCheckpoint, token: UUID) async {
        let id = runtime.threadID
        guard let app, isCurrent(id, token), runtime.continuationCheckpoint == checkpoint else { return }
        if case .claimed = checkpoint.state {
            showRecovery(id, checkpoint: checkpoint, message: "Review the earlier continuation before sending again. Its outcome is unknown.")
            return
        }
        guard let owner = runtime.continuationOwner, owner == checkpoint.owner,
              let accountID = owner.accountID, let account = app.providers.accounts.account(accountID),
              account.provider == owner.provider else {
            showRecovery(id, checkpoint: checkpoint, message: "The original account or session is unavailable. Review this checkpoint before continuing.")
            return
        }
        guard app.settings.autoContinueAfterLimit else { return }
        guard let principal = checkpoint.principal, checkpoint.provider == .codex,
              let thread = app.thread(id), let project = app.project(thread.projectID) else { return }
        switch checkpoint.decision(at: now(), expectedOwner: owner) {
        case .waiting(let deadline):
            guard let deadline else { return }
            resumesAt[id] = deadline
            while now() < deadline {
                do { try await sleep(.seconds(max(0, deadline.timeIntervalSince(now())))) } catch { return }
                guard isCurrent(id, token) else { return }
            }
        case .readyToClaim: break
        case .ineligible:
            showRecovery(id, checkpoint: checkpoint, message: "The automatic continuation window expired. Review this checkpoint before continuing.")
            return
        case .recoveryRequired: return
        }
        guard isCurrent(id, token), app.settings.autoContinueAfterLimit,
              app.thread(id)?.isArchived == false, runtime.continuationCheckpoint == checkpoint,
              runtime.continuationOwner == owner, runtime.turns.last?.id == checkpoint.sourceTurnID,
              !runtime.isRunning else { return }
        let directory = URL(fileURLWithPath: thread.worktreePath ?? project.path, isDirectory: true)
        let authConfirmed = await app.providers.confirmsContinuationAccount(account, matching: principal, directory: directory)
        guard isCurrent(id, token), app.settings.autoContinueAfterLimit,
              app.thread(id)?.isArchived == false, app.providers.isLiveAccount(account),
              runtime.continuationCheckpoint == checkpoint, runtime.continuationOwner == owner,
              runtime.turns.last?.id == checkpoint.sourceTurnID, !runtime.isRunning else { return }
        guard authConfirmed else {
            showRecovery(id, checkpoint: checkpoint, message: "Sign in to the original account before continuing.")
            return
        }
        var claimed = checkpoint
        let turnID = UUID()
        guard claimed.claim(continuationTurnID: turnID, at: now(), expectedOwner: owner) else { return }
        guard await runtime.writeContinuation(claimed, replacing: checkpoint), isCurrent(id, token) else {
            if isCurrent(id, token) {
                showRecovery(id, checkpoint: claimed, message: "The continuation could not be recorded. Review this checkpoint before continuing.")
            }
            return
        }
        resumesAt[id] = nil
        await runtime.sendClaimedContinuation(turnID)
        if runtime.isRunning || runtime.continuationCheckpoint?.state == .completed { outcomes[id] = .resumed }
    }

    private func readResetTime(_ owner: ContinuationCheckpoint.Owner) async -> Date? {
        guard let app, let id = owner.accountID, let account = app.providers.accounts.account(id),
              account.provider == owner.provider, PlanLimitsReader.exposesLimits(owner.provider),
              let executable = app.providers.executable(for: owner.provider) else { return nil }
        let environment = app.providers.environment(for: owner.provider, account: account)
        let limits = await PlanLimitsReader.read(owner.provider, executable: executable, environment: environment)
        let date = now()
        return limits?.windows
            .filter { $0.percent.isFinite && $0.percent >= 95 && ($0.resetsAt ?? .distantPast) > date }
            .max { $0.percent < $1.percent }?.resetsAt
    }

    private func showRecovery(_ id: UUID, checkpoint: ContinuationCheckpoint, message: String) {
        guard outcomes[id] != .recoveryRequired else { return }
        outcomes[id] = .recoveryRequired
        notice(id, .warning, message, checkpoint: checkpoint)
    }

    private func notice(_ id: UUID, _ level: Notice.Level, _ message: String, checkpoint: ContinuationCheckpoint) {
        var notice = Notice(level: level, message: message)
        notice.limit = LimitNotice(threadID: id, checkpointID: checkpoint.id)
        app?.existingRuntime(for: id)?.rehearse(.notice(notice))
    }

    private func notify(_ id: UUID, _ body: String) {
        guard let app, app.settings.notifyWhenFinished, let thread = app.thread(id) else { return }
        guard !NSApp.isActive || app.selectedThreadID != id else { return }
        app.notify(threadID: id, title: thread.title, body: body)
    }

    static func format(_ date: Date) -> String { UsageLimitSignal.format(date) }
}
