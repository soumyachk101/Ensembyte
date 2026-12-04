/**
 * [INPUT]: Uses the mounted NSTextView and the pure IDECodeAnalysis model.
 * [OUTPUT]: Applies temporary syntax colors and resolves revision-bound editor navigation.
 * [POS]: The native editor coordinator owns this work for one mounted buffer.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit

@MainActor
final class IDEEditorSyntax {
    enum Destination {
        case line(Int)
        case symbol(revision: UInt64, range: NSRange)

        func resolve(in text: String, revision: UInt64) -> NSRange? {
            switch self {
            case .line(let number):
                return IDECodeAnalysis.lineRange(in: text, line: number)
            case .symbol(let expected, let range):
                let source = text as NSString
                guard expected == revision, (0...source.length).contains(range.location),
                      (0...(source.length - range.location)).contains(range.length),
                      Self.isScalarBoundary(range.location, in: source),
                      Self.isScalarBoundary(NSMaxRange(range), in: source) else { return nil }
                return range
            }
        }

        private static func isScalarBoundary(_ index: Int, in source: NSString) -> Bool {
            index == source.length || !(0xDC00...0xDFFF).contains(source.character(at: index))
        }
    }

    struct Navigation {
        let id = UUID()
        let destination: Destination
    }

    struct Outline {
        let revision: UInt64
        let symbols: [IDECodeAnalysis.Symbol]
    }

    private(set) var revision: UInt64 = 0
    private var latestText: String?
    private var latestLanguage: IDECodeLanguage?
    private var analysis: IDECodeAnalysis?
    private var task: Task<Void, Never>?

    func update(_ view: NSTextView, language: IDECodeLanguage?, outline: @escaping (Outline?) -> Void) {
        let source = view.string
        if language == latestLanguage, let latestText, latestText.utf16.elementsEqual(source.utf16) { return }
        latestText = source
        latestLanguage = language
        revision &+= 1
        let expected = revision
        task?.cancel()
        let layout = view.layoutManager
        let length = (source as NSString).length
        layout?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSRange(location: 0, length: length))
        let previous = analysis
        task = Task { [weak self, weak view, weak layout] in
            guard let self, self.revision == expected else { return }
            outline(nil)
            guard let language, length <= IDECodeAnalysis.maximumUTF16 else {
                self.analysis = nil
                return
            }
            do {
                try await Task.sleep(for: .milliseconds(75))
            } catch {
                return
            }
            let computed = await Self.analyze(source, language: language, previous: previous)
            guard !Task.isCancelled, self.revision == expected, let view, !view.hasMarkedText() else { return }
            self.analysis = computed
            guard let computed else { return }
            outline(Outline(revision: expected, symbols: Array(computed.outline.prefix(500))))
            guard let layout else { return }
            await Self.paint(computed, on: layout, length: length) {
                !Task.isCancelled && self.revision == expected && !view.hasMarkedText()
            }
        }
    }

    func cancel() {
        revision &+= 1
        task?.cancel()
        task = nil
        latestText = nil
        analysis = nil
    }

    @concurrent private static func analyze(_ text: String, language: IDECodeLanguage,
                                            previous: IDECodeAnalysis?) async -> IDECodeAnalysis? {
        IDECodeAnalysis.analyze(text, language: language, previous: previous)
    }

    static func paint(_ analysis: IDECodeAnalysis, on layout: NSLayoutManager, length: Int,
                      isCurrent: () -> Bool) async {
        var applied = 0
        for (line, offset) in zip(analysis.lines, analysis.lineOffsets) {
            for run in line.runs {
                if applied.isMultiple(of: 256) {
                    await Task.yield()
                    guard isCurrent() else { return }
                }
                let start = offset + run.range.location
                guard start <= length, run.range.length <= length - start else { return }
                layout.addTemporaryAttribute(
                    .foregroundColor, value: color(for: run.style),
                    forCharacterRange: NSRange(location: start, length: run.range.length)
                )
                applied += 1
            }
        }
    }

    private static func color(for style: IDECodeAnalysis.Style) -> NSColor {
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { return .labelColor }
        return switch style {
        case .keyword: .systemPurple
        case .string: .systemRed
        case .comment: .secondaryLabelColor
        case .number: .systemIndigo
        case .declaration: .labelColor
        }
    }
}
