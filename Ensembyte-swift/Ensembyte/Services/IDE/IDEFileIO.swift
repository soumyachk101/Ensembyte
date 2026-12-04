/**
 * [INPUT]: Uses Core workspace authorization and descriptor-bound file reads and writes.
 * [OUTPUT]: Reads bounded UTF-8 and BOM-marked UTF-16, tracks disk revisions, and writes through workspace authorization.
 * [POS]: The IDE editor's file I/O boundary for the selected workspace.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import CryptoKit

enum IDEFileIO {
    private static let textLimit = 8 * 1_024 * 1_024

    enum WriteFailure: LocalizedError {
        case readOnly

        var errorDescription: String? { "This file is read-only. Use Save Copy to keep your edits." }
    }

    enum SaveResult: Sendable {
        case saved(OpenedFile?)
        case drifted(OpenedFile)
    }

    enum DiskObservation: Sendable {
        case opened(OpenedFile)
        case missing
        case unavailable
    }

    enum TextEncoding: Sendable {
        case utf8, utf8BOM, utf16LittleEndian, utf16BigEndian

        var bom: [UInt8] {
            switch self {
            case .utf8: []
            case .utf8BOM: [0xEF, 0xBB, 0xBF]
            case .utf16LittleEndian: [0xFF, 0xFE]
            case .utf16BigEndian: [0xFE, 0xFF]
            }
        }

        var foundationEncoding: String.Encoding {
            switch self {
            case .utf8, .utf8BOM: .utf8
            case .utf16LittleEndian: .utf16LittleEndian
            case .utf16BigEndian: .utf16BigEndian
            }
        }
    }

    struct OpenedFile: Sendable {
        let text: String
        let snapshot: String
        let revision: WorkspaceFileAccess.Revision
        let encoding: TextEncoding
    }

    static func readText(at path: String, workspace: String) -> String? {
        open(path, workspace: workspace)?.text
    }

    static func open(_ path: String, workspace: String) -> OpenedFile? {
        guard case .opened(let file) = readDisk(path, workspace: workspace) else { return nil }
        return file
    }

    private static func readDisk(_ path: String, workspace: String) -> DiskObservation {
        let read: WorkspaceFileAccess.ReadResult
        do {
            read = try WorkspaceFileAccess(root: workspace).readFile(path, maxBytes: textLimit)
        } catch WorkspaceFileAccess.Failure.missing {
            return .missing
        } catch {
            return .unavailable
        }
        let encoding = encoding(of: read.data)
        guard let text = decodeText(read.data, encoding: encoding) else { return .unavailable }
        let hex = SHA256.hash(data: read.data).map { String(format: "%02x", $0) }.joined()
        return .opened(OpenedFile(
            text: text,
            snapshot: "\(hex)|\(read.modifiedAt.timeIntervalSince1970)",
            revision: read.revision,
            encoding: encoding
        ))
    }

    @concurrent
    static func loadTextFile(_ path: String, workspace: String) async -> OpenedFile? {
        open(path, workspace: workspace)
    }

    @concurrent
    static func observeDisk(_ path: String, workspace: String) async -> DiskObservation {
        readDisk(path, workspace: workspace)
    }

    static func decodeText(_ data: Data) -> String? {
        decodeText(data, encoding: encoding(of: data))
    }

    private static func encoding(of data: Data) -> TextEncoding {
        if data.starts(with: TextEncoding.utf8BOM.bom) { return .utf8BOM }
        if data.starts(with: TextEncoding.utf16LittleEndian.bom) { return .utf16LittleEndian }
        if data.starts(with: TextEncoding.utf16BigEndian.bom) { return .utf16BigEndian }
        return .utf8
    }

    private static func decodeText(_ data: Data, encoding: TextEncoding) -> String? {
        guard let text = String(data: data.dropFirst(encoding.bom.count), encoding: encoding.foundationEncoding),
              !text.unicodeScalars.prefix(8 * 1_024).contains(where: { $0.value == 0 }) else { return nil }
        return text
    }

    private static func encodedText(_ text: String, encoding: TextEncoding) throws -> Data {
        guard text.utf8.count <= textLimit,
              let bytes = text.data(using: encoding.foundationEncoding),
              bytes.count <= textLimit - encoding.bom.count else { throw WorkspaceFileAccess.Failure.tooLarge }
        return Data(encoding.bom) + bytes
    }

    static func write(
        text: String, to path: String, workspace: String, expecting revision: WorkspaceFileAccess.Revision,
        encoding: TextEncoding = .utf8
    ) throws {
        guard !revision.isReadOnly else { throw WriteFailure.readOnly }
        try WorkspaceFileAccess(root: workspace).write(
            path, data: encodedText(text, encoding: encoding), maxBytes: textLimit, expecting: revision
        )
    }

    @concurrent
    static func save(text: String, to path: String, workspace: String, matching snapshot: String?) async throws -> SaveResult {
        guard let current = open(path, workspace: workspace) else {
            _ = try WorkspaceFileAccess(root: workspace).authorize(path, operation: .read)
            throw WorkspaceFileAccess.Failure.unavailable
        }
        guard current.snapshot == snapshot else { return .drifted(current) }
        try write(text: text, to: path, workspace: workspace, expecting: current.revision, encoding: current.encoding)
        return .saved(open(path, workspace: workspace))
    }

    @concurrent
    static func saveCopy(text: String, to path: String, workspace: String, recovering source: String? = nil) async throws {
        if let source {
            do {
                _ = try WorkspaceFileAccess(root: workspace).authorize(source, operation: .read)
            } catch WorkspaceFileAccess.Failure.missing {
                // A renamed or deleted source can still have a saved draft.
            }
        }
        try writeNew(text: text, to: path, workspace: workspace)
    }

    static func writeNew(text: String, to path: String, workspace: String) throws {
        guard text.utf8.count <= textLimit else { throw WorkspaceFileAccess.Failure.tooLarge }
        try WorkspaceFileAccess(root: workspace).write(
            path, data: Data(text.utf8), maxBytes: textLimit, createParents: false, replaceExisting: false
        )
    }

    /// Call only after the user has approved overwriting the reviewed revision.
    static func overwritePreservingOriginal(
        text: String, to path: String, workspace: String, expecting revision: WorkspaceFileAccess.Revision,
        backupAt backupPath: String
    ) throws {
        guard text.utf8.count <= textLimit else { throw WorkspaceFileAccess.Failure.tooLarge }
        let access = WorkspaceFileAccess(root: workspace)
        let original = try access.readForEdit(path, maxBytes: textLimit)
        guard original.revision == revision else { throw WorkspaceFileAccess.Failure.changed }
        guard !revision.isReadOnly else { throw WriteFailure.readOnly }
        let data = try encodedText(text, encoding: encoding(of: original.data))

        try access.write(backupPath, data: original.data, maxBytes: textLimit, replaceExisting: false)
        try access.write(path, data: data, maxBytes: textLimit, expecting: revision)
    }
    struct ConflictReview: Identifiable, Sendable {
        let id = UUID()
        let path: String
        let workspace: String
        let base: String
        let draft: String
        let revision: WorkspaceFileAccess.Revision
        let backupPath: String
        let editorDiff: String
        let diskDiff: String
        let canOverwrite: Bool
        let isReadOnly: Bool
    }

    @concurrent
    static func reviewConflict(at path: String, workspace: String, base: String, draft: String) async throws -> ConflictReview {
        guard let disk = open(path, workspace: workspace) else {
            throw WorkspaceFileAccess.Failure.unavailable
        }
        let diskDiff = conflictDiff(base: base, changed: disk.text)
        let editorDiff = conflictDiff(base: base, changed: draft)
        let stamp = UUID().uuidString
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        let backupPath = parent.appending(path: ".ensembyte-backup-\(stamp).txt").path
        return ConflictReview(path: path, workspace: workspace, base: base, draft: draft,
                              revision: disk.revision, backupPath: backupPath,
                              editorDiff: editorDiff ?? "The editor diff exceeds the preview limit.",
                              diskDiff: diskDiff ?? "The disk diff exceeds the preview limit.",
                              canOverwrite: !disk.revision.isReadOnly && editorDiff != nil && diskDiff != nil,
                              isReadOnly: disk.revision.isReadOnly)
    }

    private static func conflictDiff(base: String, changed: String) -> String? {
        guard base.utf8.count + changed.utf8.count <= SimpleDiff.diffLimit,
              base.utf8.lazy.filter({ $0 == 10 }).prefix(2_000).count < 2_000,
              changed.utf8.lazy.filter({ $0 == 10 }).prefix(2_000).count < 2_000 else {
            return nil
        }
        return SimpleDiff.unified(old: base, new: changed).diff ?? "No changes."
    }

    @concurrent
    static func loadReviewedVersion(_ review: ConflictReview) async throws -> OpenedFile {
        guard let disk = open(review.path, workspace: review.workspace), disk.revision == review.revision else {
            throw WorkspaceFileAccess.Failure.changed
        }
        return disk
    }

    @concurrent
    static func applyReviewedOverwrite(_ review: ConflictReview) async throws -> OpenedFile? {
        guard review.canOverwrite else { throw WorkspaceFileAccess.Failure.tooLarge }
        try overwritePreservingOriginal(
            text: review.draft, to: review.path, workspace: review.workspace,
            expecting: review.revision, backupAt: review.backupPath
        )
        return open(review.path, workspace: review.workspace)
    }

}
