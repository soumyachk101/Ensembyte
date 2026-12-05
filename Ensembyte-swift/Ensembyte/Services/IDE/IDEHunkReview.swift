/**
 * [INPUT]: Uses persisted FileEdit patches, parsed Git hunks, and authorized IDE file revisions.
 * [OUTPUT]: Binds exact hunk decisions to workspace files and applies them through IDEFileIO.
 * [POS]: Keeps repository diff provenance and one-hunk writes at the IDE file service boundary.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum IDEHunkReview {
    enum State: Equatable, Sendable { case pending, landed }
    enum Decision { case apply, reject }

    struct Proposal: Equatable, Sendable {
        let threadID: UUID
        let turnID: UUID
        let itemID: String
        let editIndex: Int
        let edit: FileEdit

        static func == (lhs: Proposal, rhs: Proposal) -> Bool {
            guard lhs.threadID == rhs.threadID, lhs.turnID == rhs.turnID, lhs.editIndex == rhs.editIndex,
                  lhs.itemID.utf8.elementsEqual(rhs.itemID.utf8), lhs.edit.path.utf8.elementsEqual(rhs.edit.path.utf8),
                  lhs.edit.additions == rhs.edit.additions, lhs.edit.deletions == rhs.edit.deletions else { return false }
            switch (lhs.edit.diff, rhs.edit.diff) {
            case (nil, nil): return true
            case (let lhs?, let rhs?): return lhs.utf8.elementsEqual(rhs.utf8)
            default: return false
            }
        }
    }

    struct Review: Equatable, Sendable {
        let workspace: String
        let path: String
        let revision: WorkspaceFileAccess.Revision
        let proposal: Proposal
        let proposalHunkID: Int
        let originalRange: Range<Int>
        let replacementRange: Range<Int>
        fileprivate let repositoryRoot: String
        fileprivate let repositoryPath: String
        fileprivate let relatedProposals: [Proposal]
        fileprivate let state: State
        fileprivate let snapshot: String
        fileprivate let byteRange: Range<Int>
        fileprivate let original: Data
        fileprivate let replacement: Data
    }

    private struct Hunk: Equatable {
        let originalRange: Range<Int>
        let replacementRange: Range<Int>
        let original: Data
        let replacement: Data

        func overlaps(_ other: Hunk) -> Bool {
            Self.overlaps(originalRange, other.originalRange)
                || Self.overlaps(replacementRange, other.replacementRange)
        }

        private static func overlaps(_ first: Range<Int>, _ second: Range<Int>) -> Bool {
            if first.isEmpty { return first.lowerBound >= second.lowerBound && first.lowerBound <= second.upperBound }
            if second.isEmpty { return overlaps(second, first) }
            return first.overlaps(second)
        }
    }

    static func targetPath(_ repositoryPath: String, repositoryRoot: String) -> String? {
        let components = repositoryPath.split(separator: "/", omittingEmptySubsequences: false)
        guard repositoryRoot.hasPrefix("/"), repositoryPath == repositoryPath.trimmed,
              !repositoryPath.contains("\\"), !repositoryPath.contains("\""),
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return (repositoryRoot as NSString).appendingPathComponent(repositoryPath)
    }

    @concurrent
    static func prepareDisplayed(
        _ shown: DiffFile, repositoryRoot: String, workspace: String, proposals: [Proposal],
        matching displayed: IDEFileIO.OpenedFile
    ) async throws -> [Int: Review] {
        try prepare(shown, repositoryRoot: repositoryRoot, workspace: workspace, proposals: proposals, matching: displayed)
    }

    static func prepare(
        _ shown: DiffFile, repositoryRoot: String, workspace: String, proposals: [Proposal],
        state: State = .landed, matching displayed: IDEFileIO.OpenedFile? = nil
    ) throws -> [Int: Review] {
        guard shown.change == .modified, shown.oldPath == nil, !shown.isBinary, !shown.hunks.isEmpty,
              let path = targetPath(shown.path, repositoryRoot: repositoryRoot) else { return [:] }
        let access = WorkspaceFileAccess(root: workspace)
        _ = try access.authorize(path, operation: .read)
        _ = try access.authorize(path, operation: .write)
        let related = relatedProposals(proposals, path: path, repositoryPath: shown.path, workspace: workspace)
        guard !related.isEmpty else { return [:] }

        var candidates: [(proposal: Proposal, hunkID: Int, hunk: Hunk)] = []
        for proposal in related {
            guard proposal.edit.path.utf8.elementsEqual(path.utf8),
                  let patch = proposal.edit.diff, let hunks = proposalHunks(patch, path: shown.path) else { return [:] }
            candidates += hunks.map { (proposal, $0.id, $0.hunk) }
        }
        guard let disk = IDEFileIO.open(path, workspace: workspace), !disk.revision.isReadOnly,
              !disk.text.utf8.contains(13) else { return [:] }
        if let displayed, displayed.revision != disk.revision || displayed.snapshot != disk.snapshot { return [:] }

        let bytes = Data(disk.text.utf8)
        var lineStarts = [0]
        for (offset, byte) in bytes.enumerated() where byte == 10 { lineStarts.append(offset + 1) }
        if lineStarts.last != bytes.count { lineStarts.append(bytes.count) }

        let displayedHunks = shown.hunks.compactMap { diff in parse(diff).map { (diff.id, $0) } }
        guard displayedHunks.count == shown.hunks.count else { return [:] }
        var reviews: [Int: Review] = [:]
        for (id, hunk) in displayedHunks {
            let overlapping = candidates.filter { $0.hunk.overlaps(hunk) }
            guard overlapping.count == 1, let match = overlapping.first, match.hunk == hunk,
                  !displayedHunks.contains(where: { $0.0 != id && $0.1.overlaps(hunk) }) else { continue }
            let lines = state == .landed ? hunk.replacementRange : hunk.originalRange
            guard lines.upperBound < lineStarts.count else { continue }
            let range = lineStarts[lines.lowerBound]..<lineStarts[lines.upperBound]
            let expected = state == .landed ? hunk.replacement : hunk.original
            guard bytes[range].elementsEqual(expected) else { continue }
            if lines.isEmpty, range.lowerBound > 0, bytes[range.lowerBound - 1] != 10 { continue }
            reviews[id] = Review(
                workspace: workspace, path: path, revision: disk.revision,
                proposal: match.proposal, proposalHunkID: match.hunkID,
                originalRange: hunk.originalRange, replacementRange: hunk.replacementRange,
                repositoryRoot: repositoryRoot, repositoryPath: shown.path, relatedProposals: related,
                state: state, snapshot: disk.snapshot, byteRange: range, original: hunk.original, replacement: hunk.replacement
            )
        }
        return reviews
    }

    static func decide(_ decision: Decision, review: Review, workspace: String, proposals: [Proposal]) throws {
        guard workspace.utf8.elementsEqual(review.workspace.utf8),
              targetPath(review.repositoryPath, repositoryRoot: review.repositoryRoot) == review.path,
              relatedProposals(proposals, path: review.path, repositoryPath: review.repositoryPath, workspace: workspace)
                == review.relatedProposals else { throw WorkspaceFileAccess.Failure.changed }
        guard let disk = IDEFileIO.open(review.path, workspace: workspace),
              disk.revision == review.revision, disk.snapshot == review.snapshot else { throw WorkspaceFileAccess.Failure.changed }
        let change: (before: Data, after: Data)
        switch (review.state, decision) {
        case (.pending, .apply): change = (review.original, review.replacement)
        case (.landed, .reject): change = (review.replacement, review.original)
        case (.landed, .apply), (.pending, .reject): return
        }
        var bytes = Data(disk.text.utf8)
        guard review.byteRange.upperBound <= bytes.count, bytes[review.byteRange].elementsEqual(change.before) else {
            throw WorkspaceFileAccess.Failure.changed
        }
        bytes.replaceSubrange(review.byteRange, with: change.after)
        try IDEFileIO.write(
            text: String(decoding: bytes, as: UTF8.self), to: review.path, workspace: workspace,
            expecting: review.revision, encoding: disk.encoding
        )
    }

    private static func relatedProposals(
        _ proposals: [Proposal], path: String, repositoryPath: String, workspace: String
    ) -> [Proposal] {
        let root = URL(fileURLWithPath: workspace, isDirectory: true)
        let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
        return proposals.filter { proposal in
            let claim = proposal.edit.path
            return claim.caseInsensitiveCompare(repositoryPath) == .orderedSame
                || URL(fileURLWithPath: claim, relativeTo: root).standardizedFileURL.path
                    .caseInsensitiveCompare(absolute) == .orderedSame
        }
    }

    private static func proposalHunks(_ patch: String, path: String) -> [(id: Int, hunk: Hunk)]? {
        guard patch.hasPrefix("diff --git "), patch.utf8.count <= SimpleDiff.diffLimit else { return nil }
        let lines = patch.split(separator: "\n", omittingEmptySubsequences: false)
        let headers = lines.filter { $0.hasPrefix("@@") }
        // DiffParser increments line numbers. Check the bounds before it reads persisted input.
        guard !headers.isEmpty, headers.allSatisfy({ ranges(in: $0) != nil }),
              lines.contains(where: { $0.utf8.elementsEqual("--- a/\(path)".utf8) }),
              lines.contains(where: { $0.utf8.elementsEqual("+++ b/\(path)".utf8) }),
              !lines.contains(where: { $0.hasPrefix("old mode ") || $0.hasPrefix("new mode ") }) else { return nil }
        let files = DiffParser.parse(patch)
        guard files.count == 1, let file = files.first,
              file.path.utf8.elementsEqual(path.utf8), file.change == .modified, file.oldPath == nil, !file.isBinary,
              file.hunks.count == headers.count else { return nil }
        let hunks = file.hunks.compactMap { diff in parse(diff).map { (diff.id, $0) } }
        return hunks.count == file.hunks.count ? hunks : nil
    }

    private static func parse(_ diff: DiffHunk) -> Hunk? {
        guard let (old, new) = ranges(in: diff.header[...]) else { return nil }
        var original = Data()
        var replacement = Data()
        var oldNumber = old.lowerBound + 1
        var newNumber = new.lowerBound + 1
        for line in diff.lines {
            guard line.kind != .note, !line.text.utf8.contains(13), !line.text.utf8.contains(0) else { return nil }
            if line.kind != .addition {
                guard line.oldNumber == oldNumber else { return nil }
                original.append(contentsOf: line.text.utf8)
                original.append(10)
                oldNumber += 1
            }
            if line.kind != .deletion {
                guard line.newNumber == newNumber else { return nil }
                replacement.append(contentsOf: line.text.utf8)
                replacement.append(10)
                newNumber += 1
            }
        }
        guard oldNumber == old.upperBound + 1, newNumber == new.upperBound + 1,
              original != replacement else { return nil }
        return Hunk(originalRange: old, replacementRange: new, original: original, replacement: replacement)
    }

    private static func ranges(in header: Substring) -> (Range<Int>, Range<Int>)? {
        let fields = header.split(separator: " ", maxSplits: 4)
        guard fields.count >= 4, fields[0] == "@@", fields[3] == "@@",
              let original = range(fields[1], prefix: "-"), let replacement = range(fields[2], prefix: "+") else { return nil }
        return (original, replacement)
    }

    private static func range(_ token: Substring, prefix: Character) -> Range<Int>? {
        guard token.first == prefix else { return nil }
        let numbers = token.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(numbers.count), let start = Int(numbers[0]),
              let count = (numbers.count == 1 ? 1 : Int(numbers[1])),
              start >= 0, count >= 0, count == 0 || start > 0 else { return nil }
        let lower = count == 0 ? start : start - 1
        let (upper, overflow) = lower.addingReportingOverflow(count)
        guard !overflow, upper < Int.max - SimpleDiff.diffLimit else { return nil }
        return lower..<upper
    }
}
