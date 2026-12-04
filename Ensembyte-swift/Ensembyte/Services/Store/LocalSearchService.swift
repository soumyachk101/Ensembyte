/**
 * [INPUT]: Receives a current library scope and reads committed transcript revisions from Storage.
 * [OUTPUT]: Returns redacted conversation and artifact excerpts from a rebuildable search cache.
 * [POS]: Refreshes changed index rows and verifies matching source revisions before reading excerpts.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import OSLog

actor LocalSearchService {
    static let shared = LocalSearchService(storageRoot: Storage.root)
    private static let log = Logger(subsystem: "org.ensembyte.desktop", category: "local-search")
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
        let artifact: LocalSearchCorpus.ArtifactTarget?
    }

    struct Results: Sendable {
        let matches: [Match]
        let hasNextPage: Bool
        let omittedThreads: Int
    }

    private let index: LocalSearchIndex
    private var generation: UInt64 = 0
    private static let maximumArtifactsPerRequest = 128

    init(storageRoot: URL) {
        index = LocalSearchIndex(storageRoot: storageRoot)
    }

    func clearCache() async throws {
        generation &+= 1
        try await index.reset()
    }

    func forgetThreads(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        generation &+= 1
        do {
            try await index.removeCachedThreads(ids)
        } catch {
            Self.log.error("Unable to remove obsolete local search entries.")
        }
    }

    func currentArtifactURL(_ artifact: LocalSearchCorpus.ArtifactTarget) -> URL? {
        LocalSearchCorpus.currentArtifactURL(artifact)
    }

    func search(_ query: String, scope: [UUID: Scope], projectID: UUID?, page: Int) async throws -> Results {
        generation &+= 1
        let ticket = generation
        let cached = try await index.sourceStamps(retaining: Set(scope.keys))
        let scopeForQuery = scope.filter { projectID == nil || $0.value.projectID == projectID }
        var current: [UUID: String] = [:]
        var artifactTargets: [LocalSearchIndex.Hit: LocalSearchCorpus.ArtifactTarget] = [:]
        var remainingArtifacts = Self.maximumArtifactsPerRequest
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
                var entries = snapshot.entries
                var remainingText = 4 * 1024 * 1024 - entries.reduce(0) { $0 + $1.text.utf8.count }
                var artifactLimitReached = false
                for reference in snapshot.artifacts {
                    try check(ticket)
                    guard remainingArtifacts > 0, entries.count < 10_000 else {
                        artifactLimitReached = true
                        break
                    }
                    remainingArtifacts -= 1
                    guard let (entry, target) = LocalSearchCorpus.readArtifact(reference, roots: source.roots) else { continue }
                    let bytes = entry.text.utf8.count
                    guard bytes <= remainingText else {
                        artifactLimitReached = true
                        break
                    }
                    remainingText -= bytes
                    entries.append(entry)
                    artifactTargets[.init(threadID: id, entryID: entry.id)] = target
                }
                if artifactLimitReached { omitted += 1 }
                // Artifact files change independently of their transcript. Recheck them on the next query.
                let indexStamp = snapshot.artifacts.isEmpty ? snapshot.stamp : "artifact:\(snapshot.stamp)"
                try await index.replaceThread(id, entries: entries, sourceStamp: indexStamp)
                current[id] = snapshot.stamp
                try await Task.sleep(for: .milliseconds(8))
            } else {
                try await index.removeThreads([id])
            }
        }

        try check(ticket)
        let ids = Set(current.keys)
        let partial = try await index.search(query, within: ids, page: page, includeLookahead: true)
        let next = partial.count > LocalSearchIndex.pageSize
        let hits = partial.prefix(LocalSearchIndex.pageSize)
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
                    excerpt: Self.excerpt(entry.text, query: query), artifact: nil
                )
            }
            for reference in snapshot.artifacts where keys.contains(reference.id) {
                try check(ticket)
                let hit = LocalSearchIndex.Hit(threadID: threadID, entryID: reference.id)
                guard let expected = artifactTargets[hit],
                      let (entry, target) = LocalSearchCorpus.readArtifact(reference, roots: source.roots),
                      target.revision == expected.revision else { continue }
                previews[hit] = Match(
                    threadID: threadID, entryID: entry.id, scope: source,
                    excerpt: Self.excerpt(entry.text, query: query), artifact: target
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
