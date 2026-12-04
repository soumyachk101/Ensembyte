/**
 * [INPUT]: Receives a bounded native editor buffer and its previous analysis.
 * [OUTPUT]: Supplies syntax ranges, declaration locations, and line navigation in UTF-16.
 * [POS]: Reuses lexical state across edits without depending on AppKit or filesystem access.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum IDECodeLanguage: String, Equatable, Sendable {
    case swift
    case typeScript = "TypeScript"
    case python = "Python"
    case json = "JSON"

    init?(path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": self = .swift
        case "ts", "tsx", "mts", "cts": self = .typeScript
        case "py", "pyw", "pyi": self = .python
        case "json": self = .json
        default: return nil
        }
    }

    var displayName: String { self == .swift ? "Swift" : rawValue }
}

struct IDECodeAnalysis: Equatable, Sendable {
    enum Style: Equatable, Sendable {
        case keyword, string, comment, number, declaration
    }

    struct Run: Equatable, Sendable {
        let range: NSRange
        let style: Style
    }

    struct Symbol: Equatable, Identifiable, Sendable {
        var id: Int { range.location }
        let name: String
        let line: Int
        let range: NSRange
    }

    fileprivate enum Context: Equatable, Sendable {
        case code, blockComment(Int), string([UInt16])
    }

    fileprivate struct State: Equatable, Sendable {
        var context = Context.code
        var depth = 0
    }

    struct Line: Equatable, Sendable {
        fileprivate let source: [UInt16]
        fileprivate let incoming: State
        fileprivate let outgoing: State
        let runs: [Run]
        fileprivate let declarations: [NSRange]
    }

    let language: IDECodeLanguage
    let lines: [Line]
    let outline: [Symbol]
    let lineOffsets: [Int]
    static let maximumUTF16 = 256 * 1024
    private static let maximumLines = 12_000

    static func analyze(_ text: String, language: IDECodeLanguage, previous: Self? = nil) -> Self? {
        guard text.utf16.count <= maximumUTF16,
              let contents = splitLines(Array(text.utf16)) else { return nil }
        let old = previous?.language == language ? previous?.lines ?? [] : []
        var prefix = 0
        while prefix < min(old.count, contents.count), old[prefix].source == contents[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(old.count, contents.count) - prefix,
              old[old.count - suffix - 1].source == contents[contents.count - suffix - 1] {
            suffix += 1
        }
        var lines = Array(old.prefix(prefix))
        var state = lines.last?.outgoing ?? State()
        let grammar = Grammar(language)
        for index in prefix..<contents.count {
            if Task.isCancelled { return nil }
            if index >= contents.count - suffix {
                let candidate = old[index + old.count - contents.count]
                if state == candidate.incoming {
                    lines.append(contentsOf: old.suffix(contents.count - index))
                    break
                }
            }
            var lexer = Lexer(source: contents[index], grammar: grammar, state: state)
            let line = lexer.scan()
            lines.append(line)
            state = line.outgoing
        }
        var outline: [Symbol] = []
        var offsets: [Int] = []
        var offset = 0
        for (index, line) in lines.enumerated() {
            offsets.append(offset)
            for range in line.declarations {
                let name = String(decoding: line.source[range.location..<NSMaxRange(range)], as: UTF16.self)
                outline.append(Symbol(
                    name: name, line: index + 1,
                    range: NSRange(location: offset + range.location, length: range.length)
                ))
            }
            offset += line.source.count
        }
        return Self(language: language, lines: lines, outline: outline, lineOffsets: offsets)
    }

    static func lineRange(in text: String, line: Int) -> NSRange? {
        guard line > 0 else { return nil }
        let source = text as NSString
        if source.length == 0 { return line == 1 ? NSRange(location: 0, length: 0) : nil }
        var position = 0
        var current = 1
        while position < source.length {
            var end = position
            var contentEnd = position
            source.getLineStart(nil, end: &end, contentsEnd: &contentEnd, for: NSRange(location: position, length: 0))
            if current == line { return NSRange(location: position, length: contentEnd - position) }
            if end == source.length, contentEnd < end, current + 1 == line {
                return NSRange(location: end, length: 0)
            }
            position = end
            current += 1
        }
        return nil
    }

    private static func splitLines(_ units: [UInt16]) -> [[UInt16]]? {
        var lines: [[UInt16]] = []
        var start = 0
        var position = 0
        while position < units.count {
            let unit = units[position]
            position += 1
            guard unit == 10 || unit == 13 || unit == 0x2028 || unit == 0x2029 else { continue }
            if unit == 13, position < units.count, units[position] == 10 { position += 1 }
            guard lines.count < maximumLines - 1 else { return nil }
            lines.append(Array(units[start..<position]))
            start = position
        }
        lines.append(Array(units[start...]))
        return lines
    }

    private struct Grammar {
        let language: IDECodeLanguage
        let keywords: Set<String>
        let declarations: Set<String>

        init(_ language: IDECodeLanguage) {
            self.language = language
            let words: String
            let names: String
            switch language {
            case .swift:
                names = "actor class enum extension func let macro protocol struct typealias var"
                words = "as async await break case catch continue default defer do else false for guard if import in init is nil private public repeat rethrows return self some super switch throw throws true try where while"
            case .typeScript:
                names = "class const enum function interface let namespace type var"
                words = "as async await break case catch continue default else export extends false finally for from if implements import in infer keyof new null of private public readonly return satisfies static super switch this throw true try typeof undefined while"
            case .python:
                names = "class def"
                words = "and as assert async await break case continue del elif else except False finally for from global if import in is lambda match None nonlocal not or pass raise return True try while with yield"
            case .json:
                names = ""
                words = "true false null"
            }
            declarations = Set(names.split(separator: " ").map(String.init))
            keywords = declarations.union(words.split(separator: " ").map(String.init))
        }

        var supportsSlashComments: Bool { language == .swift || language == .typeScript }
    }

    private struct Lexer {
        let source: [UInt16]
        let grammar: Grammar
        var state: State
        var position = 0
        var runs: [Run] = []
        var declarations: [NSRange] = []
        var expectsDeclaration = false

        mutating func scan() -> Line {
            let incoming = state
            while position < source.count {
                let start = position
                switch state.context {
                case .blockComment(let depth):
                    scanComment(from: start, depth: depth)
                case .string(let delimiter):
                    _ = scanString(from: start, delimiter: delimiter, multiline: true)
                case .code:
                    scanCode(from: start)
                }
            }
            return Line(source: source, incoming: incoming, outgoing: state, runs: runs, declarations: declarations)
        }

        private mutating func scanCode(from start: Int) {
            let unit = source[position]
            if grammar.language == .python && unit == 35 || grammar.supportsSlashComments && matches([47, 47]) {
                position = source.count
                addRun(.comment, from: start)
            } else if grammar.supportsSlashComments && matches([47, 42]) {
                position += 2
                scanComment(from: start, depth: 1)
            } else if let delimiter = quote(at: unit) {
                position += delimiter.count
                let ended = scanString(from: start, delimiter: delimiter, multiline: delimiter.count > 1 || unit == 96)
                if grammar.language == .json, state.depth == 1, ended,
                   source[position...].first(where: { !Self.isWhitespace($0) }) == 58 {
                    let content = NSRange(location: start + 1, length: position - start - 2)
                    declarations.append(content)
                }
            } else if Self.isDigit(unit) {
                position += 1
                while position < source.count, Self.isIdentifier(source[position]) || source[position] == 46 {
                    position += 1
                }
                addRun(.number, from: start)
                expectsDeclaration = false
            } else if Self.isIdentifier(unit) {
                scanIdentifier(from: start)
            } else {
                position += 1
                if grammar.language == .json {
                    if unit == 123 || unit == 91 { state.depth += 1 }
                    if unit == 125 || unit == 93 { state.depth = max(0, state.depth - 1) }
                }
                if !Self.isWhitespace(unit) { expectsDeclaration = false }
            }
        }

        private mutating func scanIdentifier(from start: Int) {
            position += 1
            while position < source.count, Self.isIdentifier(source[position]) { position += 1 }
            let word = String(decoding: source[start..<position], as: UTF16.self)
            if grammar.keywords.contains(word) {
                addRun(.keyword, from: start)
                expectsDeclaration = grammar.declarations.contains(word)
            } else if expectsDeclaration {
                addRun(.declaration, from: start)
                declarations.append(NSRange(location: start, length: position - start))
                expectsDeclaration = false
            }
        }

        private mutating func scanComment(from start: Int, depth: Int) {
            var remaining = depth
            while position < source.count {
                if matches([42, 47]) {
                    position += 2
                    remaining -= 1
                    if remaining == 0 { break }
                } else if grammar.language == .swift, matches([47, 42]) {
                    position += 2
                    remaining += 1
                } else {
                    position += 1
                }
            }
            state.context = remaining == 0 ? .code : .blockComment(remaining)
            addRun(.comment, from: start)
        }

        private func quote(at unit: UInt16) -> [UInt16]? {
            switch (grammar.language, unit) {
            case (.swift, 34), (.python, 34), (.python, 39):
                let triple = [unit, unit, unit]
                return matches(triple) ? triple : [unit]
            case (.typeScript, 34), (.typeScript, 39), (.typeScript, 96), (.json, 34):
                return [unit]
            default:
                return nil
            }
        }

        private mutating func scanString(from start: Int, delimiter: [UInt16], multiline: Bool) -> Bool {
            var ended = false
            while position < source.count {
                if source[position] == 92 {
                    position = min(source.count, position + 2)
                } else if matches(delimiter) {
                    position += delimiter.count
                    ended = true
                    break
                } else {
                    position += 1
                }
            }
            state.context = !ended && multiline ? .string(delimiter) : .code
            addRun(.string, from: start)
            return ended
        }

        private func matches(_ marker: [UInt16]) -> Bool {
            position + marker.count <= source.count && source[position..<(position + marker.count)].elementsEqual(marker)
        }

        private mutating func addRun(_ style: Style, from start: Int) {
            runs.append(Run(range: NSRange(location: start, length: position - start), style: style))
        }

        private static func isDigit(_ unit: UInt16) -> Bool { (48...57).contains(unit) }

        private static func isIdentifier(_ unit: UInt16) -> Bool {
            (65...90).contains(unit) || (97...122).contains(unit) || isDigit(unit)
                || unit == 95 || unit == 36 || (unit > 127 && !isWhitespace(unit))
        }

        private static func isWhitespace(_ unit: UInt16) -> Bool {
            unit == 32 || (9...13).contains(unit) || unit == 0x2028 || unit == 0x2029
        }
    }
}
