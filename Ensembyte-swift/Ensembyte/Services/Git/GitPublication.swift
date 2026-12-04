/**
 * [INPUT]: Uses Git worktree identity, Shell, and forge metadata to bind Git writes.
 * [OUTPUT]: Rebases immutable publication trees and rechecks caller authorization before remote writes.
 * [POS]: Keeps Hydra's remote write contracts in the Git service.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation

struct GitLandingTarget: Sendable {
    struct Rejected: LocalizedError {
        var errorDescription: String? { "The recorded Git checkout or branch changed, or another Git operation is underway." }
    }

    private struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    private struct ReferenceStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private let worktreeRoot: URL
    private let gitDirectory: URL
    private let worktreeIdentity: DirectoryIdentity
    private let gitIdentity: DirectoryIdentity
    private let commonDirectory: URL
    private let referenceStamp: ReferenceStamp?
    let reference: String
    let head: String

    fileprivate init(worktreeRoot: URL, gitDirectory: URL, commonDirectory: URL, head: String) throws {
        self.worktreeRoot = worktreeRoot
        self.gitDirectory = gitDirectory
        worktreeIdentity = try Self.directoryIdentity(worktreeRoot)
        gitIdentity = try Self.directoryIdentity(gitDirectory)
        self.commonDirectory = commonDirectory
        reference = try Self.headReference(in: gitDirectory)
        self.head = head
        referenceStamp = try Self.stamp(of: reference, in: commonDirectory)
        try validate()
    }

    var arguments: [String] { ["--git-dir=\(gitDirectory.path)", "--work-tree=\(worktreeRoot.path)"] }
    var identity: String { "\(worktreeIdentity.device):\(worktreeIdentity.inode):\(gitIdentity.device):\(gitIdentity.inode)" }

    func validate() throws {
        guard try Self.directoryIdentity(worktreeRoot) == worktreeIdentity,
              try Self.directoryIdentity(gitDirectory) == gitIdentity,
              try Self.headReference(in: gitDirectory) == reference,
              try Self.stamp(of: reference, in: commonDirectory) == referenceStamp else { throw Rejected() }
        let markers = ["rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG",
                       "sequencer", "HEAD.lock", "index.lock"]
        for marker in markers {
            var info = stat()
            guard lstat(gitDirectory.appendingPathComponent(marker).path, &info) != 0, errno == ENOENT else {
                throw Rejected()
            }
        }
    }

    private static func stamp(of reference: String, in commonDirectory: URL) throws -> ReferenceStamp? {
        guard reference.hasPrefix("refs/heads/") else { return nil }
        let components = reference.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw Rejected() }
        let loose = commonDirectory.appendingPathComponent(reference)
        if let stamp = try stamp(of: loose) { return stamp }
        guard let packed = try stamp(of: commonDirectory.appendingPathComponent("packed-refs")) else { throw Rejected() }
        return packed
    }

    private static func stamp(of url: URL) throws -> ReferenceStamp? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Rejected()
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw Rejected() }
        return .init(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                     changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }

    private static func directoryIdentity(_ url: URL) throws -> DirectoryIdentity {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw Rejected() }
        return .init(device: info.st_dev, inode: info.st_ino)
    }

    private static func headReference(in directory: URL) throws -> String {
        let descriptor = Darwin.open(directory.appendingPathComponent("HEAD").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Rejected() }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let bytes = try handle.read(upToCount: 1_025), bytes.count <= 1_024,
              let content = String(data: bytes, encoding: .utf8), !content.contains("\0") else { throw Rejected() }
        let head = content.trimmingCharacters(in: .newlines)
        if head.hasPrefix("ref: refs/heads/"), !head.contains(where: \.isNewline) {
            return String(head.dropFirst("ref: ".count))
        }
        guard [40, 64].contains(head.utf8.count),
              head.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw Rejected() }
        return "detached:" + head
    }
}

extension Git {
    func hydraLandingTarget() async throws -> GitLandingTarget {
        let head = try await commitHash()
        let locations = try await output(["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"])
            .split(separator: "\n", omittingEmptySubsequences: true)
        guard locations.count == 3, locations.allSatisfy({ $0.hasPrefix("/") }) else { throw GitLandingTarget.Rejected() }
        let target = try GitLandingTarget(
            worktreeRoot: URL(fileURLWithPath: String(locations[0])).resolvingSymlinksInPath(),
            gitDirectory: URL(fileURLWithPath: String(locations[1])).resolvingSymlinksInPath(),
            commonDirectory: URL(fileURLWithPath: String(locations[2])).resolvingSymlinksInPath(),
            head: head
        )
        guard try await commitHash() == head else { throw GitLandingTarget.Rejected() }
        try target.validate()
        return target
    }

    func expectedHydraLandingTree(from before: String, patch: String, target: GitLandingTarget) async throws -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("ensembyte-landing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: index) }
        let environment = ["GIT_INDEX_FILE": index.path]
        try target.validate()
        try Self.check(await run(target.arguments + ["read-tree", before], environment: environment, lane: .checkpoint))
        let patchBytes = Data(patch.utf8)
        let direct = try await run(target.arguments + ["apply", "--cached", "--binary", "--whitespace=nowarn", "-"],
                                   environment: environment, input: patchBytes, lane: .checkpoint)
        if !direct.succeeded {
            try Self.check(await run(target.arguments + ["read-tree", before], environment: environment, lane: .checkpoint))
            let merged = try await run(target.arguments + ["apply", "--cached", "--3way", "--binary", "--whitespace=nowarn", "-"],
                                       environment: environment, input: patchBytes, lane: .checkpoint)
            guard merged.succeeded else { throw GitLandingTarget.Rejected() }
        }
        let tree = try await run(target.arguments + ["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        try target.validate()
        return tree.trimmedOutput
    }

    func hydraLandingResult(expected: String, target: GitLandingTarget) async throws -> String {
        try target.validate()
        let after = try await captureTree()
        try target.validate()
        guard after == expected else { throw GitLandingTarget.Rejected() }
        return after
    }

    /// Uses one concrete destination for a leased push, even if origin is edited later.
    func verifiedOrigin() async throws -> String {
        let fetchURLs = try await output(["remote", "get-url", "--all", "origin"])
        let pushURLs = try await output(["remote", "get-url", "--push", "--all", "origin"])
        let destinations = fetchURLs.split(whereSeparator: \.isNewline)
        guard destinations.count == 1, fetchURLs.trimmed == pushURLs.trimmed else {
            throw GitError.ambiguousOrigin
        }
        return String(destinations[0])
    }

    func remoteDefaultBranch(at origin: String) async throws -> String {
        let refs = try await output(["ls-remote", "--symref", "--", origin, "HEAD"])
        let prefix = "ref: refs/heads/"
        for line in refs.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let fields = line.split(separator: "\t")
            if fields.count == 2, fields[1] == "HEAD" {
                return String(fields[0].dropFirst(prefix.count))
            }
        }
        throw GitError.unknownRemoteDefault
    }

    func remoteBranchHead(_ name: String, at origin: String) async throws -> String? {
        let ref = "refs/heads/\(name)"
        let refs = try await output(["ls-remote", "--refs", "--", origin, ref])
        for line in refs.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "\t")
            if fields.count == 2, fields[1] == ref { return String(fields[0]) }
        }
        return nil
    }

    func requireHydraPublicationHead(_ branch: String, commit: String, origin: String) async throws {
        guard try await verifiedOrigin() == origin,
              try await remoteBranchHead(branch, at: origin) == commit else { throw GitError.staleRemoteBranch }
    }

    /// Publishes the prepared commit with an explicit lease. A nil expectation requires a new ref.
    func pushBranch(_ name: String, commit: String, expectingRemoteHead: String?, origin: String? = nil,
                    authorizeEffect: @Sendable () async -> Bool = { true },
                    didLaunchEffect: @escaping @Sendable () -> Void = {},
                    launchGate: HydraPublicationLaunchGate? = nil) async throws {
        let destination = try await verifiedOrigin()
        if let origin, origin != destination { throw GitError.ambiguousOrigin }
        guard try await remoteDefaultBranch(at: destination) != name else { throw GitError.protectedPush }
        let ref = "refs/heads/\(name)"
        let observed = try await remoteBranchHead(name, at: destination)
        if observed == commit { return }
        guard observed == expectingRemoteHead else { throw GitError.staleRemoteBranch }
        guard await authorizeEffect(), !Task.isCancelled else { throw CancellationError() }
        let lease = "--force-with-lease=\(ref):\(expectingRemoteHead ?? "")"
        try Self.check(await run(["push", lease, "--", destination, "\(commit):\(ref)"], timeout: 300,
                                 didLaunch: didLaunchEffect, launchGate: launchGate))
    }

    /// Compare the staged index and the proposed files without modifying either.
    func hasReviewableChanges(paths: [String], at checkpoint: String) async throws -> Bool {
        guard !paths.isEmpty else { return true }
        let selected = Set(paths)
        let index = try await output(["diff", "--cached", "--name-only", "-z"])
        guard selected.isDisjoint(with: index.split(separator: "\0").map(String.init)) else { return false }
        let current = try await captureTree(paths: paths)
        return try await selected.isDisjoint(with: changedPaths(from: checkpoint, to: current))
    }

    /// Rebases only the captured changes. A concurrent checkout edit cannot enter this tree.
    func hydraPublicationTree(sourceTree: String, checkoutHead: String, targetHead: String) async throws -> String? {
        if checkoutHead == targetHead { return sourceTree }
        let scratch = FileManager.default.temporaryDirectory.appending(path: "ensembyte-publication-\(UUID())")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let environment = ["GIT_INDEX_FILE": scratch.appending(path: "index").path]
        let patch = try await run(["diff", "--binary", "--full-index", "--no-ext-diff", "--no-textconv",
                                   "--no-renames", checkoutHead, sourceTree, "--"], lane: .checkpoint)
        try Self.check(patch)
        try Self.check(await run(["read-tree", targetHead], environment: environment, lane: .checkpoint))
        if !patch.stdout.isEmpty {
            let applied = try await run(["apply", "--cached", "--3way", "--"], environment: environment,
                                        input: patch.stdout, timeout: 300, lane: .checkpoint)
            guard applied.succeeded else { return nil }
        }
        let tree = try await run(["write-tree"], environment: environment, lane: .checkpoint)
        try Self.check(tree)
        return tree.trimmedOutput
    }

    typealias ForgeCommand = @Sendable (String, [String], URL, [String: String]?) async throws -> ShellResult

    private struct GitHubRequest: Decodable {
        let headRefOid: String
        let headRefName: String
        let baseRefName: String
        let isCrossRepository: Bool
        let state: String
    }

    private struct GitLabRequest: Decodable {
        let sha: String
        let source_branch: String
        let target_branch: String
        let source_project_id: Int
        let target_project_id: Int
        let state: String
    }

    /// The exact request is checked before a write. The forge checks the same SHA when merging.
    func mergePullRequest(
        _ link: MergeRequestLink, origin: String, source: String, target: String, expectedHead: String,
        authorizeEffect: @Sendable () async -> Bool = { true },
        launchGate: HydraPublicationLaunchGate? = nil,
        runForge: ForgeCommand = { tool, args, directory, environment in
            try await Shell.run(tool: tool, args, in: directory, environment: environment, timeout: 300)
        }
    ) async throws {
        guard try await verifiedOrigin() == origin,
              Self.matchesRepository(link, origin: origin),
              !Task.isCancelled else { throw GitError.unexpectedMergeTarget }
        let request = link.url.absoluteString
        func write(_ tool: String, _ arguments: [String], environment: [String: String]?) async throws -> ShellResult {
            guard let launchGate else { return try await runForge(tool, arguments, directory, environment) }
            guard let executable = LoginEnvironment.which(tool) else { throw ShellError("\(tool) was not found on your PATH.") }
            return try await Shell.run(executable, arguments, in: directory, environment: environment, timeout: 300,
                                       launchGate: launchGate)
        }
        switch link.forge {
        case .github:
            let environment = LoginEnvironment.gitHub
            let state = try await runForge(
                "gh", ["pr", "view", request, "--json", "headRefOid,headRefName,baseRefName,isCrossRepository,state"],
                directory, environment
            )
            try Self.check(state)
            let details = try JSONDecoder().decode(GitHubRequest.self, from: state.stdout)
            guard details.headRefOid == expectedHead, details.headRefName == source,
                  details.baseRefName == target, !details.isCrossRepository else {
                throw GitError.unexpectedMergeTarget
            }
            if details.state == "MERGED" { return }
            guard details.state == "OPEN" else { throw GitError.mergeNeedsManualReview }
            guard await authorizeEffect(), !Task.isCancelled else { throw CancellationError() }
            let result = try await write(
                "gh", ["pr", "merge", request, "--merge", "--match-head-commit", expectedHead], environment: environment
            )
            try Self.check(result)
        case .gitlab:
            let state = try await runForge("glab", ["mr", "view", request, "--output", "json"], directory, nil)
            try Self.check(state)
            let details = try JSONDecoder().decode(GitLabRequest.self, from: state.stdout)
            guard details.sha == expectedHead, details.source_branch == source, details.target_branch == target,
                  details.source_project_id == details.target_project_id else {
                throw GitError.unexpectedMergeTarget
            }
            if details.state == "merged" { return }
            guard details.state == "opened" else { throw GitError.mergeNeedsManualReview }
            guard await authorizeEffect(), !Task.isCancelled else { throw CancellationError() }
            let result = try await write(
                "glab", ["mr", "merge", request, "--yes", "--squash", "--auto-merge=false", "--sha", expectedHead],
                environment: nil
            )
            try Self.check(result)
        case .gitea:
            // The legacy tea merge command has no server-enforced expected-head argument.
            throw GitError.mergeNeedsManualReview
        }
    }

    private static func matchesRepository(_ link: MergeRequestLink, origin: String) -> Bool {
        guard let repository = webURL(for: origin), let host = repository.host,
              link.url.scheme == "https", repository.scheme == "https",
              link.url.host?.lowercased() == host.lowercased(), link.url.port == repository.port,
              link.url.user == nil, link.url.password == nil,
              link.url.query == nil, link.url.fragment == nil else { return false }
        let repositoryPath = repository.pathComponents.filter { $0 != "/" }
        let requestPath = link.url.pathComponents.filter { $0 != "/" }
        let suffix = switch link.forge {
        case .github: ["pull", String(link.number)]
        case .gitlab: ["-", "merge_requests", String(link.number)]
        case .gitea: ["pulls", String(link.number)]
        }
        return requestPath == repositoryPath + suffix
    }
}
