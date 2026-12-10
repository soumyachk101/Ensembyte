/**
 * [INPUT]: Uses Library snapshots, a local storage root, SHA-256, and an atomic write function.
 * [OUTPUT]: Loads versioned library revisions, rotates validated backups, and restores an approved candidate.
 * [POS]: Owns library persistence beneath Storage and DiskWriter. Thread histories stay in per-turn files.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import Synchronization

struct LibraryStore: Sendable {
    enum LoadResult: Sendable {
        case firstLaunch
        case loaded(Library)
        case recoveryRequired(Recovery)
    }

    struct Recovery: Sendable {
        enum Reason: Equatable, Sendable {
            case missingPrimary
            case unreadablePrimary
            case damagedLibrary
            case incompleteLibrary
            case unsupportedVersion(Int)

            var message: String {
                switch self {
                case .missingPrimary: "The library file is missing. Ensembyte found other saved data."
                case .unreadablePrimary: "The library file could not be read. Check file permissions, then reopen Ensembyte."
                case .damagedLibrary: "The library file is damaged. The original is available for recovery."
                case .incompleteLibrary: "Some library records are unreadable. Intact records are available for recovery."
                case .unsupportedVersion(let version): "This library requires support for schema version \(version)."
                }
            }
        }

        let reason: Reason
        let candidate: Library?
        fileprivate let primaryURL: URL
        fileprivate let primary: PrimaryIdentity
        fileprivate let candidateRevision: UInt64?

        var canRestore: Bool {
            guard candidate != nil, primary != .unreadable else { return false }
            if case .unsupportedVersion = reason { return false }
            return true
        }
    }

    enum StoreError: LocalizedError {
        case recoveryRequired
        case staleRecovery
        case noRecoveryCandidate
        case unsupportedVersion(Int)
        case invalidRevision
        case invalidLibrary
        case oversizedLibrary
        case conflictingBackup
        case invalidStoragePath

        var errorDescription: String? {
            switch self {
            case .recoveryRequired: "The library needs recovery before it can be saved."
            case .staleRecovery: "The library changed. Review the current recovery options before restoring."
            case .noRecoveryCandidate: "There is no confirmed library revision to restore."
            case .unsupportedVersion(let version): "This library requires support for schema version \(version)."
            case .invalidRevision: "The library revision is invalid."
            case .invalidLibrary: "The library contains damaged data."
            case .oversizedLibrary: "The library exceeds the supported size."
            case .conflictingBackup: "A backup already contains different data for this revision."
            case .invalidStoragePath: "The library storage path is unavailable."
            }
        }
    }

    typealias AtomicWrite = @Sendable (Data, URL) throws -> Void

    private static let schemaVersion = 1
    private static let backupPrefix = "revision-"
    private static let maximumBytes = 128 * 1024 * 1024
    private static let lock = Mutex<Void>(())

    let root: URL
    private let backupLimit: Int
    private let atomicWrite: AtomicWrite

    init(root: URL, backupLimit: Int = 3, atomicWrite: @escaping AtomicWrite = LibraryStore.writeAtomically) {
        self.root = root
        self.backupLimit = min(10, max(1, backupLimit))
        self.atomicWrite = atomicWrite
    }

    var primaryURL: URL { root.appendingPathComponent("library.json") }
    var backupDirectory: URL { root.appendingPathComponent("library-backups", isDirectory: true) }
    private var quarantineDirectory: URL { root.appendingPathComponent("library-quarantine", isDirectory: true) }

    func load() -> LoadResult {
        Self.lock.withLock { _ in
            let primary = readPrimary()
            switch primary {
            case .absent where !hasRecoveryEvidence():
                return .firstLaunch
            case .valid(let snapshot, _):
                return .loaded(snapshot.library)
            default:
                return .recoveryRequired(recovery(for: primary))
            }
        }
    }

    @discardableResult
    func save(_ library: Library) throws -> Int {
        try Self.lock.withLock { _ in
            let primary = readPrimary()
            let previous: (Snapshot, Data)?
            switch primary {
            case .absent where !hasRecoveryEvidence(): previous = nil
            case .valid(let snapshot, let data): previous = (snapshot, data)
            default: throw StoreError.recoveryRequired
            }

            let revision = try nextRevision(after: previous?.0.revision ?? 0)
            let data = try encode(library, revision: revision)
            try ensureDirectory(root)
            if let (snapshot, previousData) = previous {
                try retainBackup(previousData, revision: snapshot.revision)
            }
            try atomicWrite(data, primaryURL)
            pruneBackups()
            return data.count
        }
    }

    func restore(_ recovery: Recovery) throws -> URL? {
        try Self.lock.withLock { _ in
            guard recovery.canRestore, let library = recovery.candidate else {
                throw StoreError.noRecoveryCandidate
            }
            let primary = readPrimary()
            guard primaryURL.standardizedFileURL == recovery.primaryURL, primary.identity == recovery.primary else {
                throw StoreError.staleRecovery
            }

            let revision = try nextRevision(after: recovery.candidateRevision ?? 0)
            let data = try encode(library, revision: revision)
            var quarantine: URL?
            if let original = primary.original {
                try ensureDirectory(quarantineDirectory)
                let url = quarantineDirectory.appendingPathComponent("library-\(UUID().uuidString).json")
                try atomicWrite(original, url)
                quarantine = url
            }
            guard readPrimary().identity == recovery.primary else { throw StoreError.staleRecovery }
            try atomicWrite(data, primaryURL)
            pruneBackups()
            return quarantine
        }
    }

    private struct Snapshot: Sendable {
        let revision: UInt64
        let library: Library
    }

    fileprivate enum PrimaryIdentity: Equatable, Sendable {
        case absent
        case unreadable
        case bytes(Data)
    }

    private enum Primary {
        case absent
        case unreadable
        case valid(Snapshot, Data)
        case damaged(Recovery.Reason, Library?, Data)

        var original: Data? {
            switch self {
            case .absent, .unreadable: nil
            case .valid(_, let data), .damaged(_, _, let data): data
            }
        }

        var identity: PrimaryIdentity {
            switch self {
            case .absent: .absent
            case .unreadable: .unreadable
            case .valid(_, let data), .damaged(_, _, let data): .bytes(Data(SHA256.hash(data: data)))
            }
        }
    }

    private func readPrimary() -> Primary {
        let data: Data
        do {
            guard let bytes = try Self.readRegularFile(primaryURL) else { return .absent }
            data = bytes
        } catch {
            return .unreadable
        }

        do {
            let snapshot = try decode(data)
            return snapshot.library.hasDamagedRecords
                ? .damaged(.incompleteLibrary, snapshot.library, data)
                : .valid(snapshot, data)
        } catch StoreError.unsupportedVersion(let version) {
            return .damaged(.unsupportedVersion(version), nil, data)
        } catch {
            return .damaged(.damagedLibrary, salvage(data), data)
        }
    }

    private func recovery(for primary: Primary) -> Recovery {
        let reason: Recovery.Reason
        let salvage: Library?
        switch primary {
        case .absent: (reason, salvage) = (.missingPrimary, nil)
        case .unreadable: (reason, salvage) = (.unreadablePrimary, nil)
        case .damaged(let issue, let candidate, _): (reason, salvage) = (issue, candidate)
        case .valid: preconditionFailure("A readable primary does not need recovery.")
        }

        if case .unsupportedVersion = reason {
            return Recovery(reason: reason, candidate: nil, primaryURL: primaryURL.standardizedFileURL, primary: primary.identity, candidateRevision: nil)
        }
        let backup = newestValidBackup()
        let candidate = reason == .damagedLibrary
            ? backup?.library ?? salvage
            : preferIntactRecords(salvage, adding: backup?.library)
        return Recovery(reason: reason, candidate: candidate, primaryURL: primaryURL.standardizedFileURL, primary: primary.identity, candidateRevision: backup?.revision)
    }

    private func preferIntactRecords(_ primary: Library?, adding backup: Library?) -> Library? {
        guard let primary else { return backup }
        var result = Library()
        let projectIDs = Set(primary.projects.map(\.id))
        let groupIDs = Set(primary.sidebarGroups.map(\.id))
        let threadIDs = Set(primary.threads.map(\.id))
        result.projects = primary.projects + (backup?.projects ?? []).filter { !projectIDs.contains($0.id) }
        result.sidebarGroups = primary.sidebarGroups + (backup?.sidebarGroups ?? []).filter { !groupIDs.contains($0.id) }
        result.threads = primary.threads + (backup?.threads ?? []).filter { !threadIDs.contains($0.id) }
        return result
    }

    /// The collections stay at the top level so earlier readers can open a new library.
    /// Hash the canonical JSON separately from the revision metadata and use a string for UInt64.
    private func encode(_ library: Library, revision: UInt64) throws -> Data {
        guard !library.hasDamagedRecords else { throw StoreError.invalidLibrary }
        var object = try jsonObject(JSONEncoder.storage.encode(library))
        let payload = try canonicalJSON(object)
        object["schemaVersion"] = Self.schemaVersion
        object["revision"] = String(revision)
        object["checksum"] = digest(payload, revision: revision)
        let encoded = try canonicalJSON(object)
        guard encoded.count <= Self.maximumBytes else { throw StoreError.oversizedLibrary }
        return encoded
    }

    private func decode(_ data: Data) throws -> Snapshot {
        var object = try jsonObject(data)
        guard let rawVersion = object.removeValue(forKey: "schemaVersion") else {
            guard object["revision"] == nil, object["checksum"] == nil else {
                throw StoreError.invalidLibrary
            }
            return try Snapshot(revision: 0, library: JSONDecoder.storage.decode(Library.self, from: data))
        }
        guard let number = rawVersion as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let version = rawVersion as? Int else {
            throw StoreError.invalidLibrary
        }
        guard version == Self.schemaVersion else { throw StoreError.unsupportedVersion(version) }
        guard let rawRevision = object.removeValue(forKey: "revision") as? String,
              let revision = UInt64(rawRevision), revision > 0, String(revision) == rawRevision,
              let checksum = object.removeValue(forKey: "checksum") as? String else {
            throw StoreError.invalidRevision
        }
        let payload = try canonicalJSON(object)
        guard checksum == digest(payload, revision: revision) else { throw StoreError.invalidLibrary }
        return try Snapshot(revision: revision, library: JSONDecoder.storage.decode(Library.self, from: payload))
    }

    private func salvage(_ data: Data) -> Library? {
        guard let object = try? jsonObject(data) else { return nil }
        let collections = [
            "projects": object["projects"] as? [Any] ?? [],
            "threads": object["threads"] as? [Any] ?? [],
        ]
        guard let payload = try? canonicalJSON(collections),
              let library = try? JSONDecoder.storage.decode(Library.self, from: payload),
              !library.projects.isEmpty || !library.threads.isEmpty else { return nil }
        return library
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError.invalidLibrary
        }
        return object
    }

    private func canonicalJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func digest(_ data: Data, revision: UInt64) -> String {
        var hash = SHA256()
        hash.update(data: Data("\(Self.schemaVersion):\(revision):".utf8))
        hash.update(data: data)
        return Data(hash.finalize()).base64EncodedString()
    }

    private func backupEntries() throws -> [(revision: UInt64, url: URL)] {
        try directoryContents(backupDirectory).compactMap { url in
            let stem = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "json", stem.hasPrefix(Self.backupPrefix),
                  let revision = UInt64(stem.dropFirst(Self.backupPrefix.count)),
                  stem == Self.backupPrefix + String(revision) else { return nil }
            return (revision, url)
        }.sorted { $0.revision > $1.revision }
    }

    private func newestValidBackup() -> Snapshot? {
        for (revision, url) in (try? backupEntries()) ?? [] {
            guard let data = try? Self.readRegularFile(url), let snapshot = try? decode(data),
                  snapshot.revision == revision, !snapshot.library.hasDamagedRecords else { continue }
            return snapshot
        }
        return nil
    }

    private func nextRevision(after revision: UInt64) throws -> UInt64 {
        let highest = max(revision, try backupEntries().first?.revision ?? 0)
        guard highest < UInt64.max else { throw StoreError.invalidRevision }
        return highest + 1
    }

    private func retainBackup(_ data: Data, revision: UInt64) throws {
        try ensureDirectory(backupDirectory)
        let url = backupDirectory.appendingPathComponent(Self.backupPrefix + String(revision) + ".json")
        if let earlier = try Self.readRegularFile(url) {
            guard earlier == data else { throw StoreError.conflictingBackup }
        } else {
            try atomicWrite(data, url)
        }
    }

    private func pruneBackups() {
        guard let entries = try? backupEntries() else { return }
        for (_, url) in entries.dropFirst(backupLimit) {
            // Remove only store-owned regular files. Keep unrelated files in this directory.
            guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
                  info[.type] as? FileAttributeType == .typeRegular else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func hasRecoveryEvidence() -> Bool {
        do {
            if !(try backupEntries()).isEmpty { return true }
            for name in ["threads", "attachments"] {
                if try directoryContents(root.appendingPathComponent(name)).contains(where: {
                    !$0.lastPathComponent.hasPrefix(".")
                }) { return true }
            }
            return false
        } catch {
            return true
        }
    }

    private func directoryContents(_ url: URL) throws -> [URL] {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw StoreError.invalidStoragePath
            }
            return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func ensureDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw StoreError.invalidStoragePath
        }
    }

    static func readRegularFile(_ url: URL, maximumBytes: Int? = nil) throws -> Data? {
        let byteLimit = min(Self.maximumBytes, maximumBytes ?? Self.maximumBytes)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw Self.posixError(code)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw Self.posixError(errno) }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw StoreError.invalidStoragePath }
        guard metadata.st_size >= 0, metadata.st_size <= byteLimit else {
            throw StoreError.oversizedLibrary
        }
        var data = Data()
        while let chunk = try handle.read(upToCount: min(1024 * 1024, byteLimit - data.count + 1)), !chunk.isEmpty {
            guard chunk.count <= byteLimit - data.count else { throw StoreError.oversizedLibrary }
            data.append(chunk)
        }
        return data
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".library-\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw posixError(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(temporary.path, url.path) == 0 else { throw posixError(errno) }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
