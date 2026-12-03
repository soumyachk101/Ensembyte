/**
 * [INPUT]: Observes GitHubConnection and uses the shared GitHub connection controls.
 * [OUTPUT]: Renders GitHub account status, clone preferences, and App key setup and removal.
 * [POS]: GitHub section of Source Control settings.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct GitHubSettingsSection: View {
    @Environment(AppModel.self) private var model
    private var connection: GitHubConnection { .shared }
    @State private var botKeyDraft = ""

    var body: some View {
        ChromeSection(title: "GitHub") {
            ChromeCard {
                if connection.isConnected {
                    HStack(spacing: 10) {
                        AsyncImage(url: connection.user?.avatarURL) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            Image("mcp-github").resizable().scaledToFit()
                        }
                        .frame(width: 28, height: 28)
                        .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: connection.user.map { $0.name ?? $0.login } ?? "GitHub")
                                .foregroundStyle(Chrome.primaryText)
                            if let detail = accountDetail {
                                Text(verbatim: detail).font(.subheadline).foregroundStyle(Chrome.secondaryText)
                            }
                        }
                        Spacer(minLength: 12)
                        Button("Disconnect") { connection.disconnect() }.buttonStyle(.glass)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, Chrome.rowControlTrailingPadding)
                    .padding(.vertical, 11)
                    ChromeRowDivider()
                    ChromeRow(title: "Clone a repository", detail: "Clone one of your repositories and start a thread in it.") {
                        Button("Clone…") { GitHubClonePanel.shared.present(model: model) }.buttonStyle(.glass)
                    }
                    ChromeRowDivider()
                    ChromeRow(title: "Clone into", detail: (connection.cloneDirectory.path as NSString).abbreviatingWithTildeInPath) {
                        Button("Change…") { GitHubClonePanel.chooseCloneDirectory() }.buttonStyle(.glass)
                    }
                } else if case .checking = connection.phase {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking GitHub connection…").foregroundStyle(Chrome.secondaryText)
                    }
                    .padding(16)
                } else {
                    ChromeRow(title: "Connect GitHub", detail: "Clone your repositories and let agents push and open pull requests.") {
                        EmptyView()
                    }
                    GitHubConnectView(showsBotControls: false).padding(.horizontal, 16).padding(.bottom, 11)
                }
                ChromeRowDivider()
                ChromeRow(
                    title: "App private key",
                    detail: connection.botKeyConfigured
                        ? "Saved in your Keychain. Paste a new key to replace it."
                        : "Save the RSA private key for the Ensembyte GitHub App to connect Ensembyte[bot]."
                ) {
                    HStack(spacing: 8) {
                        SecureField("RSA private key", text: $botKeyDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .frame(width: 180)
                        Button("Save") {
                            if connection.saveBotKey(botKeyDraft) { botKeyDraft = "" }
                        }
                        .buttonStyle(.glass)
                        .disabled(botKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if connection.botKeyConfigured {
                            Button("Remove", role: .destructive) {
                                connection.removeBotKey()
                                botKeyDraft = ""
                            }
                            .buttonStyle(.glass)
                        }
                    }
                }
                if connection.botKeyConfigured || connection.botErrorMessage != nil {
                    ChromeRowDivider()
                    GitHubBotConnectView(showsSettingsLink: false)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                }
            }
        }
        .task { connection.refreshBotKeyStatus() }
        .onDisappear { botKeyDraft = "" }
    }

    private var accountDetail: String? {
        guard let user = connection.user else { return nil }
        switch connection.source {
        case .githubCLI: return "@\(user.login), using the GitHub CLI login"
        case .ensembyte: return "@\(user.login), saved in your Keychain"
        case .bot: return "acting as the Ensembyte app"
        case nil: return "@\(user.login)"
        }
    }
}
