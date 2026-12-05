/**
 * [INPUT]: Uses the active workspace, authorized IDE file services, and editor buffer state.
 * [OUTPUT]: Presents the IDE tabs, workspace splits, and language server configuration.
 * [POS]: Routes file opening and language tools through the active authorized workspace.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI
import Foundation

/// The IDE pane's content: a tab bar over a Files tree-plus-editor and a
/// Changes diff list. The open buffers live in `AppModel.ideEditor`, so they
/// survive the pane toggling; the pane only writes a file when it is saved.
struct IDESectionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Tab: Hashable {
        case files
        case changes
        case terminal
    }

    private struct FileRequest: Equatable {
        let id = UUID()
        let scope: IDEProjectFileSearch.Scope
        let path: String
        var definition: LanguageServerSession.Definition?
        var sessionID: ObjectIdentifier?
    }

    @State private var tab: Tab = .files
    @State private var fileRequest: FileRequest?
    @State private var filePickerScope: IDEProjectFileSearch.Scope?
    @State private var languageServer = IDELanguageServerWorkspace()
    @State private var configurationScope: IDELanguageServerWorkspace.Scope?
    @State private var definitionJump: (path: String, jump: IDETextEditor.DefinitionJump)?

    private var languageScope: IDELanguageServerWorkspace.Scope? {
        Self.languageScope(for: model)
    }

    private static func languageScope(for model: AppModel) -> IDELanguageServerWorkspace.Scope? {
        guard let workspace = model.workingDirectory, let thread = model.selectedThread, !thread.isArchived else { return nil }
        return .init(projectID: thread.projectID, path: workspace)
    }

    private var fileScope: IDEProjectFileSearch.Scope? {
        guard let workspace = model.workingDirectory, let thread = model.selectedThread, !thread.isArchived else { return nil }
        return .init(workspace: workspace, threadID: thread.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
                .padding(.horizontal, Chrome.chromeHorizontalPadding)
                .padding(.top, Chrome.chromeTopPadding)
                .padding(.bottom, 8)

            switch tab {
            case .files:
                filesTab
            case .changes:
                changesTab
            case .terminal:
                terminalTab
            }
        }
        .task(id: model.localSearchFileRequest?.id) {
            guard let request = model.localSearchFileRequest else { return }
            let url = await model.localSearch.currentArtifactURL(request.target)
            guard !Task.isCancelled, model.localSearchFileRequest?.id == request.id else { return }
            defer { model.localSearchFileRequest = nil }
            guard let scope = fileScope, scope.threadID == request.threadID,
                  model.localSearchScope[request.threadID] == request.scope,
                  scope.workspace == request.target.workspace else { return }
            guard let url else {
                model.showToast("This artifact changed before the editor could open it.")
                return
            }
            tab = .files
            let root = URL(fileURLWithPath: scope.workspace).resolvingSymlinksInPath().path
            let path = TouchedPaths.relative(url.path, root: root)
                .map { (scope.workspace as NSString).appendingPathComponent($0) } ?? url.path
            requestOpen(path, in: scope)
        }
        .task(id: fileRequest) {
            guard let request = fileRequest else { return }
            defer { if fileRequest == request { fileRequest = nil } }
            let workspace = request.scope.workspace
            let store = model.ideEditor
            let isCurrent: @MainActor () -> Bool = {
                guard fileRequest == request, fileScope == request.scope else { return false }
                guard let sessionID = request.sessionID else { return true }
                return languageScope.flatMap { languageServer.session(for: $0) }.map(ObjectIdentifier.init) == sessionID
            }
            guard isCurrent() else { return }
            await store.open(request.path, workspace: workspace, isCurrent: isCurrent)
            if let definition = request.definition {
                let disk = await IDEFileIO.loadTextFile(request.path, workspace: workspace)
                guard !Task.isCancelled, isCurrent() else { return }
                guard let disk, store.tabs(in: workspace).selected == request.path,
                      let buffer = store.openFile(at: request.path, workspace: workspace),
                      let jump = IDETextEditor.DefinitionJump(target: definition, diskText: disk.text, bufferText: buffer.text)
                else {
                    model.showToast("The definition does not match the current file.")
                    return
                }
                definitionJump = (request.path, jump)
            }
        }
        .onChange(of: fileScope) { _, scope in
            if fileRequest?.scope != scope { fileRequest = nil }
            if filePickerScope != scope { filePickerScope = nil }
            definitionJump = nil
        }
        .onChange(of: languageScope) { _, scope in
            languageServer.keepOnly(scope)
            if configurationScope != scope { configurationScope = nil }
        }
        .onChange(of: languageServer.failure) { _, failure in
            if let failure { model.showToast(failure) }
        }
        .onDisappear { languageServer.stop() }
        .sheet(item: $configurationScope, content: languageServerConfiguration)
        .sheet(item: $filePickerScope) { scope in
            IDEProjectFilePicker(scope: scope) {
                filePickerScope == scope && fileScope == scope
            } open: { path in
                requestOpen(path, in: scope)
                filePickerScope = nil
            } close: {
                filePickerScope = nil
            }
        }
    }

    private func requestOpen(_ path: String, in scope: IDEProjectFileSearch.Scope) {
        guard fileScope == scope else { return }
        definitionJump = nil
        fileRequest = FileRequest(scope: scope, path: path)
    }

    private func openDefinition(
        _ definition: LanguageServerSession.Definition, in scope: IDEProjectFileSearch.Scope, from session: LanguageServerSession
    ) {
        guard fileScope == scope, let languageScope, languageServer.session(for: languageScope) === session,
              let path = languageServer.definitionPath(definition.url, in: languageScope, from: session) else { return }
        definitionJump = nil
        fileRequest = FileRequest(scope: scope, path: path, definition: definition, sessionID: ObjectIdentifier(session))
    }

    private func languageServerConfiguration(_ scope: IDELanguageServerWorkspace.Scope) -> some View {
        let activeModel = model
        let isCurrent: @MainActor () -> Bool = { [weak activeModel] in
            activeModel.flatMap { Self.languageScope(for: $0) } == scope
        }
        return VStack(alignment: .trailing, spacing: 0) {
            IDELanguageServerConfigurationPane(
                store: languageServer.approvals, projectID: scope.projectID, workspacePath: scope.path,
                isRunning: languageServer.session(for: scope) != nil,
                onStart: { executable in
                    try await languageServer.start(executable, in: scope, isCurrent: isCurrent)
                },
                onStop: { await languageServer.shutdown(in: scope) }
            )
            Divider()
            Button("Done") { configurationScope = nil }
                .padding(12)
        }
        .frame(width: 460, height: 420)
    }

    // MARK: - Tab bar

    private var tabBar: some View {
        HStack(spacing: 2) {
            segment("Files", for: .files)
            segment("Changes", for: .changes)
            segment("Terminal", for: .terminal)
            Spacer()
            if let languageScope {
                Button { configurationScope = languageScope } label: {
                    Image(systemName: "gearshape")
                        .padding(.horizontal, 9)
                }
                .buttonStyle(.plain)
                .help("Configure Language Server")
                .accessibilityLabel("Configure Language Server")
            }
        }
        .frame(height: Chrome.capsuleContentHeight)
        .chromeGlassCapsule()
        .background { NoWindowDragArea() }
        .animation(reduceMotion ? nil : Chrome.hover, value: tab)
    }

    private func segment(_ title: String, for target: Tab) -> some View {
        let isSelected = tab == target
        return Button {
            guard tab != target else { return }
            withAnimation(reduceMotion ? nil : Chrome.hover) { tab = target }
        } label: {
            Text(verbatim: title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? Chrome.primaryText : Chrome.secondaryText)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(
                    Capsule(style: .continuous)
                        .fill(isSelected ? Chrome.accent.opacity(0.22) : Chrome.overlay(0))
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityLabel(Text(verbatim: title))
    }

    // MARK: - Files tab

    private var filesTab: some View {
        let scope = fileScope
        let store = model.ideEditor
        let tabs = scope.map { store.tabs(in: $0.workspace) }
        let content: some View = Group {
            if let scope, let tabs {
                let directory = scope.workspace
                let selectedFile = Binding<String?>(
                    get: { store.tabs(in: directory).selected },
                    set: { path in
                        if let path { requestOpen(path, in: scope) }
                    }
                )
                HStack(spacing: 0) {
                    FileTreeColumn(directory: directory, store: store, selectedFile: selectedFile)
                        .frame(width: 200)
                    Rectangle()
                        .fill(Chrome.overlay(0.12))
                        .frame(width: 1)
                    VStack(spacing: 0) {
                        IDEWorkspaceTabBar(workspace: directory, store: store) { path in
                            requestOpen(path, in: scope)
                        } findFile: {
                            filePickerScope = scope
                        }
                        HSplitView {
                            if tabs.isSplit || tabs.activePane == .primary {
                                editorPane(.primary, in: scope, active: tabs.activePane == .primary)
                            }
                            if tabs.isSplit || tabs.activePane == .secondary {
                                editorPane(.secondary, in: scope, active: tabs.activePane == .secondary)
                            }
                        }
                    }
                    .id(directory)
                }
            } else {
                emptyHint("Select a thread to browse its files.")
            }
        }
        .task(id: [scope?.workspace, tabs?.primarySelection, tabs?.secondarySelection]) {
            await store.loadState()
            guard !Task.isCancelled, let scope else { return }
            let tabs = store.tabs(in: scope.workspace)
            for path in [tabs.primarySelection, tabs.secondarySelection].compactMap({ $0 }) {
                await store.loadTabContents(path, workspace: scope.workspace)
            }
        }
        return content
    }

    private func editorPane(_ pane: IDEEditorStore.Pane, in scope: IDEProjectFileSearch.Scope, active: Bool) -> some View {
        let directory = scope.workspace
        let store = model.ideEditor
        let session = languageScope.flatMap { languageServer.session(for: $0) }
        let selectedPath = store.tabs(in: directory).selection(in: pane)
        let diagnostic = selectedPath.flatMap { path in
            languageScope.flatMap { languageServer.diagnostic(for: path, in: $0) }
        }
        let jump = active && session != nil && definitionJump?.path == selectedPath ? definitionJump?.jump : nil
        let activate = {
            if fileScope == scope { store.activatePane(pane, workspace: directory) }
        }
        return EditorColumn(
            workspace: directory, store: store, isActive: active, languageServerSession: session,
            diagnostics: diagnostic, definitionJump: jump, onDefinitionConsumed: { id in
                if definitionJump?.jump.id == id { definitionJump = nil }
            }, onCrossFileDefinition: { definition in
                if let session {
                    activate()
                    openDefinition(definition, in: scope, from: session)
                }
            }, selectedFile: Binding(
                get: { store.tabs(in: directory).selection(in: pane) },
                set: { path in
                    guard let path else { return }
                    activate()
                    requestOpen(path, in: scope)
                }
            )
        )
        .frame(minWidth: 150)
        .background { IDEEditorPaneFocus(activate: activate) }
        .simultaneousGesture(TapGesture().onEnded { activate() })
    }

    @ViewBuilder
    private var changesTab: some View {
        let directory = model.workingDirectory
        if directory == nil {
            emptyHint("Select a thread to see its changes.")
        } else {
            IDEChangesColumn(directory: directory!, store: model.ideEditor)
        }
    }

    // MARK: - Terminal tab

    /// The Terminal tab: the thread's own shell, shared with the chat's bottom
    /// terminal through the store, so the two show the same shell.
    @ViewBuilder
    private var terminalTab: some View {
        let directory = model.workingDirectory
        if let threadID = model.selectedThreadID, let directory {
            IDETerminalView(
                threadID: threadID,
                directory: directory,
                runtime: model.runtime(for: threadID),
                onReturnToFiles: { tab = .files }
            )
        } else {
            emptyHint("Select a thread to open its terminal.")
        }
    }

    private func emptyHint(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct IDEEditorPaneFocus: NSViewRepresentable {
    let activate: () -> Void

    func makeNSView(context: Context) -> FocusView { FocusView(frame: .zero) }

    func updateNSView(_ view: FocusView, context: Context) {
        view.activate = activate
    }

    final class FocusView: NSView {
        var activate: (() -> Void)?
        private weak var observedWindow: NSWindow?
        private weak var lastEditor: NSTextView?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.didUpdateNotification, object: observedWindow)
            }
            observedWindow = window
            lastEditor = nil
            guard let window else { return }
            center.addObserver(self, selector: #selector(windowDidUpdate(_:)), name: NSWindow.didUpdateNotification, object: window)
        }

        @objc private func windowDidUpdate(_ notification: Notification) {
            // Native text focus arrives through AppKit, including keyboard focus changes.
            guard let editor = focusedEditor else {
                lastEditor = nil
                return
            }
            guard editor !== lastEditor else { return }
            lastEditor = editor
            Task { @MainActor [weak self, weak editor] in
                guard let self, let editor, editor === self.focusedEditor else { return }
                self.activate?()
            }
        }

        private var focusedEditor: NSTextView? {
            guard let editor = window?.firstResponder as? NSTextView, !editor.isFieldEditor,
                  let scroll = editor.enclosingScrollView else { return nil }
            let center = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
            return convert(bounds, to: nil).contains(center) ? editor : nil
        }
    }
}

// MARK: - File tree

/// The tree column of the Files tab: up to three levels of directories, each
/// expandable, children listed on demand, files selectable to open in the editor,
/// and a small mark on the ones whose buffer is dirty.
private struct FileTreeColumn: View {
    let directory: String
    let store: IDEEditorStore
    @Binding var selectedFile: String?

    /// Three visible levels: the root's children at depth 0 down to depth 2.
    private static let maxDepth = 2

    @State private var nodes: [IDEFileNode] = []
    @State private var expanded: Set<String> = []
    @State private var loadedChildren: [String: [IDEFileNode]] = [:]
    @State private var fileFilter = ""

    var body: some View {
        VStack(spacing: 0) {
            filterField
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(filteredRows) { entry in
                        rowView(entry.node, depth: entry.depth)
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 12))
        // One-level listing; restarting when the working directory moves keeps
        // the root in step with the thread, and the state resets with it.
        .task(id: directory) {
            nodes = IDEFileTree.children(of: directory, workspace: directory) ?? []
            expanded.removeAll()
            loadedChildren.removeAll()
            fileFilter = ""
        }
        // The drift tick lives here, not in the Changes column's poll, so an
        // agent write to an open buffer is detected on this tab too.
        .task(id: directory) {
            while !Task.isCancelled {
                await store.checkDiskDrift(workspace: directory)
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// The filter field up top: while it has text, the tree narrows to the
    /// matching rows instead of the full visible tree.
    private var filterField: some View {
        TextField("Filter…", text: $fileFilter)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Chrome.overlay(0.08)))
            .padding(.horizontal, 4)
            .padding(.top, 6)
    }

    /// A visible tree row: a node and how deep it sits, addressed by the
    /// node's id (unique within one tree).
    private struct Row: Identifiable {
        let node: IDEFileNode
        let depth: Int
        var id: String { node.id }
    }

    /// The tree flattened to the rows that show right now: each open
    /// directory's children indented under it, up to the depth cap.
    private var visibleRows: [Row] {
        var rows: [Row] = []
        for node in nodes { append(node, depth: 0, into: &rows) }
        return rows
    }

    /// The rows on screen: the full visible tree while the filter is empty,
    /// else only the matching rows — a directory counts as a match when one
    /// of its already-loaded descendants does, so the path to a hit stays visible.
    private var filteredRows: [Row] {
        guard !fileFilter.isEmpty else { return visibleRows }
        let query = fileFilter.lowercased()
        return visibleRows.filter { row in
            let node = row.node
            if !node.isDirectory {
                return node.name.lowercased().contains(query) || node.relativePath.lowercased().contains(query)
            }
            return node.name.lowercased().contains(query)
                || descendantMatches(node, query: query)
        }
    }

    /// Whether any already-loaded child of `directory` matches `query`; the
    /// filter only sees what the tree has listed so far, which is the set the
    /// user can act on without expanding.
    private func descendantMatches(_ directory: IDEFileNode, query: String) -> Bool {
        (loadedChildren[directory.id] ?? [])
            .contains { $0.isDirectory
                ? ($0.name.lowercased().contains(query) || descendantMatches($0, query: query))
                : ($0.name.lowercased().contains(query) || $0.relativePath.lowercased().contains(query))
            }
    }

    private func append(_ node: IDEFileNode, depth: Int, into rows: inout [Row]) {
        rows.append(Row(node: node, depth: depth))
        if node.isDirectory, expanded.contains(node.id), depth < Self.maxDepth {
            for child in loadedChildren[node.id] ?? [] {
                append(child, depth: depth + 1, into: &rows)
            }
        }
    }

    @ViewBuilder
    private func rowView(_ node: IDEFileNode, depth: Int) -> some View {
        if node.isDirectory {
            directoryRow(node, depth: depth)
        } else {
            fileRow(node, depth: depth)
        }
    }

    private func toggleDirectory(_ node: IDEFileNode) {
        if expanded.contains(node.id) {
            expanded.remove(node.id)
        } else {
            expanded.insert(node.id)
            if loadedChildren[node.id] == nil {
                loadedChildren[node.id] = IDEFileTree.children(of: node.id, workspace: directory) ?? []
            }
        }
    }

    private func directoryRow(_ node: IDEFileNode, depth: Int) -> some View {
        let isOpen = expanded.contains(node.id)
        let canExpand = depth < Self.maxDepth
        return HStack(spacing: 4) {
            if canExpand {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 11)
            } else {
                Spacer().frame(width: 11)
            }
            Image(systemName: isOpen ? "folder.open" : "folder")
                .font(.system(size: 11))
                .foregroundStyle(Chrome.secondaryText)
            Text(node.name)
                .lineLimit(1)
                .foregroundStyle(Chrome.primaryText)
        }
        .padding(.leading, CGFloat(depth) * 12)
        .contentShape(Rectangle())
        .onTapGesture {
            guard canExpand else { return }
            // Selecting a directory expands it rather than loading it; the
            // children are listed only the first time it opens.
            toggleDirectory(node)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.name)
        .accessibilityValue(canExpand ? IDEAccessibility.directoryValue(isExpanded: isOpen) : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard canExpand else { return }
            toggleDirectory(node)
        }
    }

    private func fileRow(_ node: IDEFileNode, depth: Int) -> some View {
        let isSelected = selectedFile == node.id
        let isDirty = store.isDirty(node.id, workspace: directory)
        return HStack(spacing: 4) {
            Spacer().frame(width: 11)
            Image(systemName: IDEFileIcon.symbol(for: node.id))
                .font(.system(size: 11))
                .foregroundStyle(isSelected ? Chrome.accent : Chrome.secondaryText)
            Text(node.name)
                .lineLimit(1)
                .foregroundStyle(Chrome.primaryText)
            if isDirty {
                // The buffer's unsaved mark: it sits after the name, and with the
                // row's trailing background it tucks into the row's edge.
                Circle()
                    .fill(Chrome.accent)
                    .frame(width: 4, height: 4)
            }
        }
        .padding(.leading, CGFloat(depth) * 12)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Chrome.accent.opacity(0.14))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // The pick both opens the buffer and moves the tree's highlight;
            // the parent's `onChange` of the selection is where the open lands.
            selectedFile = node.id
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.name)
        .accessibilityValue(IDEAccessibility.fileValue(isDirty: isDirty))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            selectedFile = node.id
        }
    }
}

// MARK: - Editor

/// The editor column beside the tree: the open file in a native text editor,
/// a save control up top, and a banner when the file changed
/// on disk under an edited buffer. The text lives in `IDEEditorStore`, not
/// here — this view only moves it.
private struct EditorColumn: View {
    private enum CopySource: Equatable {
        case buffer(String)
        case legacyDraft(String)
    }

    let workspace: String
    let store: IDEEditorStore
    let isActive: Bool
    let languageServerSession: LanguageServerSession?
    let diagnostics: LanguageServerSession.DiagnosticUpdate?
    let definitionJump: IDETextEditor.DefinitionJump?
    let onDefinitionConsumed: (UUID) -> Void
    let onCrossFileDefinition: (LanguageServerSession.Definition) -> Void
    @Binding var selectedFile: String?

    /// The last failed save's note, shown under the header until it is cleared.
    @State private var saveError: String?
    @State private var saveReceipt: String?
    @State private var copyPath = ""
    @State private var copySource: CopySource?
    @State private var copyPromptIsPresented = false
    @State private var copying = false
    @State private var review: IDEFileIO.ConflictReview?
    @State private var reviewError: String?
    @State private var reviewing = false
    @State private var applyingReview = false

    /// The buffer currently on screen, when it is open.
    private var file: IDEEditorStore.OpenFile? {
        guard let selectedFile else { return nil }
        return store.displayedFile(at: selectedFile, workspace: workspace)
    }

    var body: some View {
        VStack(spacing: 0) {
            draftPicker
            if let recoveryError = store.recoveryError {
                saveErrorStrip(recoveryError)
            }
            if let saveError {
                saveErrorStrip(saveError)
            }
            if let saveReceipt {
                Text(verbatim: saveReceipt)
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
            }
            if let file {
                editorBody(file: file)
            } else {
                emptyHint(selectedFile == nil ? "Select a file to open it." : "Binary or too large")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Save a Copy", isPresented: $copyPromptIsPresented) {
            TextField("Workspace-relative path", text: $copyPath)
            Button("Cancel", role: .cancel) {}
            Button("Save Copy", action: saveCopy)
                .disabled(copyPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            if case .legacyDraft? = copySource {
                Text("The original workspace of this older draft is unknown. Enter a new file path inside the current workspace to recover a copy.")
            } else {
                Text("Enter a new file path inside this workspace.")
            }
        }
        .sheet(item: $review) { snapshot in
            reviewSheet(snapshot)
        }
        .onChange(of: workspace) { _, _ in
            review = nil
            copyPromptIsPresented = false
            copySource = nil
            saveError = nil
            saveReceipt = nil
        }
        .onChange(of: selectedFile) { _, _ in
            review = nil
            saveError = nil
            saveReceipt = nil
        }
    }

    @ViewBuilder
    private var draftPicker: some View {
        let drafts = store.recoverableDrafts(workspace: workspace)
        let legacyPaths = store.legacyDraftPaths(workspace: workspace)
        if !drafts.isEmpty || !legacyPaths.isEmpty {
            HStack {
                if !drafts.isEmpty {
                    Menu("Unsaved Drafts") {
                        ForEach(drafts) { draft in
                            Button(TouchedPaths.relative(draft.path, root: workspace) ?? URL(fileURLWithPath: draft.path).lastPathComponent) {
                                selectedFile = draft.path
                            }
                        }
                    }
                }
                if !legacyPaths.isEmpty {
                    Menu("Recover Legacy Draft") {
                        ForEach(legacyPaths, id: \.self) { path in
                            Button(TouchedPaths.relative(path, root: workspace) ?? URL(fileURLWithPath: path).lastPathComponent) {
                                beginCopy(path, source: .legacyDraft(path))
                            }
                        }
                    }
                    .disabled(copying)
                }
            }
            .fixedSize()
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 8)
        }
    }

    private func editorBody(file: IDEEditorStore.OpenFile) -> some View {
        VStack(spacing: 0) {
            header
            switch file.diskAvailability {
            case .missing:
                saveErrorStrip("This file was moved or removed. Use Save Copy to keep the buffer.")
            case .unavailable:
                saveErrorStrip("The disk file is unreadable, unsupported, or too large. Use Save Copy to keep the buffer.")
            case .available where file.hasDiskChange:
                driftBanner
            case .available:
                EmptyView()
            }
            IDETextEditor(
                store: store, path: file.path, workspace: workspace, shortcutsEnabled: isActive,
                languageServerSession: languageServerSession, diagnosticUpdate: diagnostics,
                onCrossFileDefinition: onCrossFileDefinition, definitionJump: definitionJump,
                onDefinitionConsumed: onDefinitionConsumed
            )
            .id(file.path)
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            statusBar(for: file)
        }
    }

    /// The column's bottom line: the file's language on the left, its total
    /// line count on the right.
    private func statusBar(for file: IDEEditorStore.OpenFile) -> some View {
        HStack(spacing: 6) {
            Text(IDEFileIcon.language(file.path) ?? (file.path as NSString).pathExtension)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text("\(store.openFile(at: file.path, workspace: workspace)?.text.split(separator: "\n").count ?? 0) lines")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Chrome.secondaryText)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Chrome.overlay(0.06))
    }

    /// The note under the header after a save that did not land; the buffer
    /// stays dirty and the control returns until the next save.
    private func saveErrorStrip(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(Chrome.danger)
            Text(verbatim: message)
                .font(.system(size: 12))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Chrome.overlay(0.08))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(verbatim: (file?.path as NSString?)?.lastPathComponent ?? "")
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
                .lineLimit(1)
            if let file, file.isDirty {
                Text("Unsaved")
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.accent)
                    .padding(.horizontal, 6)
                    .frame(height: 16)
                    .background(Capsule(style: .continuous).fill(Chrome.accent.opacity(0.14)))
            }
            Spacer(minLength: 0)
            if let file, file.isDirty || file.diskAvailability != .available {
                if file.diskAvailability == .available {
                    saveButton(path: file.path)
                }
                ChromeTextButton(symbol: "document.on.document", title: "Save Copy", help: "Save the buffer to a new file") {
                    beginCopy(file.path, source: .buffer(file.path))
                }
                .disabled(copying)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func saveButton(path: String) -> some View {
        ChromeTextButton(symbol: "square.and.arrow.down", title: "Save", help: "Save \((path as NSString).lastPathComponent)") {
            Task {
                let error = await store.save(path, workspace: workspace)
                if selectedFile == path { saveError = error }
            }
        }
        .keyboardShortcut(isActive ? KeyboardShortcut("s", modifiers: .command) : nil)
    }

    private func beginCopy(_ path: String, source: CopySource) {
        let name = (path as NSString).lastPathComponent as NSString
        let suffix = name.pathExtension
        copyPath = name.deletingPathExtension + "-copy" + (suffix.isEmpty ? "" : "." + suffix)
        copySource = source
        copyPromptIsPresented = true
    }

    private func saveCopy() {
        guard !copying, let source = copySource else { return }
        if case .buffer(let path) = source, path != selectedFile { return }
        let destination = copyPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !destination.isEmpty else { return }
        copying = true
        saveError = nil
        saveReceipt = nil
        Task {
            defer { copying = false }
            do {
                switch source {
                case .buffer(let path):
                    try await store.saveCopy(of: path, to: destination, workspace: workspace)
                case .legacyDraft(let path):
                    try await store.saveLegacyCopy(of: path, to: destination, workspace: workspace)
                }
                if copySource == source { saveReceipt = "Saved a copy to \(destination)." }
            } catch WorkspaceFileAccess.Failure.changed {
                if copySource == source { saveError = "Choose a new path. A file already exists there." }
            } catch {
                if copySource == source { saveError = error.localizedDescription }
            }
        }
    }

    private var driftBanner: some View {
        HStack(spacing: 8) {
            Text("This file changed on disk while you were editing it.")
                .font(.system(size: 12))
                .foregroundStyle(Chrome.primaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button("Review Changes", action: loadConflictReview)
                .disabled(reviewing)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Chrome.overlay(0.08))
    }

    private func loadConflictReview() {
        guard let path = selectedFile, !reviewing else { return }
        reviewing = true
        saveError = nil
        Task {
            defer { reviewing = false }
            do {
                let snapshot = try await store.reviewConflict(at: path, workspace: workspace)
                if selectedFile == path { review = snapshot }
            } catch {
                if selectedFile == path { saveError = "The disk version is unavailable. Use Save Copy to keep your edits." }
            }
        }
    }

    private func reviewSheet(_ snapshot: IDEFileIO.ConflictReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Review Changes").font(.headline)
            Text(verbatim: URL(fileURLWithPath: snapshot.path).lastPathComponent)
            HStack(alignment: .top, spacing: 12) {
                diffPreview("Base → Your Draft", snapshot.editorDiff)
                diffPreview("Base → Disk Version", snapshot.diskDiff)
            }
            if snapshot.canOverwrite {
                Text(verbatim: "Overwrite keeps a backup named \(URL(fileURLWithPath: snapshot.backupPath).lastPathComponent) beside the file.")
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            } else if snapshot.isReadOnly {
                Text("The disk version is read-only. Use Save Copy to keep your edits.")
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            } else {
                Text("Use Save Copy to keep your edits when a full diff is unavailable.")
                    .font(.caption)
                    .foregroundStyle(Chrome.secondaryText)
            }
            if let reviewError {
                saveErrorStrip(reviewError)
            }
            HStack {
                Button("Cancel") { review = nil }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Discard Draft and Reload", role: .destructive) { applyConflictReview(snapshot, overwrite: false) }
                Button("Back Up and Overwrite", role: .destructive) { applyConflictReview(snapshot, overwrite: true) }
                    .disabled(!snapshot.canOverwrite)
            }
            .disabled(applyingReview)
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 340)
        .onAppear { reviewError = nil }
        .interactiveDismissDisabled(applyingReview)
    }

    private func diffPreview(_ title: String, _ diff: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold))
            ScrollView([.vertical, .horizontal]) {
                Text(verbatim: diff)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func applyConflictReview(_ snapshot: IDEFileIO.ConflictReview, overwrite: Bool) {
        guard !applyingReview, review?.id == snapshot.id, selectedFile == snapshot.path,
              workspace == snapshot.workspace else { return }
        applyingReview = true
        reviewError = nil
        Task {
            defer { applyingReview = false }
            do {
                if overwrite {
                    try await store.overwriteReviewedConflict(snapshot)
                    if review?.id == snapshot.id { saveReceipt = "Saved your draft and kept a backup of the disk version." }
                } else {
                    try await store.reloadReviewedConflict(snapshot)
                }
                if review?.id == snapshot.id { review = nil }
            } catch WorkspaceFileAccess.Failure.changed {
                reviewError = "The file or draft changed. Close this review and open a new one."
            } catch {
                reviewError = error.localizedDescription
            }
        }
    }

    private func emptyHint(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Chrome.secondaryText)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
