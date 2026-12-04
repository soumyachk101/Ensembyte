/**
 * [INPUT]: Uses HydraGoalCheckpoint and the existing storage queue, file locks, and atomic writer.
 * [OUTPUT]: Discovers, loads, and claims versioned current goals for lead threads.
 * [POS]: Commits checkpoints before App dispatches external work and preserves unreadable journals.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

nonisolated struct HydraGoalStore: Sendable {
    enum Failure: Equatable, LocalizedError, Sendable {
        case damagedJournal
        case oversizedJournal
        case oversizedInventory
        case unsupportedVersion(Int)
        case invalidTransition

        var errorDescription: String? {
            switch self {
            case .damagedJournal: "The Hydra goal journal could not be decoded. The original was preserved."
            case .oversizedJournal: "The Hydra goal journal exceeds the supported size."
            case .oversizedInventory: "The Hydra goal inventory exceeds the supported size."
            case .unsupportedVersion(let version): "This Hydra goal journal requires schema version \(version)."
            case .invalidTransition: "The Hydra goal transition has an invalid identity or revision."
            }
        }
    }

    private struct Version: Decodable {
        let version: Int
    }

    private struct Journal: Codable {
        let version: Int
        let checkpoint: HydraGoalCheckpoint
    }

    private static let version = 1
    private static let byteLimit = 16 * 1024 * 1024
    private static let inventoryLimit = 4_096

    private let root: URL
    private let diskWriter: DiskWriter
    private let atomicWrite: LibraryStore.AtomicWrite

    init(root: URL = Storage.root, diskWriter: DiskWriter = .shared,
         atomicWrite: @escaping LibraryStore.AtomicWrite = LibraryStore.writeAtomically) {
        self.root = root
        self.diskWriter = diskWriter
        self.atomicWrite = atomicWrite
    }

    private var directory: URL {
        root.appendingPathComponent("hydra-goals", isDirectory: true)
    }

    func journalURL(leadThreadID: UUID) -> URL {
        directory.appendingPathComponent(leadThreadID.uuidString + ".json")
    }

    func load(leadThreadID: UUID) async throws -> HydraGoalCheckpoint? {
        try await onDisk(leadThreadID) { try readCheckpoint(leadThreadID) }
    }

    func leadThreadIDs() async throws -> [UUID] {
        try await diskWriter.read {
            Result {
                do {
                    let metadata = try FileManager.default.attributesOfItem(atPath: directory.path)
                    guard metadata[.type] as? FileAttributeType == .typeDirectory else {
                        throw Failure.damagedJournal
                    }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                    return []
                }
                guard let entries = FileManager.default.enumerator(
                    at: directory, includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
                ) else { throw Failure.damagedJournal }
                var ids: [UUID] = []
                for (index, entry) in entries.enumerated() {
                    guard index < Self.inventoryLimit else { throw Failure.oversizedInventory }
                    guard let file = entry as? URL, file.pathExtension == "json",
                          let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                          file.lastPathComponent == journalURL(leadThreadID: id).lastPathComponent,
                          try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw Failure.damagedJournal
                    }
                    ids.append(id)
                }
                return ids.sorted { $0.uuidString < $1.uuidString }
            }
        }.get()
    }

    /// A stale expectation returns false. A new goal can replace a terminal goal
    /// only through an explicit write with that exact terminal checkpoint as its expectation.
    func compareAndWrite(_ checkpoint: HydraGoalCheckpoint, replacing expected: HydraGoalCheckpoint?) async throws -> Bool {
        let leadID = checkpoint.leadThreadID
        guard expected == nil || expected?.leadThreadID == leadID else { throw Failure.invalidTransition }
        let sameGoal = expected?.id == checkpoint.id
        if let expected, sameGoal {
            guard expected.revision < Int.max, checkpoint.revision == expected.revision + 1 else {
                throw Failure.invalidTransition
            }
        } else {
            guard checkpoint.revision == 0 else { throw Failure.invalidTransition }
        }

        return try await onDisk(leadID) {
            let current = try readCheckpoint(leadID)
            guard current == expected else { return false }
            if let current, !sameGoal, !current.isTerminal { return false }
            let data = try JSONEncoder().encode(Journal(version: Self.version, checkpoint: checkpoint))
            guard data.count <= Self.byteLimit else { throw Failure.oversizedJournal }
            try atomicWrite(data, journalURL(leadThreadID: leadID))
            return true
        }
    }

    private func readCheckpoint(_ leadID: UUID) throws -> HydraGoalCheckpoint? {
        let url = journalURL(leadThreadID: leadID)
        guard let bytes = try LibraryStore.readRegularFile(url) else { return nil }
        guard bytes.count <= Self.byteLimit else { throw Failure.oversizedJournal }
        // Default Date coding preserves timestamp precision for an exact checkpoint comparison.
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Version.self, from: bytes) else { throw Failure.damagedJournal }
        guard header.version == Self.version else { throw Failure.unsupportedVersion(header.version) }
        guard let journal = try? decoder.decode(Journal.self, from: bytes),
              journal.checkpoint.leadThreadID == leadID else { throw Failure.damagedJournal }
        return journal.checkpoint
    }

    private func onDisk<Value: Sendable>(_ leadID: UUID, operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        return try await diskWriter.read {
            Result {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                return try DiskWriter.withRecordLock(leadID, in: directory, operation)
            }
        }.get()
    }
}
