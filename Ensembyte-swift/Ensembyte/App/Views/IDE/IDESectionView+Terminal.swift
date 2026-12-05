/**
 * [INPUT]: Uses the current AppModel thread and workspace, the shared TerminalStore, and TerminalHost.
 * [OUTPUT]: Presents the live shell and explicit reconnect and close controls after exit.
 * [POS]: Revalidates the IDE selection before sending terminal actions to the shared store.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI
import Foundation

/// The IDE pane's Terminal tab: the thread's own shell, shared with the chat's
/// bottom terminal through the store, so the two show the same shell.
struct IDETerminalView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var reconnectFailureID: UUID?

    let threadID: UUID
    let directory: String
    let runtime: ThreadRuntime
    let onReturnToFiles: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let session = model.terminals.selected(for: threadID) {
                controlStrip(for: session)
                if session.isRunning {
                    host(session)
                        .id(session.id)
                } else {
                    exitedPlaceholder(for: session)
                }
            } else {
                ChromeTextButton(symbol: "plus", title: "New Shell", help: "Open a shell in this workspace") {
                    openShellIfNeeded()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: [threadID.uuidString, directory]) {
            if !Task.isCancelled { openShellIfNeeded() }
        }
    }

    private var isCurrentWorkspace: Bool {
        model.selectedThreadID == threadID && model.selectedThread?.isArchived == false
            && model.workingDirectory == directory
    }

    private func openShellIfNeeded() {
        guard isCurrentWorkspace else { return }
        model.terminals.ensureTerminal(threadID: threadID, directory: directory)
    }

    private func controlStrip(for session: TerminalSession) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: session.title)
                .font(.system(size: 12))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Chrome.overlay(0.06))
    }

    private func exitedPlaceholder(for session: TerminalSession) -> some View {
        VStack(spacing: 10) {
            Text("This terminal has exited.")
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
            if session.directory != directory || reconnectFailureID == session.id {
                Text("The terminal’s workspace is unavailable.")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
            }
            HStack(spacing: 8) {
                ChromeTextButton(symbol: "arrow.clockwise", title: "Reconnect", help: "Start a fresh shell in this workspace") {
                    guard isCurrentWorkspace, model.terminals.selected(for: threadID)?.id == session.id else { return }
                    let fresh = model.terminals.reconnect(
                        sessionID: session.id, threadID: threadID, authorizedDirectory: model.workingDirectory
                    )
                    reconnectFailureID = fresh == nil ? session.id : nil
                }
                .disabled(session.directory != directory)

                ChromeTextButton(symbol: "xmark", title: "Close", help: "Close this terminal") {
                    guard isCurrentWorkspace, model.terminals.selected(for: threadID)?.id == session.id else { return }
                    model.terminals.close(session)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The live host for the thread's shell; Escape at the prompt hands the pane back to
    /// Files and never touches the chat's bottom-docked terminal.
    private func host(_ session: TerminalSession) -> some View {
        TerminalHost(session: session, runtime: runtime, isDark: colorScheme == .dark) {
            onReturnToFiles()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
