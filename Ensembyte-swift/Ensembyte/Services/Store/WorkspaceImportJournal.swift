/**
 * [INPUT]: Uses a storage root, new conversation documents, and the committed library identities.
 * [OUTPUT]: Publishes complete import files and reconciles abandoned writes by identity and digest.
 * [POS]: Records pending work before DiskWriter publishes imported conversations in the library.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Darwin
import Foundation

nonisolated struct WorkspaceImportJournal: Sendable {
    private struct Entry: Codable {
        let id: UUID
        let digest: Data

        var filename: String { id.uuidString + ".json" }
    }

    let root: URL
    private var threads: URL { root.appending(path: "threads", directoryHint: .isDirectory) }
    private var pending: URL { root.appending(path: "workspace-imports", directoryHint: .isDirectory) }

    func threadURL(_ id: UUID) -> URL { threads.appending(path: id.uuidString + ".json") }

    func prepare(_ documents: [ThreadDocument]) throws -> URL {
        guard documents.count <= WorkspaceArchive.maximumThreads else { throw WorkspaceArchive.Invalid.tooLarge }
        let encoded = try documents.map { document in
            let bytes = try JSONEncoder.storage.encode(document)
            return (Entry(id: document.threadID, digest: Data(SHA256.hash(data: bytes))), bytes)
        }
        let files = FileManager.default
        for folder in [threads, pending] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try requireDirectory(folder)
        }
        let transaction = pending.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: transaction, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let markerData = try JSONEncoder.storage.encode(encoded.map { $0.0 })
        try LibraryStore.writeAtomically(markerData, to: marker(in: transaction))
        for (entry, bytes) in encoded {
            let staged = transaction.appending(path: entry.filename)
            try LibraryStore.writeAtomically(bytes, to: staged)
            try files.linkItem(at: staged, to: threadURL(entry.id))
        }
        return transaction
    }

    func complete(_ transaction: URL) throws {
        try FileManager.default.removeItem(at: transaction)
    }

    func reconcile(knownThreads: Set<UUID>) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: pending.path) else { return }
        try requireDirectory(pending)
        try requireDirectory(threads)
        let transactions = try files.contentsOfDirectory(at: pending, includingPropertiesForKeys: nil)
        for transaction in transactions where UUID(uuidString: transaction.lastPathComponent) != nil {
            try requireDirectory(transaction)
            if let markerData = try LibraryStore.readRegularFile(marker(in: transaction)) {
                let entries = try JSONDecoder.storage.decode([Entry].self, from: markerData)
                guard entries.count <= WorkspaceArchive.maximumThreads else { throw WorkspaceArchive.Invalid.tooLarge }
                for entry in entries where !knownThreads.contains(entry.id) {
                    let target = threadURL(entry.id)
                    let staged = transaction.appending(path: entry.filename)
                    guard sameFile(staged, target), let bytes = try LibraryStore.readRegularFile(target),
                          Data(SHA256.hash(data: bytes)) == entry.digest else { continue }
                    try files.removeItem(at: target)
                }
            }
            try complete(transaction)
        }
    }

    private func marker(in transaction: URL) -> URL {
        transaction.appending(path: "entries.json")
    }

    private func requireDirectory(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw WorkspaceArchive.Invalid.unreadable }
    }

    private func sameFile(_ first: URL, _ second: URL) -> Bool {
        var firstInfo = stat()
        var secondInfo = stat()
        return lstat(first.path, &firstInfo) == 0 && lstat(second.path, &secondInfo) == 0
            && firstInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && firstInfo.st_dev == secondInfo.st_dev && firstInfo.st_ino == secondInfo.st_ino
    }
}
