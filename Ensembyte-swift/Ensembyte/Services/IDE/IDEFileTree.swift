/**
 * [INPUT]: Uses Core workspace authorization for directory listing and bounded text reads.
 * [OUTPUT]: Supplies file nodes and UTF-8 previews for the selected workspace.
 * [POS]: The IDE tree and preview I/O boundary.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// One entry of the IDE pane's file tree: a file or directory as it sits in a
/// working directory, addressed by its absolute path.
struct IDEFileNode: Identifiable, Sendable {
    /// The file system path; it is also the node's identity within its directory.
    let id: String
    let name: String
    /// The path relative to the tree root, "" for the root itself.
    let relativePath: String
    let isDirectory: Bool

    init(id: String, name: String, relativePath: String, isDirectory: Bool) {
        self.id = id
        self.name = name
        self.relativePath = relativePath
        self.isDirectory = isDirectory
    }
}

/// Read-only directory and text access for the IDE pane's file tree and code view.
enum IDEFileTree {
    /// Names the pane never lists: version control, build output, and dependency trees.
    private static let ignored: Set<String> = [".git", "node_modules", ".build", "build"]

    private static let entryCap = 500

    /// Whether `name` is on the skip list, so the caller can prune whole subtrees.
    static func isIgnored(_ name: String) -> Bool {
        ignored.contains(name)
    }

    /// The direct children of `directory`, directories first, then alphabetical
    /// case-insensitive, capped at `entryCap` entries. Nil when the directory
    /// cannot be listed.
    static func children(of directory: String, workspace: String) -> [IDEFileNode]? {
        guard let entries = try? WorkspaceFileAccess(root: workspace).entries(directory, limit: entryCap) else {
            return nil
        }
        return entries.compactMap { entry -> IDEFileNode? in
            let name = (entry.relativePath as NSString).lastPathComponent
            guard !isIgnored(name), !name.hasPrefix(".") else { return nil }
            let path = (workspace as NSString).appendingPathComponent(entry.relativePath)
            return IDEFileNode(id: path, name: name, relativePath: name, isDirectory: entry.isDirectory)
        }.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.compare(b.name, options: [.caseInsensitive]) == .orderedAscending
        }
    }

    /// The file at path as strict UTF-8 within the selected workspace.
    static func readText(at path: String, workspace: String, limit: Int = 512_000) -> String? {
        guard let data = try? WorkspaceFileAccess(root: workspace).read(path, maxBytes: limit) else {
            return nil
        }
        return IDEFileIO.decodeText(data)
    }
}
