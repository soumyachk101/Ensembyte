/**
 * [INPUT]: Reads the active limit checkpoint and account list from AppModel.
 * [OUTPUT]: Requests cancellation or explicit approval of an unsent handoff draft.
 * [POS]: Adds continuation controls to the owning timeline notice.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct LimitHandoffActions: View {
    @Environment(AppModel.self) private var model
    let threadID: UUID
    let checkpointID: UUID
    @State private var preview: LimitHandoff?
    @State private var showingDraft = false
    @State private var selectedAccountID: UUID?
    @State private var objective = ""
    @State private var remaining = ""
    @State private var working = false

    private var checkpoint: ContinuationCheckpoint? {
        guard let value = model.existingRuntime(for: threadID)?.continuationCheckpoint,
              value.id == checkpointID, value.state == .waiting else { return nil }
        return value
    }

    private var targets: [ProviderAccount] {
        guard let checkpoint else { return [] }
        return model.providers.accounts.accounts(for: checkpoint.provider).filter {
            $0.id != checkpoint.accountID && model.providers.accountState($0.id).auth != .signedOut
        }
    }

    var body: some View {
        if checkpoint != nil {
            HStack {
                Button("Cancel continuation") {
                    working = true
                    Task {
                        if !(await model.autoContinue.cancelWait(threadID, checkpointID: checkpointID)) {
                            model.showToast("The wait could not be cancelled. Review the thread before sending.")
                        }
                        working = false
                    }
                }
                if !targets.isEmpty {
                    Button("Prepare handoff…") {
                        working = true
                        Task {
                            preview = await model.autoContinue.previewHandoff(threadID, checkpointID: checkpointID)
                            selectedAccountID = nil
                            objective = ""
                            remaining = ""
                            showingDraft = preview != nil
                            working = false
                        }
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(working)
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
