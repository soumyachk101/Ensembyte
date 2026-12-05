/**
 * [INPUT]: Uses a started LanguageServerSession, routed diagnostics, and the mounted NSTextView.
 * [OUTPUT]: Supplies editor actions, exact UTF-16 ranges, and explicit completion previews.
 * [POS]: Owns the mounted buffer's document token and retires work when its context changes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Observation

@MainActor
@Observable
final class IDELanguageServerTools {
    typealias Definition = LanguageServerSession.Definition
    typealias Diagnostic = LanguageServerSession.Diagnostic
    typealias CompletionItem = LanguageServerSession.CompletionItem

    enum Query {
        case hover, definition, completion

        func isSupported(by capabilities: LanguageServerSession.Capabilities) -> Bool {
            switch self {
            case .hover: capabilities.hover
            case .definition: capabilities.definition
            case .completion: capabilities.completion
            }
        }
    }

    enum Presentation {
        case loading
        case message(String)
        case diagnostics([Diagnostic])
        case hover([String])
        case definitions([Definition])
        case completions([CompletionItem])
        case completionPreview(CompletionPreview)
    }

    struct CompletionPreview {
        let item: CompletionItem
        let range: NSRange?
        let original: String?

        init(item: CompletionItem, buffer: UTF16Ranges, selection: NSRange) {
            self.item = item
            let primaryRange: NSRange?
            if let replacement = item.replacement {
                let target = replacement.range
                if target.start.line == target.end.line,
                   let resolved = buffer.range(target), resolved.location <= selection.location,
                   NSMaxRange(selection) <= NSMaxRange(resolved) {
                    primaryRange = resolved
                } else {
                    primaryRange = nil
                }
            } else {
                primaryRange = selection.length == 0 ? selection : nil
            }
            original = primaryRange.map { buffer.text.substring(with: $0) }
            range = item.additionalEdits.isEmpty ? primaryRange : nil
        }
    }

    struct UTF16Ranges {
        fileprivate let text: NSString
        private let lineStarts: [Int]

        init(_ source: String) {
            text = source as NSString
            var starts = [0]
            var offset = 0
            var afterCR = false
            for unit in source.utf16 {
                if unit == 13 || unit == 10 {
                    if unit == 10, afterCR { starts.removeLast() }
                    starts.append(offset + 1)
                }
                afterCR = unit == 13
                offset += 1
            }
            lineStarts = starts
        }

        func position(at offset: Int) -> LanguageServerSession.Position? {
            guard (0...text.length).contains(offset), isScalarBoundary(offset) else { return nil }
            var lower = 0
            var upper = lineStarts.count
            while lower + 1 < upper {
                let middle = lower + (upper - lower) / 2
                if lineStarts[middle] <= offset { lower = middle } else { upper = middle }
            }
            guard offset <= end(ofLine: lower) else { return nil }
            return .init(line: lower, character: offset - lineStarts[lower])
        }

        func range(_ span: LanguageServerSession.TextRange) -> NSRange? {
            range(from: span.start, to: span.end)
        }

        func range(from start: LanguageServerSession.Position, to end: LanguageServerSession.Position) -> NSRange? {
            guard let lower = offset(of: start), let upper = offset(of: end), lower <= upper else { return nil }
            return NSRange(location: lower, length: upper - lower)
        }

        func contains(_ range: NSRange) -> Bool {
            guard (0...text.length).contains(range.location),
                  (0...(text.length - range.location)).contains(range.length) else { return false }
            return position(at: range.location) != nil && position(at: NSMaxRange(range)) != nil
        }

        private func offset(of position: LanguageServerSession.Position) -> Int? {
            guard lineStarts.indices.contains(position.line) else { return nil }
            let start = lineStarts[position.line]
            guard (0...(end(ofLine: position.line) - start)).contains(position.character) else { return nil }
            let offset = start + position.character
            return isScalarBoundary(offset) ? offset : nil
        }

        private func end(ofLine line: Int) -> Int {
            guard line + 1 < lineStarts.count else { return text.length }
            let terminator = lineStarts[line + 1] - 1
            if terminator > lineStarts[line], text.character(at: terminator) == 10,
               text.character(at: terminator - 1) == 13 { return terminator - 1 }
            return terminator
        }

        private func isScalarBoundary(_ offset: Int) -> Bool {
            offset == text.length || !(0xDC00...0xDFFF).contains(text.character(at: offset))
        }
    }

    private struct Context {
        let id = UUID()
        let document: LanguageServerSession.Document
        let text: String
        let ranges: UTF16Ranges
        let selection: NSRange
    }

    var presentation: Presentation? {
        access(keyPath: \.presentation)
        return currentPresentation
    }

    @ObservationIgnored private var currentPresentation: Presentation?
    @ObservationIgnored private var presentationRefreshPending = false
    @ObservationIgnored private weak var editor: NSTextView?
    @ObservationIgnored private var session: LanguageServerSession?
    @ObservationIgnored private var document: LanguageServerSession.Document?
    @ObservationIgnored private var documentText: String?
    @ObservationIgnored private var documentIsSynchronized = false
    @ObservationIgnored private var path: String?
    @ObservationIgnored private var workspace: String?
    @ObservationIgnored private var diagnostics: LanguageServerSession.DiagnosticUpdate?
    @ObservationIgnored private var onDefinition: ((Definition) -> Void)?
    @ObservationIgnored private var active: Context?
    @ObservationIgnored private var pending: Task<Void, Never>?

    static func supportsDocumentSync(_ capabilities: LanguageServerSession.Capabilities) -> Bool {
        capabilities.openClose || capabilities.change == .full
    }

    func update(editor: NSTextView, path: String, workspace: String, session: LanguageServerSession?,
                diagnostics: LanguageServerSession.DiagnosticUpdate?, onDefinition: ((Definition) -> Void)?) {
        if self.editor !== editor || self.session !== session || self.path != path || self.workspace != workspace {
            detach()
            self.editor = editor
            self.session = session
            self.path = path
            self.workspace = workspace
        }
        self.onDefinition = onDefinition
        bufferDidChange()
        if self.diagnostics != diagnostics {
            self.diagnostics = diagnostics
            if case .diagnostics? = presentation, let active, currentEditor(for: active) != nil {
                present(.diagnostics(currentDiagnostics(for: active)))
            }
        }
    }

    func detach(editor retiringEditor: NSTextView? = nil) {
        if let retiringEditor, editor !== retiringEditor { return }
        closeDocument()
        editor = nil
        session = nil
        path = nil
        workspace = nil
        diagnostics = nil
        onDefinition = nil
    }

    func bufferDidChange() {
        guard let editor, let path, let session else { return }
        guard let capabilities = session.capabilities, Self.supportsDocumentSync(capabilities) else {
            closeDocument()
            return
        }
        let text = editor.string
        if let documentText, documentText.utf16.elementsEqual(text.utf16) { return }
        dismiss()
        guard !editor.hasMarkedText() else { return }
        do {
            if let document {
                self.document = try session.changeDocument(document, text: text)
                documentIsSynchronized = capabilities.change != .none
            } else {
                document = try session.openDocument(path: path, languageID: Self.languageID(for: path), text: text)
                documentIsSynchronized = capabilities.openClose
            }
            documentText = text
        } catch {
            closeDocument()
        }
    }

    func selectionDidChange() {
        if let active, let editor, !selectionMatches(active, in: editor) { dismiss() }
    }

    func dismiss() {
        pending?.cancel()
        pending = nil
        active = nil
        if currentPresentation != nil { present(nil) }
    }

    func showDiagnostics() {
        guard let context = begin() else { return }
        present(.diagnostics(currentDiagnostics(for: context)))
    }

    func selectDiagnostic(_ diagnostic: Diagnostic) {
        guard case .diagnostics? = presentation, let active, let editor = currentEditor(for: active),
              let diagnostics, diagnostics.document == active.document, diagnostics.diagnostics.contains(diagnostic),
              let range = active.ranges.range(diagnostic.range) else { return }
        navigate(in: editor, to: range)
    }

    @discardableResult
    func request(_ query: Query) -> Task<Void, Never>? {
        guard let session, let capabilities = session.capabilities, query.isSupported(by: capabilities),
              let context = begin(), let position = context.ranges.position(at: context.selection.location) else { return nil }
        present(.loading)
        let task = Task { [weak self] in
            let result: Presentation
            do {
                try Task.checkCancellation()
                switch query {
                case .hover:
                    let hover = try await session.hover(for: context.document, at: position)
                    let contents = hover?.contents.filter { !$0.isEmpty } ?? []
                    result = contents.isEmpty ? .message("No hover information.") : .hover(contents)
                case .definition:
                    let definitions = try await session.definition(for: context.document, at: position).filter {
                        $0.url != context.document.url || context.ranges.range($0.range) != nil
                    }
                    result = definitions.isEmpty ? .message("No definition found.") : .definitions(definitions)
                case .completion:
                    let completion = try await session.completion(for: context.document, at: position)
                    result = completion.items.isEmpty ? .message("No completions available.") : .completions(completion.items)
                }
            } catch {
                result = .message((error as? LanguageServerSession.Failure)?.localizedDescription
                                  ?? "The language server request ended.")
            }
            guard let self, self.active?.id == context.id, !Task.isCancelled else { return }
            self.pending = nil
            guard self.currentEditor(for: context) != nil else { self.dismiss(); return }
            self.present(result)
        }
        pending = task
        return task
    }

    func selectDefinition(_ target: Definition) {
        guard case .definitions(let targets)? = presentation, targets.contains(target), let active,
              let editor = currentEditor(for: active) else { return }
        if target.url == active.document.url {
            guard let range = active.ranges.range(target.range) else { return }
            navigate(in: editor, to: range)
        } else if let onDefinition {
            dismiss()
            onDefinition(target)
        }
    }

    func canSelectDefinition(_ target: Definition) -> Bool {
        target.url == document?.url || onDefinition != nil
    }

    func previewCompletion(_ item: CompletionItem) {
        guard case .completions(let items)? = presentation, items.contains(item), let active,
              currentEditor(for: active) != nil else { return }
        present(.completionPreview(CompletionPreview(item: item, buffer: active.ranges, selection: active.selection)))
    }

    func acceptCompletion() {
        guard case .completionPreview(let preview)? = presentation, let range = preview.range, let active,
              let editor = currentEditor(for: active), editor.isEditable,
              CompletionPreview(item: preview.item, buffer: UTF16Ranges(editor.string), selection: active.selection).range == range
        else { return }
        dismiss()
        let undo = editor.undoManager
        editor.breakUndoCoalescing()
        undo?.beginUndoGrouping()
        editor.insertText(preview.item.insertText, replacementRange: range)
        editor.breakUndoCoalescing()
        undo?.endUndoGrouping()
        editor.window?.makeFirstResponder(editor)
        bufferDidChange()
    }

    private func begin() -> Context? {
        dismiss()
        guard let editor, let document, let documentText else {
            present(.message("The language server is unavailable for this buffer."))
            return nil
        }
        let context = Context(document: document, text: documentText, ranges: UTF16Ranges(documentText),
                              selection: editor.selectedRange())
        active = context
        guard currentEditor(for: context) != nil, context.ranges.contains(context.selection) else {
            active = nil
            present(.message("A synchronized buffer and a single valid selection are required."))
            return nil
        }
        return context
    }

    private func currentEditor(for context: Context) -> NSTextView? {
        guard active?.id == context.id, document == context.document, documentIsSynchronized,
              let editor, !editor.hasMarkedText(), selectionMatches(context, in: editor),
              editor.string.utf16.elementsEqual(context.text.utf16), session?.isCurrent(context.document) == true else { return nil }
        return editor
    }

    private func selectionMatches(_ context: Context, in editor: NSTextView) -> Bool {
        editor.selectedRanges.count == 1 && editor.selectedRange() == context.selection
    }

    private func currentDiagnostics(for context: Context) -> [Diagnostic] {
        guard let diagnostics, diagnostics.document == context.document else { return [] }
        return diagnostics.diagnostics.filter { context.ranges.range($0.range) != nil }
    }

    private func present(_ value: Presentation?) {
        currentPresentation = value
        guard !presentationRefreshPending else { return }
        presentationRefreshPending = true
        // The representable also retires previews during SwiftUI's update pass.
        Task { [weak self] in
            guard let self else { return }
            self.presentationRefreshPending = false
            self.withMutation(keyPath: \.presentation) {}
        }
    }

    private func navigate(in editor: NSTextView, to range: NSRange) {
        dismiss()
        editor.window?.makeFirstResponder(editor)
        editor.setSelectedRange(range)
        editor.scrollRangeToVisible(range)
    }

    private func closeDocument() {
        dismiss()
        let closing = document
        document = nil
        documentText = nil
        documentIsSynchronized = false
        if let closing { try? session?.closeDocument(closing) }
    }

    private static func languageID(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "ts", "mts", "cts": return "typescript"
        case "tsx": return "typescriptreact"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "javascriptreact"
        case "py", "pyw", "pyi": return "python"
        case "json": return "json"
        default: return "plaintext"
        }
    }
}
