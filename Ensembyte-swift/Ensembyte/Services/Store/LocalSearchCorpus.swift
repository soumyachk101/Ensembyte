/**
 * [INPUT]: Uses committed transcript rows and the portable archive's credential redaction.
 * [OUTPUT]: Supplies bounded user and completed assistant prose for the local search index.
 * [POS]: Enforces the indexed content allowlist before SQLite receives text.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum LocalSearchCorpus {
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
