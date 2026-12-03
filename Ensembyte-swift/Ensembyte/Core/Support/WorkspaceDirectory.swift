/**
 * [INPUT]: Uses Darwin directory descriptors and bounded Foundation data buffers.
 * [OUTPUT]: Provides a no-follow filesystem walk, bounded reads, and atomic staged writes.
 * [POS]: Implements the filesystem operations selected by WorkspaceFileAccess.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation

struct WorkspaceDirectory: Sendable {
    let path: String
    private let identity: Identity

    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    init(selectedRoot: String) throws {
        guard let resolved = selectedRoot.withCString({ realpath($0, nil) }) else {
            throw Self.failure()
        }
        defer { free(resolved) }
        path = String(cString: resolved)
        let descriptor = try Self.openRoot(path)
        defer { close(descriptor) }
        identity = Identity(try Self.metadata(descriptor))
    }

    /// Bind each operation to the selected root's identity and every opened ancestor.
    func withDirectory<Result>(
        _ components: ArraySlice<String>, create: Bool = false, _ body: (Int32) throws -> Result
    ) throws -> Result {
        var descriptor = try Self.openRoot(path)
        defer { close(descriptor) }
        guard Identity(try Self.metadata(descriptor)) == identity else { throw WorkspaceFileAccess.Failure.changed }
        for name in components {
            try Task.checkCancellation()
            let next = try Self.openDirectory(name, in: descriptor, create: create)
            close(descriptor)
            descriptor = next
        }
        return try body(descriptor)
    }

    private static func openRoot(_ path: String) throws -> Int32 {
        let descriptor = path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) }
        guard descriptor >= 0 else { throw failure() }
        return descriptor
    }

    static func openDirectory(_ name: String, in parent: Int32, create: Bool = false) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        return try name.withCString { name in
            var descriptor = openat(parent, name, flags)
            if create, descriptor < 0, errno == ENOENT {
                if mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw failure() }
                descriptor = openat(parent, name, flags)
            }
            guard descriptor >= 0 else { throw failure() }
            return descriptor
        }
    }

    static func metadata(_ descriptor: Int32) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure() }
        return info
    }

    static func metadata(_ name: String, in directory: Int32) throws -> stat? {
        var info = stat()
        let result = name.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }
        if result == 0 { return info }
        if errno == ENOENT { return nil }
        throw failure()
    }

    static func isDirectory(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    static func isRegular(_ info: stat) -> Bool {
        (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) && info.st_nlink == 1
    }

    static func readFile(_ name: String, in directory: Int32, maxBytes: Int) throws -> WorkspaceFileAccess.ReadResult {
        try Task.checkCancellation()
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        let descriptor = name.withCString { openat(directory, $0, flags) }
        guard descriptor >= 0 else { throw failure() }
        defer { close(descriptor) }
        let before = try metadata(descriptor)
        guard isRegular(before) else { throw WorkspaceFileAccess.Failure.restricted }
        guard before.st_size <= off_t(maxBytes) else { throw WorkspaceFileAccess.Failure.tooLarge }
        let revision = WorkspaceFileAccess.Revision(before)
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: min(64 * 1_024, maxBytes + 1))
        while data.count <= maxBytes {
            try Task.checkCancellation()
            let count = min(buffer.count, maxBytes + 1 - data.count)
            let amount = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, count) }
            if amount < 0, errno == EINTR { continue }
            guard amount >= 0 else { throw failure() }
            if amount == 0 { break }
            data.append(contentsOf: buffer.prefix(amount))
        }
        guard data.count <= maxBytes else { throw WorkspaceFileAccess.Failure.tooLarge }
        guard WorkspaceFileAccess.Revision(try metadata(descriptor)) == revision,
              try metadata(name, in: directory).map(WorkspaceFileAccess.Revision.init) == revision else {
            throw WorkspaceFileAccess.Failure.changed
        }
        return WorkspaceFileAccess.ReadResult(data: data, modifiedAt: revision.modifiedAt, revision: revision)
    }

    func writeFile(
        _ name: String, parent: ArraySlice<String>, data: Data, createParents: Bool,
        expecting expected: WorkspaceFileAccess.Revision?, replaceExisting: Bool
    ) throws {
        try withDirectory(parent, create: createParents) { directory in
            let before = try Self.metadata(name, in: directory)
            if let before, !Self.isRegular(before) { throw WorkspaceFileAccess.Failure.restricted }
            let original = before.map(WorkspaceFileAccess.Revision.init)
            if original != nil, !replaceExisting { throw WorkspaceFileAccess.Failure.changed }
            if let expected, original != expected { throw WorkspaceFileAccess.Failure.changed }

            let stage = ".ensembyte-write-\(UUID().uuidString)"
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
            let descriptor = stage.withCString { openat(directory, $0, flags, 0o600) }
            guard descriptor >= 0 else { throw Self.failure() }
            defer { close(descriptor) }
            let stagedIdentity = Identity(try Self.metadata(descriptor))
            var published = false
            defer {
                if !published,
                   let staged = try? Self.metadata(stage, in: directory), Identity(staged) == stagedIdentity {
                    _ = stage.withCString { unlinkat(directory, $0, 0) }
                }
            }
            try Self.writeData(data, to: descriptor)
            if let before, fchmod(descriptor, before.st_mode & 0o777) != 0 { throw Self.failure() }
            guard fsync(descriptor) == 0 else { throw Self.failure() }
            try Task.checkCancellation()

            // A renamed ancestor cannot redirect the publish to the path's new occupant.
            try withDirectory(parent) { current in
                guard Identity(try Self.metadata(current)) == Identity(try Self.metadata(directory)),
                      try Self.metadata(name, in: current).map(WorkspaceFileAccess.Revision.init) == original else {
                    throw WorkspaceFileAccess.Failure.changed
                }
                guard let staged = try Self.metadata(stage, in: directory), Identity(staged) == stagedIdentity else {
                    throw WorkspaceFileAccess.Failure.changed
                }
                let exchange = original == nil ? UInt32(RENAME_EXCL) : UInt32(RENAME_SWAP)
                let result = stage.withCString { source in
                    name.withCString { destination in
                        renameatx_np(directory, source, current, destination, exchange)
                    }
                }
                guard result == 0 else { throw Self.failure() }
                published = true
                if let original {
                    // A swap keeps the displaced file recoverable while its identity is checked.
                    let displaced = try Self.metadata(stage, in: directory).map(WorkspaceFileAccess.Revision.init)
                    if let displaced, original.matchesDisplacedFile(displaced) {
                        _ = stage.withCString { unlinkat(directory, $0, 0) }
                        return
                    }
                    guard let currentFile = try Self.metadata(name, in: current),
                          Identity(currentFile) == stagedIdentity else { throw WorkspaceFileAccess.Failure.changed }
                    let rollback = stage.withCString { source in
                        name.withCString { destination in
                            renameatx_np(directory, source, current, destination, UInt32(RENAME_SWAP))
                        }
                    }
                    if rollback == 0 { published = false }
                    throw WorkspaceFileAccess.Failure.changed
                }
            }
        }
    }

    private static func writeData(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let start = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let amount = Darwin.write(descriptor, start.advanced(by: offset), bytes.count - offset)
                if amount < 0, errno == EINTR { continue }
                guard amount > 0 else { throw failure() }
                offset += amount
            }
        }
    }

    /// Read directory names from an open descriptor. The visitor limits both returned and inspected entries.
    static func visit(_ directory: Int32, _ body: (String) throws -> Bool) throws {
        let duplicate = fcntl(directory, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw failure() }
        guard let stream = fdopendir(duplicate) else {
            let error = failure()
            close(duplicate)
            throw error
        }
        defer { closedir(stream) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw failure() }
                return
            }
            let capacity = Int(entry.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name, name != ".", name != ".." else { continue }
            if try !body(name) { return }
        }
    }

    private static func failure() -> WorkspaceFileAccess.Failure {
        switch errno {
        case ENOENT: .missing
        case ELOOP, EACCES, EPERM, ENOTDIR, EISDIR: .restricted
        case EEXIST: .changed
        default: .unavailable
        }
    }
}
