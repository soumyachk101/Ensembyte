/**
 * [INPUT]: Uses full Git object IDs and a locally approved project command policy.
 * [OUTPUT]: Runs ordered validators on independent detached candidate checkouts and returns observed results.
 * [POS]: Git service used by Hydra before authorizing automatic publication.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Synchronization

enum HydraCandidateVerifier {
    typealias Verification = HydraCandidateVerification

    enum Rejected: Equatable, LocalizedError, Sendable {
        case wrongProject
        case busy
        case requestedTargetIsNotAnAncestor
        case cannotPrepareCheckout
        case authorizationChanged
        case cannotLaunch(String)
        case timedOut(String)

        var errorDescription: String? {
            switch self {
            case .wrongProject: "The verification policy belongs to a different project checkout."
            case .busy: "Another Hydra candidate verification is active."
            case .requestedTargetIsNotAnAncestor: "The candidate does not contain the exact target commit."
            case .cannotPrepareCheckout: "The isolated candidate checkout could not be prepared."
            case .authorizationChanged: "The approved verification settings changed."
            case .cannotLaunch(let name): "The approved command “\(name)” could not start."
            case .timedOut(let name): "The verification step “\(name)” reached its timeout."
            }
        }
    }

    private static let running = Mutex(false)
    private static let gitArguments = ["-c", "core.hooksPath=/dev/null", "-c", "maintenance.auto=false"]

    @concurrent
    static func verify(
        _ candidate: Verification.Candidate,
        policy: Verification.Policy,
        repository: URL,
        authorize: @Sendable () async -> Bool = { true },
        launchGate: HydraPublicationLaunchGate? = nil
    ) async throws -> Verification.Evidence {
        try Task.checkCancellation()
        guard repository.isFileURL, candidate.projectID == policy.projectID,
              Verification.Command.canonicalPath(repository.path) == policy.repositoryPath
        else { throw Rejected.wrongProject }
        guard await authorize() else { throw Rejected.authorizationChanged }
        try running.withLock { active in
            guard !active else { throw Rejected.busy }
            active = true
        }
        defer { running.withLock { $0 = false } }

        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("ensembyte-verify-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: root) }

        let archive = root.appendingPathComponent("archive")
        let archiveEnvironment = try isolatedEnvironment(in: root.appendingPathComponent("archive-environment"))
        try await prepareArchive(
            candidate, repository: URL(fileURLWithPath: policy.repositoryPath), archive: archive, environment: archiveEnvironment
        )

        var results: [Verification.Result] = []
        for command in policy.commands {
            try Task.checkCancellation()
            guard await authorize() else { throw Rejected.authorizationChanged }
            guard Verification.Command.digest(at: command.executable) == command.executableDigest else {
                throw Rejected.cannotLaunch(command.name)
            }
            let result = try await runValidator(
                command, candidate: candidate, archive: archive, root: root, authorize: authorize, launchGate: launchGate
            )
            results.append(result)
            if result.exitCode != 0 { break }
        }
        try Task.checkCancellation()
        guard await authorize() else { throw Rejected.authorizationChanged }
        return Verification.Evidence(candidate: candidate, policy: policy, results: results, recordedAt: Date())
    }

    private static func prepareArchive(
        _ candidate: Verification.Candidate, repository: URL, archive: URL, environment: [String: String]
    ) async throws {
        let objects = try await checkedGit(
            ["rev-parse", "--path-format=absolute", "--git-path", "objects"], in: repository, environment: environment
        ).output
        let objectPath = objects.hasSuffix("\n") ? String(objects.dropLast()) : objects
        guard objectPath.hasPrefix("/"), !objectPath.contains("\n"), !objectPath.contains("\r") else {
            throw Rejected.cannotPrepareCheckout
        }
        let format = candidate.commit.count == 64 ? "sha256" : "sha1"
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        _ = try await checkedGit(["init", "--bare", "--template=", "--object-format=\(format)"], in: archive, environment: environment)
        let alternates = archive.appendingPathComponent("objects/info/alternates")
        try Data((objectPath + "\n").utf8).write(to: alternates)
        let pack = archive.appendingPathComponent("objects/pack/pack")
        // Materialize the exact object and its history without consulting source refs, filters, or hooks.
        // The alternates link is removed before any validator receives access to its own copy.
        _ = try await checkedGit(
            ["-c", "pack.threads=1", "-c", "pack.windowMemory=32m", "-c", "pack.deltaCacheSize=32m",
             "pack-objects", "--revs", "--quiet", pack.path],
            in: archive, environment: environment, input: Data((candidate.commit + "\n").utf8)
        )
        try FileManager.default.removeItem(at: alternates)
        let ancestry = try await runGit(
            ["merge-base", "--is-ancestor", candidate.targetCommit, candidate.commit],
            in: archive, environment: environment
        )
        guard ancestry.succeeded else { throw Rejected.requestedTargetIsNotAnAncestor }
    }

    private static func runValidator(
        _ command: Verification.Command, candidate: Verification.Candidate, archive: URL, root: URL,
        authorize: @Sendable () async -> Bool, launchGate: HydraPublicationLaunchGate?
    ) async throws -> Verification.Result {
        let directory = root.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let environment = try isolatedEnvironment(in: directory)
        let checkout = directory.appendingPathComponent("checkout")
        try files.createDirectory(at: checkout, withIntermediateDirectories: false)
        let format = candidate.commit.count == 64 ? "sha256" : "sha1"
        _ = try await checkedGit(["init", "--template=", "--object-format=\(format)"], in: checkout, environment: environment)
        let pack = checkout.appendingPathComponent(".git/objects/pack")
        try files.removeItem(at: pack)
        try files.copyItem(at: archive.appendingPathComponent("objects/pack"), to: pack)
        _ = try await checkedGit(["checkout", "--detach", candidate.commit], in: checkout, environment: environment)
        let actual = try await checkedGit(["rev-parse", "--verify", "HEAD^{commit}"], in: checkout, environment: environment)
        guard actual.trimmedOutput == candidate.commit else { throw Rejected.cannotPrepareCheckout }
        guard await authorize() else { throw Rejected.authorizationChanged }
        guard Verification.Command.canonicalPath(command.executable) == command.executable,
              files.isExecutableFile(atPath: command.executable),
              (try? URL(fileURLWithPath: command.executable).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        else { throw Rejected.cannotLaunch(command.name) }
        let result = try await boundedRun(
            URL(fileURLWithPath: command.executable), command.arguments, in: checkout, environment: environment,
            timeout: command.timeoutSeconds, name: command.name, launchGate: launchGate
        )
        return Verification.Result(
            command: command, exitCode: result.status, output: result.output, errorOutput: result.errorOutput
        )
    }

    private static func isolatedEnvironment(in directory: URL) throws -> [String: String] {
        let home = directory.appendingPathComponent("home")
        let temporary = directory.appendingPathComponent("tmp")
        for path in [home, temporary] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        return [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin",
            "HOME": home.path,
            "TMPDIR": temporary.path,
            "XDG_CONFIG_HOME": home.path,
            "LANG": "C",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_SYSTEM": "/dev/null",
            "GIT_NO_REPLACE_OBJECTS": "1",
            "GIT_NO_LAZY_FETCH": "1",
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ATTR_NOSYSTEM": "1",
        ]
    }

    private static func checkedGit(
        _ arguments: [String], in directory: URL, environment: [String: String], input: Data? = nil
    ) async throws -> ShellResult {
        let result = try await runGit(arguments, in: directory, environment: environment, input: input)
        guard result.succeeded else { throw Rejected.cannotPrepareCheckout }
        return result
    }

    private static func runGit(
        _ arguments: [String], in directory: URL, environment: [String: String], input: Data? = nil
    ) async throws -> ShellResult {
        try await boundedRun(
            LoginEnvironment.git, gitArguments + arguments, in: directory, environment: environment,
            input: input, timeout: 120, name: "Candidate checkout"
        )
    }

    private static func boundedRun(
        _ executable: URL, _ arguments: [String], in directory: URL, environment: [String: String],
        input: Data? = nil, timeout: Int, name: String, launchGate: HydraPublicationLaunchGate? = nil
    ) async throws -> ShellResult {
        try await withThrowingTaskGroup(of: ShellResult.self) { group in
            group.addTask {
                do {
                    return try await Shell.run(
                        executable, arguments, in: directory, environment: environment, input: input,
                        timeout: TimeInterval(timeout + 5), outputLimit: 16_384, launchGate: launchGate
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw Rejected.cannotLaunch(name)
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw Rejected.timedOut(name)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}
