/**
 * [INPUT]: Accepts one Debug test-host request and a marked temporary home.
 * [OUTPUT]: Emits a correlated receipt after committing or validating synthetic persistence.
 * [POS]: Runs in disposable child hosts before interactive services start.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Darwin
import Foundation

enum PersistenceRestartBenchmark {
    static let environmentKey = "ENSEMBYTE_PERSISTENCE_RESTART_BENCHMARK"

    enum Phase: String, Codable, Sendable {
        case prepare, reopen
    }

    struct Identity: Codable, Equatable, Sendable {
        var projectID = UUID()
        var threadID = UUID()
        var accountID = UUID()
        let messageCount: Int

        fileprivate var sessionID: String { "synthetic-session-\(threadID)" }
        fileprivate var principal: ProviderAccountPrincipal? {
            ProviderAccountPrincipal(provider: .codex, subject: "synthetic-account-\(accountID)")
        }

        fileprivate func turnID(at index: Int) -> UUID {
            // The last two bytes bind each expected turn to its thread and ordinal.
            var bytes = threadID.uuid
            bytes.14 ^= UInt8(index >> 8)
            bytes.15 ^= UInt8(truncatingIfNeeded: index)
            return UUID(uuid: bytes)
        }
    }

    struct Request: Codable, Sendable {
        var launchID = UUID()
        let phase: Phase
        let identity: Identity
    }

    struct Receipt: Codable, Sendable {
        let phase: Phase
        let launchID: UUID
        let identity: Identity
        let processID: Int32
        let readyUptime: TimeInterval

        func validatedElapsed(for request: Request, spawnedAt: TimeInterval, observedAt: TimeInterval) -> TimeInterval? {
            guard phase == request.phase, launchID == request.launchID, identity == request.identity,
                  processID > 0, spawnedAt.isFinite, observedAt.isFinite,
                  readyUptime > spawnedAt, readyUptime <= observedAt else { return nil }
            return readyUptime - spawnedAt
        }
    }

    private enum Failure: Error {
        case invalidRequest
        case unsafeHome
        case fixtureAlreadyExists
        case fixtureWriteFailed
        case invalidLibrary
        case invalidTranscript
    }

    static func run(_ encodedRequest: String) async -> Never {
        do {
            let request = try JSONDecoder().decode(Request.self, from: Data(encodedRequest.utf8))
            let identity = request.identity
            guard identity.messageCount == 1_000 || identity.messageCount == 10_000 else {
                throw Failure.invalidRequest
            }
            let (home, root) = try fixturePaths()
            switch request.phase {
            case .prepare:
                try prepare(identity, home: home, root: root)
            case .reopen:
                try reopen(identity, home: home, root: root)
            }
            let receipt = Receipt(phase: request.phase, launchID: request.launchID, identity: identity,
                                  processID: getpid(), readyUptime: ProcessInfo.processInfo.systemUptime)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(receipt))
            exit(EXIT_SUCCESS)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("Persistence benchmark child: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func fixturePaths() throws -> (home: URL, root: URL) {
        let environment = ProcessInfo.processInfo.environment
        let manager = FileManager.default
        guard EnsembyteApp.isUnitTestHost, !CaptureRun.isEnabled,
              let path = environment["HOME"], path.hasPrefix("/"), environment["CFFIXED_USER_HOME"] == path else {
            throw Failure.unsafeHome
        }
        let suppliedHome = URL(fileURLWithPath: path, isDirectory: true)
        let home = suppliedHome.resolvingSymlinksInPath()
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = buffer.withUnsafeMutableBufferPointer { confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) }
        let userTemporaryPath = size > 0 && size <= buffer.count ? buffer.withUnsafeBufferPointer {
            $0.baseAddress.flatMap { String(validatingCString: $0) }
        } : nil
        let temporaryPaths = [userTemporaryPath, "/private/tmp"].compactMap { $0 }.map {
            URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().path
        }
        var metadata = stat()
        guard UUID(uuidString: home.lastPathComponent) != nil,
              temporaryPaths.contains(home.deletingLastPathComponent().resolvingSymlinksInPath().path),
              home.path == URL(fileURLWithPath: manager.currentDirectoryPath, isDirectory: true).resolvingSymlinksInPath().path,
              lstat(suppliedHome.path, &metadata) == 0, metadata.st_mode & 0o777 == 0o700, metadata.st_uid == getuid(),
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              try LibraryStore.readRegularFile(home.appending(path: ".fixture-workspace")) == Data() else {
            throw Failure.unsafeHome
        }

        return (home, home.appending(path: "profile", directoryHint: .isDirectory))
    }

    // Reject symlinks even when their targets are directories.
    private static func isDirectory(_ url: URL) throws -> Bool {
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            if errno == ENOENT { return false }
            throw Failure.unsafeHome
        }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw Failure.unsafeHome }
        return true
    }

    private static func prepare(_ identity: Identity, home: URL, root: URL) throws {
        guard try !isDirectory(root) else { throw Failure.fixtureAlreadyExists }
        let projectPath = home.appending(path: "synthetic-project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: projectPath, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var project = Project(name: "Synthetic inventory", path: projectPath.path)
        project.id = identity.projectID
        var thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        thread.id = identity.threadID
        thread.title = "Committed inventory"
        thread.providerAccountID = identity.accountID
        thread.providerAccountPrincipal = identity.principal
        thread.providerSessionID = identity.sessionID
        thread.lastStatus = .completed
        var library = Library()
        library.projects = [project]
        library.threads = [thread]
        try LibraryStore(root: root).save(library)

        var head = ThreadDocument(threadID: thread.id)
        var references: [ThreadTurnReference] = []
        var turns: [UUID: StoredTurn] = [:]
        for index in 0..<identity.messageCount / 2 {
            let id = identity.turnID(at: index)
            let (turn, prompt, reply) = contents(index: index, turnID: id)
            references.append(ThreadTurnReference(id: id, revision: 1))
            turns[id] = StoredTurn(turn: turn, items: [prompt, reply],
                                   itemPositions: [prompt.id: Double(index * 2), reply.id: Double(index * 2 + 1)])
        }
        head.turnIndex = references
        let writer = DiskWriter(threadsDirectory: root.appending(path: "threads"))
        guard writer.writeThreadSynchronously(ThreadSave(head: head, dirtyTurns: turns)) else {
            throw Failure.fixtureWriteFailed
        }
    }

    private static func reopen(_ identity: Identity, home: URL, root: URL) throws {
        guard try isDirectory(root), case .loaded(let library) = LibraryStore(root: root).load(),
              library.projects.count == 1, let project = library.projects.first,
              project.id == identity.projectID, project.name == "Synthetic inventory",
              project.path == home.appending(path: "synthetic-project").path,
              library.threads.count == 1, let thread = library.threads.first,
              thread.id == identity.threadID, thread.projectID == project.id, thread.title == "Committed inventory",
              thread.provider == .codex, thread.runtimeMode == .supervised, thread.providerAccountID == identity.accountID,
              let principal = identity.principal, thread.providerAccountPrincipal == principal,
              thread.providerSessionID == identity.sessionID, thread.lastStatus == .completed else {
            throw Failure.invalidLibrary
        }
        let threads = root.appending(path: "threads", directoryHint: .isDirectory)
        let turns = threads.appending(path: "\(thread.id.uuidString).turns", directoryHint: .isDirectory)
        let turnCount = identity.messageCount / 2
        let headURL = threads.appending(path: "\(thread.id.uuidString).json")
        guard try isDirectory(threads), try isDirectory(turns),
              let headData = try LibraryStore.readRegularFile(headURL),
              let head = try? JSONDecoder.storage.decode(ThreadDocument.self, from: headData),
              head.threadID == identity.threadID, head.turns.isEmpty, head.items.isEmpty,
              let references = head.turnIndex, references.count == turnCount else {
            throw Failure.invalidTranscript
        }
        let document = Storage.readTurns(thread.id, from: turns, references: references).document
        guard document.turnIndex == references, document.turns.count == turnCount,
              document.items.count == identity.messageCount else {
            throw Failure.invalidTranscript
        }
        for (index, reference) in references.enumerated() {
            let id = identity.turnID(at: index)
            let (turn, prompt, reply) = contents(index: index, turnID: id)
            guard reference.id == id, reference.revision == 1, document.turns[index] == turn,
                  document.items[index * 2] == prompt, document.items[index * 2 + 1] == reply else {
                throw Failure.invalidTranscript
            }
        }
    }

    private static func contents(index: Int, turnID: UUID) -> (TurnRecord, TimelineItem, TimelineItem) {
        let date = Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
        let prompt = TimelineItem(id: "user-\(index)", turnID: turnID, date: date, content: .user(UserMessage(
            text: "Review synthetic inventory item \(index)."
        )))
        let reply = TimelineItem(id: "assistant-\(index)", turnID: turnID, date: date, content: .assistant(AssistantMessage(
            text: "**Inventory audit \(index)**\n\nReorder threshold: 30."
        )))
        let turn = TurnRecord(id: turnID, index: index, startedAt: date, completedAt: date, status: .completed,
                              userItemID: prompt.id)
        return (turn, prompt, reply)
    }
}
#endif
