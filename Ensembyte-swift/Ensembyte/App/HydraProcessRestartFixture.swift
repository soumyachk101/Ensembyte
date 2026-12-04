/**
 * [INPUT]: Uses the Debug test host, a marked temporary root, the Hydra journal, and startup reconciliation.
 * [OUTPUT]: Commits synthetic interruptions, timestamps the child reply, reports checkpoint identity, and runs recovery in fresh children.
 * [POS]: AppDelegate enters this fixture before interactive startup. Git effects stay within the temporary root.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Darwin
import Foundation

enum HydraProcessRestartFixture {
    static let requestVariable = "ENSEMBYTE_HYDRA_PROCESS_RESTART_FIXTURE"
    static let interruptByte: UInt8 = 1
    static let replyLimit = 4_096

    enum Scenario: String, Codable, CaseIterable, Sendable {
        case beforeDispatch, dirtyWorktree, publication
    }

    enum Mode: Codable, Sendable {
        case hold(Scenario)
        case recover
    }

    struct Request: Codable, Sendable {
        let invocationID: UUID
        let mode: Mode
        var applicationMessages: Int? = nil
    }

    struct Identity: Codable, Sendable {
        let leadThreadID: UUID
        let goalID: UUID
        let operationID: UUID
        let revision: Int

        init(_ saved: HydraGoalCheckpoint) throws {
            guard let operation = saved.publications.last?.operation ?? saved.tasks.first?.attempts.last?.currentOperation else {
                throw FixtureError("Missing committed fixture operation.")
            }
            leadThreadID = saved.leadThreadID
            goalID = saved.id
            operationID = operation.id
            revision = saved.revision
        }
    }

    struct Startup: Codable, Equatable, Sendable {
        let allowsMaintenance: Bool
        let fenced: Bool
        let worktreeNames: [String]
        var application: ApplicationRestartBenchmarkFixture.Ready? = nil
    }

    enum Event: Codable, Sendable {
        case committed(Identity)
        case recovered(Identity, Startup)
        case failed(String)
    }

    struct Response: Codable, Sendable {
        let invocationID: UUID?
        let pid: Int32
        let emittedUptime: TimeInterval
        let event: Event
    }

    @MainActor
    static func runIfRequested() -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard EnsembyteApp.isUnitTestHost, let encoded = environment[requestVariable] else { return false }
        Task {
            var invocationID: UUID?
            do {
                guard encoded.utf8.count <= replyLimit, let data = Data(base64Encoded: encoded) else {
                    throw FixtureError("Invalid fixture request.")
                }
                let request = try JSONDecoder().decode(Request.self, from: data)
                invocationID = request.invocationID
                let root = try disposableRoot(environment)
                guard let leadID = UUID(uuidString: root.lastPathComponent) else {
                    throw FixtureError("Invalid disposable fixture root.")
                }
                if let messages = request.applicationMessages {
                    guard messages == 1_000 || messages == 10_000 else {
                        throw FixtureError("Invalid application benchmark workload.")
                    }
                    if case .hold(let scenario) = request.mode, scenario != .dirtyWorktree {
                        throw FixtureError("Application recovery requires a dirty worktree fixture.")
                    }
                    try ApplicationRestartBenchmarkFixture.validateStorage(in: root)
                }
                let profile = root.appending(path: "profile")
                let store = HydraGoalStore(root: profile)
                switch request.mode {
                case .hold(let scenario):
                    try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false,
                                                            attributes: [.posixPermissions: 0o700])
                    try await hold(scenario, root: root, store: store, leadID: leadID, request: request)
                case .recover:
                    guard isPrivateDirectory(profile), isPrivateDirectory(profile.appending(path: "hydra-goals")),
                          try await store.leadThreadIDs() == [leadID] else {
                        throw FixtureError("Missing isolated fixture journal.")
                    }
                    try await recover(store: store, root: root, leadID: leadID, request: request)
                }
                Darwin.exit(EXIT_SUCCESS)
            } catch {
                let explanation = (error as? FixtureError)?.message
                    ?? (error as? ApplicationRestartBenchmarkFixture.CheckFailed)?.errorDescription
                    ?? "Fixture I/O failed (\((error as NSError).code))."
                try? respond(.failed(explanation), invocationID: invocationID)
                Darwin.exit(EXIT_FAILURE)
            }
        }
        return true
    }

    @MainActor
    private static func hold(
        _ scenario: Scenario, root: URL, store: HydraGoalStore, leadID: UUID, request: Request
    ) async throws {
        let journal = HydraRuntimeGoalJournal(leadThreadID: leadID, store: store)
        // Keep the journal's process lock through the abrupt stop.
        defer { withExtendedLifetime(journal) {} }

        let now = Date.now
        let task = try HydraGoalCheckpoint.Task(
            delegation: .init(task: "Prepare", prompt: "Edit the temporary Git fixture", id: "prepare"),
            provider: .codex
        )
        let goal = try HydraGoalCheckpoint(
            id: UUID(), leadThreadID: leadID, sourceTurnID: UUID(), objective: "Exercise process restart",
            tasks: [task], limits: .init(heads: 1, cpuUnits: 1, memoryUnits: 1), createdAt: now
        )
        guard await journal.admit(goal) else { throw FixtureError("Could not admit the fixture goal.") }

        let repository = root.appending(path: "repository")
        let worktree = root.appending(path: "owned-worktree")
        let commit: String
        if scenario == .dirtyWorktree {
            commit = try await createRepository(repository, home: root)
        } else {
            commit = String(repeating: "a", count: 40)
        }
        let attemptID = UUID()
        let projectID = UUID()
        let binding = HydraGoalCheckpoint.AttemptBinding(
            headID: UUID(), projectID: projectID,
            worktreePath: scenario == .publication ? nil : worktree.path, baseCommit: commit
        )
        guard await journal.update(goalID: goal.id, {
            $0.beginTask(task.id, attemptID: attemptID, operationID: UUID(), binding: binding, at: now)
        }) else { throw FixtureError("Could not commit the fixture dispatch.") }

        switch scenario {
        case .beforeDispatch:
            break
        case .dirtyWorktree:
            _ = try await git(["worktree", "add", "--detach", worktree.path, commit], in: repository, home: root)
            try Data("uncommitted fixture edit\n".utf8).write(to: worktree.appending(path: "tracked.txt"), options: .atomic)
            if let messages = request.applicationMessages {
                try await ApplicationRestartBenchmarkFixture.prepare(
                    root: root, worktree: worktree, projectID: projectID, leadID: leadID, messages: messages
                )
            }
        case .publication:
            try await markPublication(journal, goalID: goal.id, taskID: task.id, attemptID: attemptID,
                                      projectID: projectID, commit: commit, at: now)
        }

        guard let committed = try await store.load(leadThreadID: leadID), committed == journal.snapshot else {
            throw FixtureError("The committed fixture journal did not match its owner.")
        }
        try respond(.committed(Identity(committed)), invocationID: request.invocationID)
        guard try await readInterruption() == Data([interruptByte]) else {
            throw FixtureError("The fixture control pipe closed without an interruption.")
        }
        // The parent authorizes this through the private pipe. The signal only targets this child.
        guard Darwin.kill(Darwin.getpid(), SIGKILL) == 0 else {
            throw FixtureError("The fixture could not interrupt itself.")
        }
        Darwin._exit(EXIT_FAILURE)
    }

    @MainActor
    private static func markPublication(
        _ journal: HydraRuntimeGoalJournal, goalID: UUID, taskID: String, attemptID: UUID,
        projectID: UUID, commit: String, at now: Date
    ) async throws {
        for stage in [HydraGoalCheckpoint.Operation.Kind.provider, .landing] {
            guard await journal.update(goalID: goalID, {
                $0.advanceTask(taskID, attemptID: attemptID, to: stage, operationID: UUID(), at: now)
            }) else { throw FixtureError("Could not advance the synthetic publication task.") }
        }
        let operationID = UUID()
        guard await journal.update(goalID: goalID, {
            $0.finishTask(taskID, attemptID: attemptID, result: .succeeded(.verifiedNoChanges), at: now)
        }), await journal.update(goalID: goalID, {
            $0.beginPublication(operationID: operationID, projectID: projectID, candidateCommit: commit,
                                remoteWriteAuthorized: false, at: now)
        }), await journal.update(goalID: goalID, {
            $0.recordPublicationMayLaunch(operationID: operationID)
        }) else { throw FixtureError("Could not commit the synthetic publication launch marker.") }
    }

    @MainActor
    private static func recover(store: HydraGoalStore, root: URL, leadID: UUID, request: Request) async throws {
        let app = AppModel(hydraGoalStore: store)
        if request.applicationMessages != nil {
            guard await app.loadLocalLibrary(), app.thread(leadID) != nil else {
                throw FixtureError("Application fixture library failed to load.")
            }
        }
        let allowsMaintenance = await app.reconcileHydraStartup()
        let application: ApplicationRestartBenchmarkFixture.Ready?
        if let messages = request.applicationMessages {
            application = try await ApplicationRestartBenchmarkFixture.recover(
                using: app, root: root, leadID: leadID, messages: messages
            )
        } else {
            application = nil
        }
        guard let saved = try await store.load(leadThreadID: leadID),
              let projectID = saved.publications.last?.projectID ?? saved.tasks.first?.attempts.last?.binding.projectID else {
            throw FixtureError("Missing persisted fixture checkpoint after startup.")
        }
        let otherLead = application == nil ? leadID : UUID()
        let startup = Startup(allowsMaintenance: allowsMaintenance,
                              fenced: app.hydraPublicationIsFenced(projectID: projectID, excluding: otherLead),
                              worktreeNames: app.orphanedHydraWorktreeNames.sorted(), application: application)
        try respond(.recovered(Identity(saved), startup), invocationID: request.invocationID)
    }

    private static func createRepository(_ repository: URL, home: URL) async throws -> String {
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        _ = try await git(["init", "--template=", "--initial-branch=main"], in: repository, home: home)
        try Data("fixture baseline\n".utf8).write(to: repository.appending(path: "tracked.txt"))
        _ = try await git(["add", "--", "tracked.txt"], in: repository, home: home)
        _ = try await git(["commit", "--no-gpg-sign", "-m", "Fixture baseline"], in: repository, home: home)
        return try await git(["rev-parse", "HEAD"], in: repository, home: home)
    }

    private static func git(_ arguments: [String], in repository: URL, home: URL) async throws -> String {
        let result = try await Shell.run(
            URL(fileURLWithPath: "/usr/bin/git"),
            ["-c", "core.hooksPath=/dev/null", "-c", "user.name=Hydra Fixture",
             "-c", "user.email=fixture@example.invalid"] + arguments,
            in: repository,
            environment: [
                "HOME": home.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0", "GIT_ALLOW_PROTOCOL": ""
            ],
            timeout: 5, outputLimit: 1_024
        )
        guard result.succeeded else {
            throw FixtureError("Fixture Git command \(arguments[0]) exited with status \(result.status).")
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func disposableRoot(_ environment: [String: String]) throws -> URL {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .resolvingSymlinksInPath()
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = buffer.withUnsafeMutableBufferPointer { confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) }
        let userTemp = size > 0 && size <= buffer.count ? buffer.withUnsafeBufferPointer {
            $0.baseAddress.flatMap { String(validatingCString: $0) }
        } : nil
        let tempPaths = [userTemp, "/private/tmp"].compactMap { $0 }.map {
            URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().path
        }
        var marker = stat()
        guard environment["HOME"] == root.path, environment["CFFIXED_USER_HOME"] == root.path,
              tempPaths.contains(root.deletingLastPathComponent().path), isPrivateDirectory(root),
              Darwin.lstat(root.appending(path: ".fixture-workspace").path, &marker) == 0,
              marker.st_uid == Darwin.getuid(), marker.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              marker.st_size == 0 else {
            throw FixtureError("Invalid disposable fixture root.")
        }
        return root
    }

    private static func isPrivateDirectory(_ url: URL) -> Bool {
        var info = stat()
        return Darwin.lstat(url.path, &info) == 0 && info.st_uid == Darwin.getuid()
            && info.st_mode & mode_t(S_IFMT | 0o777) == mode_t(S_IFDIR | 0o700)
    }

    private static func readInterruption() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try FileHandle.standardInput.read(upToCount: 1) })
            }
        }
    }

    private static func respond(_ event: Event, invocationID: UUID?) throws {
        let response = Response(invocationID: invocationID, pid: Darwin.getpid(),
                                emittedUptime: ProcessInfo.processInfo.systemUptime, event: event)
        var data = try JSONEncoder().encode(response)
        guard data.count < replyLimit else { throw FixtureError("Fixture reply exceeded its byte limit.") }
        data.append(0x0A)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    private struct FixtureError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }
}
#endif
