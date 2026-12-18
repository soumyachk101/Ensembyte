/**
 * [INPUT]: Uses local storage paths, LibraryStore, timeline values, attachment metadata, and Darwin file locks.
 * [OUTPUT]: Exposes library recovery, versioned thread transactions, atomic handoff claims for existing and new chats, committed search snapshots, attachment storage, and record locks.
 * [POS]: Coordinates persistence for App. Holds an edited handoff for manual send across saves until discard or a committed turn.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import CryptoKit
import Darwin
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// Just enough of a stored thread to read the files a forwarded continuation points at:
/// the sweep runs over whole files as text, so only this key is ever decoded.
private struct StoredContinuation: Decodable {
    struct Continuation: Decodable {
        var attachments: [Attachment]?
    }

    var continuation: Continuation?
}

private struct StoredContinuationCheckpoint: Decodable {
    let threadID: UUID
    let saveRevision: ThreadSaveRevision?
    let continuationCheckpoint: ContinuationCheckpoint?
    let turnIndex: [ThreadTurnReference]?
    let handoffDraft: ContinuationHandoffIntent?
    let handoffRequiresManualSend: Bool?

    private enum CodingKeys: String, CodingKey {
        case threadID, saveRevision, continuationCheckpoint, turnIndex, handoffDraft, handoffRequiresManualSend
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadID = try c.decode(UUID.self, forKey: .threadID)
        saveRevision = try c.decodeIfPresent(ThreadSaveRevision.self, forKey: .saveRevision)
        continuationCheckpoint = try c.decodeIfPresent(ContinuationCheckpoint.self, forKey: .continuationCheckpoint)
        turnIndex = try c.decodeIfPresent([ThreadTurnReference].self, forKey: .turnIndex)
        handoffDraft = try c.decodeIfPresent(ContinuationHandoffIntent.self, forKey: .handoffDraft)
        // ThreadDocument-এর মতোই ভুল মান পেলে কেবল ম্যানুয়াল Send মঞ্জুর করি।
        handoffRequiresManualSend = handoffDraft != nil && c.contains(.handoffRequiresManualSend)
            && c.value(.handoffRequiresManualSend, default: true) ? true : nil
    }
}

struct StoredTurn: Codable, Sendable {
    var turn: TurnRecord
    var items: [TimelineItem]
    var itemPositions: [String: Double]
}

private struct StoredTurnFile: Codable {
    // Keep the head's previous revision until the replacement head commits.
    var revisions: [String: StoredTurn] = [:]
}

struct ThreadSave: Sendable {
    var head: ThreadDocument
    var dirtyTurns: [UUID: StoredTurn]
    var baseRevision: ThreadSaveRevision? = nil
}

/// Where the app keeps its library, thread histories and attachments.
enum Storage {
    static let root: URL = StoragePaths.root
    static let searchSourceDidChange = Notification.Name("EnsembyteSearchSourceDidChange")

    static let libraryURL: URL = root.appendingPathComponent("library.json")

    // Each directory is created on first use and its URL kept: the thread URL is taken on
    // every save, prefetch and delete, and a stat plus mkdir per call was pure waste.
    static let threadsDirectory: URL = directory("threads")

    static let attachmentsDirectory: URL = directory("attachments")

    static let worktreesDirectory: URL = stateDirectory("worktrees")

    /// Where a head's work is kept as a patch when it would not land in the checkout.
    static let patchesDirectory: URL = stateDirectory("patches")

    private static func stateDirectory(_ name: String) -> URL {
        let url = URL(fileURLWithPath: LoginEnvironment.homeDirectory)
            .appendingPathComponent(AppInfo.stateDirectoryName + "/" + name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func threadURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private static func directory(_ name: String) -> URL {
        StoragePaths.directory(name)
    }

    nonisolated static func loadLibrary() -> LibraryStore.LoadResult {
        DiskWriter.shared.readSynchronously {
            let result = LibraryStore(root: root).load()
            if case .loaded(let library) = result {
                try? WorkspaceImportJournal(root: root).reconcile(knownThreads: Set(library.threads.map(\.id)))
            }
            return result
        }
    }

    nonisolated static func restoreLibrary(_ recovery: LibraryStore.Recovery) async throws -> URL? {
        try await DiskWriter.shared.restoreLibrary(recovery, at: libraryURL)
    }

    /// Reads and decodes a thread file. Safe from any thread: the decoder is made here.
    nonisolated static func decodeDocument(_ id: UUID) -> ThreadDocument? {
        readDocument(id)?.document
    }

    /// The document as the runtime wants it: a save queued for it has landed first, blank
    /// thinking blocks are gone and model prose is clean of em dashes, so the prefetch
    /// worker does that work rather than the click that opens the thread.
    nonisolated static func turnsURL(_ id: UUID) -> URL {
        threadsDirectory.appendingPathComponent("\(id.uuidString).turns", isDirectory: true)
    }

    nonisolated static func turnURL(_ threadID: UUID, _ turnID: UUID) -> URL {
        turnsURL(threadID).appendingPathComponent("\(turnID.uuidString).json")
    }

    /// Must not be called from the main actor: it blocks the calling thread behind the
    /// slowest in-flight write on the queue. Await `readDocument(_:)` instead.
    nonisolated static func readDocument(_ id: UUID) -> (document: ThreadDocument, cost: Int)? {
        DiskWriter.shared.readSynchronously {
            readDocumentUnlocked(id, recentOnly: false)
        }
    }

    /// The awaited twin of `readDocument(_:)`: it queues behind in-flight writes instead of
    /// blocking the thread that asks, so a main-actor caller is not held by a slow encode.
    nonisolated static func readDocument(_ id: UUID, recent: Bool = false) async -> (document: ThreadDocument, cost: Int)? {
        await DiskWriter.shared.read {
            readDocumentUnlocked(id, recentOnly: recent)
        }
    }

    nonisolated static func readContinuation(_ id: UUID) async -> ContinuationCheckpoint? {
        await DiskWriter.shared.read {
            guard let data = try? LibraryStore.readRegularFile(threadURL(id)),
                  let stored = try? JSONDecoder.storage.decode(StoredContinuationCheckpoint.self, from: data),
                  stored.threadID == id else { return nil }
            return stored.continuationCheckpoint
        }
    }

    /// Must not be called from the main actor: it blocks the calling thread behind the
    /// slowest in-flight write on the queue. Await `readRecentDocument(_:)` instead.
    nonisolated static func readRecentDocument(_ id: UUID) -> (document: ThreadDocument, cost: Int)? {
        DiskWriter.shared.readSynchronously {
            readDocumentUnlocked(id, recentOnly: true)
        }
    }

    /// The awaited twin of `readRecentDocument(_:)`: it queues behind in-flight writes
    /// instead of blocking the thread that asks.
    nonisolated static func readRecentDocument(_ id: UUID) async -> (document: ThreadDocument, cost: Int)? {
        await DiskWriter.shared.read {
            readDocumentUnlocked(id, recentOnly: true)
        }
    }

    struct SearchSnapshot: Sendable {
        let stamp: String
        let entries: [LocalSearchIndex.Entry]
        let artifacts: [LocalSearchCorpus.ArtifactReference]
    }

    nonisolated static func searchSourceStamp(_ id: UUID, roots: [String]) async throws -> String? {
        let result = await DiskWriter.shared.read { Result { try searchSourceStamp(head: threadURL(id), roots: roots) } }
        try Task.checkCancellation()
        return try result.get()
    }

    /// Reads only revisions named by the committed head. The index never owns the source transcript.
    nonisolated static func readSearchSnapshot(_ id: UUID, roots: [String]) async throws -> SearchSnapshot? {
        let result = await DiskWriter.shared.read {
            Result {
                try DiskWriter.withRecordLock(id, in: threadsDirectory) {
                    try readSearchSnapshot(id, head: threadURL(id), turns: turnsURL(id), roots: roots)
                }
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    nonisolated static func readSearchSnapshot(_ id: UUID, head: URL, turns: URL,
                                              roots: [String]) throws -> SearchSnapshot? {
        guard let stamp = try searchSourceStamp(head: head, roots: roots) else { return nil }
        let (entries, artifacts) = try readSearchContent(id, head: head, turns: turns, roots: roots)
        guard stamp == (try searchSourceStamp(head: head, roots: roots)) else {
            throw LocalSearchIndex.Failure.indexUnavailable
        }
        return SearchSnapshot(stamp: stamp, entries: entries, artifacts: artifacts)
    }

    private nonisolated static func searchSourceStamp(head: URL, roots: [String]) throws -> String? {
        var info = stat()
        guard lstat(head.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw LocalSearchIndex.Failure.indexUnavailable
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else {
            throw LocalSearchIndex.Failure.indexUnavailable
        }
        let metadata = [
            String(info.st_dev), String(info.st_ino), String(info.st_size),
            String(info.st_mtimespec.tv_sec), String(info.st_mtimespec.tv_nsec),
            String(info.st_ctimespec.tv_sec), String(info.st_ctimespec.tv_nsec),
        ]
        // Bind an index revision to both the committed head and the current redaction scope.
        let encoded = try JSONEncoder().encode(["v1"] + metadata + roots)
        return SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func readSearchCorpus(_ id: UUID, head: URL, turns: URL,
                                             roots: [String]) throws -> [LocalSearchIndex.Entry] {
        try readSearchContent(id, head: head, turns: turns, roots: roots).0
    }

    private nonisolated static func readSearchContent(_ id: UUID, head: URL, turns: URL, roots: [String]) throws
        -> ([LocalSearchIndex.Entry], [LocalSearchCorpus.ArtifactReference]) {
        var diskBudget = 16 * 1024 * 1024
        var textBudget = 4 * 1024 * 1024
        var entries: [LocalSearchIndex.Entry] = []
        var entryIDs: Set<String> = []
        var artifacts: [LocalSearchCorpus.ArtifactReference] = []
        var artifactIDs: Set<String> = []

        func read(_ url: URL) throws -> Data {
            guard let data = try LibraryStore.readRegularFile(url, maximumBytes: diskBudget) else {
                throw LocalSearchIndex.Failure.indexUnavailable
            }
            diskBudget -= data.count
            return data
        }

        func append(_ rows: [TimelineItem]) throws {
            for entry in try LocalSearchCorpus.entries(rows, roots: roots) {
                guard entryIDs.insert(entry.id).inserted else { continue }
                let count = entry.text.utf8.count
                guard count <= textBudget, entries.count < 10_000 else {
                    throw LocalSearchIndex.Failure.workloadTooLarge
                }
                textBudget -= count
                entries.append(entry)
            }
            for row in rows {
                guard artifacts.count < LocalSearchCorpus.artifactLimit else { break }
                if let artifact = LocalSearchCorpus.artifactReference(for: row), artifactIDs.insert(artifact.id).inserted {
                    artifacts.append(artifact)
                }
            }
        }

        let document = try JSONDecoder.storage.decode(ThreadDocument.self, from: read(head))
        guard document.threadID == id else { throw LocalSearchIndex.Failure.indexUnavailable }
        let references = document.turnIndex ?? []
        guard references.count <= 10_000 else { throw LocalSearchIndex.Failure.workloadTooLarge }
        for reference in references {
            let url = turns.appending(path: "\(reference.id.uuidString).json")
            let file = try JSONDecoder.storage.decode(StoredTurnFile.self, from: read(url))
            guard let stored = file.revisions[String(reference.revision)], stored.turn.id == reference.id else {
                throw LocalSearchIndex.Failure.indexUnavailable
            }
            try append(stored.items)
        }
        try append(document.items)
        return (entries, artifacts.filter { !entryIDs.contains($0.id) })
    }

    private static func readDocumentUnlocked(_ id: UUID, recentOnly: Bool) -> (document: ThreadDocument, cost: Int)? {
        guard let data = try? LibraryStore.readRegularFile(threadURL(id)),
              var document = try? JSONDecoder.storage.decode(ThreadDocument.self, from: data),
              document.threadID == id else { return nil }
        var cost = data.count
        if let index = document.turnIndex {
            let count = max(0, 6 - document.turns.count)
            let requested = recentOnly ? Array(index.suffix(count)) : index
            guard let stored = readTurnsUnlocked(id, references: requested) else { return nil }
            document.items = stored.document.items + document.items
            document.turns = stored.document.turns + document.turns
            document.itemPositions = (document.itemPositions ?? [:]).merging(stored.document.itemPositions ?? [:]) { _, new in new }
            cost += stored.cost
            sortItems(&document)
        }
        document.items = document.items.filter { !$0.isEmptyReasoning }.map(\.cleanedOfEmDashes)
        return (document, cost)
    }

    /// Must not be called from the main actor: it blocks the calling thread behind the
    /// slowest in-flight write on the queue. Await `readTurns(_:references:)` instead.
    nonisolated static func readTurns(_ id: UUID, references: [ThreadTurnReference]) -> (document: ThreadDocument, cost: Int)? {
        DiskWriter.shared.readSynchronously { readTurnsUnlocked(id, references: references) }
    }

    /// The awaited twin of `readTurns(_:references:)`: it queues behind in-flight writes
    /// instead of blocking the thread that asks.
    nonisolated static func readTurns(_ id: UUID, references: [ThreadTurnReference]) async -> (document: ThreadDocument, cost: Int)? {
        await DiskWriter.shared.read { readTurnsUnlocked(id, references: references) }
    }

    /// Preserves the head and turn files together before recovery can change either.
    /// The original paths stay in place until an authorized save supersedes them.
    nonisolated static func setAside(_ id: UUID) async -> URL? {
        await DiskWriter.shared.setAsideThread(id)
    }

    nonisolated static func preserveThreadFiles(_ id: UUID, head: URL, turns: URL, under archives: URL) -> URL? {
        let manager = FileManager.default
        let paths = [head, turns]
        let identifier = UUID().uuidString
        let pending = archives.appendingPathComponent(".staging-\(identifier)", isDirectory: true)
        let folder = archives.appendingPathComponent("\(id.uuidString)-\(identifier)", isDirectory: true)
        do {
            var sources: [URL] = []
            for path in paths {
                do {
                    let attributes = try manager.attributesOfItem(atPath: path.path)
                    let type = attributes[.type] as? FileAttributeType
                    guard type == .typeRegular || type == .typeDirectory else { throw CocoaError(.fileReadUnknown) }
                    sources.append(path)
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    continue
                }
            }
            guard !sources.isEmpty else { return nil }
            try manager.createDirectory(at: pending, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for source in sources {
                try manager.copyItem(at: source, to: pending.appendingPathComponent(source.lastPathComponent))
            }
            try manager.moveItem(at: pending, to: folder)
            return folder
        } catch {
            try? manager.removeItem(at: pending)
            NSLog("Ensembyte could not preserve unreadable thread %@.", id.uuidString)
            return nil
        }
    }

    private nonisolated static func readTurnsUnlocked(_ id: UUID, references: [ThreadTurnReference]) -> (document: ThreadDocument, cost: Int)? {
        readTurns(id, from: turnsURL(id), references: references)
    }

    nonisolated static func readTurns(_ id: UUID, from directory: URL, references: [ThreadTurnReference]) -> (document: ThreadDocument, cost: Int) {
        var document = ThreadDocument(threadID: id)
        var intactReferences: [ThreadTurnReference] = []
        document.itemPositions = [:]
        var cost = 0
        for reference in references {
            let url = directory.appendingPathComponent("\(reference.id.uuidString).json")
            guard let data = try? LibraryStore.readRegularFile(url),
                  let file = try? JSONDecoder.storage.decode(StoredTurnFile.self, from: data),
                  let stored = file.revisions[String(reference.revision)], stored.turn.id == reference.id else { continue }
            intactReferences.append(reference)
            document.turns.append(stored.turn)
            document.items += stored.items.filter { !$0.isEmptyReasoning }.map(\.cleanedOfEmDashes)
            document.itemPositions?.merge(stored.itemPositions) { _, new in new }
            cost += data.count
        }
        document.turnIndex = intactReferences
        sortItems(&document)
        return (document, cost)
    }

    private nonisolated static func sortItems(_ document: inout ThreadDocument) {
        let positions = document.itemPositions ?? [:]
        document.items.sort { (positions[$0.id] ?? 0) < (positions[$1.id] ?? 0) }
    }

    /// Must not be called from the main actor: it blocks the calling thread behind the
    /// slowest in-flight write on the queue. Await `deleteDocument(_:)` instead.
    static func deleteDocument(_ id: UUID) {
        deleteDocuments([id])
    }

    /// The awaited twin of `deleteDocument(_:)`: it queues the removal instead of blocking
    /// the thread that asks, so a main-actor caller is not held by a slow encode elsewhere.
    nonisolated static func deleteDocument(_ id: UUID) async {
        await deleteDocuments([id])
    }

    /// Deletes several threads' files in one hop to the writer, so a bulk delete waits for
    /// the queued saves once rather than once per thread. A save of a thread may still be
    /// on its way to the writer; the removal takes its place, so the thread never comes back.
    ///
    /// Must not be called from the main actor: it blocks the calling thread behind the
    /// slowest in-flight write on the queue. Await `deleteDocuments(_:)` instead.
    static func deleteDocuments(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for id in ids { DocumentPrefetch.shared.forget(id) }
        DiskWriter.shared.removeSynchronously(ids.flatMap { [threadURL($0), turnsURL($0)] })
        Task {
            await LocalSearchService.shared.forgetThreads(Set(ids))
            NotificationCenter.default.post(name: searchSourceDidChange, object: nil)
        }
    }

    /// The awaited twin of `deleteDocuments(_:)`: it queues the removal behind in-flight
    /// writes instead of blocking the thread that asks.
    nonisolated static func deleteDocuments(_ ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        for id in ids { DocumentPrefetch.shared.forget(id) }
        await DiskWriter.shared.remove(ids.flatMap { [threadURL($0), turnsURL($0)] })
        await LocalSearchService.shared.forgetThreads(Set(ids))
        NotificationCenter.default.post(name: searchSourceDidChange, object: nil)
    }

    /// Copies a file into app storage so a message keeps its attachment after the original moves.
    static func importAttachment(from source: URL) throws -> Attachment {
        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "bin" : source.pathExtension.lowercased()
        let destination = attachmentsDirectory.appendingPathComponent("\(id.uuidString).\(ext)")
        try FileManager.default.copyItem(at: source, to: destination)
        return Attachment(id: id, name: source.lastPathComponent, path: destination.path, mimeType: MimeType.of(ext))
    }

    static func importAttachment(data: Data, name: String, fileExtension: String) throws -> Attachment {
        let id = UUID()
        let destination = attachmentsDirectory.appendingPathComponent("\(id.uuidString).\(fileExtension)")
        try data.write(to: destination, options: .atomic)
        return Attachment(id: id, name: name, path: destination.path, mimeType: MimeType.of(fileExtension))
    }

    /// Deletes only aged, app-owned attachment files after reading every reference source.
    nonisolated static func sweepOrphanedAttachments() async {
        let attachments = attachmentsDirectory
        let threads = threadsDirectory
        let cutoff = Date.now.addingTimeInterval(-24 * 60 * 60)
        await DiskWriter.shared.read {
            sweepOrphanedAttachments(in: attachments, referencedBy: threads, olderThan: cutoff)
        }
    }

    nonisolated static func sweepOrphanedAttachments(in attachments: URL, referencedBy threads: URL, olderThan cutoff: Date) {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: attachments.path), !names.isEmpty else { return }
        let enumerationFailed = Mutex(false)
        guard let documents = fileManager.enumerator(
            at: threads,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            errorHandler: { _, _ in
                enumerationFailed.withLock { $0 = true }
                return false
            }
        ) else { return }
        var referenced = Set<String>()
        for case let document as URL in documents {
            guard let values = try? document.resourceValues(forKeys: [.isSymbolicLinkKey]),
                  values.isSymbolicLink != true else { return }
            guard document.pathExtension == "json" else { continue }
            guard let values = try? document.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, let size = values.fileSize, size <= 128 * 1024 * 1024,
                  let data = try? LibraryStore.readRegularFile(document),
                  let json = try? JSONSerialization.jsonObject(with: data), json is [String: Any] else { return }

            let text = String(decoding: data, as: UTF8.self)
            for match in text.matches(of: #/attachments\\?\/([0-9A-Fa-f-]{36}\.[A-Za-z0-9]+)/#) {
                referenced.insert(String(match.output.1))
            }
            if text.contains("\"continuation\"") {
                guard let stored = try? JSONDecoder.storage.decode(StoredContinuation.self, from: data) else { return }
                for attachment in stored.continuation?.attachments ?? [] {
                    referenced.insert(attachment.url.lastPathComponent)
                }
            }
        }
        guard !enumerationFailed.withLock({ $0 }) else { return }

        for name in names where !referenced.contains(name) {
            guard let extensionStart = name.lastIndex(of: "."),
                  UUID(uuidString: String(name[..<extensionStart])) != nil,
                  name[name.index(after: extensionStart)...].wholeMatch(of: #/[A-Za-z0-9]+/#) != nil else { continue }
            let url = attachments.appendingPathComponent(name)
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    /// How many files a message carries.
    static let attachmentLimit = 8

    /// Imports what a drop, paste, picker or downloads pick handed over and returns the
    /// results, in that order, plain values the caller adds to its own attachments. The
    /// copies and transcodes run off the main actor; a dropped video or a pasted
    /// screenshot never stalls the composer.
    static func importSources(_ sources: [AttachmentSource]) -> [Attachment] {
        sources.compactMap(importSource)
    }

    /// A file the user picked, dropped or pasted, copied into app storage: folders are
    /// skipped, HEIC photos become JPEGs, which every provider can read, and pasted
    /// images are stored as PNGs. Runs off the main actor; ImageIO does the transcodes.
    static func importSource(_ source: AttachmentSource) -> Attachment? {
        switch source {
        case .file(let url):
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return nil }
            let fileExtension = url.pathExtension.lowercased()
            guard fileExtension == "heic" || fileExtension == "heif" else { return try? importAttachment(from: url) }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let data = transcode(source, to: .jpeg) else { return nil }
            return try? importAttachment(data: data, name: url.deletingPathExtension().lastPathComponent + ".jpg", fileExtension: "jpg")
        case .image(let data, let type):
            let png: Data?
            if type == .png {
                png = data
            } else {
                png = CGImageSourceCreateWithData(data as CFData, nil).flatMap { transcode($0, to: .png) }
            }
            guard let png else { return nil }
            // The on-disk file is UUID-named (as `importAttachment` names every file), so the
            // orphan sweep's reap regex matches it and deletes it once unreferenced; the
            // human-readable "Pasted image.png" survives only as the display `name`.
            return try? importAttachment(data: png, name: "Pasted image.png", fileExtension: "png")
        }
    }

    /// The first image of the source re-encoded at full size with its orientation
    /// applied, the way the photo looked where it came from.
    private static func transcode(_ source: CGImageSource, to type: UTType) -> Data? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let encoding: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.88] : [:]
        CGImageDestinationAddImage(destination, image, encoding as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// A file or image handed to a composer, imported by `Storage.attach`.
enum AttachmentSource: Sendable {
    case file(URL)
    /// Image bytes off the pasteboard, in the type they came as.
    case image(Data, UTType)
}

enum MimeType {
    static func of(_ fileExtension: String) -> String {
        switch fileExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "pdf": "application/pdf"
        case "json": "application/json"
        case "md", "markdown": "text/markdown"
        default: "text/plain"
        }
    }
}

final class DocumentPrefetch: Sendable {
    static let shared = DocumentPrefetch()

    private struct Request {
        let id: UUID
        let token = UUID()
    }

    private struct State {
        var ready: RecentCache<UUID, ThreadDocument>
        var pending: [UUID: UUID] = [:]
        var queue: [Request] = []
        var worker: Task<Void, Never>?
    }

    private let state: Mutex<State>
    private let pendingLimit: Int
    private let load: @Sendable (UUID) -> (document: ThreadDocument, cost: Int)?

    init(
        limit: Int = 12,
        costLimit: Int = 16 * 1_024 * 1_024,
        pendingLimit: Int = 24,
        load: @escaping @Sendable (UUID) -> (document: ThreadDocument, cost: Int)? = Storage.readRecentDocument
    ) {
        state = Mutex(State(ready: RecentCache(limit: limit, costLimit: costLimit)))
        self.pendingLimit = max(1, pendingLimit)
        self.load = load
    }

    /// Queues documents to decode. `urgent` ones go to the front, ahead of what launch
    /// queued: they are the rows beside the selection and under the pointer, which the next
    /// click is likely to open, while launch's dozen can wait their turn.
    @discardableResult
    func warm(_ ids: [UUID], urgent: Bool = false) -> Task<Void, Never>? {
        state.withLock { state -> Task<Void, Never>? in
            for id in ids.reversed() where urgent {
                guard !state.ready.contains(id), let index = state.queue.firstIndex(where: { $0.id == id }) else { continue }
                state.queue.insert(state.queue.remove(at: index), at: 0)
            }
            for id in ids {
                guard !state.ready.contains(id), state.pending[id] == nil else { continue }
                guard state.queue.count < pendingLimit else { break }
                let request = Request(id: id)
                if urgent { state.queue.insert(request, at: 0) } else { state.queue.append(request) }
                state.pending[id] = request.token
            }
            guard state.worker == nil, !state.queue.isEmpty else { return state.worker }
            let task = Task.detached(priority: .utility) { [self] in
                while let request = next() {
                    let result = load(request.id)
                    self.state.withLock { state in
                        guard state.pending[request.id] == request.token else { return }
                        state.pending[request.id] = nil
                        if let result, !Task.isCancelled {
                            state.ready.insert(result.document, for: request.id, cost: result.cost)
                        }
                    }
                }
            }
            state.worker = task
            return task
        }
    }

    private func next() -> Request? {
        state.withLock { state in
            if Task.isCancelled {
                state.queue.removeAll(keepingCapacity: true)
                state.pending.removeAll(keepingCapacity: true)
            }
            guard !state.queue.isEmpty else {
                state.worker = nil
                return nil
            }
            return state.queue.removeFirst()
        }
    }

    func take(_ id: UUID) -> ThreadDocument? {
        state.withLock { state in
            state.pending[id] = nil
            state.queue.removeAll { $0.id == id }
            return state.ready.removeValue(for: id)
        }
    }

    func forget(_ id: UUID) {
        _ = take(id)
    }
}

final class DiskWriter: Sendable {
    static let shared = DiskWriter()
    private let queue = DispatchQueue(label: "ensembyte.storage.write", qos: .utility)
    private let threadsDirectory: URL?
    private let preservedHeads = Mutex<[UUID: URL]>([:])

    init(threadsDirectory: URL? = nil) {
        self.threadsDirectory = threadsDirectory
    }

    private var threadDirectory: URL { threadsDirectory ?? Storage.threadsDirectory }

    private func threadURL(_ id: UUID) -> URL {
        threadDirectory.appendingPathComponent("\(id.uuidString).json")
    }

    private func turnsURL(_ id: UUID) -> URL {
        threadDirectory.appendingPathComponent("\(id.uuidString).turns", isDirectory: true)
    }

    private func forgetPrefetchedThread(_ id: UUID) {
        if threadsDirectory == nil { DocumentPrefetch.shared.forget(id) }
    }
    /// The newest snapshot waiting per file. A save queued behind a slow write is replaced
    /// by the next one for the same file, so a backlog never encodes and writes documents
    /// that are already stale when their turn comes.
    private struct PendingWrite: Sendable {
        var value: any Encodable & Sendable
        var completions: [@Sendable (Bool) -> Void]
    }
    private let pending = Mutex<[URL: PendingWrite]>([:])
    private struct PendingThread: Sendable {
        var snapshot: ThreadSave
        var completions: [@Sendable (Bool) -> Void]
    }
    private let pendingThreads = Mutex<[URL: PendingThread]>([:])
    private let errors = Mutex<[URL: String]>([:])

    func lastWriteError(of url: URL) -> String? {
        errors.withLock { $0[url] }
    }
    /// The size of the last write per file, so a caller can space its saves by it.
    private let sizes = Mutex<[URL: Int]>([:])

    func lastWrittenSize(of url: URL) -> Int? {
        sizes.withLock { $0[url] }
    }

    func encodeAndWrite<Value: Encodable & Sendable>(_ value: Value, to url: URL) {
        encodeAndWrite(value, to: url, completion: { _ in })
    }

    func encodeAndWrite<Value: Encodable & Sendable>(_ value: Value, to url: URL, completion: @escaping @Sendable (Bool) -> Void) {
        let queued = pending.withLock { pending in
            let previous = pending[url]
            pending[url] = PendingWrite(value: value, completions: (previous?.completions ?? []) + [completion])
            return previous != nil
        }
        guard !queued else { return }
        queue.async { [self] in
            guard let write = pending.withLock({ $0.removeValue(forKey: url) }) else { return }
            let size = self.write(write.value, to: url)
            if let size { sizes.withLock { $0[url] = size } }
            for completion in write.completions { completion(size != nil) }
        }
    }

    func writeThread(_ snapshot: ThreadSave, completion: @escaping @Sendable (Bool) -> Void) {
        let url = threadURL(snapshot.head.threadID)
        forgetPrefetchedThread(snapshot.head.threadID)
        let queued: Bool? = pendingThreads.withLock { pending in
            guard let previous = pending[url] else {
                pending[url] = PendingThread(snapshot: snapshot, completions: [completion])
                return false
            }
            let prior = previous.snapshot.head.saveRevision
            let next = snapshot.head.saveRevision
            guard prior?.writerID == next?.writerID,
                  (prior?.sequence ?? 0) <= (next?.sequence ?? 0) else { return nil }
            var newest = snapshot
            let priorHead = previous.snapshot.head
            if priorHead.handoffRequiresManualSend == true, let draft = priorHead.handoffDraft,
               newest.head.handoffDraft == nil || newest.head.handoffDraft == draft {
                newest.head.handoffDraft = draft
                newest.head.handoffRequiresManualSend = true
            }
            let oldReferences = Dictionary((previous.snapshot.head.turnIndex ?? []).map { ($0.id, $0.revision) },
                                           uniquingKeysWith: { _, new in new })
            let unchanged = Set((snapshot.head.turnIndex ?? []).filter { oldReferences[$0.id] == $0.revision }.map(\.id))
            newest.dirtyTurns = previous.snapshot.dirtyTurns.filter { unchanged.contains($0.key) }
                .merging(snapshot.dirtyTurns) { _, new in new }
            pending[url] = PendingThread(snapshot: newest, completions: previous.completions + [completion])
            return true
        }
        switch queued {
        case .some(true):
            return
        case .some(false):
            queue.async { [self] in
                guard let pending = pendingThreads.withLock({ $0.removeValue(forKey: url) }) else { return }
                let success = writeThread(pending.snapshot)
                for completion in pending.completions { completion(success) }
            }
        case nil:
            queue.async { [self] in completion(writeThread(snapshot)) }
        }
    }

    @discardableResult
    func writeThreadSynchronously(_ snapshot: ThreadSave) -> Bool {
        forgetPrefetchedThread(snapshot.head.threadID)
        return queue.sync { writeThread(snapshot) }
    }

    func claimHandoffTurn(_ snapshot: ThreadSave, consuming intent: ContinuationHandoffIntent,
                          automatic: Bool = true) -> Bool {
        forgetPrefetchedThread(snapshot.head.threadID)
        return queue.sync { writeThread(snapshot, checkpoint: .consumeHandoff(intent, automatic: automatic)) }
    }

    func requireManualHandoffSend(_ intent: ContinuationHandoffIntent) -> Bool {
        let id = intent.destinationThreadID
        forgetPrefetchedThread(id)
        return queue.sync {
            (try? withThreadLock(id) {
                let url = threadURL(id)
                guard let data = try LibraryStore.readRegularFile(url) else { return false }
                return try persistManualSend(intent, in: data, to: url)
            }) ?? false
        }
    }

    // একই রিভিশনের সেভ আবার এলে শুধু এই সিদ্ধান্ত বদলাই। বাকি তথ্য ডিস্কে যেমন আছে তেমন থাকে।
    private func persistManualSend(_ intent: ContinuationHandoffIntent, in data: Data, to url: URL) throws -> Bool {
        var head = try JSONDecoder.storage.decode(ThreadDocument.self, from: data)
        guard head.threadID == intent.destinationThreadID, head.handoffDraft == intent else { return false }
        if head.handoffRequiresManualSend == true { return true }
        head.handoffRequiresManualSend = true
        try JSONEncoder.storage.encode(head).write(to: url, options: .atomic)
        return true
    }

    func writeThreadDurably(_ snapshot: ThreadSave) async -> Bool {
        forgetPrefetchedThread(snapshot.head.threadID)
        return await read { [self] in writeThread(snapshot) }
    }

    /// Pass the checkpoint decoded from storage and the intended snapshot after the transition.
    /// A nil expectation matches a new thread or a stored head without a checkpoint.
    func compareAndWriteContinuation(_ snapshot: ThreadSave, replacing expected: ContinuationCheckpoint?) async -> Bool {
        let id = snapshot.head.threadID
        forgetPrefetchedThread(id)
        return await read { [self] in
            writeThread(snapshot, checkpoint: .replace(expected))
        }
    }

    func compareAndUpdateContinuation(_ checkpoint: ContinuationCheckpoint, threadID id: UUID,
                                      replacing expected: ContinuationCheckpoint) async -> Bool {
        forgetPrefetchedThread(id)
        return await read { [self] in
            let url = threadURL(id)
            do {
                return try withThreadLock(id) {
                    guard let data = try LibraryStore.readRegularFile(url),
                          try storedHead(in: data, for: id).continuationCheckpoint == expected else {
                        errors.withLock { $0[url] = "The persisted continuation checkpoint changed." }
                        return false
                    }
                    var head = try JSONDecoder.storage.decode(ThreadDocument.self, from: data)
                    head.continuationCheckpoint = checkpoint
                    try JSONEncoder.storage.encode(head).write(to: url, options: .atomic)
                    errors.withLock { $0[url] = nil }
                    return true
                }
            } catch {
                errors.withLock { $0[url] = error.localizedDescription }
                return false
            }
        }
    }

    func prepareHandoffDestination(_ intent: ContinuationHandoffIntent) async -> Bool {
        let id = intent.destinationThreadID
        forgetPrefetchedThread(id)
        return await read { [self] in
            (try? withThreadLock(id) {
                let url = threadURL(id)
                if intent.continuesInSourceThread {
                    guard let data = try LibraryStore.readRegularFile(url) else { return false }
                    var head = try JSONDecoder.storage.decode(ThreadDocument.self, from: data)
                    guard head.threadID == id, head.continuationCheckpoint?.pendingHandoff == intent,
                          head.handoffDraft == nil || head.handoffDraft == intent else { return false }
                    head.handoffDraft = intent
                    head.handoffVisitedAccountIDs = intent.visitedAccountIDs
                    try JSONEncoder.storage.encode(head).write(to: url, options: .atomic)
                    return true
                }
                if let existing = try LibraryStore.readRegularFile(url) {
                    let head = try storedHead(in: existing, for: id)
                    return head.handoffDraft == nil || head.handoffDraft == intent
                }
                try persistThread(intent.makeDestinationDocument(), dirtyTurns: [:], previousIndex: [], to: url)
                return true
            }) ?? false
        }
    }

    func clearHandoffDraft(_ intent: ContinuationHandoffIntent) async -> Bool {
        let id = intent.destinationThreadID
        forgetPrefetchedThread(id)
        return await read { [self] in
            (try? withThreadLock(id) {
                let url = threadURL(id)
                guard let data = try LibraryStore.readRegularFile(url) else { return false }
                var head = try JSONDecoder.storage.decode(ThreadDocument.self, from: data)
                guard head.threadID == id, head.handoffDraft == intent else { return false }
                if intent.continuesInSourceThread {
                    guard head.continuationCheckpoint?.approvedHandoff == intent,
                          head.continuationCheckpoint?.pendingHandoff == nil else { return false }
                    head.continuationCheckpoint = nil
                    head.handoffVisitedAccountIDs = intent.visitedAccountIDs
                }
                head.handoffDraft = nil
                head.handoffRequiresManualSend = nil
                try JSONEncoder.storage.encode(head).write(to: url, options: .atomic)
                return true
            }) ?? false
        }
    }

    func setAsideThread(_ id: UUID) async -> URL? {
        await read { [self] in
            try? withThreadLock(id) {
                let head = threadURL(id)
                let archives = threadDirectory.appendingPathComponent("Unreadable", isDirectory: true)
                let folder = Storage.preserveThreadFiles(id, head: head, turns: turnsURL(id), under: archives)
                preservedHeads.withLock { $0[id] = folder?.appendingPathComponent(head.lastPathComponent) }
                return folder
            }
        }
    }

    private enum CheckpointWrite {
        case preserve
        case replace(ContinuationCheckpoint?)
        case consumeHandoff(ContinuationHandoffIntent, automatic: Bool)
    }

    private func writeThread(_ snapshot: ThreadSave, checkpoint: CheckpointWrite = .preserve) -> Bool {
        let id = snapshot.head.threadID
        let url = threadURL(id)
        do {
            return try withThreadLock(id) {
                var head = snapshot.head
                let previous = try LibraryStore.readRegularFile(url)
                let stored: StoredContinuationCheckpoint?
                do {
                    stored = try previous.map { try storedHead(in: $0, for: id) }
                } catch {
                    // Recovery can replace the unreadable head whose bytes were archived.
                    guard case .preserve = checkpoint, let previous,
                          (try? JSONDecoder.storage.decode(ThreadDocument.self, from: previous))?.threadID != id,
                          let archive = preservedHeads.withLock({ $0[id] }),
                          try LibraryStore.readRegularFile(archive) == previous else {
                        throw error
                    }
                    stored = nil
                }

                // পুরনো সেভ সিদ্ধান্ত মুছতে পারে না। ব্যর্থ লেখার পুনরায় চেষ্টা একই খসড়াতেই সীমিত।
                let retryHold = head.handoffRequiresManualSend == true && head.handoffDraft != nil &&
                    head.handoffDraft == stored?.handoffDraft
                head.handoffDraft = stored?.handoffDraft
                head.handoffRequiresManualSend = retryHold ? true : stored?.handoffRequiresManualSend
                switch checkpoint {
                case .preserve:
                    head.continuationCheckpoint = stored?.continuationCheckpoint
                case .replace(let expected):
                    guard stored?.continuationCheckpoint == expected else {
                        errors.withLock { $0[url] = "The persisted continuation checkpoint changed." }
                        return false
                    }
                case .consumeHandoff(let intent, let automatic):
                    guard intent.autoStart, intent.destinationThreadID == id, stored?.handoffDraft == intent,
                          !automatic || head.handoffRequiresManualSend != true else { return false }
                    if intent.continuesInSourceThread {
                        guard stored?.continuationCheckpoint?.approvedHandoff == intent,
                              stored?.continuationCheckpoint?.pendingHandoff == nil else { return false }
                    } else {
                        // নতুন চ্যাটে অন্য কোনো টার্ন বা কিউ এলে পুরোনো খসড়া দিয়ে সেটি বদলাই না।
                        guard let previous, stored?.continuationCheckpoint == nil,
                              stored?.turnIndex?.isEmpty != false,
                              head.turns.count == 1, let turn = head.turns.first, turn.status == .running,
                              let item = head.items.first(where: { $0.id == turn.userItemID && $0.turnID == turn.id }),
                              case .user(let message) = item.content else { return false }
                        if automatic {
                            guard message.text == intent.draftText.trimmingCharacters(in: .whitespacesAndNewlines),
                                  !intent.requiresAttachmentReview || !message.attachments.isEmpty else { return false }
                        }
                        let destination = try JSONDecoder.storage.decode(ThreadDocument.self, from: previous)
                        guard destination.turns.isEmpty, destination.followUps.isEmpty else { return false }
                    }
                    head.handoffDraft = nil
                    head.handoffRequiresManualSend = nil
                    head.continuationCheckpoint = nil
                }
                // A runtime advances its own revision or takes over the head it loaded.
                if let intended = head.saveRevision {
                    if let committed = stored?.saveRevision, committed.writerID == intended.writerID {
                        guard committed.sequence <= intended.sequence else {
                            errors.withLock { $0[url] = "The persisted thread revision is newer." }
                            return false
                        }
                        if committed == intended {
                            if case .consumeHandoff = checkpoint { return false }
                            guard head.continuationCheckpoint == stored?.continuationCheckpoint else { return false }
                            if retryHold, stored?.handoffRequiresManualSend != true,
                               let intent = head.handoffDraft, let previous {
                                return try persistManualSend(intent, in: previous, to: url)
                            }
                            return true
                        }
                    } else if stored?.saveRevision != snapshot.baseRevision {
                        errors.withLock { $0[url] = "The persisted thread revision belongs to another writer." }
                        return false
                    }
                } else if stored?.saveRevision != nil {
                    errors.withLock { $0[url] = "The thread snapshot has no save revision." }
                    return false
                }
                try persistThread(head, dirtyTurns: snapshot.dirtyTurns, previousIndex: stored?.turnIndex ?? [], to: url)
                preservedHeads.withLock { $0[id] = nil }
                return true
            }
        } catch {
            errors.withLock { $0[url] = error.localizedDescription }
            return false
        }
    }

    private func storedHead(in data: Data, for id: UUID) throws -> StoredContinuationCheckpoint {
        let stored = try JSONDecoder.storage.decode(StoredContinuationCheckpoint.self, from: data)
        guard stored.threadID == id else { throw CocoaError(.fileReadCorruptFile) }
        return stored
    }

    private func withThreadLock<Value>(_ id: UUID, _ operation: () throws -> Value) throws -> Value {
        try Self.withRecordLock(id, in: threadDirectory, operation)
    }

    static func withRecordLock<Value>(_ id: UUID, in root: URL, _ operation: () throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw lockError() }
        defer { Darwin.close(directory) }

        // Leave the lock file in place so every writer continues to lock the same inode.
        let name = ".\(id.uuidString).lock"
        let flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let lock = name.withCString { openat(directory, $0, flags, 0o600) }
        guard lock >= 0 else { throw lockError() }
        defer { Darwin.close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0 else { throw lockError() }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), metadata.st_nlink == 1 else {
            throw CocoaError(.fileWriteInvalidFileName)
        }

        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EINTR || errno == EWOULDBLOCK else { throw lockError() }
            guard ContinuousClock.now < deadline else { throw POSIXError(.ETIMEDOUT) }
            usleep(10_000)
        }
        var entry = stat()
        guard name.withCString({ fstatat(directory, $0, &entry, AT_SYMLINK_NOFOLLOW) }) == 0 else { throw lockError() }
        guard entry.st_dev == metadata.st_dev, entry.st_ino == metadata.st_ino else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        return try operation()
    }

    private static func lockError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private func persistThread(_ head: ThreadDocument, dirtyTurns: [UUID: StoredTurn],
                               previousIndex: [ThreadTurnReference], to url: URL) throws {
        let directory = turnsURL(head.threadID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = head.turnIndex ?? []
        let previousRevisions = Dictionary(previousIndex.map { ($0.id, $0.revision) }, uniquingKeysWith: { first, _ in first })
        var needsPruning = Set<UUID>()
        for reference in index {
            let turnURL = directory.appendingPathComponent("\(reference.id.uuidString).json")
            let revision = String(reference.revision)
            let wasLive = previousRevisions[reference.id] == reference.revision
            if let turn = dirtyTurns[reference.id] {
                var file = StoredTurnFile()
                if let data = try LibraryStore.readRegularFile(turnURL) {
                    file = try JSONDecoder.storage.decode(StoredTurnFile.self, from: data)
                }
                if wasLive, let previous = file.revisions[revision] {
                    // Two runtimes can produce different turn contents with the same revision.
                    // Keep the revision referenced by the committed head intact.
                    guard try JSONEncoder.storage.encode(previous) == JSONEncoder.storage.encode(turn) else {
                        throw CocoaError(.fileWriteFileExists)
                    }
                    continue
                }
                file.revisions[revision] = turn
                if file.revisions.count > 1 { needsPruning.insert(reference.id) }
                try JSONEncoder.storage.encode(file).write(to: turnURL, options: .atomic)
            } else if wasLive {
                guard FileManager.default.fileExists(atPath: turnURL.path) else { throw CocoaError(.fileNoSuchFile) }
            } else {
                guard let data = try LibraryStore.readRegularFile(turnURL),
                      try JSONDecoder.storage.decode(StoredTurnFile.self, from: data).revisions[revision]?.turn.id == reference.id else {
                    throw CocoaError(.fileNoSuchFile)
                }
            }
        }
        let data = try JSONEncoder.storage.encode(head)
        try data.write(to: url, options: .atomic)
        if threadsDirectory == nil {
            NotificationCenter.default.post(name: Storage.searchSourceDidChange, object: nil)
        }
        sizes.withLock { $0[url] = data.count }
        errors.withLock { $0[url] = nil }
        let live = Set(index.map { "\($0.id.uuidString).json" })
        for file in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [] where !live.contains(file.lastPathComponent) {
            try? FileManager.default.removeItem(at: file)
        }
        // Cleanup is optional: failure leaves extra recovery revisions, never a broken head.
        for reference in index where needsPruning.contains(reference.id) {
            guard let turn = dirtyTurns[reference.id] else { continue }
            let file = StoredTurnFile(revisions: [String(reference.revision): turn])
            if let data = try? JSONEncoder.storage.encode(file) {
                try? data.write(to: directory.appendingPathComponent("\(reference.id.uuidString).json"), options: .atomic)
            }
        }
    }

    /// A provider-history action must not proceed if its recovery state cannot save.
    /// Awaited rather than run with `queue.sync`: the caller is the main actor, and a
    /// whole-library write queued behind other documents would hold the app still.
    func writeOrThrow<Value: Encodable & Sendable>(_ value: Value, to url: URL) async throws {
        let completions = pending.withLock { $0.removeValue(forKey: url)?.completions ?? [] }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    let size = try persist(value, to: url)
                    sizes.withLock { $0[url] = size }
                    errors.withLock { $0[url] = nil }
                    for completion in completions { completion(true) }
                    continuation.resume()
                } catch {
                    errors.withLock { $0[url] = error.localizedDescription }
                    for completion in completions { completion(false) }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func commitWorkspaceImport(_ documents: [ThreadDocument], library: Library, root: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let store = LibraryStore(root: root)
                let journal = WorkspaceImportJournal(root: root)
                do {
                    let marker = try journal.prepare(documents)
                    try store.save(library)
                    try? journal.complete(marker)
                    continuation.resume()
                } catch {
                    if case .loaded(let existing) = store.load() {
                        try? journal.reconcile(knownThreads: Set(existing.threads.map(\.id)))
                    }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// An explicit restore uses the same queue as ordinary library writes.
    func restoreLibrary(_ recovery: LibraryStore.Recovery, at url: URL) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let preserved = try LibraryStore(root: url.deletingLastPathComponent()).restore(recovery)
                    errors.withLock { $0[url] = nil }
                    continuation.resume(returning: preserved)
                } catch {
                    errors.withLock { $0[url] = error.localizedDescription }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func removeSynchronously(_ url: URL) {
        removeSynchronously([url])
    }

    /// Must not be called from the main actor: it blocks behind the slowest in-flight
    /// write on the queue; await `remove` instead.
    func removeSynchronously(_ urls: [URL]) {
        let threadCompletions = pendingThreads.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        let completions = pending.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        queue.sync {
            for url in urls { try? FileManager.default.removeItem(at: url) }
            for completion in threadCompletions { completion(false) }
            for completion in completions { completion(false) }
        }
    }

    /// Must not be called from the main actor: it blocks behind the slowest in-flight
    /// write on the queue, and only the `read` variant below is safe to await there.
    func readSynchronously<Value>(_ read: () -> Value) -> Value {
        queue.sync(execute: read)
    }

    /// The awaited twin of `readSynchronously`: it queues behind in-flight writes instead
    /// of blocking the thread that asks, so a main-actor caller is not held by a slow
    /// encode elsewhere.
    func read<Value>(_ read: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: read())
            }
        }
    }

    /// The awaited twin of `removeSynchronously`: it queues the removal instead of
    /// blocking the thread that asks.
    func remove(_ urls: [URL]) async {
        let threadCompletions = pendingThreads.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        let completions = pending.withLock { pending in
            urls.flatMap { pending.removeValue(forKey: $0)?.completions ?? [] }
        }
        await withCheckedContinuation { continuation in
            queue.async {
                for url in urls { try? FileManager.default.removeItem(at: url) }
                for completion in threadCompletions { completion(false) }
                for completion in completions { completion(false) }
                continuation.resume()
            }
        }
    }

    /// Must not be called from the main actor: it blocks behind the slowest in-flight
    /// write on the queue, and `writeOrThrow` is the awaited form of it.
    func writeSynchronously<Value: Encodable & Sendable>(_ value: Value, to url: URL) {
        let completions = pending.withLock { $0.removeValue(forKey: url)?.completions ?? [] }
        queue.sync {
            let size = write(value, to: url)
            if let size { sizes.withLock { $0[url] = size } }
            for completion in completions { completion(size != nil) }
        }
    }

    /// Returns once every write queued so far has landed, so a read that follows sees them.
    func waitForQueuedWrites() {
        queue.sync {}
    }

    private func persist(_ value: any Encodable, to url: URL) throws -> Int {
        if let library = value as? Library, url.lastPathComponent == "library.json" {
            return try LibraryStore(root: url.deletingLastPathComponent()).save(library)
        }
        let data = try JSONEncoder.storage.encode(value)
        try data.write(to: url, options: .atomic)
        return data.count
    }

    @discardableResult
    private func write(_ value: any Encodable, to url: URL) -> Int? {
        do {
            let size = try persist(value, to: url)
            errors.withLock { $0[url] = nil }
            return size
        } catch {
            errors.withLock { $0[url] = error.localizedDescription }
            NSLog("Ensembyte could not save %@: %@", url.lastPathComponent, error.localizedDescription)
            return nil
        }
    }
}
