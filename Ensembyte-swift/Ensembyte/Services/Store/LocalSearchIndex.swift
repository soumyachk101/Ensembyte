/**
 * [INPUT]: Receives bounded text from the authorized local search source and exact scope identifiers.
 * [OUTPUT]: Stores a rebuildable SQLite FTS5 index and returns matching identifiers.
 * [POS]: Serializes cache changes. The library and thread storage remain authoritative.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation
import SQLite3

actor LocalSearchIndex {
    struct Entry: Sendable {
        let id: String
        let text: String
    }

    struct Hit: Hashable, Sendable {
        let threadID: UUID
        let entryID: String
    }

    enum Failure: LocalizedError {
        case indexUnavailable
        case workloadTooLarge

        var errorDescription: String? {
            switch self {
            case .indexUnavailable: "The local search index is unavailable. Rebuild it to continue."
            case .workloadTooLarge: "The local search workload exceeds its supported size."
            }
        }
    }

    private let storageRoot: URL
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    static let pageSize = 20
    static let pageLimit = 5

    init(storageRoot: URL) {
        self.storageRoot = storageRoot
    }

    func replaceThread(_ threadID: UUID, entries: [Entry], sourceStamp: String? = nil) throws {
        guard entries.count <= 10_000 else { throw Failure.workloadTooLarge }
        if let sourceStamp, sourceStamp.utf8.count > 128 { throw Failure.workloadTooLarge }
        var remaining = 4 * 1024 * 1024
        for entry in entries {
            let count = entry.text.utf8.count
            guard !entry.id.isEmpty, entry.id.utf8.count <= 512, !entry.id.utf8.contains(0),
                  count <= 16_384, count <= remaining else { throw Failure.workloadTooLarge }
            remaining -= count
        }
        try withDatabase { database in
            try transaction(database) {
                try removeThreads([threadID], from: database)
                try statement(database, "INSERT INTO documents(thread_id, entry_id, ordinal, body) VALUES (?, ?, ?, ?)") { command in
                    for (ordinal, entry) in entries.enumerated() {
                        try Task.checkCancellation()
                        try bind(threadID.uuidString, to: command, slot: 1)
                        try bind(entry.id, to: command, slot: 2)
                        sqlite3_bind_int(command, 3, Int32(ordinal))
                        try bind(entry.text, to: command, slot: 4)
                        try done(command)
                        sqlite3_reset(command)
                    }
                }
                if let sourceStamp {
                    try statement(database, "INSERT INTO thread_sources(thread_id, stamp) VALUES (?, ?)") { command in
                        try bind(threadID.uuidString, to: command, slot: 1)
                        try bind(sourceStamp, to: command, slot: 2)
                        try done(command)
                    }
                }
            }
        }
    }

    func sourceStamps(retaining threadIDs: Set<UUID>) throws -> [UUID: String] {
        guard threadIDs.count <= 4_096 else { throw Failure.workloadTooLarge }
        return try withDatabase { database in
            var stamps: [UUID: String] = [:]
            var obsolete: Set<UUID> = []
            try transaction(database) {
                try statement(database, """
                    SELECT thread_id, stamp FROM thread_sources
                    UNION ALL
                    SELECT DISTINCT thread_id, NULL FROM documents
                    WHERE thread_id NOT IN (SELECT thread_id FROM thread_sources)
                    """) { command in
                    while true {
                        try Task.checkCancellation()
                        switch sqlite3_step(command) {
                        case SQLITE_DONE: return
                        case SQLITE_ROW:
                            guard let value = sqlite3_column_text(command, 0),
                                  let id = UUID(uuidString: String(cString: value)) else { throw Failure.indexUnavailable }
                            if !threadIDs.contains(id) {
                                obsolete.insert(id)
                            } else if let stamp = sqlite3_column_text(command, 1) {
                                stamps[id] = String(cString: stamp)
                            }
                        case SQLITE_INTERRUPT: throw CancellationError()
                        default: throw Failure.indexUnavailable
                        }
                    }
                }
                try removeThreads(obsolete, from: database)
            }
            return stamps
        }
    }

    func removeThreads(_ ids: Set<UUID>) throws {
        guard !ids.isEmpty else { return }
        try withDatabase { database in
            try transaction(database) { try removeThreads(ids, from: database) }
        }
    }

    func removeCachedThreads(_ ids: Set<UUID>) throws {
        let path = storageRoot.appending(path: "search-index/local.sqlite3").path
        var info = stat()
        if lstat(path, &info) != 0, errno == ENOENT { return }
        try removeThreads(ids)
    }

    func search(_ input: String, within threadIDs: Set<UUID>, page: Int = 0, includeLookahead: Bool = false) throws -> [Hit] {
        guard !threadIDs.isEmpty, (0..<Self.pageLimit).contains(page), let query = Self.literalQuery(input) else { return [] }
        guard threadIDs.count <= 4_096 else { throw Failure.workloadTooLarge }
        let limit = Self.pageSize + (includeLookahead && page < Self.pageLimit - 1 ? 1 : 0)
        let arguments = Array(repeating: "?", count: threadIDs.count).joined(separator: ", ")
        let sql = """
            SELECT d.thread_id, d.entry_id FROM searchable
            JOIN documents AS d ON d.rowid = searchable.rowid
            WHERE searchable MATCH ? AND d.thread_id IN (\(arguments))
            ORDER BY searchable.rank, d.thread_id, d.ordinal, d.entry_id
            LIMIT \(limit) OFFSET \(page * Self.pageSize)
            """
        return try withDatabase { database in
            guard threadIDs.count + 1 <= Int(sqlite3_limit(database, SQLITE_LIMIT_VARIABLE_NUMBER, -1)) else {
                throw Failure.workloadTooLarge
            }
            return try statement(database, sql) { command in
                try bind(query, to: command, slot: 1)
                for (index, id) in threadIDs.enumerated() {
                    try bind(id.uuidString, to: command, slot: Int32(index + 2))
                }
                var result: [Hit] = []
                while true {
                    try Task.checkCancellation()
                    switch sqlite3_step(command) {
                    case SQLITE_DONE: return result
                    case SQLITE_ROW:
                        guard let thread = sqlite3_column_text(command, 0), let text = sqlite3_column_text(command, 1),
                              let id = UUID(uuidString: String(cString: thread)) else { throw Failure.indexUnavailable }
                        result.append(Hit(threadID: id, entryID: String(cString: text)))
                    case SQLITE_INTERRUPT: throw CancellationError()
                    default: throw Failure.indexUnavailable
                    }
                }
            }
        }
    }

    func reset() throws {
        let directory = try ensureDirectory()
        for suffix in ["", "-journal", "-wal", "-shm"] {
            let path = directory.appending(path: "local.sqlite3" + suffix)
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
                guard (attributes[.type] as? FileAttributeType) == .typeRegular else { throw Failure.indexUnavailable }
                try FileManager.default.removeItem(at: path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
        }
    }

    private func ensureDirectory() throws -> URL {
        // SQLite's no-follow flag rejects even macOS system aliases such as /var.
        guard let path = realpath(storageRoot.path, nil) else { throw Failure.indexUnavailable }
        defer { free(path) }
        let directory = URL(filePath: String(cString: path))
            .appending(path: "search-index", directoryHint: .isDirectory)
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_mode & 0o777 == 0o700 else { throw Failure.indexUnavailable }
        return directory
    }

    private func withDatabase<Value>(_ body: (OpaquePointer) throws -> Value) throws -> Value {
        try Task.checkCancellation()
        let databaseURL = try ensureDirectory().appending(path: "local.sqlite3")
        var info = stat()
        if lstat(databaseURL.path, &info) == 0 {
            guard info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_mode & 0o777 == 0o600 else { throw Failure.indexUnavailable }
        } else if errno != ENOENT {
            throw Failure.indexUnavailable
        }
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        let opened = sqlite3_open_v2(databaseURL.path, &database, flags, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK, let database else { throw Failure.indexUnavailable }
        let descriptor = open(databaseURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.indexUnavailable }
        defer { Darwin.close(descriptor) }
        guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              fchmod(descriptor, 0o600) == 0 else { throw Failure.indexUnavailable }
        sqlite3_progress_handler(database, 2_000, { _ in
            withUnsafeCurrentTask { $0?.isCancelled == true ? 1 : 0 }
        }, nil)
        try execute(database, "PRAGMA page_size=4096; PRAGMA journal_mode=DELETE; PRAGMA secure_delete=ON; PRAGMA temp_store=MEMORY;")
        try statement(database, "PRAGMA page_size") { command in
            guard sqlite3_step(command) == SQLITE_ROW, sqlite3_column_int(command, 0) == 4_096 else {
                throw Failure.indexUnavailable
            }
        }
        try statement(database, "PRAGMA max_page_count=8192") { command in
            guard sqlite3_step(command) == SQLITE_ROW, sqlite3_column_int(command, 0) == 8_192 else {
                throw Failure.indexUnavailable
            }
        }
        try execute(database, """
            CREATE TABLE IF NOT EXISTS documents (
                thread_id TEXT NOT NULL, entry_id TEXT NOT NULL, ordinal INTEGER NOT NULL, body TEXT NOT NULL,
                UNIQUE(thread_id, entry_id)
            );
            CREATE TABLE IF NOT EXISTS thread_sources (
                thread_id TEXT PRIMARY KEY, stamp TEXT NOT NULL
            ) WITHOUT ROWID;
            CREATE VIRTUAL TABLE IF NOT EXISTS searchable USING fts5(
                body, content='documents', content_rowid='rowid', tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TRIGGER IF NOT EXISTS search_insert AFTER INSERT ON documents BEGIN
                INSERT INTO searchable(rowid, body) VALUES (new.rowid, new.body);
            END;
            CREATE TRIGGER IF NOT EXISTS search_delete AFTER DELETE ON documents BEGIN
                INSERT INTO searchable(searchable, rowid, body) VALUES ('delete', old.rowid, old.body);
            END;
            """)
        return try body(database)
    }

    private func removeThreads(_ ids: Set<UUID>, from database: OpaquePointer) throws {
        guard !ids.isEmpty else { return }
        for sql in ["DELETE FROM documents WHERE thread_id = ?", "DELETE FROM thread_sources WHERE thread_id = ?"] {
            try statement(database, sql) { command in
                for id in ids {
                    try Task.checkCancellation()
                    try bind(id.uuidString, to: command, slot: 1)
                    try done(command)
                    sqlite3_reset(command)
                }
            }
        }
    }

    private func transaction(_ database: OpaquePointer, _ change: () throws -> Void) throws {
        try execute(database, "BEGIN IMMEDIATE")
        do {
            try change()
            try Task.checkCancellation()
            try execute(database, "COMMIT")
        } catch {
            try? execute(database, "ROLLBACK")
            throw error
        }
    }

    private func execute(_ database: OpaquePointer, _ sql: String) throws {
        switch sqlite3_exec(database, sql, nil, nil, nil) {
        case SQLITE_OK: return
        case SQLITE_INTERRUPT: throw CancellationError()
        case SQLITE_FULL: throw Failure.workloadTooLarge
        default: throw Failure.indexUnavailable
        }
    }

    private func statement<Value>(_ database: OpaquePointer, _ sql: String,
                                  _ body: (OpaquePointer) throws -> Value) throws -> Value {
        var command: OpaquePointer?
        defer { sqlite3_finalize(command) }
        guard sqlite3_prepare_v2(database, sql, -1, &command, nil) == SQLITE_OK,
              let command else { throw Failure.indexUnavailable }
        return try body(command)
    }

    private func bind(_ value: String, to command: OpaquePointer, slot: Int32) throws {
        let byteCount = Int32(value.utf8.count)
        guard sqlite3_bind_text(command, slot, value, byteCount, Self.transient) == SQLITE_OK else {
            throw Failure.indexUnavailable
        }
    }

    private func done(_ command: OpaquePointer) throws {
        switch sqlite3_step(command) {
        case SQLITE_DONE: return
        case SQLITE_FULL: throw Failure.workloadTooLarge
        case SQLITE_INTERRUPT: throw CancellationError()
        default: throw Failure.indexUnavailable
        }
    }

    private static func literalQuery(_ input: String) -> String? {
        let characterSet = CharacterSet.alphanumerics.union(.nonBaseCharacters)
        let bounded = String(String.UnicodeScalarView(input.unicodeScalars.prefix(256)))
            .precomposedStringWithCanonicalMapping
        let terms = bounded.unicodeScalars.split { !characterSet.contains($0) }
        guard !terms.isEmpty else { return nil }
        return terms.prefix(12).map { "\"" + String(String.UnicodeScalarView($0)) + "\"" }.joined(separator: " AND ")
    }
}
