/**
 * [INPUT]: Uses AppKit text editing, IDEEditorStore, and optional routed language server state.
 * [OUTPUT]: Provides native editing, syntax navigation, and language server controls for the mounted buffer.
 * [POS]: Routes cross-file definitions to the Files tab and keeps same-file actions in the NSTextView.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

/// AppKit owns the mounted buffer's undo stack and reports completed changes to the editor store.
@MainActor
struct IDETextEditor: View {
    let store: IDEEditorStore
    let path: String
    let workspace: String
    var languageServerSession: LanguageServerSession? = nil
    var diagnosticUpdate: LanguageServerSession.DiagnosticUpdate? = nil
    var onCrossFileDefinition: ((LanguageServerSession.Definition) -> Void)? = nil
    @State private var languageServerTools = IDELanguageServerTools()
    @State private var outline: IDEEditorSyntax.Outline?
    @State private var navigation: IDEEditorSyntax.Navigation?
    @State private var showingLine = false
    @State private var lineInput = ""
    @State private var lineError = false
    @FocusState private var lineFocused: Bool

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
                if let capabilities = languageServerSession?.capabilities,
                   IDELanguageServerTools.supportsDocumentSync(capabilities) {
                    languageServerMenu(capabilities)
                }
                Button("Go to Line") {
                    lineInput = ""
                    lineError = false
                    showingLine = true
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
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
                path: path, workspace: workspace, languageServerTools: languageServerTools,
                languageServerSession: languageServerSession, diagnosticUpdate: diagnosticUpdate,
                onCrossFileDefinition: onCrossFileDefinition,
                onOutline: { outline = $0 },
                onTextChange: { store.updateText($0, at: path, workspace: workspace) }
            )
        }
    }

    private func languageServerMenu(_ capabilities: LanguageServerSession.Capabilities) -> some View {
        let result = languageServerTools.presentation
        return Menu("Language Server") {
            Button("Diagnostics") { languageServerTools.showDiagnostics() }
                .keyboardShortcut("m", modifiers: [.command, .shift])
            if capabilities.hover {
                Button("Hover") { languageServerTools.request(.hover) }
                    .keyboardShortcut("i", modifiers: [.command, .option])
            }
            if capabilities.definition {
                Button("Go to Definition") { languageServerTools.request(.definition) }
                    .keyboardShortcut("j", modifiers: [.command, .option])
            }
            if capabilities.completion {
                Button("Completion") { languageServerTools.request(.completion) }
                    .keyboardShortcut(".", modifiers: [.command, .option])
            }
        }
        .fixedSize()
        .popover(isPresented: Binding(
            get: { result != nil },
            set: { if !$0 { languageServerTools.dismiss() } }
        )) {
            VStack(alignment: .leading, spacing: 8) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let result = languageServerTools.presentation { languageServerResult(result) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Close") { languageServerTools.dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            .frame(width: 340, height: 240)
        }
    }

    @ViewBuilder
    private func languageServerResult(_ result: IDELanguageServerTools.Presentation) -> some View {
        switch result {
        case .loading:
            ProgressView("Waiting for the language server…")
        case .message(let message):
            Text(verbatim: message)
        case .diagnostics(let diagnostics):
            if diagnostics.isEmpty { Text("No diagnostics for this buffer.") }
            ForEach(diagnostics.indices, id: \.self) { index in
                let diagnostic = diagnostics[index]
                Button {
                    languageServerTools.selectDiagnostic(diagnostic)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Line \(diagnostic.range.start.line + 1)").foregroundStyle(.secondary)
                        Text(verbatim: diagnostic.message)
                    }
                }
            }
        case .hover(let paragraphs):
            ForEach(paragraphs.indices, id: \.self) { index in
                Text(verbatim: paragraphs[index]).textSelection(.enabled)
            }
        case .definitions(let targets):
            ForEach(targets.indices, id: \.self) { index in
                let target = targets[index]
                Button {
                    languageServerTools.selectDefinition(target)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: target.url.path)
                        Text("Line \(target.range.start.line + 1)").foregroundStyle(.secondary)
                    }
                }
                .disabled(!languageServerTools.canSelectDefinition(target))
            }
        case .completions(let items):
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                Button {
                    languageServerTools.previewCompletion(item)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.label)
                        if let detail = item.detail { Text(verbatim: detail).foregroundStyle(.secondary) }
                    }
                }
            }
        case .completionPreview(let preview):
            Text(verbatim: preview.item.label).font(.headline)
            if let documentation = preview.item.documentation {
                Text(verbatim: documentation).textSelection(.enabled)
            }
            if let original = preview.original, !original.isEmpty {
                Text("Replace")
                Text(verbatim: original).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            if preview.item.insertText.isEmpty {
                Text("Delete the indicated text.")
            } else {
                Text("Insert")
                Text(verbatim: preview.item.insertText).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            }
            if !preview.item.additionalEdits.isEmpty {
                Text("Additional edits")
                ForEach(preview.item.additionalEdits.indices, id: \.self) { index in
                    let edit = preview.item.additionalEdits[index]
                    Text("Line \(edit.range.start.line + 1), column \(edit.range.start.character + 1)")
                    Text(verbatim: edit.newText).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
            }
            if preview.range != nil {
                Button("Apply Completion") { languageServerTools.acceptCompletion() }
            } else {
                Text("This edit is available for preview only.").foregroundStyle(.secondary)
            }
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
    let path: String
    let workspace: String
    let languageServerTools: IDELanguageServerTools
    let languageServerSession: LanguageServerSession?
    let diagnosticUpdate: LanguageServerSession.DiagnosticUpdate?
    let onCrossFileDefinition: ((LanguageServerSession.Definition) -> Void)?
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
        context.coordinator.updateLanguageServer(textView)
        context.coordinator.refreshSyntax(textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.editor = self
        guard let textView = scrollView.documentView as? IDEUndoTextView else { return }
        guard !textView.hasMarkedText(), !textView.history.isUndoing, !textView.history.isRedoing else {
            context.coordinator.updateLanguageServer(textView)
            return
        }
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
        context.coordinator.updateLanguageServer(textView)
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
            guard let textView, notification.object as? NSTextView === textView else { return }
            editor.onTextChange(textView.string)
            editor.languageServerTools.bufferDidChange()
            refreshSyntax(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView, notification.object as? NSTextView === textView else { return }
            editor.languageServerTools.selectionDidChange()
        }

        func updateLanguageServer(_ textView: NSTextView) {
            editor.languageServerTools.update(
                editor: textView, path: editor.path, workspace: editor.workspace, session: editor.languageServerSession,
                diagnostics: editor.diagnosticUpdate, onDefinition: editor.onCrossFileDefinition
            )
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
            if let textView { editor.languageServerTools.detach(editor: textView) }
            NotificationCenter.default.removeObserver(self)
            textView = nil
        }

        @objc private func undoDidFinish(_ notification: Notification) {
            guard let textView, notification.object as? UndoManager === textView.history else { return }
            // AppKit undo can restore native text without calling textDidChange.
            editor.onTextChange(textView.string)
            editor.languageServerTools.bufferDidChange()
            refreshSyntax(textView)
        }
    }
}

private final class IDEUndoTextView: NSTextView {
    let history = UndoManager()

    override var undoManager: UndoManager? { history }
}
