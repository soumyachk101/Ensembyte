/**
 * [INPUT]: Uses sidebar projects and the approved command policies in AppSettings.
 * [OUTPUT]: Edits, confirms, and revokes project-specific validator approvals.
 * [POS]: Presents the user-controlled authorizations that gate Hydra publication.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import SwiftUI

struct HydraVerificationSettingsSection: View {
    @Environment(AppModel.self) private var model
    @State private var selectedProject: Project?

    var body: some View {
        ChromeSection(title: "Candidate verification") {
            ChromeCard {
                if model.projects.isEmpty {
                    ChromeRow(title: "No projects", detail: "Open a project to approve its local checks.") {
                        EmptyView()
                    }
                } else {
                    ForEach(Array(model.projects.enumerated()), id: \.element.id) { index, project in
                        if index > 0 { ChromeRowDivider() }
                        let policy = model.settings.hydraVerificationPolicy(for: project)
                        ChromeRow(title: project.name, detail: policy.map { "\($0.commands.count) approved commands" }
                                  ?? "Approve local checks before Hydra can open a verified request.") {
                            HStack {
                                if policy != nil {
                                    Button("Revoke", role: .destructive) {
                                        model.settings.revokeHydraVerification(for: project)
                                    }
                                    .accessibilityLabel("Revoke verification approval for \(project.name)")
                                    .help("Stops future launches and prevents publication under this approval. A check already running can finish.")
                                }
                                Button(policy == nil ? "Configure…" : "Edit…") { selectedProject = project }
                                    .accessibilityLabel("Configure verification for \(project.name)")
                            }
                        }
                    }
                }
            }
            Text("Reapprove a command after its executable changes. Revoking approval prevents new checks and publication under that approval. A check already running can finish.")
                .font(.subheadline)
                .foregroundStyle(Chrome.secondaryText)
                .padding(.horizontal, 4)
        }
        .sheet(item: $selectedProject) { project in
            HydraVerificationPolicyEditor(project: project, policy: model.settings.hydraVerificationPolicy(for: project))
        }
    }
}

private struct HydraVerificationPolicyEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let project: Project

    @State private var drafts: [Draft]
    @State private var pendingPolicy: HydraCandidateVerification.Policy?
    @State private var error: String?

    private struct Draft: Identifiable {
        let id = UUID()
        var name = ""
        var executable = ""
        var arguments = "[]"
        var timeoutSeconds = 120

        init() {}

        init(_ command: HydraCandidateVerification.Command) {
            name = command.name
            executable = command.executable
            if let data = try? JSONEncoder().encode(command.arguments) {
                arguments = String(decoding: data, as: UTF8.self)
            }
            timeoutSeconds = command.timeoutSeconds
        }

        func command() throws -> HydraCandidateVerification.Command {
            let arguments = try JSONDecoder().decode([String].self, from: Data(arguments.utf8))
            return try .init(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                             executable: executable.trimmingCharacters(in: .whitespacesAndNewlines),
                             arguments: arguments, timeoutSeconds: timeoutSeconds)
        }
    }

    init(project: Project, policy: HydraCandidateVerification.Policy?) {
        self.project = project
        _drafts = State(initialValue: policy?.commands.map(Draft.init) ?? [Draft()])
    }

    var body: some View {
        Group {
            if let pendingPolicy {
                approvalReview(pendingPolicy)
            } else {
                commandEditor
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var commandEditor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Verification for \(project.name)")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(project.path).font(.caption.monospaced()).textSelection(.enabled)
            Text("Use absolute executable paths and a JSON array of arguments. Leave credentials out of commands.")
                .font(.subheadline)
                .foregroundStyle(Chrome.secondaryText)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach($drafts) { $draft in
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Check name", text: $draft.name)
                            TextField("Executable path", text: $draft.executable, prompt: Text("/usr/bin/xcodebuild"))
                            TextField("Arguments", text: $draft.arguments, prompt: Text(#"["test", "-scheme", "MyApp"]"#))
                                .font(.body.monospaced())
                            Stepper("Timeout \(draft.timeoutSeconds) seconds", value: $draft.timeoutSeconds, in: 1...600)
                            if drafts.count > 1 {
                                Button("Remove command", role: .destructive) {
                                    let id = draft.id
                                    drafts.removeAll { $0.id == id }
                                }
                            }
                        }
                        Divider()
                    }
                    Button("Add command") { drafts.append(Draft()) }
                        .disabled(drafts.count >= 8)
                }
                .padding(.vertical, 3)
            }
            .frame(minHeight: 155, maxHeight: 380)
            if let error {
                Text(error).font(.caption).foregroundStyle(Chrome.danger)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Review approval…", action: reviewApproval)
            }
        }
    }

    private func approvalReview(_ policy: HydraCandidateVerification.Policy) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Approve checks for \(project.name)?")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(policy.repositoryPath)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Label("These commands can execute candidate-controlled code with your macOS user privileges, including access to files and the network. Approve only commands and project code you trust.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(Chrome.secondaryText)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(policy.commands.enumerated()), id: \.offset) { _, command in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(command.name).font(.subheadline.weight(.semibold))
                            Text(command.executable).font(.caption.monospaced())
                            Text(Draft(command).arguments).font(.caption.monospaced())
                            Text("Timeout \(command.timeoutSeconds) seconds").font(.caption)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                    }
                }
            }
            .frame(minHeight: 110, maxHeight: 340)
            if let error {
                Text(error).font(.caption).foregroundStyle(Chrome.danger)
            }
            HStack {
                Spacer()
                Button("Back to commands") { pendingPolicy = nil }.keyboardShortcut(.cancelAction)
                Button("Approve commands") { approve(policy) }
            }
        }
    }

    private func reviewApproval() {
        error = nil
        do {
            pendingPolicy = try HydraCandidateVerification.Policy(
                projectID: project.id, repositoryPath: project.path, commands: drafts.map { try $0.command() }
            )
        } catch is DecodingError {
            error = "Enter each command’s arguments as a JSON array of strings."
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func approve(_ policy: HydraCandidateVerification.Policy) {
        guard let current = model.project(project.id), current.path == project.path,
              HydraCandidateVerification.Command.canonicalPath(current.path) == policy.repositoryPath else {
            error = "The project folder changed. Reopen verification settings to review its current path."
            return
        }
        do {
            try model.settings.approveHydraVerification(for: current, commands: policy.commands)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
