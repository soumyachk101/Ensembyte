/**
 * [INPUT]: Observes GitHubConnection and opens GitHub and Source Control settings.
 * [OUTPUT]: Renders user sign-in, bot setup, and installation selection.
 * [POS]: Shared connection controls for the GitHub clone panel and Settings.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

struct GitHubConnectView: View {
    private var connection: GitHubConnection { .shared }
    @State private var showsToken = false
    @State private var token = ""
    var showsBotControls = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch connection.phase {
            case .awaitingBrowser(let code):
                Text("Enter this code on GitHub")
                Text(verbatim: code.userCode)
                    .font(.system(size: 24, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("Copy code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code.userCode, forType: .string)
                    }
                    .buttonStyle(.glass)
                    Button("Open GitHub") { NSWorkspace.shared.open(code.verificationURI) }
                        .buttonStyle(.glass)
                }
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for GitHub…").foregroundStyle(Chrome.secondaryText)
                    Spacer()
                    Button("Cancel") { connection.cancelSignIn() }.buttonStyle(.glass)
                }
            case .connecting:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Connecting…")
                }
            default:
                if connection.canSignInWithBrowser {
                    Button("Sign in with GitHub") { connection.signInWithBrowser() }
                        .buttonStyle(.glassProminent)
                }
                if connection.cliIsSignedIn {
                    Button("Use GitHub CLI login") {
                        Task { await connection.useGitHubCLI() }
                    }
                    .buttonStyle(.glass)
                }
                Button("Use a token…") { showsToken.toggle() }.buttonStyle(.glass)
                if showsToken {
                    HStack(spacing: 8) {
                        SecureField("Personal access token", text: $token)
                            .textFieldStyle(.plain)
                            .padding(8)
                            .background(Chrome.overlay(0.06), in: RoundedRectangle(cornerRadius: 8))
                        Button("Connect") {
                            let value = token
                            Task {
                                await connection.connect(token: value)
                                token = ""
                            }
                        }
                        .buttonStyle(.glass)
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Button("Create a token on GitHub") {
                        if let url = URL(string: "https://github.com/settings/tokens/new?scopes=repo,read:org,workflow&description=Ensembyte") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Chrome.accent)
                }
            }
            if showsBotControls {
                switch connection.phase {
                case .connecting, .awaitingBrowser: EmptyView()
                default: GitHubBotConnectView()
                }
            }
            if let error = connection.errorMessage {
                Text(verbatim: error).font(.caption).foregroundStyle(.red)
            }
        }
        .font(.system(.callout))
        .task { await connection.refreshCLIStatus() }
    }
}

struct GitHubBotConnectView: View {
    private var connection: GitHubConnection { .shared }
    @State private var showsPicker = false
    @State private var isLoading = false
    @State private var isConnecting = false
    @State private var installationID = ""

    var showsSettingsLink = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if connection.botConnected {
                HStack(spacing: 8) {
                    Text("Connected as Ensembyte[bot]")
                    Spacer(minLength: 8)
                    Button("Disconnect") { connection.disconnectBot() }.buttonStyle(.glass)
                }
            } else if !connection.botKeyConfigured {
                if showsSettingsLink {
                    Text("Save the Ensembyte GitHub App’s private key to connect the bot.")
                        .foregroundStyle(Chrome.secondaryText)
                    Button("Open Source Control Settings…") { WindowManager.shared.showSettings(page: .sourceControl) }
                        .buttonStyle(.glass)
                }
            } else if showsPicker {
                if isLoading || isConnecting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(isLoading ? "Loading installations…" : "Connecting Ensembyte[bot]…")
                    }
                } else {
                    HStack(spacing: 8) {
                        installationPicker
                        Button("Connect") { connect() }
                            .buttonStyle(.glass)
                            .disabled(selectedInstallationID == nil)
                        Button("Cancel") { showsPicker = false }.buttonStyle(.glass)
                    }
                }
            } else {
                Button("Connect as Ensembyte[bot]…") {
                    showsPicker = true
                    isLoading = true
                    installationID = connection.botInstallationID.map(String.init) ?? ""
                    Task {
                        await connection.loadBotInstallations()
                        isLoading = false
                    }
                }
                .buttonStyle(.glass)
            }
            if let error = connection.botErrorMessage {
                Text(verbatim: error).font(.caption).foregroundStyle(.red)
            }
        }
        .task { connection.refreshBotKeyStatus() }
        .onChange(of: connection.botKeyConfigured) { _, configured in
            if !configured { showsPicker = false }
        }
    }

    private var selectedInstallationID: Int? {
        switch connection.botInstallations.count {
        case 0:
            if let id = Int(installationID), id > 0 { return id }
            return nil
        case 1: return connection.botInstallations.first?.id
        default: return connection.botInstallationID
        }
    }

    @ViewBuilder private var installationPicker: some View {
        switch connection.botInstallations.count {
        case 0:
            TextField("Installation ID", text: $installationID)
                .textFieldStyle(.roundedBorder)
        case 1:
            if let installation = connection.botInstallations.first {
                Text(verbatim: installation.owner)
            }
        default:
            Menu {
                ForEach(connection.botInstallations) { installation in
                    Button(installation.owner) { connection.botInstallationID = installation.id }
                }
            } label: {
                Text(connection.botInstallations.first { $0.id == connection.botInstallationID }?.owner ?? "Installation…")
                    .frame(minWidth: 120, alignment: .leading)
            }
        }
    }

    private func connect() {
        guard let id = selectedInstallationID else { return }
        connection.botInstallationID = id
        isConnecting = true
        Task {
            await connection.connectBot()
            isConnecting = false
            showsPicker = !connection.botConnected
        }
    }
}
