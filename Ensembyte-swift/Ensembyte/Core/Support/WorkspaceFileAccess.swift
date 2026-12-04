/**
 * [INPUT]: Uses WorkspaceDirectory for anchored filesystem operations and OSLog for redacted denials.
 * [OUTPUT]: Provides workspace authorization, scoped external grants, and bounded file operations.
 * [POS]: Shared by native file tools and IDE file services.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation
import OSLog

struct WorkspaceFileAccess: Sendable {
    enum Operation: String, Sendable {
        case read
        case write
        case list
    }

    enum Failure: String, LocalizedError, Sendable {
        case invalidPath
        case outsideWorkspace
        case restricted
        case missing
        case changed
        case tooLarge
        case unavailable

        var errorDescription: String? {
            switch self {
            case .invalidPath: "Select a valid workspace path."
            case .outsideWorkspace: "That path is outside the authorized workspace."
            case .restricted: "That file or folder is restricted."
            case .missing: "The file or folder no longer exists."
            case .changed: "The file or folder changed during the operation. Try again."
            case .tooLarge: "The file or directory exceeds the allowed size."
            case .unavailable: "The workspace file operation failed."
            }
        }
    }

    struct Revision: Equatable, Sendable {
        private let identity: WorkspaceDirectory.Identity
        private let size: off_t
        let isReadOnly: Bool
        private let modifiedSeconds: Int
        private let modifiedNanoseconds: Int
        private let changedSeconds: Int
        private let changedNanoseconds: Int

        init(_ info: stat) {
            identity = WorkspaceDirectory.Identity(info)
            size = info.st_size
            isReadOnly = info.st_mode & 0o222 == 0
            modifiedSeconds = Int(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int(info.st_mtimespec.tv_nsec)
            changedSeconds = Int(info.st_ctimespec.tv_sec)
            changedNanoseconds = Int(info.st_ctimespec.tv_nsec)
        }

        func matchesDisplacedFile(_ other: Revision) -> Bool {
            identity == other.identity && size == other.size
                && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
        }

        var modifiedAt: Date {
            Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) / 1_000_000_000)
        }
    }

    struct ReadResult: Sendable {
        let data: Data
        let modifiedAt: Date
        let revision: Revision
    }

    struct Entry: Sendable {
        let relativePath: String
        let isDirectory: Bool
    }

    /// The caller must ask for confirmation before passing this exact-path grant to an operation.
    struct Grant: Sendable {
        fileprivate let workspace: String
        fileprivate let components: [String]
        fileprivate let operation: Operation
        fileprivate let revision: Revision
    }

    private struct Location {
        let directory: WorkspaceDirectory
        let components: [String]
        let grant: Grant?

        var name: String? { components.last }
        var parents: ArraySlice<String> { components.dropLast() }
        var url: URL {
            components.reduce(URL(fileURLWithPath: directory.path)) { $0.appendingPathComponent($1) }
        }
    }

    private static let log = Logger(subsystem: "org.ensembyte.desktop", category: "workspace-files")
    private static let maximumBytes = 16 * 1_024 * 1_024
    private static let maximumEntries = 500
    private static let maximumInspection = 10_000
    private static let maximumDepth = 32
    private static let sensitiveNames: Set<String> = [
        ".git", ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".netrc", ".npmrc", ".pypirc",
        ".git-credentials", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa", "keychains",
    ]
    private static let sensitiveExtensions: Set<String> = ["pem", "key", "p12", "pfx", "keychain", "keychain-db"]

    private let rootComponents: [String]
    private let anchor: WorkspaceDirectory?

    init(root: String) {
        guard root.hasPrefix("/"), !root.contains("\0"), root.utf8.count <= Int(PATH_MAX) else {
            rootComponents = []
            anchor = nil
            return
        }
        let selected = URL(fileURLWithPath: root).standardizedFileURL.path
        rootComponents = selected.split(separator: "/").map(String.init)
        let selectedAnchor = try? WorkspaceDirectory(selectedRoot: selected)
        if let selectedAnchor,
           !selectedAnchor.path.split(separator: "/").contains(where: { Self.isSensitive(String($0)) }) {
            anchor = selectedAnchor
        } else {
            anchor = nil
        }
    }

    /// Checks a path for presentation without returning a filesystem handle. I/O rechecks authorization.
    func authorize(_ path: String, operation: Operation) throws -> URL {
        try Self.audited(operation) {
            let location = try resolve(path, operation: operation, grant: nil)
            try validate(location, operation: operation, allowsMissing: operation == .write)
            return location.url
        }
    }

    /// Prepares an approval for exactly one existing file or folder. A changed target invalidates it.
    func prepareExternalGrant(_ path: String, operation: Operation) throws -> Grant {
        try Self.audited(operation) {
            guard let anchor else { throw Failure.unavailable }
            let path = try Self.parse(path)
            guard path.isAbsolute, !path.components.isEmpty, !isInsideRoot(path.components, anchor: anchor) else {
                throw Failure.invalidPath
            }
            guard !path.components.contains(where: Self.isSensitive) else { throw Failure.restricted }
            let outside = try WorkspaceDirectory(selectedRoot: "/")
            let location = Location(directory: outside, components: path.components, grant: nil)
            let revision = try validate(location, operation: operation, allowsMissing: false)
            return Grant(workspace: anchor.path, components: path.components, operation: operation, revision: revision)
        }
    }

    func read(_ path: String, maxBytes: Int, grant: Grant? = nil) throws -> Data {
        try readFile(path, maxBytes: maxBytes, grant: grant).data
    }

    func readFile(_ path: String, maxBytes: Int, grant: Grant? = nil) throws -> ReadResult {
        try readFile(path, maxBytes: maxBytes, operation: .read, grant: grant)
    }

    func readForEdit(_ path: String, maxBytes: Int, grant: Grant? = nil) throws -> ReadResult {
        try readFile(path, maxBytes: maxBytes, operation: .write, grant: grant)
    }

    private func readFile(_ path: String, maxBytes: Int, operation: Operation, grant: Grant?) throws -> ReadResult {
        try Self.audited(operation) {
            guard (0...Self.maximumBytes).contains(maxBytes) else { throw Failure.tooLarge }
            let location = try resolve(path, operation: operation, grant: grant)
            guard let name = location.name else { throw Failure.restricted }
            let result = try location.directory.withDirectory(location.parents) { directory in
                try WorkspaceDirectory.readFile(name, in: directory, maxBytes: maxBytes)
            }
            if let grant, grant.revision != result.revision { throw Failure.changed }
            guard try validate(location, operation: operation, allowsMissing: false) == result.revision else { throw Failure.changed }
            return result
        }
    }

    func write(
        _ path: String, data: Data, maxBytes: Int, createParents: Bool = false,
        expecting: Revision? = nil, grant: Grant? = nil, replaceExisting: Bool = true
    ) throws {
        try Self.audited(.write) {
            guard (0...Self.maximumBytes).contains(maxBytes), data.count <= maxBytes else { throw Failure.tooLarge }
            let location = try resolve(path, operation: .write, grant: grant)
            guard let name = location.name else { throw Failure.restricted }
            if let grant, let expecting, grant.revision != expecting { throw Failure.changed }
            try location.directory.writeFile(name, parent: location.parents, data: data,
                                             createParents: createParents && grant == nil,
                                             expecting: grant?.revision ?? expecting, replaceExisting: replaceExisting)
        }
    }

    func entries(
        _ path: String, recursive: Bool = false, limit: Int = 500,
        skipping: Set<String> = [], includeHidden: Bool = true, includeDirectories: Bool = true, grant: Grant? = nil
    ) throws -> [Entry] {
        try Self.audited(.list) {
            guard (1...Self.maximumEntries).contains(limit) else { throw Failure.tooLarge }
            if grant != nil, recursive { throw Failure.restricted }
            let location = try resolve(path, operation: .list, grant: grant)
            return try location.directory.withDirectory(location.components[...]) { descriptor in
                let revision = Revision(try WorkspaceDirectory.metadata(descriptor))
                if let grant, grant.revision != revision { throw Failure.changed }
                let prefix = grant == nil ? location.components : []
                var listing = Listing(limit: limit, recursive: recursive, skipping: skipping,
                                      includeHidden: includeHidden, includeDirectories: includeDirectories)
                try listing.visit(descriptor, prefix: prefix, depth: 0)
                guard try validate(location, operation: .list, allowsMissing: false) == revision else { throw Failure.changed }
                return listing.entries
            }
        }
    }

    private func resolve(_ raw: String, operation: Operation, grant: Grant?) throws -> Location {
        guard let anchor else { throw Failure.unavailable }
        let path = try Self.parse(raw)
        if path.isAbsolute, !isInsideRoot(path.components, anchor: anchor) {
            guard let grant, grant.workspace == anchor.path, grant.components == path.components,
                  grant.operation == operation else { throw Failure.outsideWorkspace }
            try anchor.withDirectory([]) { _ in }
            let outside = try WorkspaceDirectory(selectedRoot: "/")
            return Location(directory: outside, components: path.components, grant: grant)
        }
        guard grant == nil else { throw Failure.restricted }
        let canonical = anchor.path.split(separator: "/").map(String.init)
        let relative = path.isAbsolute
            ? Array(path.components.dropFirst(path.components.starts(with: rootComponents) ? rootComponents.count : canonical.count))
            : path.components
        guard !relative.contains(where: Self.isSensitive) else { throw Failure.restricted }
        return Location(directory: anchor, components: relative, grant: nil)
    }

    private func isInsideRoot(_ components: [String], anchor: WorkspaceDirectory) -> Bool {
        let canonical = anchor.path.split(separator: "/").map(String.init)
        return components.starts(with: canonical) || components.starts(with: rootComponents)
    }

    private static func parse(_ raw: String) throws -> (isAbsolute: Bool, components: [String]) {
        let path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.contains("\0"), !path.hasPrefix("~"), path.utf8.count <= Int(PATH_MAX) else { throw Failure.invalidPath }
        let components = path.split(separator: "/").filter { $0 != "." }.map(String.init)
        guard components.count <= 256, !components.contains(".."),
              components.allSatisfy({ $0.utf8.count <= Int(NAME_MAX) }) else { throw Failure.invalidPath }
        return (path.hasPrefix("/"), components)
    }

    private static func isSensitive(_ name: String) -> Bool {
        let normalized = name.lowercased()
        return sensitiveNames.contains(normalized) || normalized == ".env" || normalized.hasPrefix(".env.")
            || normalized.hasPrefix(".ensembyte-write-")
            || sensitiveExtensions.contains((normalized as NSString).pathExtension)
    }

    private func validate(_ location: Location, operation: Operation, allowsMissing: Bool) throws -> Revision {
        if operation == .list {
            return try location.directory.withDirectory(location.components[...]) { Revision(try WorkspaceDirectory.metadata($0)) }
        }
        guard let name = location.name else { throw Failure.invalidPath }
        do {
            return try location.directory.withDirectory(location.parents) { directory in
                guard let info = try WorkspaceDirectory.metadata(name, in: directory) else { throw Failure.missing }
                guard WorkspaceDirectory.isRegular(info) else { throw Failure.restricted }
                return Revision(info)
            }
        } catch Failure.missing where allowsMissing {
            // A prospective write may have missing parents. The actual write reopens the full path.
            return try location.directory.withDirectory([]) { Revision(try WorkspaceDirectory.metadata($0)) }
        }
    }

    private static func audited<Result>(_ operation: Operation, _ body: () throws -> Result) throws -> Result {
        do {
            return try body()
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch let failure as Failure {
            // Operation and outcome are enough for local diagnostics. Paths never enter this log.
            log.notice("Workspace \(operation.rawValue, privacy: .public) refused (\(failure.rawValue, privacy: .public)).")
            throw failure
        } catch {
            log.notice("Workspace \(operation.rawValue, privacy: .public) failed.")
            throw Failure.unavailable
        }
    }

    private struct Listing {
        let limit: Int
        let recursive: Bool
        let skipping: Set<String>
        let includeHidden: Bool
        let includeDirectories: Bool
        var entries: [Entry] = []
        var inspected = 0

        mutating func visit(_ directory: Int32, prefix: [String], depth: Int) throws {
            try WorkspaceDirectory.visit(directory) { name in
                guard entries.count < limit else { return false }
                inspected += 1
                guard inspected <= WorkspaceFileAccess.maximumInspection else { throw Failure.tooLarge }
                guard !WorkspaceFileAccess.isSensitive(name), !skipping.contains(name), includeHidden || !name.hasPrefix("."),
                      let info = try WorkspaceDirectory.metadata(name, in: directory) else { return true }
                let path = prefix + [name]
                if WorkspaceDirectory.isDirectory(info) {
                    if includeDirectories { entries.append(Entry(relativePath: path.joined(separator: "/"), isDirectory: true)) }
                    if recursive, entries.count < limit {
                        guard depth < WorkspaceFileAccess.maximumDepth else { throw Failure.tooLarge }
                        let child = try WorkspaceDirectory.openDirectory(name, in: directory)
                        defer { close(child) }
                        guard WorkspaceDirectory.Identity(try WorkspaceDirectory.metadata(child)) == WorkspaceDirectory.Identity(info) else {
                            throw Failure.changed
                        }
                        try visit(child, prefix: path, depth: depth + 1)
                    }
                } else if WorkspaceDirectory.isRegular(info) {
                    entries.append(Entry(relativePath: path.joined(separator: "/"), isDirectory: false))
                }
                return entries.count < limit
            }
        }
    }
}
