/**
 * [INPUT]: Uses WorkspaceFileAccess for authorization and Shell for bounded text matching.
 * [OUTPUT]: Reads, writes, edits, lists, and searches workspace files on behalf of native providers.
 * [POS]: File tool boundary for OpenAICompatibleSession. The session obtains external approvals.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct NativeFileTools: Sendable {
    let workingDirectory: String
    private let access: WorkspaceFileAccess

    private static let readLimit = 1_000_000
    private static let textLimit = 60_000
    private static let listLimit = 300
    private static let searchInputLimit = 4_000_000
    private static let searchOutputLimit = 64_000
    private static let searchResultLimit = 120
    private static let searchPatternLimit = 1_024
    private static let mutations = Mutations()
    private static let skippedDirectories: Set<String> = [".git", "node_modules", ".build", "build", "dist", "DerivedData", "Pods", "target", ".venv", "venv"]

    private actor Mutations {
        func run(_ operation: @Sendable () throws -> Void) rethrows {
            try operation()
        }
    }

    private struct SearchSource {
        let relativePath: String
        let firstLine: Int
        let lineCount: Int
    }

    init(workingDirectory: String) {
        self.workingDirectory = workingDirectory
        access = WorkspaceFileAccess(root: workingDirectory)
    }

    func resolveURL(_ path: String, operation: WorkspaceFileAccess.Operation = .read) throws -> URL {
        try access.authorize(path, operation: operation)
    }

    func prepareExternalGrant(_ path: String, operation: WorkspaceFileAccess.Operation) throws -> WorkspaceFileAccess.Grant {
        try access.prepareExternalGrant(path, operation: operation)
    }

    func isReplacement(_ path: String) throws -> Bool {
        do {
            _ = try resolveURL(path)
            return true
        } catch WorkspaceFileAccess.Failure.missing {
            return false
        }
    }

    func searchOperation(_ path: String) throws -> WorkspaceFileAccess.Operation {
        if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .list }
        do {
            _ = try resolveURL(path, operation: .list)
            return .list
        } catch WorkspaceFileAccess.Failure.outsideWorkspace {
            // An external search approval applies to one file only.
            return .read
        } catch WorkspaceFileAccess.Failure.restricted {
            _ = try resolveURL(path, operation: .read)
            return .read
        }
    }

    func displayPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "." }
        if trimmed.hasPrefix(workingDirectory + "/") { return String(trimmed.dropFirst(workingDirectory.count + 1)) }
        if trimmed.hasPrefix("/") { return (trimmed as NSString).lastPathComponent }
        return trimmed
    }

    @concurrent func readFile(
        _ path: String, startLine: Int? = nil, lineCount: Int? = nil, grant: WorkspaceFileAccess.Grant? = nil
    ) async throws -> String {
        let data = try access.read(path, maxBytes: Self.readLimit, grant: grant)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ProviderError.failed("That file is not readable as text.")
        }
        if startLine != nil || lineCount != nil {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            let first = max(1, startLine ?? 1)
            guard first <= lines.count else { return "(the file has \(lines.count) lines; start_line \(first) is past the end)" }
            let count = max(1, lineCount ?? 200)
            let last = first - 1 + min(count, lines.count - first + 1)
            let slice = lines[(first - 1)..<last].joined(separator: "\n")
            return "(lines \(first)-\(last) of \(lines.count))\n" + Self.boundedText(slice)
        }
        return Self.boundedText(text)
    }

    private static func boundedText(_ text: String) -> String {
        guard text.utf8.count > textLimit else { return text }
        let characters = text.count
        if characters > textLimit {
            return String(text.prefix(textLimit)) + "\n…(truncated, \(characters) chars total; read the rest with start_line and line_count)"
        }
        return text
    }

    @concurrent func writeFile(
        path: String, content: String, grant: WorkspaceFileAccess.Grant? = nil, replaceExisting: Bool = true
    ) async throws {
        try Task.checkCancellation()
        guard content.utf8.count <= Self.readLimit else { throw WorkspaceFileAccess.Failure.tooLarge }
        try await Self.mutations.run {
            try Task.checkCancellation()
            try access.write(path, data: Data(content.utf8), maxBytes: Self.readLimit, createParents: true,
                             grant: grant, replaceExisting: replaceExisting)
        }
    }

    @concurrent func editFile(path: String, old: String, new: String, grant: WorkspaceFileAccess.Grant? = nil) async throws {
        try Task.checkCancellation()
        try await Self.mutations.run {
            try Task.checkCancellation()
            guard !old.isEmpty else { throw ProviderError.failed("old_string must not be empty. Read the file first, then edit an exact block.") }
            let snapshot = try access.readForEdit(path, maxBytes: Self.readLimit, grant: grant)
            guard let text = String(data: snapshot.data, encoding: .utf8) else {
                throw ProviderError.failed("That file is not readable as UTF-8 text.")
            }
            let current = text as NSString
            var remaining = NSRange(location: 0, length: current.length)
            var firstMatch = NSRange(location: NSNotFound, length: 0)
            var occurrences = 0
            while remaining.length > 0 {
                try Task.checkCancellation()
                let match = current.range(of: old, options: .literal, range: remaining)
                guard match.location != NSNotFound else { break }
                if occurrences == 0 { firstMatch = match }
                occurrences += 1
                remaining.location = NSMaxRange(match)
                remaining.length = current.length - remaining.location
            }
            guard occurrences == 1 else {
                if occurrences == 0 { throw ProviderError.failed("That exact text was not found. Read the file and copy it exactly.") }
                throw ProviderError.failed("That text appears \(occurrences) times. Include more context so it matches once.")
            }
            guard new.utf8.count <= Self.readLimit else { throw WorkspaceFileAccess.Failure.tooLarge }
            let replacement = current.replacingCharacters(in: firstMatch, with: new)
            try Task.checkCancellation()
            try access.write(path, data: Data(replacement.utf8), maxBytes: Self.readLimit,
                             expecting: snapshot.revision, grant: grant)
        }
    }

    @concurrent func listFiles(_ path: String, recursive: Bool, grant: WorkspaceFileAccess.Grant? = nil) async throws -> String {
        let items = try access.entries(path, recursive: recursive, limit: Self.listLimit + 1,
                                       skipping: Self.skippedDirectories, includeHidden: !recursive,
                                       includeDirectories: !recursive, grant: grant)
        if items.isEmpty { return "(empty)" }
        let listed = items.prefix(Self.listLimit).sorted { $0.relativePath < $1.relativePath }
            .map { $0.relativePath + ($0.isDirectory ? "/" : "") }
        let result = listed.joined(separator: "\n")
        return items.count > Self.listLimit ? result + "\n…(truncated)" : result
    }

    /// Grep receives authorized text over stdin and never opens workspace paths.
    @concurrent func searchText(
        pattern: String, path: String, regex: Bool, operation: WorkspaceFileAccess.Operation,
        grant: WorkspaceFileAccess.Grant? = nil
    ) async throws -> String {
        let pattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty, !pattern.contains("\0"), pattern.utf8.count <= Self.searchPatternLimit else {
            throw ProviderError.failed("A bounded, nonempty search pattern is required.")
        }
        let targets: [String]
        if operation == .list {
            targets = try access.entries(path, recursive: true, limit: Self.listLimit + 1,
                                         skipping: Self.skippedDirectories, includeHidden: false,
                                         includeDirectories: false).map(\.relativePath)
        } else {
            targets = [path]
        }
        var incomplete = targets.count > Self.listLimit
        var input = Data()
        var nextLine = 1
        var sources: [SearchSource] = []
        for target in targets.prefix(Self.listLimit) {
            try Task.checkCancellation()
            let budget = min(Self.readLimit, Self.searchInputLimit - input.count)
            if budget == 0 { incomplete = true; break }
            let data: Data
            do {
                data = try access.read(target, maxBytes: budget, grant: grant)
            } catch is WorkspaceFileAccess.Failure where operation == .list {
                incomplete = true
                continue
            }
            guard !data.isEmpty, !data.contains(0) else { continue }
            let needsTerminator = data.last != 0x0A
            if needsTerminator, data.count == Self.searchInputLimit - input.count { incomplete = true; break }
            let lineCount = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 } + (needsTerminator ? 1 : 0)
            sources.append(SearchSource(relativePath: displayPath(target), firstLine: nextLine, lineCount: lineCount))
            nextLine += lineCount
            input.append(data)
            if needsTerminator { input.append(0x0A) }
        }
        if input.isEmpty { return incomplete ? "(no matches in the files searched; search was bounded)" : "(no matches)" }
        let grep = URL(fileURLWithPath: "/usr/bin/grep")
        let args = ["-n", "-I", regex ? "-E" : "-F", "--", pattern]
        let result = try await Shell.run(grep, args, environment: ["LC_ALL": "C"], input: input,
                                         timeout: 30, outputLimit: Self.searchOutputLimit)
        guard result.status == 0 || result.status == 1 else { throw ProviderError.failed("Text search failed.") }
        let lines = result.output.split(separator: "\n")
        let matches = lines.prefix(Self.searchResultLimit).compactMap { line -> String? in
            guard let separator = line.firstIndex(of: ":"), let number = Int(line[..<separator]),
                  let source = sources.last(where: { $0.firstLine <= number }), number < source.firstLine + source.lineCount else {
                return nil
            }
            let fileLine = number - source.firstLine + 1
            return "\(source.relativePath):\(fileLine):\(line[line.index(after: separator)...])"
        }
        let heading = matches.isEmpty ? "(no matches)" : matches.joined(separator: "\n")
        let clipped = incomplete || result.stdout.count >= Self.searchOutputLimit || lines.count > Self.searchResultLimit
        return clipped ? heading + "\n…(search results limited)" : heading
    }
}
