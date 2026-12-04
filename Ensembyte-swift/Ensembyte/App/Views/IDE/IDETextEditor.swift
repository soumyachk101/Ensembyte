/**
 * [INPUT]: Uses AppKit text editing and the workspace buffer in IDEEditorStore.
 * [OUTPUT]: Provides IDETextEditor with native typing, undo, and redo.
 * [POS]: Forwards AppKit text changes and buffer-local undo completion into the Files tab buffer.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI

/// AppKit owns the mounted buffer's undo stack and reports completed changes to the editor store.
struct IDETextEditor: View {
    let store: IDEEditorStore
    let path: String
    let workspace: String

    var body: some View {
        IDENativeTextView(text: store.openFile(at: path, workspace: workspace)?.text ?? "") { value in
            store.updateText(value, at: path, workspace: workspace)
        }
    }
}

private struct IDENativeTextView: NSViewRepresentable {
    let text: String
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
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.editor = self
        guard let textView = scrollView.documentView as? IDEUndoTextView, !textView.hasMarkedText(),
              !textView.history.isUndoing, !textView.history.isRedoing else { return }
        let nextText = text
        guard textView.string != nextText else { return }
        let selection = textView.selectedRange()
        let length = (nextText as NSString).length
        let location = min(selection.location, length)
        textView.breakUndoCoalescing()
        textView.history.removeAllActions()
        textView.string = nextText
        textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopObservingUndo()
        (scrollView.documentView as? IDEUndoTextView)?.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var editor: IDENativeTextView
        private weak var textView: IDEUndoTextView?

        init(editor: IDENativeTextView) {
            self.editor = editor
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            editor.onTextChange(textView.string)
        }

        func observeUndo(of textView: IDEUndoTextView) {
            self.textView = textView
            for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
                NotificationCenter.default.addObserver(self, selector: #selector(undoDidFinish(_:)),
                                                       name: name, object: textView.history)
            }
        }

        func stopObservingUndo() {
            NotificationCenter.default.removeObserver(self)
            textView = nil
        }

        @objc private func undoDidFinish(_ notification: Notification) {
            guard let textView, notification.object as? UndoManager === textView.history else { return }
            // AppKit undo can restore native text without calling textDidChange.
            editor.onTextChange(textView.string)
        }
    }
}

private final class IDEUndoTextView: NSTextView {
    let history = UndoManager()

    override var undoManager: UndoManager? { history }
}
