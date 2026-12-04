/**
 * [INPUT]: Reads open and selected editor tabs for the active workspace.
 * [OUTPUT]: Provides keyboard and pointer navigation and closes tabs without discarding drafts.
 * [POS]: Sits above the native editor and leaves tab persistence to IDEEditorStore.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct IDEWorkspaceTabBar: View {
    let workspace: String
    let store: IDEEditorStore
    let open: (String) -> Void

    var body: some View {
        let tabs = store.tabs(in: workspace)
        if !tabs.paths.isEmpty {
            HStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(tabs.paths, id: \.self) { path in
                                tab(path, selected: tabs.selected == path)
                                    .id(path)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .onChange(of: tabs.selected, initial: true) { _, path in
                        if let path { proxy.scrollTo(path) }
                    }
                }
                Menu("Editor Tabs", systemImage: "rectangle.on.rectangle") {
                    Button("Previous Editor Tab") { store.selectRelativeTab(-1, workspace: workspace) }
                        .keyboardShortcut(.tab, modifiers: [.control, .shift])
                    Button("Next Editor Tab") { store.selectRelativeTab(1, workspace: workspace) }
                        .keyboardShortcut(.tab, modifiers: .control)
                }
                .labelStyle(.iconOnly)
                .fixedSize()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    private func tab(_ path: String, selected: Bool) -> some View {
        let name = (path as NSString).lastPathComponent
        let dirty = store.isDirty(path, workspace: workspace)
        return HStack(spacing: 5) {
            Button { open(path) } label: {
                Label(name, systemImage: dirty ? "circle.fill" : "doc")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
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
        .background(selected ? Chrome.accent.opacity(0.16) : Color.clear, in: .rect(cornerRadius: 6))
    }
}
