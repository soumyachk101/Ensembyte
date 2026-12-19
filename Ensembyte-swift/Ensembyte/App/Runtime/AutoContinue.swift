/**
 * [INPUT]: Uses account and workspace limit events, persisted thread checkpoints, live provider account status, active Hydra state, and a clock.
 * [OUTPUT]: Spreads same-sweep switches across healthy accounts on their originating threads, creates separate threads for manual handoffs, holds incomplete queued work, and schedules waits after all blocking windows reset.
 * [POS]: Rechecks Codex workspace eligibility across automatic switches, manual submissions and recovery. Keeps workspace credit refusals separate from timed usage resets.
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
    private(set) var activeHandoffThreadIDs: Set<UUID> = []

    func isHandoffInFlight(for threadID: UUID) -> Bool {
        activeHandoffThreadIDs.contains(threadID)
    }

    func hasPendingWork(for threadID: UUID) -> Bool {
        waitTokens[threadID] != nil || isHandoffInFlight(for: threadID)
    }

    private struct LimitSignal {
        let owner: ContinuationCheckpoint.Owner
        let sourceTurnID: UUID
        let reset: Date?
        let workspaceDepleted: Bool
        let queued: [FollowUpPrompt]
    }

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (Duration) async throws -> Void
    @ObservationIgnored private let refreshAccounts: (@MainActor (ProviderKind) async -> Void)?
    @ObservationIgnored private var accountCooldowns = AccountCooldownTracker()
    @ObservationIgnored private var pendingSwitchReservations: [UUID: Set<UUID>] = [:]
    // একই চেকে যত কাজ ভাগ হয়েছে তা রাখি। দ্রুত উত্তর এলেও আগের ভাগটি মুছি না।
    @ObservationIgnored private var assignmentsBySweep: [ProviderKind: [UUID: Int]] = [:]
    @ObservationIgnored private var knownPrincipals: [UUID: ProviderAccountPrincipal] = [:]
    @ObservationIgnored private var providerFailoverTail: [ProviderKind: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastAccountSweepStartedAt: [ProviderKind: Date] = [:]
    @ObservationIgnored private var lastAccountSweepFinishedAt: [ProviderKind: Date] = [:]
    @ObservationIgnored private(set) var autoSwitchRefreshCounts: [ProviderKind: Int] = [:]
    @ObservationIgnored private var noted: [UUID: LimitSignal] = [:]
    @ObservationIgnored private var waits: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var waitTokens: [UUID: UUID] = [:]
    @ObservationIgnored private var reconciling = false

    init(app: AppModel, now: @escaping () -> Date = Date.init,
         sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         refreshAccounts: (@MainActor (ProviderKind) async -> Void)? = nil) {
        self.app = app
        self.now = now
        self.sleep = sleep
        self.refreshAccounts = refreshAccounts
    }

    func isAccountLimited(_ accountID: UUID) -> Bool {
        accountCooldowns.isLimited(accountID, at: now())
    }

    // একই চ্যাটে অ্যাকাউন্ট বদলে গেলে checkpoint-এই আগের মালিক থাকে।
    func sharesDepletedWorkspace(_ candidateID: UUID, with sourceThreadID: UUID) -> Bool {
        guard let app, let runtime = app.existingRuntime(for: sourceThreadID),
              runtime.thread?.provider == .codex,
              let sourceID = runtime.continuationCheckpoint?.accountID ?? runtime.thread?.providerAccountID,
              let workspace = app.providers.accountState(sourceID).codexWorkspace,
              app.providers.accountState(candidateID).codexWorkspace == workspace else { return false }
        if app.providers.accountState(sourceID).limits?.workspaceCreditsDepleted == true { return true }
        guard runtime.lastTurnHitWorkspaceLimit, let failureDate = runtime.lastLimitFailureDate else { return false }
        let age = app.providers.accountObservationNow().timeIntervalSince(failureDate)
        return age >= -AutoSwitchPolicy.maxClockSkewTolerance && age < AccountCooldownTracker.defaultCooldown
    }

    func shouldInterceptFailedTurnForLimit(_ threadID: UUID) -> Bool {
        guard let note = noted[threadID], let app,
              app.settings.autoContinueAfterLimit || app.settings.autoSwitchAccountOnLimit,
              let thread = app.thread(threadID), !thread.isHydraHead, !thread.isArchived,
              !hasActiveHydraTeam(threadID),
              let runtime = app.existingRuntime(for: threadID),
              runtime.turns.last?.id == note.sourceTurnID,
              note.owner == runtime.limitOwner else { return false }
        if case .claimed = runtime.continuationCheckpoint?.state { return false }
        return true
    }

    func hasActiveHydraTeam(_ threadID: UUID) -> Bool {
        guard let app else { return false }
        if let runtime = app.existingRuntime(for: threadID),
           runtime.hasWorkingHeads || runtime.hasWorkingHelpers
            || runtime.isHydraMerging || runtime.isHydraMergeQueued
            || runtime.hydraLanding != nil {
            return true
        }
        return app.runningHydraHeads(of: threadID) > 0 || app.hydraHasPendingLanding(threadID)
    }

    func noteLimit(_ threadID: UUID, resetsAt: Date?, workspaceDepleted: Bool = false) {
        guard let runtime = app?.existingRuntime(for: threadID), let owner = runtime.limitOwner,
              let turnID = runtime.continuationSourceTurnID else { return }
        if workspaceDepleted, owner.provider == .codex, let accountID = owner.accountID {
            app?.providers.noteWorkspaceCreditDenial(for: accountID)
        }
        let reset = resetsAt.flatMap { $0 > now() ? $0 : nil }
        let previous = noted[threadID].flatMap { $0.owner == owner && $0.sourceTurnID == turnID ? $0 : nil }
        let depleted = workspaceDepleted || previous?.workspaceDepleted == true
        noted[threadID] = LimitSignal(owner: owner, sourceTurnID: turnID, reset: depleted ? nil : previous?.reset ?? reset,
                                       workspaceDepleted: depleted, queued: previous?.queued ?? runtime.followUps)
    }

    func turnFinished(_ threadID: UUID, status: TurnStatus, continues: Bool) -> Bool {
        guard let note = noted.removeValue(forKey: threadID), let app,
              app.settings.autoContinueAfterLimit || app.settings.autoSwitchAccountOnLimit,
              status == .failed, !continues, let thread = app.thread(threadID),
              !thread.isHydraHead, !thread.isArchived, !hasActiveHydraTeam(threadID),
              let runtime = app.existingRuntime(for: threadID),
              runtime.turns.last?.id == note.sourceTurnID, note.owner == runtime.limitOwner else { return false }
        if case .claimed = runtime.continuationCheckpoint?.state { return false }
        if let accountID = note.owner.accountID, let principal = note.owner.principal {
            knownPrincipals[accountID] = principal
        }
        outcomes[threadID] = nil
        begin(threadID) { [weak self, weak runtime] token in
            guard let self, let runtime else { return }
            var reset = note.reset
            guard self.isCurrent(threadID, token), let app = self.app, runtime.limitOwner == note.owner,
                  runtime.turns.last?.id == note.sourceTurnID, !runtime.isRunning else { return }
            if app.settings.autoSwitchAccountOnLimit, note.owner.provider.supportsAccounts,
               let sourceAccountID = note.owner.accountID {
                if await self.tryAutoSwitch(
                    runtime: runtime, threadID: threadID, note: note, resolvedReset: reset,
                    sourceAccountID: sourceAccountID, token: token
                ) {
                    return
                }
                guard self.isCurrent(threadID, token), let currentApp = self.app,
                      runtime.limitOwner == note.owner,
                      runtime.turns.last?.id == note.sourceTurnID, !runtime.isRunning else { return }
                let hasHeldQueue = !runtime.followUps.isEmpty || !note.queued.isEmpty
                if hasHeldQueue || !currentApp.settings.autoContinueAfterLimit {
                    let checkpoint = ContinuationCheckpoint(
                        id: UUID(), sourceTurnID: note.sourceTurnID, provider: note.owner.provider,
                        accountID: note.owner.accountID, providerSessionID: note.owner.providerSessionID,
                        waitDeadline: nil, expiresAt: nil, principal: note.owner.principal
                    )
                    let written = await runtime.writeContinuation(checkpoint, replacing: runtime.continuationCheckpoint)
                    guard self.isCurrent(threadID, token) else { return }
                    guard written else {
                        self.showRecovery(threadID, checkpoint: checkpoint, message: "The continuation wait could not be saved.")
                        return
                    }
                    let message = hasHeldQueue
                        ? "Usage limit reached. Review your queued work before continuing. Nothing queued was sent to another account."
                        : "Usage limit reached. No other signed-in account has headroom for automatic switching; this session needs manual continuation."
                    self.notice(threadID, .warning, message, checkpoint: checkpoint)
                    self.notifyUsageLimit(threadID)
                    return
                }
            }
            guard self.app?.settings.autoContinueAfterLimit == true else { return }
            if reset == nil, !note.workspaceDepleted, runtime.continuationOwner != nil {
                if app.settings.autoSwitchAccountOnLimit, let id = note.owner.accountID {
                    let state = app.providers.accountState(id)
                    if !state.checkFailed { reset = self.resetTime(in: state.limits) }
                } else {
                    reset = await self.readResetTime(note.owner)
                }
                guard self.isCurrent(threadID, token), runtime.limitOwner == note.owner,
                      runtime.turns.last?.id == note.sourceTurnID, !runtime.isRunning,
                      app.settings.autoContinueAfterLimit else { return }
            }
            if let sourceAccountID = note.owner.accountID, reset != nil || !PlanLimitsReader.exposesLimits(note.owner.provider) {
                self.accountCooldowns.markLimited(sourceAccountID, resetsAt: reset, now: self.now(), margin: Self.margin)
            }
            let supportsResume = runtime.continuationOwner != nil && note.owner.accountID != nil && note.owner.principal != nil && note.owner.provider == .codex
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
            self.notifyUsageLimit(threadID)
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
        let gitState = await gitStateSummary(for: thread, project: project)
        guard runtime.continuationCheckpoint == checkpoint, app.thread(threadID)?.projectID == thread.projectID else { return nil }
        let completedTools = completedToolCount(in: runtime, turnID: checkpoint.sourceTurnID)
        return LimitHandoff(sourceThreadID: threadID, checkpointID: checkpointID, provider: checkpoint.provider,
                            sourceAccountID: checkpoint.accountID, completedTools: completedTools, gitState: gitState)
    }

    private func gitStateSummary(for thread: ChatThread, project: Project) async -> String {
        let git = Git(thread.worktreePath ?? project.path)
        let gitStatus = await git.status()
        let revision = (try? await git.output(["rev-parse", "--verify", "HEAD"]))?.trimmed
        let shortRevision = revision.flatMap { value in
            value.range(of: #"^[0-9a-f]{40,64}$"#, options: .regularExpression) == nil ? nil : String(value.prefix(12))
        }
        return gitStatus.map { "HEAD \(shortRevision ?? "unavailable"), \($0.changedFiles) changed paths." }
            ?? "Git status is unavailable."
    }

    private func completedToolCount(in runtime: ThreadRuntime, turnID: UUID) -> Int {
        runtime.entries.count { entry in
            guard entry.turnID == turnID, case .tool(let call) = entry.item.content else { return false }
            return call.status == .completed
        }
    }

    private func performAccountRefresh(_ provider: ProviderKind) async {
        autoSwitchRefreshCounts[provider, default: 0] += 1
        if let refreshAccounts {
            await refreshAccounts(provider)
        } else if let app {
            // আগের চেকের সঙ্গে নতুন চেক মিশলে পুরোনো ওয়ার্কস্পেস বেছে নেওয়া যায়।
            if provider == .codex {
                let pending = app.providers.accounts.accounts(for: provider).compactMap { app.providers.accountRefreshes[$0.id] }
                for task in pending { await task.value }
                guard !Task.isCancelled else { return }
            }
            await app.providers.refreshAccounts(provider, force: true)
        }
    }

    private func performSingleAccountRefresh(_ account: ProviderAccount) async {
        if let refreshAccounts {
            await refreshAccounts(account.provider)
        } else if let app {
            await app.providers.refreshAccount(account)
        }
    }

    // ক্লিকের আগে শুরু হওয়া চেকের উত্তর দিয়ে নতুন হ্যান্ডঅফ মঞ্জুর করি না।
    private func refreshWorkspaceTarget(_ target: ProviderAccount, sourceID: UUID, app: AppModel) async {
        if app.providers.accountState(sourceID).codexWorkspace == nil,
           let source = app.providers.accounts.account(sourceID), source.provider == .codex {
            await performSingleAccountRefresh(source)
        }
        await app.providers.accountRefreshes[target.id]?.value
        guard !Task.isCancelled else { return }
        await performSingleAccountRefresh(target)
    }

    private func canContinue(on target: ProviderAccount, from threadID: UUID, requireUsage: Bool) -> Bool {
        guard let app, app.providers.isLiveAccount(target),
              !sharesDepletedWorkspace(target.id, with: threadID), !isAccountLimited(target.id) else { return false }
        let state = app.providers.accountState(target.id)
        guard state.auth != .signedOut, !state.isExhausted, !state.checkFailed else { return false }
        guard requireUsage else { return true }
        guard case .signedIn = state.auth, let observed = state.usageObservedAt,
              let peak = state.peakPercent, peak.isFinite, peak >= 0 else { return false }
        let age = app.providers.accountObservationNow().timeIntervalSince(observed)
        return age >= -AutoSwitchPolicy.maxClockSkewTolerance && age <= AutoSwitchPolicy.maxUsageAge
    }

    private func reserveSwitchAccount(_ accountID: UUID, sourceThreadID: UUID) {
        pendingSwitchReservations[accountID, default: []].insert(sourceThreadID)
    }

    private func releaseSwitchAccount(_ accountID: UUID, sourceThreadID: UUID) {
        pendingSwitchReservations[accountID]?.remove(sourceThreadID)
        if pendingSwitchReservations[accountID]?.isEmpty == true {
            pendingSwitchReservations.removeValue(forKey: accountID)
        }
    }

    private func withSerializedFailover<T: Sendable>(
        for provider: ProviderKind,
        work: @escaping @MainActor () async -> T
    ) async -> T {
        let previous = providerFailoverTail[provider]
        let task = Task<T, Never> { @MainActor in
            await previous?.value
            return await work()
        }
        let sentinel = Task<Void, Never> { @MainActor in
            _ = await task.value
        }
        providerFailoverTail[provider] = sentinel
        let result = await task.value
        if providerFailoverTail[provider] == sentinel {
            providerFailoverTail.removeValue(forKey: provider)
        }
        return result
    }

    private func resolveCodexPrincipal(
        for account: ProviderAccount,
        excludingPrincipals excludedPrincipals: Set<ProviderAccountPrincipal>,
        sourceHasPrincipal: Bool,
        workDirectory: URL,
        app: AppModel
    ) async -> (allowed: Bool, principal: ProviderAccountPrincipal?) {
        let principal: ProviderAccountPrincipal?
        let hadExecutable: Bool
        if let executable = app.providers.executable(for: .codex) {
            hadExecutable = true
            let env = app.providers.environment(for: .codex, account: account)
            principal = await app.providers.continuationPrincipal(
                for: account, executable: executable, environment: env, directory: workDirectory
            )
        } else {
            hadExecutable = false
            principal = nil
        }
        if let principal {
            knownPrincipals[account.id] = principal
            return (!excludedPrincipals.contains(principal), principal)
        }
        if hadExecutable,
           account.plan != "API key",
           sourceHasPrincipal || !excludedPrincipals.isEmpty {
            return (false, nil)
        }
        return (true, nil)
    }

    private func tryAutoSwitch(
        runtime: ThreadRuntime,
        threadID: UUID,
        note: LimitSignal,
        resolvedReset: Date?,
        sourceAccountID: UUID,
        token: UUID
    ) async -> Bool {
        guard !isHandoffInFlight(for: threadID),
              isCurrent(threadID, token), let app, let thread = app.thread(threadID),
              !thread.isHydraHead, !thread.isArchived, !hasActiveHydraTeam(threadID),
              let project = app.project(thread.projectID) else { return false }
        activeHandoffThreadIDs.insert(threadID)
        defer { activeHandoffThreadIDs.remove(threadID) }
        let queuedAt = now()
        let preFetchedGitState = await gitStateSummary(for: thread, project: project)
        return await withSerializedFailover(for: note.owner.provider) {
            await self.performAutoSwitch(
                runtime: runtime,
                threadID: threadID,
                note: note,
                resolvedReset: resolvedReset,
                sourceAccountID: sourceAccountID,
                queuedAt: queuedAt,
                preFetchedGitState: preFetchedGitState,
                token: token
            )
        }
    }

    private func performAutoSwitch(
        runtime: ThreadRuntime,
        threadID: UUID,
        note: LimitSignal,
        resolvedReset: Date?,
        sourceAccountID: UUID,
        queuedAt: Date,
        preFetchedGitState: String,
        token: UUID
    ) async -> Bool {
        guard isCurrent(threadID, token), let app, let thread = app.thread(threadID),
              !thread.isHydraHead, !thread.isArchived, !hasActiveHydraTeam(threadID),
              let project = app.project(thread.projectID) else { return false }
        let priorVisited = runtime.handoffVisitedAccountIDs
        guard priorVisited.count < AutoSwitchPolicy.maxHopCount else { return false }
        if case .claimed = runtime.continuationCheckpoint?.state { return false }

        let gitState = preFetchedGitState
        let provider = note.owner.provider
        let checkTime = now()
        let hasLinearizableSweep = lastAccountSweepStartedAt[provider].map { $0 >= queuedAt } == true
            && lastAccountSweepFinishedAt[provider].map { checkTime.timeIntervalSince($0) < 15 } == true
        if !hasLinearizableSweep {
            let sweepStart = checkTime
            await performAccountRefresh(provider)
            assignmentsBySweep[provider] = [:]
            lastAccountSweepStartedAt[provider] = sweepStart
            lastAccountSweepFinishedAt[provider] = now()
        }

        guard isCurrent(threadID, token), let app = self.app, app.settings.autoSwitchAccountOnLimit,
              let currentThread = app.thread(threadID), !currentThread.isHydraHead, !currentThread.isArchived,
              !hasActiveHydraTeam(threadID), currentThread.projectID == thread.projectID,
              runtime.limitOwner == note.owner, runtime.turns.last?.id == note.sourceTurnID,
              !runtime.isRunning, runtime.continuationCheckpoint?.approvedHandoff == nil else { return false }
        if case .claimed = runtime.continuationCheckpoint?.state { return false }

        let currentNow = now()
        accountCooldowns.pruneExpired(at: currentNow)
        let exposesLimits = PlanLimitsReader.exposesLimits(provider)
        // A limit failure that triggered auto-switch marks the source account limited immediately
        // even when a cached peak readout was below 95% (for instance workspace credit exhaustion).
        accountCooldowns.markLimited(sourceAccountID, resetsAt: resolvedReset, now: currentNow, margin: Self.margin)

        let providerAccounts = app.providers.accounts.accounts(for: provider)
        var visitedPrincipals = Set(priorVisited.compactMap { knownPrincipals[$0] })
        if let sourcePrincipal = note.owner.principal {
            visitedPrincipals.insert(sourcePrincipal)
        }
        var visitedEmails = Set(
            providerAccounts.filter { priorVisited.contains($0.id) }
                .compactMap { AutoSwitchPolicy.normalizedEmail($0.email) }
        )
        let sourceEmail = providerAccounts.first(where: { $0.id == sourceAccountID })?.email
        if let normalizedSourceEmail = AutoSwitchPolicy.normalizedEmail(sourceEmail) {
            visitedEmails.insert(normalizedSourceEmail)
        }

        var rejectedIDs = Set(priorVisited).union([sourceAccountID])
        let sourceState = app.providers.accountState(sourceAccountID)
        if note.workspaceDepleted || sourceState.limits?.workspaceCreditsDepleted == true,
           let workspace = sourceState.codexWorkspace {
            for account in providerAccounts where app.providers.accountState(account.id).codexWorkspace == workspace {
                rejectedIDs.insert(account.id)
            }
        }
        var selectedFallback: ProviderAccount?
        var selectedPrincipal: ProviderAccountPrincipal?
        let workDirectory = URL(fileURLWithPath: currentThread.worktreePath ?? project.path, isDirectory: true)

        for _ in 0..<providerAccounts.count {
            let loopNow = now()
            let candidates: [AutoSwitchCandidate] = providerAccounts.map { account in
                let state = app.providers.accountState(account.id)
                if account.id != sourceAccountID, !state.isLimitReached, !state.checkFailed,
                   provider != .codex || state.limits?.ordinaryUsageAllowed == true {
                    accountCooldowns.clearIfRecovered(
                        account.id,
                        peakPercent: state.peakPercent,
                        usageObservedAt: state.usageObservedAt
                    )
                }
                let exhausted = rejectedIDs.contains(account.id) || accountCooldowns.isLimited(account.id, at: loopNow)
                return AutoSwitchCandidate(
                    account: account,
                    auth: state.auth,
                    peakPercent: state.peakPercent,
                    usageObservedAt: state.usageObservedAt,
                    exhausted: exhausted,
                    lastUsageReadFailed: state.checkFailed,
                    principal: nil,
                    reservedCount: max(pendingSwitchReservations[account.id]?.count ?? 0,
                                       assignmentsBySweep[provider]?[account.id] ?? 0),
                    limitReached: state.isLimitReached
                )
            }
            guard let candidate = AutoSwitchPolicy.selectFallback(
                for: provider,
                sourceAccountID: sourceAccountID,
                visitedAccountIDs: priorVisited,
                candidates: candidates,
                exposesLimits: exposesLimits,
                now: loopNow,
                sourcePrincipal: note.owner.principal,
                visitedPrincipals: visitedPrincipals,
                sourceEmail: sourceEmail,
                visitedEmails: visitedEmails
            ), app.providers.isLiveAccount(candidate),
               app.providers.accountState(candidate.id).auth != .signedOut else {
                break
            }

            if provider == .codex {
                let resolution = await resolveCodexPrincipal(
                    for: candidate,
                    excludingPrincipals: visitedPrincipals,
                    sourceHasPrincipal: note.owner.principal != nil,
                    workDirectory: workDirectory,
                    app: app
                )
                guard isCurrent(threadID, token),
                      let checkedApp = self.app,
                      checkedApp.settings.autoSwitchAccountOnLimit,
                      checkedApp.thread(threadID)?.isArchived == false,
                      runtime.limitOwner == note.owner,
                      runtime.turns.last?.id == note.sourceTurnID,
                      !runtime.isRunning else {
                    return false
                }
                guard resolution.allowed, canContinue(on: candidate, from: threadID, requireUsage: true) else {
                    rejectedIDs.insert(candidate.id)
                    continue
                }
                selectedPrincipal = resolution.principal
            }
            selectedFallback = candidate
            break
        }

        guard let fallback = selectedFallback,
              app.providers.isLiveAccount(fallback),
              case .signedIn = app.providers.accountState(fallback.id).auth,
              !app.providers.accountState(fallback.id).checkFailed,
              !app.providers.accountState(fallback.id).isExhausted else {
            return false
        }

        reserveSwitchAccount(fallback.id, sourceThreadID: threadID)
        var reservationTransferredToTurn = false
        defer {
            if !reservationTransferredToTurn {
                releaseSwitchAccount(fallback.id, sourceThreadID: threadID)
            }
        }

        guard runtime.followUps == note.queued, runtime.followUpEdit == nil,
              note.queued.allSatisfy({ $0.attachments.isEmpty }) else { return false }
        let existingCheckpoint = runtime.continuationCheckpoint
        let baseCheckpoint: ContinuationCheckpoint
        if let existing = existingCheckpoint,
           existing.state == .waiting,
           existing.owner == note.owner,
           existing.sourceTurnID == note.sourceTurnID,
           existing.pendingHandoff == nil,
           existing.approvedHandoff == nil {
            baseCheckpoint = existing
        } else {
            baseCheckpoint = ContinuationCheckpoint(
                id: UUID(),
                sourceTurnID: note.sourceTurnID,
                provider: provider,
                accountID: note.owner.accountID,
                providerSessionID: note.owner.providerSessionID,
                waitDeadline: nil,
                expiresAt: nil,
                principal: note.owner.principal
            )
        }

        let completedTools = completedToolCount(in: runtime, turnID: note.sourceTurnID)
        let unmergedFiles = app.hydraUnmergedFileCount(of: threadID)
        guard await executeHandoff(
            runtime: runtime,
            threadID: threadID,
            destinationThreadID: threadID,
            sourceThread: currentThread,
            project: project,
            baseCheckpoint: baseCheckpoint,
            existingCheckpoint: existingCheckpoint,
            destination: fallback,
            selectedPrincipal: selectedPrincipal,
            completedTools: completedTools,
            gitState: gitState,
            priorVisited: priorVisited,
            extraPrompt: nil,
            attachmentCount: 0,
            unmergedFiles: unmergedFiles,
            noticeMessage: "Usage limit reached. Switched automatically to \(fallback.title).",
            notifyLimit: true,
            playSwitchedSound: true,
            forceSelectDestination: false
        ) != nil else {
            if let checkpoint = runtime.continuationCheckpoint,
               checkpoint.pendingHandoff?.continuesInSourceThread == true {
                showRecovery(threadID, checkpoint: checkpoint, message: "The account switch could not be saved. Review this thread before continuing.")
                return true
            }
            return false
        }
        guard let handoff = runtime.continuationCheckpoint?.approvedHandoff else { return true }
        assignmentsBySweep[provider, default: [:]][fallback.id, default: 0] += 1
        reservationTransferredToTurn = true
        let sourceID = threadID
        let fallbackID = fallback.id
        Task { @MainActor [weak self] in
            defer { self?.releaseSwitchAccount(fallbackID, sourceThreadID: sourceID) }
            await runtime.sendHandoffTurnIfReady(expected: handoff, mergedFollowUps: note.queued)
        }
        return true
    }

    // বোতাম চাপার সময়ের খসড়াটিই পাঠাই। অপেক্ষার মধ্যে নতুন লেখা বা ফাইল এলে তা রাখি।
    func continueStoppedThread(_ threadID: UUID, on accountID: UUID, submitting submitted: ComposerDraft) async -> UUID? {
        let prompt = submitted.outgoingText.trimmingCharacters(in: .whitespacesAndNewlines)
        let destination = await continueStoppedThread(threadID, on: accountID, userPrompt: prompt.isEmpty ? nil : prompt,
                                                      attachments: submitted.attachments)
        if let destination, !submitted.isEmpty,
           app?.existingRuntime(for: destination)?.hasSentPrompts == true,
           let source = app?.existingRuntime(for: threadID), source.draft == submitted {
            source.draft = ComposerDraft()
        }
        return destination
    }

    /// Hands off an idle limit-stopped thread directly to `destinationAccountID` and starts continuing it.
    @discardableResult
    func continueStoppedThread(
        _ threadID: UUID,
        on destinationAccountID: UUID,
        userPrompt: String? = nil,
        attachments: [Attachment] = []
    ) async -> UUID? {
        guard !isHandoffInFlight(for: threadID),
              let app, let thread = app.thread(threadID),
              !thread.isHydraHead, !thread.isArchived, !hasActiveHydraTeam(threadID),
              thread.provider.supportsAccounts,
              let sourceAccountID = thread.providerAccountID,
              sourceAccountID != destinationAccountID,
              let project = app.project(thread.projectID),
              let runtime = app.existingRuntime(for: threadID),
              !runtime.isRunning, runtime.lastTurnHitLimit,
              let sourceTurnID = runtime.turns.last?.id,
              runtime.continuationCheckpoint?.approvedHandoff == nil,
              let destination = app.providers.accounts.account(destinationAccountID),
              destination.provider == thread.provider,
              app.providers.isLiveAccount(destination),
              !app.providers.sharesIdentity(destination, with: sourceAccountID) else { return nil }

        let priorVisited = runtime.handoffVisitedAccountIDs
        guard priorVisited.count < AutoSwitchPolicy.maxHopCount,
              !priorVisited.contains(destinationAccountID) else { return nil }
        let verifyWorkspace = thread.provider == .codex && (runtime.lastTurnHitWorkspaceLimit
            || app.providers.accountState(sourceAccountID).limits?.workspaceCreditsDepleted == true)
        if !verifyWorkspace, !canContinue(on: destination, from: threadID, requireUsage: false) { return nil }

        activeHandoffThreadIDs.insert(threadID)
        defer { activeHandoffThreadIDs.remove(threadID) }

        let gitState = await gitStateSummary(for: thread, project: project)
        return await withSerializedFailover(for: thread.provider) {
            if verifyWorkspace {
                guard !app.providers.accountState(destination.id).isWaitingForSignIn else { return nil }
                await self.refreshWorkspaceTarget(destination, sourceID: sourceAccountID, app: app)
            }
            guard let app = self.app, let currentThread = app.thread(threadID),
                  !currentThread.isHydraHead, !currentThread.isArchived, !self.hasActiveHydraTeam(threadID),
                  currentThread.projectID == project.id,
                  currentThread.providerAccountID == sourceAccountID,
                  !runtime.isRunning, runtime.turns.last?.id == sourceTurnID,
                  runtime.continuationCheckpoint?.approvedHandoff == nil,
                  let liveDestination = app.providers.accounts.account(destinationAccountID),
                  liveDestination.provider == currentThread.provider,
                  app.providers.isLiveAccount(liveDestination),
                  !app.providers.sharesIdentity(liveDestination, with: sourceAccountID) else { return nil }

            guard self.canContinue(on: liveDestination, from: threadID, requireUsage: verifyWorkspace) else { return nil }

            var selectedPrincipal: ProviderAccountPrincipal?
            if currentThread.provider == .codex {
                let workDir = URL(fileURLWithPath: currentThread.worktreePath ?? project.path, isDirectory: true)
                var excludedPrincipals = Set(priorVisited.compactMap { self.knownPrincipals[$0] })
                if let sourcePrincipal = currentThread.providerAccountPrincipal {
                    excludedPrincipals.insert(sourcePrincipal)
                }
                let resolution = await self.resolveCodexPrincipal(
                    for: liveDestination,
                    excludingPrincipals: excludedPrincipals,
                    sourceHasPrincipal: currentThread.providerAccountPrincipal != nil,
                    workDirectory: workDir,
                    app: app
                )
                guard resolution.allowed else { return nil }
                selectedPrincipal = resolution.principal
            }
            guard !runtime.isRunning, runtime.turns.last?.id == sourceTurnID,
                  runtime.continuationCheckpoint?.approvedHandoff == nil,
                  app.thread(threadID)?.providerAccountID == sourceAccountID,
                  !app.providers.sharesIdentity(liveDestination, with: sourceAccountID),
                  self.canContinue(on: liveDestination, from: threadID, requireUsage: verifyWorkspace) else { return nil }

            self.stop(threadID)
            self.reserveSwitchAccount(liveDestination.id, sourceThreadID: threadID)
            defer { self.releaseSwitchAccount(liveDestination.id, sourceThreadID: threadID) }

            let ownerSessionID = currentThread.providerSessionID ?? "pre-session-\(threadID.uuidString.lowercased())"
            let existingCheckpoint = runtime.continuationCheckpoint
            let expectedOwner = ContinuationCheckpoint.Owner(
                provider: currentThread.provider,
                accountID: sourceAccountID,
                providerSessionID: ownerSessionID,
                principal: currentThread.providerAccountPrincipal
            )
            let baseCheckpoint: ContinuationCheckpoint
            if let existing = existingCheckpoint,
               existing.state == .waiting,
               existing.owner == expectedOwner,
               existing.sourceTurnID == sourceTurnID,
               existing.pendingHandoff == nil,
               existing.approvedHandoff == nil {
                baseCheckpoint = existing
            } else {
                baseCheckpoint = ContinuationCheckpoint(
                    id: UUID(),
                    sourceTurnID: sourceTurnID,
                    provider: currentThread.provider,
                    accountID: sourceAccountID,
                    providerSessionID: ownerSessionID,
                    waitDeadline: nil,
                    expiresAt: nil,
                    principal: currentThread.providerAccountPrincipal
                )
            }

            let completedTools = self.completedToolCount(in: runtime, turnID: sourceTurnID)
            let unmergedFiles = app.hydraUnmergedFileCount(of: threadID)
            guard let destID = await self.executeHandoff(
                runtime: runtime,
                threadID: threadID,
                destinationThreadID: UUID(),
                sourceThread: currentThread,
                project: project,
                baseCheckpoint: baseCheckpoint,
                existingCheckpoint: existingCheckpoint,
                destination: liveDestination,
                selectedPrincipal: selectedPrincipal,
                completedTools: completedTools,
                gitState: gitState,
                priorVisited: priorVisited,
                extraPrompt: userPrompt,
                attachmentCount: attachments.count,
                unmergedFiles: unmergedFiles,
                noticeMessage: "Switched manually to \(liveDestination.title) to continue this chat.",
                notifyLimit: false,
                forceSelectDestination: true
            ) else {
                return nil
            }
            app.providers.useAccount(liveDestination, scopedProjectID: nil, scopedThreadID: destID)
            let destRuntime = app.runtime(for: destID)
            await destRuntime.ensureLoaded()
            await destRuntime.sendHandoffTurnIfReady(attachments: attachments)
            return destID
        }
    }

    private func executeHandoff(
        runtime: ThreadRuntime,
        threadID: UUID,
        destinationThreadID: UUID,
        sourceThread: ChatThread,
        project: Project,
        baseCheckpoint: ContinuationCheckpoint,
        existingCheckpoint: ContinuationCheckpoint?,
        destination: ProviderAccount,
        selectedPrincipal: ProviderAccountPrincipal?,
        completedTools: Int,
        gitState: String,
        priorVisited: [UUID],
        extraPrompt: String?,
        attachmentCount: Int = 0,
        unmergedFiles: Int,
        noticeMessage: String,
        notifyLimit: Bool,
        playSwitchedSound: Bool = false,
        forceSelectDestination: Bool
    ) async -> UUID? {
        guard let app, let sourceAccountID = baseCheckpoint.accountID else { return nil }
        let providerAccounts = app.providers.accounts.accounts(for: baseCheckpoint.provider)
        let accountPaths = providerAccounts.compactMap(\.home)
        let secrets = [baseCheckpoint.providerSessionID] + accountPaths
        let objective = AutoSwitchDraftBuilder.objective(
            fromSourcePrompt: runtime.autoSwitchSourcePrompt,
            earlierPrompt: runtime.autoSwitchEarlierPrompt,
            assistantSummary: runtime.autoSwitchAssistantSummary,
            threadTitle: sourceThread.title,
            extraPrompt: extraPrompt,
            attachmentCount: attachmentCount,
            unmergedFiles: unmergedFiles,
            excluding: secrets
        )
        let queuedText = destinationThreadID == threadID ? runtime.autoSwitchFollowUpsText : nil
        let remaining = AutoSwitchDraftBuilder.remainingWork(
            completedTools: completedTools,
            followUpText: queuedText,
            unmergedFiles: unmergedFiles,
            excluding: secrets
        )
        let visited = AutoSwitchDraftBuilder.mergedVisitedAccounts(
            sourceAccountID: sourceAccountID,
            existing: priorVisited
        )
        guard let proposed = LimitHandoff(
            sourceThreadID: threadID,
            checkpointID: baseCheckpoint.id,
            provider: baseCheckpoint.provider,
            sourceAccountID: sourceAccountID,
            completedTools: completedTools,
            gitState: gitState
        ).intent(
            to: destination.id,
            destinationThreadID: destinationThreadID,
            objective: objective,
            remaining: remaining,
            sourceProviderSessionID: baseCheckpoint.providerSessionID,
            accountHomePaths: accountPaths,
            autoStart: true,
            requiresAttachmentReview: attachmentCount > 0,
            visitedAccountIDs: visited,
            destinationPrincipal: selectedPrincipal
        ) else {
            return nil
        }

        // পুরো কিউ একই বার্তায় না থাকলে মূল চ্যাটেই রেখে দিই।
        if proposed.continuesInSourceThread, !runtime.followUps.isEmpty {
            guard let queuedText, remaining.hasSuffix(" Queued follow-up requests: \(queuedText)"),
                  proposed.draftText.contains("\n\nRemaining work: \(remaining)\n\nSource Git state:") else { return nil }
        }
        var approved = baseCheckpoint
        guard let intent = approved.approveHandoff(proposed, expectedOwner: baseCheckpoint.owner),
              await runtime.writeContinuation(approved, replacing: existingCheckpoint),
              let committed = runtime.continuationCheckpoint,
              committed.approvedHandoff == intent else {
            return nil
        }
        let destinationExistedBefore = (app.thread(intent.destinationThreadID) != nil)
        let created = await establishHandoffDestination(
            runtime, checkpoint: committed, intent: intent, projectID: project.id,
            forceSelectDestination: forceSelectDestination
        )
        guard created else {
            if !intent.continuesInSourceThread, !destinationExistedBefore, let currentApp = self.app, currentApp.thread(intent.destinationThreadID) != nil {
                currentApp.delete(intent.destinationThreadID, removeWorktree: false)
            }
            return nil
        }
        notice(threadID, .info, noticeMessage, checkpoint: runtime.continuationCheckpoint ?? committed)
        if playSwitchedSound {
            let played = app.playSoundCue(.accountSwitched)
            if notifyLimit { notifyUsageLimit(threadID, emitSound: false, silentBannerIfSoundPlayed: played) }
        } else if notifyLimit {
            notifyUsageLimit(threadID)
        }
        return intent.destinationThreadID
    }

    func approveHandoff(_ handoff: LimitHandoff, to accountID: UUID, objective: String, remaining: String) async -> UUID? {
        guard let app, !objective.trimmed.isEmpty, accountID != handoff.sourceAccountID,
              let destination = app.providers.accounts.account(accountID), destination.provider == handoff.provider,
              app.providers.isLiveAccount(destination),
              app.providers.accountState(accountID).auth != .signedOut,
              !sharesDepletedWorkspace(accountID, with: handoff.sourceThreadID),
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

    private func establishHandoffDestination(
        _ runtime: ThreadRuntime,
        checkpoint: ContinuationCheckpoint,
        intent: ContinuationHandoffIntent,
        projectID: UUID,
        forceSelectDestination: Bool = false
    ) async -> Bool {
        guard let app, intent.sourceThreadID == runtime.threadID, checkpoint.approvedHandoff == intent else { return false }
        if checkpoint.pendingHandoff == nil {
            guard app.thread(intent.destinationThreadID) != nil else { return false }
            if !intent.continuesInSourceThread, intent.autoStart, forceSelectDestination || app.selectedThreadID == nil || app.selectedThreadID == intent.sourceThreadID {
                app.selectedThreadID = intent.destinationThreadID
            }
            return true
        }
        guard await app.ensureHandoffDestination(intent, projectID: projectID) else { return false }
        var completed = checkpoint
        guard completed.markHandoffDraftCreated(destinationThreadID: intent.destinationThreadID) else { return false }
        let recorded = await runtime.writeContinuation(completed, replacing: checkpoint)
        if recorded {
            outcomes[runtime.threadID] = .handedOff(intent.destinationThreadID)
            if !intent.continuesInSourceThread, intent.autoStart, forceSelectDestination || app.selectedThreadID == nil || app.selectedThreadID == intent.sourceThreadID {
                app.selectedThreadID = intent.destinationThreadID
            }
        }
        return recorded
    }

    private func recoverHandoff(_ runtime: ThreadRuntime, checkpoint: ContinuationCheckpoint,
                                intent: ContinuationHandoffIntent, projectID: UUID) async -> Bool {
        guard await establishHandoffDestination(runtime, checkpoint: checkpoint, intent: intent, projectID: projectID),
              let app else { return false }
        if intent.autoStart {
            await dispatchVerifiedAutoStart(intent: intent, projectID: projectID, app: app)
        }
        return true
    }

    private func dispatchVerifiedAutoStart(
        intent: ContinuationHandoffIntent,
        projectID: UUID,
        app: AppModel
    ) async {
        let destination = app.runtime(for: intent.destinationThreadID)
        await destination.ensureLoaded()
        guard destination.canSendHandoffTurn(intent),
              let destThread = app.thread(intent.destinationThreadID), !destThread.isArchived else { return }
        func holdDraft(_ message: String) {
            if case .notice(let previous)? = destination.entries.last?.item.content, previous.message == message { return }
            destination.rehearse(.notice(Notice(level: .warning, message: message)))
        }
        guard !intent.requiresAttachmentReview else {
            holdDraft("This recovered draft needs its original files. Reattach them and review the message before sending.")
            return
        }
        guard let destAccount = app.providers.accounts.account(intent.destinationAccountID),
              destAccount.provider == intent.destinationProvider,
              app.providers.isLiveAccount(destAccount) else {
            holdDraft("This recovered draft was left unsent because the destination account is unavailable.")
            return
        }
        if destAccount.provider == .codex {
            let source = app.runtime(for: intent.sourceThreadID)
            await source.ensureLoaded()
            guard let checkpoint = source.continuationCheckpoint, checkpoint.approvedHandoff == intent,
                  let sourceID = checkpoint.accountID else { return }
            if source.lastTurnHitWorkspaceLimit {
                await refreshWorkspaceTarget(destAccount, sourceID: sourceID, app: app)
            } else {
                await performSingleAccountRefresh(destAccount)
            }
        } else {
            await performSingleAccountRefresh(destAccount)
        }
        guard destination.canSendHandoffTurn(intent) else { return }
        guard !sharesDepletedWorkspace(destAccount.id, with: intent.sourceThreadID) else {
            holdDraft("This draft was left unsent because the destination shares a workspace that is out of credits.")
            return
        }
        let currentNow = now()
        let state = app.providers.accountState(destAccount.id)
        guard app.providers.isLiveAccount(destAccount), case .signedIn = state.auth, !state.checkFailed else {
            holdDraft("Could not verify the destination account. Check sign-in before sending this recovered draft.")
            return
        }
        guard !state.isExhausted, !accountCooldowns.isLimited(destAccount.id, at: currentNow) else {
            holdDraft("This recovered draft was left unsent because the destination account is low on quota.")
            return
        }
        if PlanLimitsReader.exposesLimits(destAccount.provider) {
            guard let observed = state.usageObservedAt,
                  observed <= currentNow.addingTimeInterval(AutoSwitchPolicy.maxClockSkewTolerance),
                  currentNow.timeIntervalSince(observed) <= AutoSwitchPolicy.maxUsageAge,
                  let peak = state.peakPercent, peak.isFinite, peak >= 0,
                  peak < AutoSwitchPolicy.maxEligiblePeakPercent else {
                holdDraft("Check the destination account’s quota before sending this recovered draft.")
                return
            }
        }
        if destAccount.provider == .codex, let expectedPrincipal = intent.destinationPrincipal {
            let directory = URL(fileURLWithPath: destThread.worktreePath ?? app.project(projectID)?.path ?? "", isDirectory: true)
            let matches = await app.providers.confirmsContinuationAccount(destAccount, matching: expectedPrincipal, directory: directory)
            guard matches else {
                holdDraft("Sign in to the assigned destination account before sending this recovered draft.")
                return
            }
        }
        guard canContinue(on: destAccount, from: intent.sourceThreadID, requireUsage: false) else { return }
        await destination.sendHandoffTurnIfReady(expected: intent)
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
                if intent.continuesInSourceThread, !app.settings.autoSwitchAccountOnLimit { continue }
                let runtime = app.runtime(for: id)
                await runtime.ensureLoaded()
                guard runtime.continuationCheckpoint == restored else { continue }
                _ = await recoverHandoff(runtime, checkpoint: restored, intent: intent, projectID: source.projectID)
                continue
            }
            if let intent = restored.approvedHandoff, intent.autoStart,
               app.settings.autoSwitchAccountOnLimit,
               let destThread = app.thread(intent.destinationThreadID),
               !destThread.isArchived, intent.continuesInSourceThread || destThread.lastStatus == nil {
                await dispatchVerifiedAutoStart(intent: intent, projectID: source.projectID, app: app)
            }
            switch restored.state {
            case .cancelled, .completed: continue
            case .waiting, .claimed: break
            }
            let runtime = app.runtime(for: id)
            await runtime.ensureLoaded()
            guard waitTokens[id] == nil, runtime.continuationCheckpoint == restored else { continue }
            // সময়ভিত্তিক কোটা ফিরলেও ওয়ার্কস্পেসের ক্রেডিট ফেরার নিশ্চয়তা নেই।
            if restored.state == .waiting, restored.provider == .codex,
               runtime.turns.last?.id == restored.sourceTurnID, runtime.lastTurnHitWorkspaceLimit { continue }
            begin(id) { [weak self, weak runtime] token in
                guard let self, let runtime else { return }
                var checkpoint = restored
                if restored.state == .waiting, restored.waitDeadline == nil, runtime.followUps.isEmpty,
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
        return resetTime(in: limits)
    }

    private func resetTime(in limits: PlanLimits?) -> Date? {
        guard limits?.workspaceCreditsDepleted != true else { return nil }
        let date = now()
        return limits?.windows
            .filter { $0.percent.isFinite && $0.percent >= 95 && ($0.resetsAt ?? .distantPast) > date }
            .compactMap(\.resetsAt).max()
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

    private func notifyUsageLimit(_ id: UUID, emitSound: Bool = true, silentBannerIfSoundPlayed: Bool = false) {
        guard let app, app.thread(id) != nil else { return }
        let played = emitSound ? app.playSoundCue(.usageLimit) : silentBannerIfSoundPlayed
        guard app.settings.notifyWhenFinished else { return }
        guard !NSApp.isActive || app.selectedThreadID != id else { return }
        app.notify(threadID: id, event: .usageLimitReached, sound: app.notificationSound(for: .usageLimit, chimed: played))
    }

    static func format(_ date: Date) -> String { UsageLimitSignal.format(date) }
}
