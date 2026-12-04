/**
 * [INPUT]: Receives a current library scope and reads committed transcript revisions from Storage.
 * [OUTPUT]: Returns bounded, redacted conversation excerpts and supports clearing the search cache.
 * [POS]: Refreshes changed index rows and verifies matching source revisions before reading excerpts.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

actor LocalSearchService {
    struct Scope: Equatable, Sendable {
        let projectID: UUID
        let roots: [String]
    }

    struct Match: Identifiable, Sendable {
        var id: String { "\(threadID.uuidString)/\(entryID)" }
        let threadID: UUID
        let entryID: String
        let scope: Scope
        let excerpt: String
    }

    struct Results: Sendable {
        let matches: [Match]
        let hasNextPage: Bool
        let omittedThreads: Int
    }

    private let index: LocalSearchIndex
    private var generation: UInt64 = 0

    init(storageRoot: URL) {
        index = LocalSearchIndex(storageRoot: storageRoot)
    }

    func clearCache() async throws {
        generation &+= 1
        try await index.reset()
    }

    func search(_ query: String, scope: [UUID: Scope], projectID: UUID?, page: Int) async throws -> Results {
        generation &+= 1
        let ticket = generation
        let cached = try await index.sourceStamps(retaining: Set(scope.keys))
        let scopeForQuery = scope.filter { projectID == nil || $0.value.projectID == projectID }
        var current: [UUID: String] = [:]
        var omitted = 0
        for (id, source) in scopeForQuery.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try check(ticket)
            let stamp: String?
            do {
                stamp = try await Storage.searchSourceStamp(id, roots: source.roots)
            } catch {
                try check(ticket)
                omitted += 1
                try await index.removeThreads([id])
                continue
            }
            try check(ticket)
            guard let stamp else {
                if cached[id] != nil { try await index.removeThreads([id]) }
                continue
            }
            if stamp == cached[id] {
                current[id] = stamp
                continue
            }
            let snapshot: Storage.SearchSnapshot?
            do {
                snapshot = try await Storage.readSearchSnapshot(id, roots: source.roots)
            } catch {
                try check(ticket)
                omitted += 1
                try await index.removeThreads([id])
                continue
            }
            try check(ticket)
            if let snapshot {
                try await index.replaceThread(id, entries: snapshot.entries, sourceStamp: snapshot.stamp)
                current[id] = snapshot.stamp
                try await Task.sleep(for: .milliseconds(8))
            } else {
                try await index.removeThreads([id])
            }
        }

        try check(ticket)
        let ids = Set(current.keys)
        let hits = try await index.search(query, within: ids, page: page)
        let next = hits.count == LocalSearchIndex.pageSize && (page + 1) < LocalSearchIndex.pageLimit
        var previews: [LocalSearchIndex.Hit: Match] = [:]
        for (threadID, entries) in Dictionary(grouping: hits, by: \.threadID) {
            try check(ticket)
            guard let source = scopeForQuery[threadID] else { continue }
            let snapshot: Storage.SearchSnapshot?
            do {
                snapshot = try await Storage.readSearchSnapshot(threadID, roots: source.roots)
            } catch {
                try check(ticket)
                continue
            }
            guard let snapshot, snapshot.stamp == current[threadID] else { continue }
            let keys = Set(entries.map(\.entryID))
            for entry in snapshot.entries where keys.contains(entry.id) {
                previews[.init(threadID: threadID, entryID: entry.id)] = Match(
                    threadID: threadID, entryID: entry.id, scope: source,
                    excerpt: Self.excerpt(entry.text, query: query)
                )
            }
        }
        try check(ticket)
        return Results(matches: hits.compactMap { previews[$0] }, hasNextPage: next, omittedThreads: omitted)
    }

    private func check(_ ticket: UInt64) throws {
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
    }

    static func excerpt(_ text: String, query: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let term = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first
        let found = term.flatMap { line.range(of: String($0), options: [.caseInsensitive, .diacriticInsensitive]) }
        let start = found.map {
            line.index($0.lowerBound, offsetBy: -55, limitedBy: line.startIndex) ?? line.startIndex
        } ?? line.startIndex
        let end = line.index(start, offsetBy: 175, limitedBy: line.endIndex) ?? line.endIndex
        return (start == line.startIndex ? "" : "…") + String(line[start..<end]) + (end == line.endIndex ? "" : "…")
    }
}
