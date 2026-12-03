/**
 * [INPUT]: Uses Git, Shell, and forge metadata to bind a publish to its destination and commit.
 * [OUTPUT]: Validates and publishes a leased branch, then lands the verified merge request.
 * [POS]: Keeps Hydra's remote write contracts in the Git service.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

extension Git {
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

    /// Publishes the prepared commit with an explicit lease. A nil expectation requires a new ref.
    func pushBranch(_ name: String, commit: String, expectingRemoteHead: String?, origin: String? = nil) async throws {
        let destination = try await verifiedOrigin()
        if let origin, origin != destination { throw GitError.ambiguousOrigin }
        guard try await remoteDefaultBranch(at: destination) != name else { throw GitError.protectedPush }
        let ref = "refs/heads/\(name)"
        let observed = try await remoteBranchHead(name, at: destination)
        if observed == commit { return }
        guard observed == expectingRemoteHead else { throw GitError.staleRemoteBranch }
        let lease = "--force-with-lease=\(ref):\(expectingRemoteHead ?? "")"
        try Self.check(await run(["push", lease, "--", destination, "\(commit):\(ref)"], timeout: 300))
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
        runForge: ForgeCommand = { tool, args, directory, environment in
            try await Shell.run(tool: tool, args, in: directory, environment: environment, timeout: 300)
        }
    ) async throws {
        guard try await verifiedOrigin() == origin,
              Self.matchesRepository(link, origin: origin),
              !Task.isCancelled else { throw GitError.unexpectedMergeTarget }
        let request = link.url.absoluteString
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
            try Task.checkCancellation()
            let result = try await runForge(
                "gh", ["pr", "merge", request, "--merge", "--match-head-commit", expectedHead], directory, environment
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
            try Task.checkCancellation()
            let result = try await runForge(
                "glab", ["mr", "merge", request, "--yes", "--squash", "--auto-merge=false", "--sha", expectedHead],
                directory, nil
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
