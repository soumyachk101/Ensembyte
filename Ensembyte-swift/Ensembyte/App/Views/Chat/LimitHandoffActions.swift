/**
 * [INPUT]: Reads the active limit checkpoint, visited accounts for the displayed thread and confirmed account checks from AppModel.
 * [OUTPUT]: Renders one-click continuation onto healthy accounts, wait cancellation, pre-populated handoff approval, and the composer limit banner.
 * [POS]: চলতি নোটিশ আর কম্পোজারেই অ্যাকাউন্ট বদলের নিয়ন্ত্রণ দেখায়।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

enum LimitContinueTargetResolver {
    static func isCurrentNotice(_ checkpointID: UUID?, waitingID: UUID?) -> Bool {
        checkpointID == nil || checkpointID == waitingID
    }

    @MainActor
    static func eligibleTargets(for provider: ProviderKind, excluding sourceAccountID: UUID?, in model: AppModel) -> [ProviderAccount] {
        model.providers.accounts.accounts(for: provider).filter { account in
            let state = model.providers.accountState(account.id)
            guard case .signedIn = state.auth else { return false }
            return !model.providers.sharesIdentity(account, with: sourceAccountID)
                && !state.isLimitReached
                && !state.isExhausted
                && !state.checkFailed
                && !model.autoContinue.isAccountLimited(account.id)
        }
    }

    @MainActor
    static func preferredTarget(
        for provider: ProviderKind, excluding sourceAccountID: UUID?, in model: AppModel, threadID: UUID? = nil
    ) -> ProviderAccount? {
        let runtime = (threadID ?? model.selectedThreadID).flatMap { model.existingRuntime(for: $0) }
        let visited = runtime?.thread?.providerAccountID == sourceAccountID ? runtime?.handoffVisitedAccountIDs ?? [] : []
        guard visited.count < AutoSwitchPolicy.maxHopCount else { return nil }
        let targets = eligibleTargets(for: provider, excluding: sourceAccountID, in: model)
        if let active = model.providers.accounts.activeAccount(for: provider),
           !visited.contains(active.id), targets.contains(where: { $0.id == active.id }) {
            let state = model.providers.accountState(active.id)
            let exposesLimits = PlanLimitsReader.exposesLimits(provider)
            if !exposesLimits {
                return active
            }
            if let observedAt = state.usageObservedAt,
               Date.now.timeIntervalSince(observedAt) <= AutoSwitchPolicy.maxUsageAge,
               let peak = state.peakPercent, peak.isFinite, peak >= 0,
               peak < AutoSwitchPolicy.maxEligiblePeakPercent {
                return active
            }
        }
        return model.providers.healthyAlternateAccount(
            for: provider,
            excluding: sourceAccountID,
            coolingDown: { visited.contains($0) || model.autoContinue.isAccountLimited($0) }
        )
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
        return LimitContinueTargetResolver.eligibleTargets(for: activeProvider, excluding: sourceAccountID, in: model)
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
        let activeMatches = preferred.map { $0.id == model.providers.accounts.activeAccount(for: thread.provider)?.id } ?? false
        HStack(spacing: 10) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Chrome.warning)
            if let preferred {
                Text(
                    activeMatches && runtime.manualSwitchTargetAfterLimit() == preferred.id
                        ? "Switched to \(preferred.title) — send or click to continue from \(sourceTitle)."
                        : "Usage limit reached on \(sourceTitle)."
                )
                .font(.system(.caption))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(2)
                Spacer(minLength: 8)
                Button("Continue on \(preferred.title)") {
                    working = true
                    Task {
                        let extra = runtime.draft.outgoingText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let attachments = runtime.draft.attachments
                        let handoff = await model.autoContinue.continueStoppedThread(
                            thread.id,
                            on: preferred.id,
                            userPrompt: extra.isEmpty ? nil : extra,
                            attachments: attachments
                        )
                        if handoff == nil {
                            model.showToast("Could not switch this chat to \(preferred.title). Check account status.")
                        } else if !extra.isEmpty || !attachments.isEmpty {
                            runtime.draft = ComposerDraft()
                        }
                        working = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(working || model.autoContinue.isHandoffInFlight(for: thread.id))
            } else {
                Text("Usage limit reached on \(sourceTitle). No eligible account is available for this continuation.")
                    .font(.system(.caption))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(2)
                Spacer(minLength: 0)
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
