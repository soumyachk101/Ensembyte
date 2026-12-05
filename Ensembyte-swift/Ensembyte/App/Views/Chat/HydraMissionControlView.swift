/**
 * [INPUT]: Reads the live Hydra runtime, committed journals, and AppModel orphan recovery state.
 * [OUTPUT]: Presents paged goals, keyboard and VoiceOver dependency navigation, dense-graph task summaries, Reduce Motion scrolling, evidence, and ownership-revalidated worktree actions.
 * [POS]: Routes live controls through the lead runtime and orphan/worktree actions through AppModel's scoped authorization checks.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

struct HydraMissionControlView: View {
    private enum EntryControl: Hashable {
        case leadPicker, refreshGoals
    }

    @Environment(AppModel.self) private var model
    @FocusState private var focusedControl: EntryControl?
    @State private var journalIDs: [UUID] = []
    @State private var selectedLeadID: UUID?
    @State private var page = 0
    @State private var refresh = 0
    @State private var isLoading = true
    @State private var failure: String?
    private let focusesOnEntry: Bool
    private let scrollProxy: ScrollViewProxy

    init(focusesOnEntry: Bool = false, scrollProxy: ScrollViewProxy) {
        self.focusesOnEntry = focusesOnEntry
        self.scrollProxy = scrollProxy
    }

    var body: some View {
        ChromeSection(title: "Hydra Mission Control") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    if !journalIDs.isEmpty {
                        Picker("Lead chat", selection: $selectedLeadID) {
                            ForEach(HydraMissionControlSnapshot.page(journalIDs, index: page), id: \.self) { id in
                                Text(model.thread(id)?.title ?? "Orphaned goal \(id.uuidString.prefix(8))").tag(Optional(id))
                            }
                        }
                        .focused($focusedControl, equals: .leadPicker)
                    }
                    if isLoading {
                        ProgressView("Reading goal journals").controlSize(.small)
                    }
                    Spacer()
                    Button { refresh += 1 } label: {
                        Label("Refresh goals", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(isLoading)
                    .focused($focusedControl, equals: .refreshGoals)
                }
                if journalIDs.count > HydraMissionControlSnapshot.pageSize {
                    let pageCount = HydraMissionControlSnapshot.pageCount(for: journalIDs.count)
                    HStack(spacing: 10) {
                        Button("Previous goals") { movePage(-1) }
                            .disabled(page == 0 || isLoading)
                            .accessibilityHint("Shows the previous page of saved Hydra goals")
                        Text("Page \(page + 1) of \(pageCount)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Next goals") { movePage(1) }
                            .disabled((page + 1) * HydraMissionControlSnapshot.pageSize >= journalIDs.count || isLoading)
                            .accessibilityHint("Shows the next page of saved Hydra goals")
                    }
                    .controlSize(.small)
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.secondary)
                } else if !isLoading && journalIDs.isEmpty {
                    Text("No saved Hydra goals").font(.callout).foregroundStyle(.secondary)
                }
                if let selectedLeadID {
                    HydraMissionGoalView(leadID: selectedLeadID, refresh: refresh, scrollProxy: scrollProxy)
                        .id(selectedLeadID)
                }
            }
            .padding(12)
        }
        .task(id: refresh) { await loadInventory() }
        .onChange(of: isLoading) { _, isLoading in
            guard focusesOnEntry, !isLoading, refresh == 0 else { return }
            focusedControl = failure == nil && !journalIDs.isEmpty ? .leadPicker : .refreshGoals
        }
    }

    private func loadInventory() async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let ids = try await model.hydraGoalStore.leadThreadIDs()
            try Task.checkCancellation()
            journalIDs = HydraMissionControlSnapshot.prioritizedLeadIDs(ids, current: model.selectedThreadID)
            if let selectedLeadID, let index = journalIDs.firstIndex(of: selectedLeadID) {
                page = index / HydraMissionControlSnapshot.pageSize
            } else {
                page = 0
                selectedLeadID = journalIDs.first
            }
            failure = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func movePage(_ offset: Int) {
        page += offset
        selectedLeadID = HydraMissionControlSnapshot.page(journalIDs, index: page).first
    }
}

private struct HydraMissionGoalView: View {
    private enum Action {
        case pause, resume, cancel(UUID), retry(String)
    }

    @Environment(AppModel.self) private var model
    @State private var diskCheckpoint: HydraGoalCheckpoint?
    @State private var failure: String?
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var isConfirmingCancel = false
    @State private var cancellationTarget: UUID?

    let leadID: UUID
    let refresh: Int
    let scrollProxy: ScrollViewProxy

    private var lead: ChatThread? {
        guard let thread = model.thread(leadID), !thread.isHelper, !thread.isArchived else { return nil }
        return thread
    }

    var body: some View {
        let thread = model.thread(leadID)
        let runtime = lead == nil ? nil : model.existingRuntime(for: leadID)
        let liveCheckpoint = runtime?.persistedHydraGoal
        let recovery = HydraMissionControlSnapshot.canOfferOrphanRecovery(for: thread)
            ? model.orphanHydraRecoveries.first { $0.id == leadID } : nil
        Group {
            if let failure = runtime?.hydraGoalJournalFailure ?? failure {
                Label(failure, systemImage: "exclamationmark.triangle").font(.caption)
            }
            if let checkpoint = liveCheckpoint ?? diskCheckpoint {
                let snapshot = HydraMissionControlSnapshot(checkpoint: checkpoint)
                let orphanCheckpoint = snapshot.orphanRecoveryCheckpoint(lead: thread, current: recovery?.checkpoint)
                let controlsAvailable = liveCheckpoint != nil && runtime?.hydraGoalJournalFailure == nil && failure == nil
                let recoveryMatches = recovery?.checkpoint.map { $0 == checkpoint } ?? true
                let authoritativeCheckpoint: HydraGoalCheckpoint? =
                    runtime?.hydraGoalJournalFailure == nil && failure == nil && recoveryMatches
                    ? (liveCheckpoint ?? (isLoading ? nil : diskCheckpoint))
                    : nil
                goal(snapshot, controlsAvailable: controlsAvailable, authoritativeCheckpoint: authoritativeCheckpoint,
                     recovery: recovery, orphanCheckpoint: failure == nil && !isLoading ? orphanCheckpoint : nil)
                    .id(checkpoint.id)
                    .confirmationDialog(
                        "Cancel this Hydra goal?", isPresented: $isConfirmingCancel,
                        presenting: cancellationTarget
                    ) { confirmedGoalID in
                        Button("Cancel goal", role: .destructive) { perform(.cancel(confirmedGoalID), for: checkpoint) }
                        Button("Keep goal", role: .cancel) {}
                    } message: { _ in
                        Text("Pending work will stop. Existing worktrees remain available for inspection.")
                    }
            } else if isLoading {
                ProgressView("Reading checkpoint").controlSize(.small)
            } else if failure == nil {
                Text("The checkpoint is unavailable. Refresh goals to update the list.")
                    .font(.caption)
            }
        }
        .task(id: refresh) { await loadCheckpoint() }
    }

    private func goal(
        _ snapshot: HydraMissionControlSnapshot, controlsAvailable: Bool,
        authoritativeCheckpoint: HydraGoalCheckpoint?,
        recovery: AppModel.OrphanHydraRecovery?, orphanCheckpoint: HydraGoalCheckpoint?
    ) -> some View {
        let checkpoint = snapshot.checkpoint
        return VStack(alignment: .leading, spacing: 10) {
            Text(checkpoint.objective)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .textSelection(.enabled)
            Text("Checkpoint \(checkpoint.revision) · \(checkpoint.createdAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary)
            if checkpoint.requiresRecovery {
                Label("Interrupted work needs review", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Chrome.danger)
            } else if checkpoint.isCancelled {
                Text("Goal cancelled")
            } else if checkpoint.isPaused {
                Text("Goal paused")
            } else if checkpoint.isComplete {
                Text("Goal complete")
            } else if checkpoint.isTerminal {
                Text("Goal ended")
            } else {
                Text("Goal in progress")
            }
            Text(snapshot.summary.summaryLine)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if lead != nil {
                    Button("Open lead chat") { navigateToLead() }
                    Button("Review changes") { openChanges() }
                }
                if controlsAvailable {
                    if snapshot.canPause { Button("Pause") { perform(.pause, for: checkpoint) } }
                    if snapshot.canResume { Button("Resume") { perform(.resume, for: checkpoint) } }
                    if snapshot.canCancel {
                        Button("Cancel goal") {
                            cancellationTarget = checkpoint.id
                            isConfirmingCancel = true
                        }
                    }
                }
                if isWorking { ProgressView("Updating goal").controlSize(.small) }
            }
            .controlSize(.small)
            .disabled(isWorking)
            if lead != nil && !controlsAvailable && recovery == nil && !isLoading && failure == nil {
                Text("Open the lead chat to pause, resume, cancel, or retry this goal.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let recovery {
                orphanRecovery(recovery, checkpoint: orphanCheckpoint)
            }
            HydraMissionTaskGraphView(snapshot: snapshot, authoritativeCheckpoint: authoritativeCheckpoint,
                                      leadID: leadID, scrollProxy: scrollProxy,
                                      canRetry: controlsAvailable && snapshot.canRetry && !isWorking,
                                      onRefresh: { await loadCheckpoint() }) { taskID in
                perform(.retry(taskID), for: checkpoint)
            }
            evidence(checkpoint)
        }
    }

    @ViewBuilder
    private func orphanRecovery(_ recovery: AppModel.OrphanHydraRecovery, checkpoint: HydraGoalCheckpoint?) -> some View {
        let isRecovering = model.orphanHydraActionsInProgress.contains(recovery.id)
        if let checkpoint {
            HydraGoalRecoveryView(
                checkpoint: checkpoint,
                onCancel: {
                    Task {
                        guard canActOnOrphan(checkpoint) else { return }
                        if await model.cancelOrphanHydraGoal(checkpoint) { await loadCheckpoint() }
                    }
                },
                onVerifyPublication: { operationID, requestURL in
                    guard canActOnOrphan(checkpoint) else { return false }
                    let verified = await model.reconcileOrphanHydraPublication(
                        checkpoint, operationID: operationID, requestURL: requestURL
                    )
                    if verified { await loadCheckpoint() }
                    return verified
                },
                onInspect: {
                    guard canActOnOrphan(checkpoint) else { return false }
                    return await model.inspectOrphanHydraGoal(checkpoint)
                },
                onPreserve: {
                    Task {
                        guard canActOnOrphan(checkpoint) else { return }
                        await model.preserveOrphanHydraGoal(checkpoint)
                    }
                },
                isWorking: isRecovering
            )
            .id(checkpoint.revision)
        } else if isRecovering {
            ProgressView("Reading Hydra journal").controlSize(.small)
        } else if !isLoading {
            Button("Refresh checkpoint") {
                Task {
                    await model.refreshOrphanHydraGoal(recovery.id)
                    await loadCheckpoint()
                }
            }
            .controlSize(.small)
        }
        if let status = recovery.status {
            Text(status).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func canActOnOrphan(_ checkpoint: HydraGoalCheckpoint) -> Bool {
        guard HydraMissionControlSnapshot.canOfferOrphanRecovery(for: model.thread(leadID)),
              let current = model.orphanHydraRecoveries.first(where: { $0.id == leadID })?.checkpoint,
              current == checkpoint else {
            model.showToast("The Hydra checkpoint changed. Refresh it before continuing.")
            return false
        }
        return true
    }

    @ViewBuilder
    private func evidence(_ checkpoint: HydraGoalCheckpoint) -> some View {
        if !checkpoint.verification.isEmpty || !checkpoint.publications.isEmpty {
            DisclosureGroup("Verification and publication evidence") {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(checkpoint.verification.indices.reversed(), id: \.self) { index in
                        let entry = checkpoint.verification[index]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.passed ? "Passed" : "Failed with exit code \(entry.exitCode)")
                            Text(entry.command)
                            Text(entry.candidateCommit).monospaced()
                            Text(entry.recordedAt.formatted())
                        }
                        .textSelection(.enabled)
                    }
                    ForEach(checkpoint.publications.reversed(), id: \.operation.id) { publication in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(publicationText(publication.outcome))
                            Text(publication.candidateCommit).monospaced()
                        }
                        .textSelection(.enabled)
                    }
                }
                .font(.caption)
            }
        }
    }

    private func publicationText(_ outcome: HydraGoalCheckpoint.Publication.Outcome) -> String {
        switch outcome {
        case .inProgress: "Publication in progress"
        case .recoveryRequired: "Publication needs recovery"
        case .finished(let commit): commit.map { "Merged at \($0)" } ?? "Publication finished"
        case .abandoned: "Publication blocked"
        case .closedWithoutMerge: "Request closed without merge"
        }
    }

    private func navigateToLead() {
        guard lead != nil else { return }
        model.isHydraMissionControlPresented = false
        WindowManager.shared.hideSettings()
        model.selectedThreadID = leadID
    }

    private func openChanges() {
        guard lead != nil else { return }
        navigateToLead()
        model.runtime(for: leadID).showThreadDiff()
    }

    private func loadCheckpoint() async {
        isLoading = true
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            let checkpoint = try await model.hydraGoalStore.load(leadThreadID: leadID)
            try Task.checkCancellation()
            diskCheckpoint = checkpoint
            failure = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            diskCheckpoint = nil
            failure = error.localizedDescription
        }
    }

    private func perform(_ action: Action, for checkpoint: HydraGoalCheckpoint) {
        guard !isWorking, lead != nil, checkpoint.leadThreadID == leadID,
              let runtime = model.existingRuntime(for: leadID), runtime.persistedHydraGoal != nil else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            let changed: Bool
            switch action {
            case .pause: changed = await runtime.pauseHydraGoal(expectedGoalID: checkpoint.id)
            case .resume: changed = await runtime.resumeHydraGoal(expectedGoalID: checkpoint.id)
            case .cancel(let confirmedGoalID): changed = await runtime.cancelHydraGoal(expectedGoalID: confirmedGoalID)
            case .retry(let id): changed = await runtime.retryHydraGoalTask(id, expectedGoalID: checkpoint.id)
            }
            if !changed {
                model.showToast(runtime.hydraGoalJournalFailure ?? "The goal changed or this action is unavailable.")
            }
            await loadCheckpoint()
        }
    }
}

private struct HydraMissionTaskGraphView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var keyboardTaskID: String?
    @AccessibilityFocusState(for: .voiceOver) private var voiceOverTaskID: String?
    @State private var selection: HydraMissionControlSnapshot.TaskSelection?
    @State private var isRevealingWorktree = false

    let snapshot: HydraMissionControlSnapshot
    let authoritativeCheckpoint: HydraGoalCheckpoint?
    let leadID: UUID
    let scrollProxy: ScrollViewProxy
    let canRetry: Bool
    let onRefresh: @MainActor () async -> Void
    let retry: (String) -> Void

    var body: some View {
        let selectedTaskID = snapshot.selectedTaskID(selection)
        // The checkpoint caps this list at 32 tasks. Keep offscreen focus targets mounted.
        VStack(alignment: .leading, spacing: 8) {
            Text("Task dependencies").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if snapshot.tasks.isEmpty {
                Text("No tasks recorded in this checkpoint.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(snapshot.tasks) { row in
                    let isSelected = row.id == selectedTaskID
                    let isFocused = keyboardTaskID == row.id
                    VStack(alignment: .leading, spacing: 4) {
                        taskButton(row, isSelected: isSelected, isFocused: isFocused)
                            .id(HydraMissionControlSnapshot.TaskSelection(goalID: snapshot.checkpoint.id, taskID: row.id))
                        if isSelected { taskDetails(row) }
                    }
                }
            }
        }
        .onKeyPress(.upArrow) {
            moveFocus(step: -1)
        }
        .onKeyPress(.downArrow) {
            moveFocus(step: 1)
        }
        .onChange(of: selectedTaskID) { _, taskID in
            guard let taskID, let selection = snapshot.selection(for: taskID) else { return }
            scrollToTask(selection)
            keyboardTaskID = taskID
            voiceOverTaskID = taskID
        }
    }

    private func moveFocus(step: Int) -> KeyPress.Result {
        guard let nextID = HydraMissionControlSnapshot.adjacentTaskID(from: keyboardTaskID ?? snapshot.selectedTaskID(selection), in: snapshot.tasks, step: step),
              let target = snapshot.selection(for: nextID) else {
            return .ignored
        }
        keyboardTaskID = nextID
        voiceOverTaskID = nextID
        scrollToTask(target)
        return .handled
    }

    private func scrollToTask(_ target: HydraMissionControlSnapshot.TaskSelection) {
        if reduceMotion {
            scrollProxy.scrollTo(target, anchor: .center)
        } else {
            withAnimation(.smooth(duration: 0.2)) {
                scrollProxy.scrollTo(target, anchor: .center)
            }
        }
    }

    private func taskButton(_ row: HydraMissionControlSnapshot.TaskRow, isSelected: Bool, isFocused: Bool) -> some View {
        let status = status(for: row)
        let predecessors = snapshot.dependencies.predecessors(of: row.id).count
        let successors = snapshot.dependencies.successors(of: row.id).count
        return Button {
            selection = isSelected ? nil : snapshot.selection(for: row.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: isSelected ? "chevron.down" : "chevron.right")
                    .font(.caption2).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Image(systemName: statusSymbol(for: row))
                    .font(.caption)
                    .foregroundStyle(statusColor(for: row))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(row.id) · \(row.task.delegation.task)").font(.callout.weight(.medium))
                    HStack(spacing: 6) {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                        if predecessors > 0 || successors > 0 {
                            Text("· \(predecessors) in · \(successors) out")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Chrome.overlay(0.08) : .clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isFocused ? Chrome.accent.opacity(0.75) : .clear, lineWidth: 1.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(row.id), \(row.task.delegation.task)")
        .accessibilityValue("\(status), \(isSelected ? "expanded" : "collapsed")")
        .accessibilityHint(isSelected ? "Collapses task details and dependency links" : "Expands task details and dependency links")
        .focused($keyboardTaskID, equals: row.id)
        .accessibilityFocused($voiceOverTaskID, equals: row.id)
    }

    private func statusSymbol(for row: HydraMissionControlSnapshot.TaskRow) -> String {
        if row.task.retainsLandingFence { return "exclamationmark.triangle.fill" }
        switch row.status {
        case .pending: return "clock"
        case .active: return "play.circle.fill"
        case .blocked: return "pause.circle"
        case .finished(.succeeded): return "checkmark.circle.fill"
        case .finished(.failed), .finished(.failedBeforeProvider): return "xmark.circle.fill"
        case .finished(.interrupted): return "stop.circle"
        case .recoveryRequired: return "exclamationmark.triangle.fill"
        }
    }

    private func statusColor(for row: HydraMissionControlSnapshot.TaskRow) -> Color {
        if row.task.retainsLandingFence { return Chrome.warning }
        switch row.status {
        case .pending, .blocked, .finished(.interrupted): return .secondary
        case .active: return Chrome.accent
        case .finished(.succeeded): return Chrome.success
        case .finished(.failed), .finished(.failedBeforeProvider), .recoveryRequired: return Chrome.danger
        }
    }

    private func taskDetails(_ row: HydraMissionControlSnapshot.TaskRow) -> some View {
        let task = row.task
        return VStack(alignment: .leading, spacing: 4) {
            dependencyLinks(snapshot.dependencies.predecessors(of: row.id), direction: "Predecessor", heading: "Predecessors")
            dependencyLinks(snapshot.dependencies.successors(of: row.id), direction: "Successor", heading: "Successors")
            VStack(alignment: .leading, spacing: 4) {
                Text("Provider: \(task.specification.provider.displayName)")
                Text("Scheduler reservation: \(task.specification.cpuUnits) CPU, \(task.specification.memoryUnits) memory units")
                if let attempt = task.attempts.last { attemptDetails(attempt, for: row) }
                if task.canRetry {
                    Button("Retry task") { retry(row.id) }
                        .accessibilityLabel("Retry task \(row.id), \(task.delegation.task)")
                        .disabled(!canRetry)
                }
            }
            .textSelection(.enabled)
        }
        .font(.caption)
        .padding(.leading, 14)
    }

    @ViewBuilder
    private func dependencyLinks(
        _ endpoints: [HydraMissionControlSnapshot.DependencyIndex.Endpoint], direction: String, heading: String
    ) -> some View {
        if endpoints.isEmpty {
            Text("No \(heading.lowercased())").foregroundStyle(.secondary)
        } else {
            Text(heading).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            ForEach(endpoints) { endpoint in
                if let title = endpoint.title {
                    Button("\(endpoint.id) · \(title)") { selection = snapshot.selection(for: endpoint.id) }
                        .accessibilityLabel("\(direction) \(endpoint.id), \(title)")
                } else {
                    Text("\(endpoint.id) (task unavailable)")
                        .accessibilityLabel("\(direction) \(endpoint.id), task unavailable")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func attemptDetails(_ attempt: HydraGoalCheckpoint.Attempt, for row: HydraMissionControlSnapshot.TaskRow) -> some View {
        let binding = attempt.binding
        return Group {
            if let operation = attempt.currentOperation {
                Text("Latest operation: \(operation.kind.rawValue) · \(operation.startedAt.formatted())")
            }
            if let accountID = binding.providerAccountID { Text("Account: \(accountID.uuidString)") }
            if let sessionID = binding.providerSessionID { Text("Provider session: \(sessionID)") }
            if let base = binding.baseCommit { Text("Base commit: \(base)").monospaced() }
            if let tree = binding.resultTree { Text("Result tree: \(tree)").monospaced() }
            if let path = binding.worktreePath {
                Text("Worktree: \(path)").monospaced()
                if model.authorizedHydraWorktreeURL(
                    for: snapshot.checkpoint,
                    taskID: row.id,
                    attemptID: attempt.id,
                    authoritativeCheckpoint: authoritativeCheckpoint
                ) != nil {
                    Button("Reveal worktree") {
                        guard !isRevealingWorktree else { return }
                        isRevealingWorktree = true
                        Task { @MainActor in
                            defer { isRevealingWorktree = false }
                            let revealed = await model.revealAuthorizedHydraWorktree(
                                for: snapshot.checkpoint,
                                taskID: row.id,
                                attemptID: attempt.id
                            )
                            if !revealed {
                                await onRefresh()
                            }
                        }
                    }
                    .disabled(isRevealingWorktree)
                    .accessibilityLabel("Reveal worktree for task \(row.id)")
                }
            }
            if let elapsed = attempt.measurements?.elapsed {
                Text("Elapsed: \(elapsed, format: .number.precision(.fractionLength(2))) s")
            }
            Text(attempt.measurements?.tokens.map { "Tokens: \($0)" } ?? "Tokens unavailable")
            Text(attempt.measurements?.costUSD.map { "Cost: USD \($0)" } ?? "Cost unavailable")
            if let headID = binding.headID {
                if let head = model.thread(headID), head.parentThreadID == leadID {
                    if head.isArchived {
                        Text("Head chat archived").foregroundStyle(.secondary)
                    } else {
                        Button("Open head chat") {
                            model.isHydraMissionControlPresented = false
                            WindowManager.shared.hideSettings()
                            model.selectedThreadID = headID
                        }
                        .accessibilityLabel("Open head chat for task \(row.id), \(row.task.delegation.task)")
                    }
                } else {
                    Text("Head chat unavailable").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func status(for row: HydraMissionControlSnapshot.TaskRow) -> String {
        if row.task.retainsLandingFence { return "Worktree landing remains blocked" }
        switch row.status {
        case .pending: return "Pending"
        case .active: return "In progress"
        case .blocked(let prerequisite): return "Blocked by \(prerequisite)"
        case .finished(.succeeded): return "Completed"
        case .finished(.failedBeforeProvider): return "Failed before provider started"
        case .finished(.failed): return "Failed"
        case .finished(.interrupted(.budget)): return "Stopped at resource budget"
        case .finished(.interrupted(.watchdog)): return "Stopped by watchdog"
        case .finished(.interrupted(.providerLimit)): return "Stopped at provider limit"
        case .finished(.interrupted(.cancelled)): return "Cancelled"
        case .finished(.interrupted(.crash)): return "Interrupted"
        case .recoveryRequired(let operation): return "Review interrupted \(operation.rawValue)"
        }
    }
}
