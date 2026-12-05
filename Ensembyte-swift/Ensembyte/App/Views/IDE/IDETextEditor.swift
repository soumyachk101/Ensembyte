/**
 * [INPUT]: Uses AppKit text editing, the workspace buffer, and the active pane's shortcut state.
 * [OUTPUT]: Provides native typing, undo, syntax highlighting, outline, and line navigation.
 * [POS]: Connects the mounted NSTextView and its current buffer to the Files tab.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

/// AppKit owns the mounted buffer's undo stack and reports completed changes to the editor store.
struct IDETextEditor: View {
    let store: IDEEditorStore
    let path: String
    let workspace: String
    let shortcutsEnabled: Bool
    @State private var outline: IDEEditorSyntax.Outline?
    @State private var navigation: IDEEditorSyntax.Navigation?
    @State private var showingLine = false
    @State private var lineInput = ""
    @State private var lineError = false
    @FocusState private var lineFocused: Bool

    init(store: IDEEditorStore, path: String, workspace: String, shortcutsEnabled: Bool = true) {
        self.store = store
        self.path = path
        self.workspace = workspace
        self.shortcutsEnabled = shortcutsEnabled
    }

    private var text: String { store.openFile(at: path, workspace: workspace)?.text ?? "" }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                if let outline, !outline.symbols.isEmpty {
                    Menu("Outline") {
                        ForEach(outline.symbols) { symbol in
                            Button("\(symbol.name), line \(symbol.line)") {
                                navigation = .init(destination: .symbol(revision: outline.revision, range: symbol.range))
                            }
                        }
                    }
                    .fixedSize()
                }
                Spacer()
                Button("Go to Line") {
                    lineInput = ""
                    lineError = false
                    showingLine = true
                }
                .keyboardShortcut(shortcutsEnabled ? KeyboardShortcut("l", modifiers: [.command, .option]) : nil)
                .popover(isPresented: $showingLine) {
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Line number", text: $lineInput)
                            .focused($lineFocused)
                            .onSubmit(goToLine)
                        if lineError { Text("Enter a line number in this file.").foregroundStyle(.secondary) }
                        Button("Go", action: goToLine)
                    }
                    .padding(12)
                    .frame(width: 230)
                    .onAppear { lineFocused = true }
                }
            }
            IDENativeTextView(
                text: text, language: IDECodeLanguage(path: path), navigation: navigation,
                onOutline: { outline = $0 },
                onTextChange: { store.updateText($0, at: path, workspace: workspace) }
            )
        }
    }

    private func goToLine() {
        guard let line = Int(lineInput), IDECodeAnalysis.lineRange(in: text, line: line) != nil else {
            lineError = true
            return
        }
        showingLine = false
        navigation = .init(destination: .line(line))
    }
}

private struct IDENativeTextView: NSViewRepresentable {
    let text: String
    let language: IDECodeLanguage?
    let navigation: IDEEditorSyntax.Navigation?
    let onOutline: (IDEEditorSyntax.Outline?) -> Void
    let onTextChange: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(editor: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = IDEUndoTextView(frame: .zero)
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .labelColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("File contents")
        textView.string = text
        textView.delegate = context.coordinator
        context.coordinator.observeUndo(of: textView)
        scrollView.documentView = textView
        context.coordinator.refreshSyntax(textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.editor = self
        guard let textView = scrollView.documentView as? IDEUndoTextView, !textView.hasMarkedText(),
              !textView.history.isUndoing, !textView.history.isRedoing else { return }
        let nextText = text
        if !textView.string.utf16.elementsEqual(nextText.utf16) {
            let selection = textView.selectedRange()
            let length = (nextText as NSString).length
            let location = min(selection.location, length)
            textView.breakUndoCoalescing()
            textView.history.removeAllActions()
            textView.string = nextText
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
        context.coordinator.refreshSyntax(textView)
        context.coordinator.navigateIfRequested(textView)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingUndo()
        (scrollView.documentView as? IDEUndoTextView)?.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var editor: IDENativeTextView
        private weak var textView: IDEUndoTextView?
        private let syntax = IDEEditorSyntax()
        private var handledNavigation: UUID?

        init(editor: IDENativeTextView) {
            self.editor = editor
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            editor.onTextChange(textView.string)
            refreshSyntax(textView)
        }

        func refreshSyntax(_ textView: NSTextView) {
            guard !textView.hasMarkedText() else { return }
            syntax.update(textView, language: editor.language, outline: editor.onOutline)
        }

        func navigateIfRequested(_ textView: NSTextView) {
            guard let request = editor.navigation, request.id != handledNavigation else { return }
            handledNavigation = request.id
            let revision = syntax.revision
            Task { [weak self, weak textView] in
                guard let self, let textView, self.textView === textView,
                      self.handledNavigation == request.id, self.syntax.revision == revision,
                      let target = request.destination.resolve(in: textView.string, revision: revision) else { return }
                textView.window?.makeFirstResponder(textView)
                textView.setSelectedRange(target)
                textView.scrollRangeToVisible(target)
            }
        }

        func observeUndo(of textView: IDEUndoTextView) {
            self.textView = textView
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoDidFinish(_:)),
                                                       name: name, object: textView.history)
            }
        }

        func stopObservingUndo() {
            syntax.cancel()
            NotificationCenter.default.removeObserver(self)
            textView = nil
        }

        @objc private func undoDidFinish(_ notification: Notification) {
            guard let textView, notification.object as? UndoManager === textView.history else { return }
            // AppKit undo can restore native text without calling textDidChange.
            editor.onTextChange(textView.string)
            refreshSyntax(textView)
        }
    }
}

private final class IDEUndoTextView: NSTextView {
    let history = UndoManager()

    override var undoManager: UndoManager? { history }
}
