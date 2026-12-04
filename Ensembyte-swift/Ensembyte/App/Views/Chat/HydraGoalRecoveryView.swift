/**
 * [INPUT]: Reads a persisted Hydra checkpoint and receives chat or orphan recovery actions.
 * [OUTPUT]: Shows checkpoint state and requests read-only verification of a publication.
 * [POS]: Shares checkpoint inspection between the chat and app-wide recovery.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import SwiftUI

struct HydraGoalRecoveryView: View {
    let checkpoint: HydraGoalCheckpoint
    var onResume: (() -> Void)? = nil
    let onCancel: () -> Void
    var onPause: (() -> Void)? = nil
    var onRetry: ((String) -> Void)? = nil
    var onAbandonInterruptedTask: ((String, UUID) -> Void)? = nil
    var onAbandonPublication: ((UUID) -> Void)? = nil
    var onVerifyPublication: (@MainActor (UUID, URL?) async -> Bool)? = nil
    var onInspect: (@MainActor () async -> Bool)? = nil
    var onPreserve: (() -> Void)? = nil
    var isWorking = false

    @State private var isInspecting = false
    @State private var isConfirmingCancel = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                summary
                Spacer(minLength: 0)
                actions
            }
            VStack(alignment: .leading, spacing: 8) {
                summary
                actions
            }
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .popover(isPresented: $isInspecting) { details }
        .confirmationDialog("Cancel this Hydra goal?", isPresented: $isConfirmingCancel) {
            Button("Cancel goal", role: .destructive, action: onCancel)
            Button("Keep goal", role: .cancel) {}
        } message: {
            if onPreserve != nil {
                Text("Pending work will stop. Worktrees, editor drafts, and unresolved operations will be kept.")
            } else {
                Text("Pending work will stop. Existing worktrees remain available for inspection.")
            }
        }
    }

    private var title: String {
        if checkpoint.requiresRecovery { return "Hydra recovery required" }
        if checkpoint.isCancelled { return "Hydra goal cancelled" }
        if checkpoint.isPaused && checkpoint.isComplete { return "Hydra publication paused" }
        if checkpoint.isComplete { return "Hydra goal complete" }
        if checkpoint.isTerminal { return "Hydra goal ended" }
        if checkpoint.isPaused { return "Hydra goal paused" }
        return "Hydra goal"
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(title, systemImage: checkpoint.requiresRecovery ? "exclamationmark.triangle" : "point.3.connected.trianglepath.dotted")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(checkpoint.requiresRecovery ? Chrome.danger : Chrome.primaryText)
                .accessibilityAddTraits(.isHeader)
            Text(checkpoint.objective)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if checkpoint.requiresRecovery {
                Text(onPreserve == nil ? "Review interrupted operations before resuming." : "Review interrupted operations in the checkpoint.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("Inspect checkpoint") {
                if let onInspect {
                    Task { isInspecting = await onInspect() }
                } else {
                    isInspecting.toggle()
                }
            }
            if let onPreserve {
                Button("Preserve work", action: onPreserve)
            }
            if let onResume, checkpoint.isPaused || checkpoint.requiresRecovery {
                Button("Resume", action: onResume)
                    .disabled(checkpoint.requiresRecovery || checkpoint.isCancelled
                              || (checkpoint.isTerminal && !checkpoint.isComplete))
            } else if let onPause, !checkpoint.isTerminal {
                Button("Pause", action: onPause)
            }
            if !checkpoint.isCancelled && !checkpoint.isTerminal {
                Button("Cancel goal") { isConfirmingCancel = true }
            }
            if isWorking { ProgressView().controlSize(.small).accessibilityLabel("Reading Hydra journal") }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .disabled(isWorking)
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Hydra checkpoint")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(checkpoint.objective)
                    .textSelection(.enabled)
                ForEach(checkpoint.tasks, id: \.id) { task in
                    Divider()
                    taskDetails(task)
                }
                ForEach(checkpoint.publications.filter {
                    onPreserve != nil || $0.outcome == .recoveryRequired || $0.outcome == .abandoned
                        || $0.outcome == .closedWithoutMerge
                }, id: \.operation.id) { publication in
                    Divider()
                    HydraPublicationRecoveryRow(publication: publication, onAbandon: onAbandonPublication,
                                                onVerify: onVerifyPublication)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
        .frame(width: 380, height: 330)
    }

    private func taskDetails(_ task: HydraGoalCheckpoint.Task) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(task.delegation.task).font(.subheadline.weight(.semibold))
            Text(task.retainsLandingFence ? "Worktree landing remains blocked" : status(task.state))
                .font(.caption).foregroundStyle(.secondary)
            if onPreserve != nil {
                ForEach(task.attempts, id: \.id) { attempt in
                    if let path = attempt.binding.worktreePath {
                        Text(path).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            } else if let path = task.attempts.last?.binding.worktreePath {
                Text(path).font(.caption.monospaced()).textSelection(.enabled)
            }
            if task.retainsLandingFence, let destination = task.attempts.last?.binding.landingDestination {
                Text("Inspect checkout: \(destination)")
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
            if case .recoveryRequired = task.state, let attempt = task.attempts.last,
               let onAbandonInterruptedTask {
                Button(task.state == .recoveryRequired(.landing) ? "Keep landing blocked" : "Leave task interrupted") {
                    onAbandonInterruptedTask(task.id, attempt.id)
                }
            } else if task.canRetry, let onRetry {
                Button("Retry task") { onRetry(task.id) }
                    .disabled(checkpoint.isCancelled || checkpoint.requiresRecovery)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func status(_ state: HydraGoalCheckpoint.TaskState) -> String {
        switch state {
        case .pending: "Pending"
        case .active: "In progress"
        case .finished(.succeeded): "Finished"
        case .finished(.failedBeforeProvider): "Failed before provider started"
        case .finished(.failed): "Failed"
        case .finished(.interrupted(.budget)): "Stopped at resource budget"
        case .finished(.interrupted(.watchdog)): "Stopped by watchdog"
        case .finished(.interrupted(.providerLimit)): "Stopped at provider limit"
        case .finished(.interrupted(.cancelled)): "Cancelled"
        case .finished(.interrupted(.crash)): "Interrupted"
        case .recoveryRequired(.dispatch): "Interrupted during dispatch"
        case .recoveryRequired(.provider): "Provider operation needs review"
        case .recoveryRequired(.landing): "Worktree landing needs review"
        case .recoveryRequired(.publication): "Publication needs review"
        }
    }
}

private struct HydraPublicationRecoveryRow: View {
    let publication: HydraGoalCheckpoint.Publication
    let onAbandon: ((UUID) -> Void)?
    let onVerify: (@MainActor (UUID, URL?) async -> Bool)?

    @State private var request = ""
    @State private var isVerifying = false
    @State private var verificationFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(publicationTitle)
                .font(.subheadline.weight(.semibold))
            Text("Candidate commit \(publication.candidateCommit)")
                .font(.caption.monospaced())
                .textSelection(.enabled)
            if publication.outcome == .closedWithoutMerge {
                Text("The request closed without a merge. Hydra keeps this work blocked from automatic publication.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let onVerify, publication.outcome == .recoveryRequired || publication.outcome == .abandoned {
                if publication.remote != nil, publication.sourceBranch != nil, publication.targetBranch != nil {
                    if publication.requestURL == nil {
                        TextField("Pull or merge request URL", text: $request)
                            .disabled(isVerifying)
                            .onChange(of: request) { verificationFailed = false }
                    }
                    HStack {
                        Button("Verify merge") {
                            verify(using: onVerify)
                        }
                        .disabled(isVerifying || (publication.requestURL == nil && enteredURL == nil))
                        if isVerifying {
                            ProgressView("Verifying merge").controlSize(.small)
                        }
                    }
                    if verificationFailed {
                        Text("The merge could not be verified. Check the request URL and your forge access.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("This checkpoint lacks the saved repository or branch details required to verify a merge.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if publication.outcome == .recoveryRequired, let onAbandon {
                Button("Keep publication blocked") { onAbandon(publication.operation.id) }
                    .disabled(isVerifying)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var publicationTitle: String {
        switch publication.outcome {
        case .abandoned: "Publication blocked"
        case .closedWithoutMerge: "Request closed without merging"
        case .finished(let commit): commit == nil ? "Publication ended without a recorded merge" : "Merge verified"
        case .inProgress, .recoveryRequired: "Publication needs review"
        }
    }

    private var enteredURL: URL? {
        let input = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: input), components.scheme == "https",
              let host = components.host, !host.isEmpty, components.user == nil,
              components.password == nil, components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }

    private func verify(using action: @escaping @MainActor (UUID, URL?) async -> Bool) {
        guard !isVerifying else { return }
        let suppliedURL = publication.requestURL == nil ? enteredURL : nil
        guard publication.requestURL != nil || suppliedURL != nil else { return }
        isVerifying = true
        verificationFailed = false
        Task { @MainActor in
            verificationFailed = !(await action(publication.operation.id, suppliedURL))
            isVerifying = false
        }
    }
}
