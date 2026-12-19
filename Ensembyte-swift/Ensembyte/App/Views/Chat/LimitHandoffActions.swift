/**
 * [INPUT]: Reads the active limit checkpoint, visited accounts for the displayed thread and confirmed account checks from AppModel.
 * [OUTPUT]: Filters fresh targets for the displayed chat, scopes selections to that chat and distinguishes workspace credits from usage limits.
 * [POS]: চলতি নোটিশ আর কম্পোজারে অ্যাকাউন্ট বদলের নিয়ন্ত্রণ দেখায়। বোতাম চাপার সময়ের ড্রাফট পাঠায়।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

enum LimitContinueTargetResolver {
    static func isCurrentNotice(_ checkpointID: UUID?, waitingID: UUID?) -> Bool {
        checkpointID == nil || checkpointID == waitingID
    }

    @MainActor
    static func isFresh(_ state: ProviderAccountState, provider: ProviderKind, now: Date) -> Bool {
        guard case .signedIn = state.auth, !state.needsSignIn, !state.isExhausted, !state.checkFailed else { return false }
        guard PlanLimitsReader.exposesLimits(provider) else { return true }
        guard let observed = state.usageObservedAt, let peak = state.peakPercent,
              peak.isFinite, peak >= 0, peak < AutoSwitchPolicy.maxEligiblePeakPercent else { return false }
        let age = now.timeIntervalSince(observed)
        return age >= -AutoSwitchPolicy.maxClockSkewTolerance && age <= AutoSwitchPolicy.maxUsageAge
    }

    @MainActor
    static func eligibleTargets(
        for provider: ProviderKind, excluding sourceAccountID: UUID?, in model: AppModel, threadID: UUID? = nil
    ) -> [ProviderAccount] {
        let runtime = (threadID ?? model.selectedThreadID).flatMap { model.existingRuntime(for: $0) }
        let source = runtime.flatMap { $0.thread?.providerAccountID == sourceAccountID ? $0 : nil }
        let visited = source?.handoffVisitedAccountIDs ?? []
        guard visited.count < AutoSwitchPolicy.maxHopCount else { return [] }
        let registry = model.providers
        let now = registry.accountObservationNow()
        return registry.accounts.accounts(for: provider).filter { account in
            guard !visited.contains(account.id), registry.isLiveAccount(account),
                  !registry.sharesIdentity(account, with: sourceAccountID),
                  !model.autoContinue.isAccountLimited(account.id),
                  isFresh(registry.accountState(account.id), provider: provider, now: now) else { return false }
            if let source, model.autoContinue.sharesDepletedWorkspace(account.id, with: source.threadID) { return false }
            return true
        }
    }

    @MainActor
    static func preferredTarget(
        for provider: ProviderKind, excluding sourceAccountID: UUID?, in model: AppModel, threadID: UUID? = nil
    ) -> ProviderAccount? {
        let targets = eligibleTargets(for: provider, excluding: sourceAccountID, in: model, threadID: threadID)
        let registry = model.providers
        if let active = registry.accounts.activeAccount(for: provider),
           let matching = targets.first(where: { $0.id == active.id }) { return matching }
        return targets.min {
            (registry.accountState($0.id).peakPercent ?? 0) < (registry.accountState($1.id).peakPercent ?? 0)
        }
    }

    @MainActor
    static func blockedThread(for provider: ProviderKind, in model: AppModel) -> ChatThread? {
        guard let thread = model.selectedThread, thread.provider == provider,
              !thread.isHydraHead, !thread.isArchived, thread.providerAccountID != nil,
              !model.autoContinue.hasActiveHydraTeam(thread.id),
              let runtime = model.existingRuntime(for: thread.id), runtime.lastTurnHitLimit,
              runtime.continuationCheckpoint?.approvedHandoff == nil else { return nil }
        return thread
    }

    @MainActor
    static func canSelect(_ account: ProviderAccount, in model: AppModel) -> Bool {
        let registry = model.providers
        let state = registry.accountState(account.id)
        guard registry.isLiveAccount(account), !state.needsSignIn, !state.isWaitingForSignIn else { return false }
        guard let blocked = blockedThread(for: account.provider, in: model) else {
            return registry.accounts.activeAccount(for: account.provider)?.id != account.id
        }
        // ডিফল্ট আর আটকে থাকা চ্যাটের মালিক আলাদা হলে ডিফল্টটিও আবার বেছে নেওয়া যায়।
        return eligibleTargets(for: account.provider, excluding: blocked.providerAccountID, in: model, threadID: blocked.id)
            .contains { $0.id == account.id }
    }

    @MainActor
    static func selectAccount(_ account: ProviderAccount, in model: AppModel) {
        guard canSelect(account, in: model) else { return }
        let thread = model.selectedThread
        model.providers.useAccount(account, scopedProjectID: thread?.projectID,
                                   scopedThreadID: thread?.provider == account.provider ? thread?.id : nil)
    }

    static func bannerMessage(source: String, selected: String?, workspaceBlocked: Bool, hasTarget: Bool) -> String {
        let reason = workspaceBlocked ? "The workspace for \(source) is out of credits." : "Usage limit reached on \(source)."
        if let selected { return "\(reason) Send will continue on \(selected)." }
        if hasTarget { return reason }
        return workspaceBlocked ? "\(reason) Choose an account in a different workspace or ask the owner to refill."
                                : "\(reason) No eligible account is available."
    }
}

struct LimitHandoffActions: View {
    @Environment(AppModel.self) private var model
    let threadID: UUID
    var checkpointID: UUID? = nil
    var showsStoppedActions: Bool = false
    @State private var preview: LimitHandoff?
    @State private var showingDraft = false
    @State private var selectedAccountID: UUID?
    @State private var objective = ""
    @State private var remaining = ""
    @State private var working = false

    private var checkpoint: ContinuationCheckpoint? {
        guard let checkpointID,
              let value = model.existingRuntime(for: threadID)?.continuationCheckpoint,
              value.id == checkpointID, value.state == .waiting else { return nil }
        return value
    }

    private var thread: ChatThread? { model.thread(threadID) }
    private var runtime: ThreadRuntime? { model.existingRuntime(for: threadID) }

    private var sourceAccountID: UUID? {
        checkpoint?.accountID ?? thread?.providerAccountID
    }

    private var activeProvider: ProviderKind? {
        checkpoint?.provider ?? thread?.provider
    }

    private var targets: [ProviderAccount] {
        guard let activeProvider else { return [] }
        return LimitContinueTargetResolver.eligibleTargets(for: activeProvider, excluding: sourceAccountID, in: model, threadID: threadID)
    }

    private var preferredTarget: ProviderAccount? {
        guard let activeProvider else { return nil }
        return LimitContinueTargetResolver.preferredTarget(for: activeProvider, excluding: sourceAccountID, in: model, threadID: threadID)
    }

    private var canContinueStoppedThread: Bool {
        guard showsStoppedActions, LimitContinueTargetResolver.isCurrentNotice(checkpointID, waitingID: checkpoint?.id),
              let runtime, let thread,
              !thread.isHydraHead, !thread.isArchived,
              !model.autoContinue.hasActiveHydraTeam(threadID) else { return false }
        return runtime.lastTurnHitLimit && preferredTarget != nil
    }

    var body: some View {
        if checkpoint != nil || canContinueStoppedThread {
            HStack {
                if let checkpoint {
                    Button("Cancel continuation") {
                        working = true
                        Task {
                            if !(await model.autoContinue.cancelWait(threadID, checkpointID: checkpoint.id)) {
                                model.showToast("The wait could not be cancelled. Review the thread before sending.")
                            }
                            working = false
                        }
                    }
                }
                if let preferred = preferredTarget {
                    Button("Continue on \(preferred.title)") {
                        working = true
                        Task {
                            if await model.autoContinue.continueStoppedThread(threadID, on: preferred.id) == nil {
                                model.showToast("Could not switch this chat to \(preferred.title). Review account status before retrying.")
                            }
                            working = false
                        }
                    }
                }
                if let checkpoint, !targets.isEmpty {
                    Button("Prepare handoff…") {
                        working = true
                        Task {
                            preview = await model.autoContinue.previewHandoff(threadID, checkpointID: checkpoint.id)
                            selectedAccountID = preferredTarget?.id ?? targets.first?.id
                            if let thread, let runtime {
                                let unmerged = model.hydraUnmergedFileCount(of: threadID)
                                objective = AutoSwitchDraftBuilder.objective(
                                    fromSourcePrompt: runtime.autoSwitchSourcePrompt,
                                    earlierPrompt: runtime.autoSwitchEarlierPrompt,
                                    assistantSummary: runtime.autoSwitchAssistantSummary,
                                    threadTitle: thread.title,
                                    unmergedFiles: unmerged
                                )
                                remaining = AutoSwitchDraftBuilder.remainingWork(
                                    completedTools: preview?.completedTools ?? 0,
                                    followUpText: runtime.autoSwitchFollowUpsText,
                                    unmergedFiles: unmerged
                                )
                            } else {
                                objective = ""
                                remaining = ""
                            }
                            showingDraft = preview != nil
                            working = false
                        }
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(working || model.autoContinue.isHandoffInFlight(for: threadID))
            .popover(isPresented: $showingDraft) {
                if let preview {
                    Form {
                        Picker("Destination account", selection: $selectedAccountID) {
                            Text("Choose an account").tag(nil as UUID?)
                            ForEach(targets) { account in
                                Text(verbatim: account.title).tag(Optional(account.id))
                            }
                        }
                        TextField("Objective", text: $objective, axis: .vertical)
                        TextField("Remaining work", text: $remaining, axis: .vertical)
                        Text("Completed tool operations: \(preview.completedTools)")
                        Text(verbatim: preview.gitState)
                        HStack {
                            Button("Dismiss") { showingDraft = false }
                            Spacer()
                            Button("Create unsent draft") {
                                guard let selectedAccountID else { return }
                                working = true
                                Task {
                                    let id = await model.autoContinue.approveHandoff(
                                        preview, to: selectedAccountID, objective: objective, remaining: remaining
                                    )
                                    if id == nil { model.showToast("The source checkpoint or account changed.") }
                                    showingDraft = false
                                    working = false
                                }
                            }
                            .disabled(selectedAccountID == nil || objective.trimmed.isEmpty || working)
                        }
                    }
                    .padding()
                    .frame(width: 360)
                }
            }
        }
    }
}

struct LegacySessionAccountPicker: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    @State private var selecting = false
    @State private var selectedAccountID: UUID?

    var body: some View {
        Button("Confirm conversation account…") { selecting = true }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .popover(isPresented: $selecting) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Choose the account that started this conversation.")
                    Picker("Original account", selection: $selectedAccountID) {
                        Text("Choose an account").tag(nil as UUID?)
                        ForEach(model.providers.accounts.accounts(for: thread.provider)) { account in
                            Text(verbatim: account.title).tag(Optional(account.id))
                        }
                    }
                    Button("Confirm account") {
                        guard let selectedAccountID else { return }
                        if model.confirmLegacySessionOwner(thread, accountID: selectedAccountID) {
                            selecting = false
                        } else {
                            model.showToast("The conversation or account is no longer available.")
                        }
                    }
                    .disabled(selectedAccountID == nil)
                }
                .padding()
                .frame(width: 300)
            }
    }
}

struct LimitContinueBanner: View {
    @Environment(AppModel.self) private var model
    let thread: ChatThread
    let runtime: ThreadRuntime
    let sourceAccountID: UUID
    @State private var working = false

    private var sourceTitle: String {
        model.providers.accounts.account(sourceAccountID)?.title ?? thread.provider.displayName
    }

    private var preferredTarget: ProviderAccount? {
        LimitContinueTargetResolver.preferredTarget(
            for: thread.provider,
            excluding: sourceAccountID,
            in: model,
            threadID: thread.id
        )
    }

    var body: some View {
        let preferred = preferredTarget
        let selected = preferred.flatMap { runtime.manualSwitchTargetAfterLimit() == $0.id ? $0.title : nil }
        let workspaceBlocked = runtime.lastTurnHitWorkspaceLimit
            || model.providers.accountState(sourceAccountID).limits?.workspaceCreditsDepleted == true
        HStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Chrome.warning)
            Text(verbatim: LimitContinueTargetResolver.bannerMessage(
                source: sourceTitle, selected: selected, workspaceBlocked: workspaceBlocked, hasTarget: preferred != nil
            ))
            .font(.system(.caption))
            .foregroundStyle(Chrome.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let preferred {
                Button("Continue on \(preferred.title)") {
                    let submitted = runtime.draft
                    working = true
                    Task {
                        let handoff = await model.autoContinue.continueStoppedThread(
                            thread.id, on: preferred.id, submitting: submitted
                        )
                        if handoff == nil {
                            model.showToast("Could not switch this chat to \(preferred.title). Check account status.")
                        }
                        working = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(working || model.autoContinue.isHandoffInFlight(for: thread.id))
            } else {
                Button("Refresh") {
                    working = true
                    Task {
                        defer { working = false }
                        await model.providers.refreshAccounts(thread.provider)
                    }
                }
                .controlSize(.small)
                .disabled(working)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Chrome.warning.opacity(0.10))
        )
        .task(id: thread.id) {
            await model.providers.refreshAccounts(thread.provider, force: false)
        }
    }
}
