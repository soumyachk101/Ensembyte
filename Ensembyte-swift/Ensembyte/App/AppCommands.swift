/**
 * [INPUT]: Uses the selected app workspace, keyboard shortcuts, and native menu commands.
 * [OUTPUT]: Exposes native file, thread, archive, and Mission Control commands.
 * [POS]: Builds the menu bar for the active application model.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct AppCommands: Commands {
    let model: AppModel
    private let shortcuts = ShortcutStore.shared

    private var runtime: ThreadRuntime? {
        model.selectedThreadID.map(model.runtime(for:))
    }

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { WindowManager.shared.toggleSettings() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .openSettings))
        }

        // File's stock Close sits before the Thread menu and would take ⌘W from Archive thread…,
        // closing the main window instead.
        CommandGroup(replacing: .saveItem) {}

        CommandGroup(before: .windowArrangement) {
            Button(AppInfo.name) { WindowManager.shared.showMain() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .showMainWindow))
            Divider()
        }

        CommandGroup(replacing: .newItem) {
            Button("New thread") { model.newThread() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .newThread))
            Button("New thread in worktree") { model.newThread(workspace: .worktree) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .newWorktreeThread))
            Button("New group…") { model.requestCreateSidebarGroup() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .newSidebarGroup))
            Divider()
            Button("Add project…") { model.chooseProjectFolder() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .addProject))
            Button("Clone from GitHub…") { GitHubClonePanel.shared.present(model: model) }
            Divider()
            Button("Export workspace conversations…") { Task { await model.exportCurrentWorkspace() } }
                .disabled(!model.isLibraryLoaded || model.isTransferringWorkspace || model.currentProject == nil)
            Button("Import workspace conversations…") { Task { await model.importCurrentWorkspace() } }
                .disabled(!model.isLibraryLoaded || model.isTransferringWorkspace || model.currentProject == nil)
        }

        CommandGroup(after: .windowSize) {
            Button("Zoom In") { model.settings.appZoom = AppZoom.next(model.settings.appZoom, increasing: true) }
                .keyboardShortcut("+", modifiers: .command)
            Button("Zoom Out") { model.settings.appZoom = AppZoom.next(model.settings.appZoom, increasing: false) }
                .keyboardShortcut("-", modifiers: .command)
            Button("Actual Size") { model.settings.appZoom = 100 }
                .keyboardShortcut("0", modifiers: .command)
            // US keyboards produce '=' for Command-plus without Shift.
            Button("Zoom In") { model.settings.appZoom = AppZoom.next(model.settings.appZoom, increasing: true) }
                .keyboardShortcut("=", modifiers: .command)
            Divider()
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle sidebar") { model.sidebar.toggle() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleSidebar))
            Button("Command palette") { model.isCommandPalettePresented.toggle() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .commandPalette))
            Button("Toggle terminal") { runtime?.isTerminalVisible.toggle() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleTerminal))
                .disabled(model.selectedThreadID == nil)
            Button("Toggle changes") { runtime?.toggleDiff() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleChanges))
                .disabled(model.selectedThreadID == nil)
            Button("Toggle Hydra panel") {
                guard let runtime else { return }
                withAnimation(Chrome.panelSlide) { runtime.isHydraPanelHidden.toggle() }
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleHydraPanel))
            .disabled(model.selectedThreadID == nil)
            Button("Hydra Mission Control…") {
                WindowManager.shared.showMain()
                model.isHydraMissionControlPresented = true
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .openHydraMissionControl))
            Button("Toggle activity view") {
                withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : Chrome.panelSlide) {
                    model.settings.sidebarActivityView.toggle()
                }
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .toggleActivityView))
            Divider()
        }

        CommandGroup(after: .sidebar) {
            Button("Toggle Browser") { BrowserCoordinator.shared.requestToggle() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserToggle))
            Button("Focus Address Bar") { BrowserCoordinator.shared.post(.focusAddress) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserFocusAddress))
            Button("New Browser Tab") { BrowserCoordinator.shared.post(.newTab) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserNewTab))
            Button("Close Browser Tab") { BrowserCoordinator.shared.post(.closeTab) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserCloseTab))
            Button("Back") { BrowserCoordinator.shared.post(.back) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserBack))
            Button("Forward") { BrowserCoordinator.shared.post(.forward) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserForward))
            Button("Reload Page") { BrowserCoordinator.shared.post(.reload) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .browserReload))
        }

        CommandMenu("Thread") {
            Button("Pause") { runtime?.interrupt() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .stopTurn))
                .disabled(!(runtime?.isRunning ?? false))
            Button("Resume paused task") { runtime?.resumePausedTurn() }
                .disabled(!(runtime?.canResumePausedTurn ?? false))
            // Off while the thread is waiting on an approval: the approve button ships with
            // the same ⌘Return, and a menu command always wins over a button's shortcut, so
            // the queue would swallow the chord the card is asking for. On with nothing to
            // queue behind: the draft then just goes out (see `queueDraftAsFollowUp`),
            // rather than the chord doing nothing at all.
            Button("Queue a chat") { runtime?.queueDraftAsFollowUp() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .queueChat))
                .disabled((runtime?.draftIsEmpty ?? true)
                    || !(runtime?.approvals.isEmpty ?? true))
            Button("Toggle plan mode") {
                guard let id = model.selectedThreadID else { return }
                model.updateThread(id) { $0.interactionMode = $0.interactionMode == .plan ? .build : .plan }
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .togglePlanMode))
            .disabled(model.selectedThreadID == nil)
            Divider()
            Button("Previous thread") { model.selectThread(offset: -1) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .previousThread))
            Button("Next thread") { model.selectThread(offset: 1) }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .nextThread))
            Button(model.topScript.map { "Run \($0.name)" } ?? "Run top script") {
                guard let script = model.topScript, let threadID = model.selectedThreadID else { return }
                model.runScript(script, threadID: threadID)
            }
            .keyboardShortcut(shortcuts.keyboardShortcut(for: .runScript))
            .disabled(model.topScript == nil)
            ForEach(1...9, id: \.self) { number in
                Button("Thread \(number)") { model.selectThread(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
            Divider()
            Button(model.finishActionTitle) { model.finishSelectedThread() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .finishThread))
                .disabled(model.selectedThreadID == nil)
            Button("Archive thread…") { model.askToArchiveSelectedThread() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .archiveThread))
                .disabled(model.selectedThreadID == nil)
            Button(model.selectedThread?.isSettled == true ? "Reopen thread" : "Settle thread") { model.settleSelectedThread() }
                .keyboardShortcut(shortcuts.keyboardShortcut(for: .settleThread))
                .disabled(model.selectedThread.map { $0.isHelper } ?? true)
            Divider()
            Button("Delete Settled and Archived Threads…") { model.askToDeleteFinishedThreads() }
                .disabled(model.finishedThreads.isEmpty)
        }

        CommandGroup(replacing: .help) {
            Button("Welcome tour") { Tour.present(model: model) }
        }
    }
}
