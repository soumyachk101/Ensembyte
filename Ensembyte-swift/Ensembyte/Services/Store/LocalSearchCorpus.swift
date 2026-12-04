/**
 * [INPUT]: Uses committed transcript rows and the portable archive's credential redaction.
 * [OUTPUT]: Supplies bounded conversation prose and authorized text artifacts for the search index.
 * [POS]: Enforces the indexed content allowlist before SQLite receives text.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum LocalSearchCorpus {
    struct ArtifactReference: Sendable {
        let id: String
        let path: String
    }

    struct ArtifactTarget: Sendable {
        let workspace: String
        let path: String
        let revision: WorkspaceFileAccess.Revision
        var displayName: String { (path as NSString).lastPathComponent }
    }

    static let artifactLimit = 32
    static let maximumArtifactBytes = 64 * 1024

    static func artifactReference(for item: TimelineItem) -> ArtifactReference? {
        guard case .artifact(let artifact) = item.content else { return nil }
        let path = artifact.path
        guard !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("\0"), path.utf8.count <= 1_024,
              ["md", "txt"].contains((path as NSString).pathExtension.lowercased()) else { return nil }
        let components = path.lowercased().split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ name in
            !name.isEmpty && !name.hasPrefix(".")
                && !["credential", "secret", "keychain", "password", "token"].contains(where: { name.contains($0) })
        }) else { return nil }
        return ArtifactReference(id: item.id, path: path)
    }

    static func readArtifact(_ reference: ArtifactReference, roots: [String]) -> (LocalSearchIndex.Entry, ArtifactTarget)? {
        guard let workspace = roots.last else { return nil }
        let access = WorkspaceFileAccess(root: workspace)
        guard let file = try? access.readFile(reference.path, maxBytes: maximumArtifactBytes),
              !file.data.contains(0), let original = String(data: file.data, encoding: .utf8),
              let text = boundedText(original, roots: roots) else { return nil }
        return (
            .init(id: reference.id, text: text),
            .init(workspace: workspace, path: reference.path, revision: file.revision)
        )
    }

    static func currentArtifactURL(_ target: ArtifactTarget) -> URL? {
        let access = WorkspaceFileAccess(root: target.workspace)
        guard let file = try? access.readFile(target.path, maxBytes: maximumArtifactBytes),
              file.revision == target.revision else { return nil }
        return try? access.authorize(target.path, operation: .read)
    }

    static func entries(_ items: [TimelineItem], roots: [String]) throws -> [LocalSearchIndex.Entry] {
        var entries: [LocalSearchIndex.Entry] = []
        for item in items {
            try Task.checkCancellation()
            guard let text = text(for: item, roots: roots) else { continue }
            entries.append(.init(id: item.id, text: text))
        }
        return entries
    }

    static func text(for item: TimelineItem, roots: [String]) -> String? {
        let original: String
        switch item.content {
        case .user(let message) where !message.isFromHydra && !message.isHydraBrief: original = message.text
        case .assistant(let message) where !message.isStreaming: original = message.text
        default: return nil
        }
        return boundedText(original, roots: roots)
    }

    private static func boundedText(_ original: String, roots: [String]) -> String? {
        guard !original.isEmpty, original.utf8.count <= 256 * 1024 else { return nil }
        let clean = WorkspaceArchive.redacted(HydraPrompts.withoutDelegationBlock(original), roots: roots)
        var bytes = clean.utf8.prefix(16_384)
        for _ in 0..<4 {
            if let bounded = String(validating: bytes, as: UTF8.self) {
                return bounded.isEmpty ? nil : bounded
            }
            bytes = bytes.dropLast()
        }
        return nil
    }
}
