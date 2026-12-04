/**
 * [INPUT]: Reads open and selected editor tabs for the active workspace.
 * [OUTPUT]: Opens the path picker, selects the active editor pane, and navigates or closes tabs.
 * [POS]: Sits above the native editor and leaves tab persistence to IDEEditorStore.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct IDEWorkspaceTabBar: View {
    let workspace: String
    let store: IDEEditorStore
    let open: (String) -> Void
    let findFile: () -> Void

    var body: some View {
        let tabs = store.tabs(in: workspace)
        HStack(spacing: 4) {
            if tabs.paths.isEmpty {
                Spacer(minLength: 0)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(tabs.paths, id: \.self) { path in
                                tab(path, selected: tabs.selected == path,
                                    alsoVisible: tabs.isSplit && tabs.selection(in: tabs.activePane.other) == path)
                                    .id(path)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: tabs.selected, initial: true) { _, path in
                        if let path { proxy.scrollTo(path) }
                    }
                }
            }
            if tabs.isSplit {
                Picker("Active Editor Pane", selection: Binding(
                    get: { store.tabs(in: workspace).activePane },
                    set: { store.activatePane($0, workspace: workspace) }
                )) {
                    Text("Left").tag(IDEEditorStore.Pane.primary)
                    Text("Right").tag(IDEEditorStore.Pane.secondary)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Button("Find Workspace File", systemImage: "magnifyingglass", action: findFile)
                .labelStyle(.iconOnly)
                .help("Find Workspace File")
                .keyboardShortcut("p", modifiers: .command)
            Button(tabs.isSplit ? "Close Split" : "Split Editor", systemImage: "rectangle.split.2x1") {
                store.setSplit(!tabs.isSplit, workspace: workspace)
            }
            .disabled(!store.recoveryLoaded)
            .labelStyle(.iconOnly)
            .help(tabs.isSplit ? "Close Split" : "Split Editor")
            if !tabs.paths.isEmpty {
                Menu("Editor Tabs", systemImage: "rectangle.on.rectangle") {
                    Button("Previous Editor Tab") { store.selectRelativeTab(-1, workspace: workspace) }
                        .keyboardShortcut(.tab, modifiers: [.control, .shift])
                    Button("Next Editor Tab") { store.selectRelativeTab(1, workspace: workspace) }
                        .keyboardShortcut(.tab, modifiers: .control)
                }
                .labelStyle(.iconOnly)
                .fixedSize()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private func tab(_ path: String, selected: Bool, alsoVisible: Bool) -> some View {
        let name = (path as NSString).lastPathComponent
        let dirty = store.isDirty(path, workspace: workspace)
        let background = selected ? Chrome.accent.opacity(0.16) : (alsoVisible ? Chrome.overlay(0.10) : .clear)
        return HStack(spacing: 5) {
            Button { open(path) } label: {
                Label(name, systemImage: dirty ? "circle.fill" : "doc")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityValue(alsoVisible ? "Open in the other pane" : "")
            .accessibilityHint(dirty ? "Unsaved edits" : "")
            .help(path)
            Button { store.closeTab(path, workspace: workspace) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(name)")
        }
        .font(.system(size: 11))
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(background, in: .rect(cornerRadius: 6))
    }
}
