/**
 * [INPUT]: Uses Core workspace authorization and descriptor-bound file reads and writes.
 * [OUTPUT]: Reads bounded UTF-8 editor text and supplies disk snapshots and revisions for saves.
 * [POS]: The IDE editor's file I/O boundary for the selected workspace.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import CryptoKit

enum IDEFileIO {
    private static let textLimit = 8 * 1_024 * 1_024

    struct OpenedFile {
        let text: String
        let snapshot: String
        let revision: WorkspaceFileAccess.Revision
    }

    static func readText(at path: String, workspace: String) -> String? {
        open(path, workspace: workspace)?.text
    }

    static func open(_ path: String, workspace: String) -> OpenedFile? {
        guard let read = try? WorkspaceFileAccess(root: workspace).readFile(path, maxBytes: textLimit),
              let text = decodeText(read.data) else { return nil }
        let hex = SHA256.hash(data: read.data).map { String(format: "%02x", $0) }.joined()
        return OpenedFile(
            text: text,
            snapshot: "\(hex)|\(read.modifiedAt.timeIntervalSince1970)",
            revision: read.revision
        )
    }

    static func decodeText(_ data: Data) -> String? {
        guard !data.prefix(8 * 1_024).contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(text: String, to path: String, workspace: String, expecting revision: WorkspaceFileAccess.Revision) throws {
        try WorkspaceFileAccess(root: workspace).write(
            path, data: Data(text.utf8), maxBytes: textLimit, expecting: revision
        )
    }
}
