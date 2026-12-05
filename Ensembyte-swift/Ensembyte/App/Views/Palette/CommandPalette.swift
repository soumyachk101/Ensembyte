/**
 * [INPUT]: Uses AppModel for workspace navigation and owns keyboard focus for the palette.
 * [OUTPUT]: Presents paged commands, project navigation, explicit local conversation search, and pre-palette keyboard focus restoration.
 * [POS]: Preserves selection by identity, revalidates visible commands before activation, and restores the prior window responder on dismissal.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

@MainActor
final class CommandPaletteFocusRestorer {
    private weak var window: NSWindow?
    private(set) weak var target: NSView?
    private(set) var hasCaptured = false
    private var isPendingRestore = false

    static func focusTarget(from responder: NSResponder?) -> NSView? {
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            return textView.delegate as? NSView
        }
        return responder as? NSView
    }

    func captureIfNeeded(from window: NSWindow?) {
        guard !hasCaptured, let window else { return }
        hasCaptured = true
        self.window = window
        target = Self.focusTarget(from: window.firstResponder)
        isPendingRestore = true
    }

    func discard() {
        isPendingRestore = false
        target = nil
    }

    func restoreIfNeeded(deferReassert: Bool = false) {
        guard isPendingRestore else { return }
        isPendingRestore = false
        guard let window else {
            target = nil
            return
        }
        let savedTarget = target
        target = nil
        if let savedTarget, savedTarget.window === window, !savedTarget.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(savedTarget)
            if deferReassert {
                Task { @MainActor [weak window, weak savedTarget] in
                    await Task.yield()
                    guard let window, let savedTarget,
                          savedTarget.window === window,
                          !savedTarget.isHiddenOrHasHiddenAncestor,
                          window.firstResponder == nil || window.firstResponder === window else { return }
                    window.makeFirstResponder(savedTarget)
                }
            }
        } else if let current = Self.focusTarget(from: window.firstResponder), current.window !== window {
            window.makeFirstResponder(nil)
        }
    }
}

private struct CommandPaletteWindowProbe: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> ProbeView { ProbeView(onWindow: onWindow) }

    func updateNSView(_ view: ProbeView, context: Context) {
        view.onWindow = onWindow
        if let window = view.window { onWindow(window) }
    }

    final class ProbeView: NSView {
        var onWindow: (NSWindow) -> Void

        init(onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow(window) }
        }
    }
}

nonisolated struct CommandPaletteSelection {
    private(set) var id: String?

    mutating func update(_ available: [String], reset: Bool) {
        if reset { id = available.first }
        else if let id, !available.contains(id) { self.id = nil }
    }

    mutating func select(_ id: String) { self.id = id }

    mutating func move(_ offset: Int, through available: [String]) {
        guard !available.isEmpty else { return }
        guard let id, let current = available.firstIndex(of: id) else {
            self.id = offset < 0 ? available.last : available.first
            return
        }
        self.id = available[min(available.count - 1, max(0, current + offset))]
    }
}

nonisolated struct CommandPalettePage {
    static let size = 12
    private(set) var index = 0

    func count(for resultCount: Int) -> Int {
        max(0, resultCount - 1) / Self.size + 1
    }

    func visible<Item>(in items: [Item]) -> ArraySlice<Item> {
        items.dropFirst(index * Self.size).prefix(Self.size)
    }

    mutating func refresh(resultCount: Int, selectedIndex: Int?, reset: Bool) {
        if reset {
            index = 0
        } else if let selectedIndex {
            index = selectedIndex / Self.size
        } else {
            index = min(index, count(for: resultCount) - 1)
        }
    }

    mutating func move(_ offset: Int, resultCount: Int) -> Bool {
        let destination = index + offset
        guard destination != index, (0..<count(for: resultCount)).contains(destination) else { return false }
        index = destination
        return true
    }
}

struct CommandPalette: View {
    @Environment(AppModel.self) private var model

    @Environment(\.colorScheme) private var colorScheme

    @State private var query = ""
    @State private var selection = CommandPaletteSelection()
    @State private var page = CommandPalettePage()
    @State private var searchConversations = false
    /// The rows for the query as the library stands: built when either changes, not on
    /// every arrow key or selection change.
    @State private var items: [Item] = []
    @State private var resultsQuery: String?
    @State private var focusRestorer = CommandPaletteFocusRestorer()
    @FocusState private var isFocused: Bool

    private struct ResultsKey: Equatable {
        var query: String
        var threads: [ChatThread]
        var projects: [Project]
        var currentProjectID: UUID?
        var selectedThreadID: UUID?
        var finishActionTitle: String
        var libraryReady: Bool
        var reviewThreadIDs: [UUID]
        var hasInterruptedGoals: Bool
    }

    private struct Item: Identifiable {
        let id: String
        let title: String
        var subtitle: String?
        var icon: ProjectIcon?
        let symbol: String
        var shortcut: String?
        var disabledReason: String?
        var restoresFocusOnRun = true
        var isCurrent: () -> Bool = { true }
        let perform: () -> Void
    }

    var body: some View {
        ZStack(alignment: .top) {
            // A dark window needs more of a wash than a light one to push the palette
            // forward; a single fixed value read as nothing at all in dark themes.
            Color.black.opacity(colorScheme == .dark ? 0.24 : 0.08)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { close() }
                .accessibilityHidden(true)
            Group {
                if searchConversations {
                    ConversationSearchView(
                        query: $query,
                        showCommands: { searchConversations = false },
                        close: close,
                        willOpenResult: { focusRestorer.discard() }
                    )
                } else {
                    commandResults
                }
            }
            .frame(width: 600)
            .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
            .padding(.top, 72)
        }
        .background {
            CommandPaletteWindowProbe { window in
                Task { @MainActor in
                    focusRestorer.captureIfNeeded(from: window)
                }
            }
        }
        .onAppear {
            focusRestorer.captureIfNeeded(from: NSApp.keyWindow)
        }
        .onDisappear {
            focusRestorer.restoreIfNeeded(deferReassert: true)
        }
    }

    private var commandResults: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search threads, projects and actions", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isFocused)
                    .accessibilityIdentifier("commandPalette.query")
                    .onSubmit { if let id = selection.id { run(id) } }
                    .onKeyPress(.upArrow) {
                        selection.move(-1, through: enabledIDs)
                        return .handled
                    }
                    .onKeyPress(.downArrow) {
                        selection.move(1, through: enabledIDs)
                        return .handled
                    }
                    .onKeyPress(.pageUp) {
                        movePage(-1)
                        return .handled
                    }
                    .onKeyPress(.pageDown) {
                        movePage(1)
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                Button("Search Content") {
                    isFocused = false
                    searchConversations = true
                }
                    .help("Search locally stored conversations and artifacts")
                Button(action: close) {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close command palette")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 15)
            if visibleItems.isEmpty {
                // Never a blank box: a query that matches nothing says so rather
                // than leaving the field alone above an empty panel.
                Text("Nothing matches “\(query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 16)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(visibleItems) { item in
                                Button { run(item.id) } label: {
                                    row(item, isSelected: item.id == selection.id)
                                }
                                .buttonStyle(.plain)
                                .disabled(item.disabledReason != nil)
                                .accessibilityIdentifier("commandPalette.result.\(item.id)")
                                .accessibilityAddTraits(item.id == selection.id ? .isSelected : [])
                                .id(item.id)
                                .onHover { if $0, item.disabledReason == nil { selection.select(item.id) } }
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: min(420, CGFloat(visibleItems.count * 44 + 6)))
                    .onChange(of: selection.id) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                    .onChange(of: visibleItems.map(\.id)) {
                        if let id = selection.id ?? visibleItems.first?.id { proxy.scrollTo(id) }
                    }
                }
            }
            if page.count(for: items.count) > 1 {
                pageControls
            }
        }
        .onAppear {
            focusRestorer.captureIfNeeded(from: NSApp.keyWindow)
            focusSearchField()
        }
        .onDisappear { isFocused = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            guard !searchConversations, let window = notification.object as? NSWindow, window.isKeyWindow,
                  !(window.firstResponder is NSTextView) else { return }
            focusSearchField()
        }
        .onChange(of: ResultsKey(
            query: query, threads: model.threads, projects: model.projects,
            currentProjectID: model.currentProject?.id,
            selectedThreadID: model.selectedThreadID, finishActionTitle: model.finishActionTitle,
            libraryReady: libraryReady, reviewThreadIDs: reviewThreadIDs,
            hasInterruptedGoals: !model.orphanHydraRecoveries.isEmpty
        ), initial: true) { _, current in
            let reset = resultsQuery != current.query
            let refreshed = results
            let selectedIndex = reset ? nil : selection.id.flatMap { id in
                refreshed.firstIndex { $0.id == id && $0.disabledReason == nil }
            }
            page.refresh(resultCount: refreshed.count, selectedIndex: selectedIndex, reset: reset)
            items = refreshed
            resultsQuery = current.query
            selection.update(enabledIDs, reset: reset)
        }
    }

    private var pageControls: some View {
        let count = page.count(for: items.count)
        return HStack(spacing: 12) {
            Button("Previous Page") { movePage(-1) }
                .accessibilityIdentifier("commandPalette.previousPage")
                .help("Page Up")
                .disabled(page.index == 0)
            Text("Page \(page.index + 1) of \(count)")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("commandPalette.page")
            Button("Next Page") { movePage(1) }
                .accessibilityIdentifier("commandPalette.nextPage")
                .help("Page Down")
                .disabled(page.index + 1 == count)
        }
        .font(.caption)
        .padding(.bottom, 12)
    }

    private var libraryReady: Bool { model.isLibraryLoaded && !model.isTransferringWorkspace }

    private var reviewThreadIDs: [UUID] {
        guard libraryReady else { return [] }
        return model.liveRuntimes.compactMap { runtime in
            guard !runtime.approvals.isEmpty, model.workspaceNavigationThread(runtime.threadID) != nil else { return nil }
            return runtime.threadID
        }.sorted { $0.uuidString < $1.uuidString }
    }

    private var visibleItems: ArraySlice<Item> { page.visible(in: items) }

    private var enabledIDs: [String] { visibleItems.filter { $0.disabledReason == nil }.map(\.id) }

    private func movePage(_ offset: Int) {
        guard resultsQuery == query, page.move(offset, resultCount: items.count) else { return }
        selection.update(enabledIDs, reset: true)
        isFocused = true
    }

    private func row(_ item: Item, isSelected: Bool) -> some View {
        HStack(spacing: 12) {
            Group {
                if item.icon != nil {
                    ProjectIconMark(icon: item.icon, size: 13)
                } else {
                    Image(systemName: item.symbol)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
            }
            .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .lineLimit(1)
                if let subtitle = item.disabledReason ?? item.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if let shortcut = item.shortcut {
                Text(shortcut)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? AnyShapeStyle(.tint.opacity(0.16)) : AnyShapeStyle(Color.clear), in: .rect(cornerRadius: 12, style: .continuous))
        .contentShape(.rect)
    }

    private var results: [Item] {
        let model = model
        let libraryReady = model.isLibraryLoaded && !model.isTransferringWorkspace
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        // Chords come from the shortcut store, so the column never shows a key the user
        // has remapped away, and shows nothing at all once a chord is cleared.
        let currentProject = model.currentProject
        let projectContext = currentProject?.id.uuidString ?? "unselected"
        func currentCreationProject() -> Project? {
            guard let currentProject else { return nil }
            return model.workspaceNavigationProject(matching: currentProject, requireCurrent: true)
        }
        let newThreadReason: String? = if !libraryReady {
            "Wait for the workspace library."
        } else if currentProject == nil {
            "Add a project first."
        } else {
            nil
        }
        var actions = [
            Item(id: "new-thread-\(projectContext)", title: "New thread", symbol: "square.and.pencil", shortcut: ShortcutStore.label(for: .newThread),
                 disabledReason: newThreadReason, restoresFocusOnRun: false, isCurrent: { currentCreationProject() != nil }) {
                if let project = currentCreationProject() { model.newThread(in: project) }
            },
            Item(id: "new-worktree-\(projectContext)", title: "New thread in worktree", symbol: "arrow.triangle.branch",
                 shortcut: ShortcutStore.label(for: .newWorktreeThread), disabledReason: newThreadReason,
                 restoresFocusOnRun: false, isCurrent: { currentCreationProject() != nil }) {
                if let project = currentCreationProject() { model.newThread(in: project, workspace: .worktree) }
            },
            Item(id: "add-project", title: "Add project", symbol: "folder.badge.plus", shortcut: ShortcutStore.label(for: .addProject)) {
                model.chooseProjectFolder()
            },
            Item(id: "clone-github", title: "Clone from GitHub", symbol: "arrow.down.circle", shortcut: nil) {
                GitHubClonePanel.shared.present(model: model)
            },
        ]
        let threadID = model.selectedThreadID
        let selectedReason: String? = if !libraryReady {
            "Wait for the workspace library."
        } else if threadID == nil {
            "Select a thread."
        } else {
            nil
        }
        let context = threadID?.uuidString ?? "unselected"
        let canRunInSelectedThread = {
            guard model.isLibraryLoaded, !model.isTransferringWorkspace,
                  let threadID, model.selectedThreadID == threadID,
                  model.thread(threadID)?.isArchived == false else { return false }
            return true
        }
        let finishTitle = model.finishActionTitle
        actions += [
            Item(id: "terminal-\(context)", title: "Toggle terminal", symbol: "terminal", shortcut: ShortcutStore.label(for: .toggleTerminal),
                 disabledReason: selectedReason, isCurrent: canRunInSelectedThread) {
                if let threadID { model.runtime(for: threadID).isTerminalVisible.toggle() }
            },
            Item(id: "changes-\(context)", title: "Toggle changes", symbol: "plusminus", shortcut: ShortcutStore.label(for: .toggleChanges),
                 disabledReason: selectedReason, isCurrent: canRunInSelectedThread) {
                if let threadID { model.runtime(for: threadID).toggleDiff() }
            },
            Item(id: "review-\(context)", title: "Review thread changes", symbol: "checkmark.bubble",
                 disabledReason: selectedReason, isCurrent: canRunInSelectedThread) {
                if let threadID { model.runtime(for: threadID).showThreadDiff() }
            },
            Item(id: "hydra-panel-\(context)", title: "Toggle Hydra panel", symbol: "eye.slash",
                 shortcut: ShortcutStore.label(for: .toggleHydraPanel), disabledReason: selectedReason, isCurrent: canRunInSelectedThread) {
                if let threadID {
                    withAnimation(.easeInOut(duration: 0.25)) { model.runtime(for: threadID).isHydraPanelHidden.toggle() }
                }
            },
            Item(id: "finish-\(context)", title: finishTitle, symbol: model.finishActionSymbol,
                 shortcut: ShortcutStore.label(for: .finishThread), disabledReason: selectedReason,
                 isCurrent: { canRunInSelectedThread() && model.finishActionTitle == finishTitle }) {
                model.finishSelectedThread()
            },
            Item(id: "mission-control", title: "Hydra Mission Control", symbol: "point.3.connected.trianglepath.dotted",
                 shortcut: ShortcutStore.label(for: .openHydraMissionControl), disabledReason: libraryReady ? nil : "Wait for the workspace library.",
                 isCurrent: { model.isLibraryLoaded && !model.isTransferringWorkspace }) {
                model.isHydraMissionControlPresented = true
            },
        ]
        actions.append(Item(id: "settings", title: "Settings", symbol: "gearshape", shortcut: ShortcutStore.label(for: .openSettings)) {
            WindowManager.shared.showSettings()
        })

        let queuedReviews = reviewThreadIDs.compactMap { id -> Item? in
            guard let thread = model.workspaceNavigationThread(id) else { return nil }
            return Item(id: "approval-review-\(id)", title: "Review approval in \(thread.title)",
                        subtitle: model.project(thread.projectID)?.name, symbol: "checkmark.shield",
                        restoresFocusOnRun: false, isCurrent: {
                guard model.isLibraryLoaded, !model.isTransferringWorkspace,
                      model.workspaceNavigationThread(id, in: thread.projectID) != nil,
                      let runtime = model.existingRuntime(for: id) else { return false }
                return !runtime.approvals.isEmpty
            }) {
                if model.navigateToWorkspaceThread(id, in: thread.projectID) { WindowManager.shared.hideSettings() }
            }
        }
        if !model.orphanHydraRecoveries.isEmpty {
            actions.insert(Item(id: "review-goal-recovery", title: "Review interrupted Hydra goals", symbol: "exclamationmark.triangle",
                                isCurrent: { !model.orphanHydraRecoveries.isEmpty }) {
                model.isHydraMissionControlPresented = true
            }, at: 0)
        }
        actions.insert(contentsOf: queuedReviews, at: 0)

        let matchingActions = needle.isEmpty ? actions : actions.filter { $0.title.lowercased().contains(needle) }
        let matchingThreads = model.threads
            .filter { !$0.isArchived && !$0.isInPanel && (needle.isEmpty || $0.title.lowercased().contains(needle)) }
            .sorted { $0.updatedAt > $1.updatedAt }
        let suggestedThreads = needle.isEmpty ? matchingThreads.prefix(6) : matchingThreads[...]
        let threads = suggestedThreads
            .map { thread in
                Item(id: "thread-\(thread.id)", title: thread.title, subtitle: model.project(thread.projectID)?.name,
                     symbol: "bubble.left", restoresFocusOnRun: false, isCurrent: {
                    guard model.isLibraryLoaded, !model.isTransferringWorkspace,
                          let live = model.workspaceNavigationThread(thread.id, in: thread.projectID) else { return false }
                    return !live.isInPanel
                }) {
                    if model.navigateToWorkspaceThread(thread.id, in: thread.projectID) { WindowManager.shared.hideSettings() }
                }
            }
        let projects = needle.isEmpty ? [] : model.projects
            .filter {
                $0.name.lowercased().contains(needle) || "open \($0.name)".lowercased().contains(needle)
                    || "new thread in \($0.name)".lowercased().contains(needle)
            }
            .flatMap { project in
                let available = { model.workspaceNavigationProject(matching: project) != nil }
                return [
                    Item(id: "project-\(project.id)", title: "Open \(project.name)", icon: project.icon,
                         symbol: "folder", restoresFocusOnRun: false, isCurrent: available) {
                        model.navigateToWorkspaceProject(project.id)
                        WindowManager.shared.hideSettings()
                    },
                    Item(id: "new-project-thread-\(project.id)", title: "New thread in \(project.name)", icon: project.icon,
                         symbol: "square.and.pencil", restoresFocusOnRun: false, isCurrent: available) {
                        if let current = model.workspaceNavigationProject(matching: project) { model.newThread(in: current) }
                    },
                ]
            }
        if needle.isEmpty {
            return threads + matchingActions
        }
        return matchingActions + projects + threads
    }

    private func focusSearchField() {
        isFocused = false
        Task { @MainActor in
            for delayMs in [0, 20, 60, 120] {
                if delayMs == 0 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(delayMs))
                }
                guard !Task.isCancelled, model.isCommandPalettePresented, !searchConversations else { return }
                if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
                   textView.isFieldEditor,
                   let field = textView.delegate as? NSView,
                   field !== focusRestorer.target {
                    return
                }
                isFocused = false
                await Task.yield()
                guard !Task.isCancelled, model.isCommandPalettePresented, !searchConversations else { return }
                isFocused = true
            }
        }
    }

    private func run(_ id: String) {
        guard resultsQuery == query, let item = visibleItems.first(where: { $0.id == id }), item.disabledReason == nil else { return }
        guard item.isCurrent() else {
            model.showToast("This command is no longer available.")
            return
        }
        if !item.restoresFocusOnRun {
            focusRestorer.discard()
        }
        close()
        item.perform()
    }

    private func close() {
        focusRestorer.restoreIfNeeded()
        model.isCommandPalettePresented = false
    }
}
