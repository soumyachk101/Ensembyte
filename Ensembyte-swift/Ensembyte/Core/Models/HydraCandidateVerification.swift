/**
 * [INPUT]: Uses Foundation and locally approved executable arguments bound to one project checkout.
 * [OUTPUT]: Defines exact candidate and target identity, validated policies, and per-command results.
 * [POS]: Publication and the isolated verifier share this verification contract.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import CryptoKit

enum HydraCandidateVerification {
    enum Invalid: LocalizedError {
        case command, policy, candidate

        var errorDescription: String? {
            switch self {
            case .command:
                "Use an absolute executable path, a name, bounded arguments, and a timeout between 1 and 600 seconds."
            case .policy:
                "Approve between one and eight commands outside the project checkout, with at most 900 seconds of total timeout."
            case .candidate:
                "Verification requires full candidate and target commit IDs and the exact publication destination."
            }
        }
    }

    struct Command: Codable, Equatable, Sendable {
        let name: String
        let executable: String
        let executableDigest: String
        let arguments: [String]
        let timeoutSeconds: Int

        init(name: String, executable: String, arguments: [String], timeoutSeconds: Int = 120) throws {
            guard !name.trimmed.isEmpty, name.utf8.count <= 120,
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
                  executable.hasPrefix("/"), executable.utf8.count <= 4096,
                  !executable.utf8.contains(0), arguments.count <= 128,
                  arguments.allSatisfy({ $0.utf8.count <= 4096 && !$0.utf8.contains(0) }),
                  arguments.reduce(0, { $0 + $1.utf8.count }) <= 32_768,
                  (1...600).contains(timeoutSeconds)
            else { throw Invalid.command }
            self.name = name.trimmed
            self.executable = Self.canonicalPath(executable)
            guard FileManager.default.isExecutableFile(atPath: self.executable),
                  let bytes = FileManager.default.contents(atPath: self.executable) else { throw Invalid.command }
            self.executableDigest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            self.arguments = arguments
            self.timeoutSeconds = timeoutSeconds
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let executable = try values.decode(String.self, forKey: .executable)
            try self.init(
                name: values.decode(String.self, forKey: .name),
                executable: executable,
                arguments: values.decode([String].self, forKey: .arguments),
                timeoutSeconds: values.decode(Int.self, forKey: .timeoutSeconds)
            )
            let encodedDigest = try values.decode(String.self, forKey: .executableDigest)
            guard self.executable == executable, self.executableDigest == encodedDigest else { throw Invalid.command }
        }

        static func canonicalPath(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }

        static func digest(at path: String) -> String? {
            guard let bytes = FileManager.default.contents(atPath: path) else { return nil }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Policy: Codable, Equatable, Sendable {
        let projectID: UUID
        let repositoryPath: String
        let commands: [Command]

        var fingerprint: String {
            let text = "\(projectID.uuidString)|\(repositoryPath)|" + commands.map {
                "\($0.name)|\($0.executable)|\($0.executableDigest)|\($0.arguments.joined(separator: "\u{1f}"))|\($0.timeoutSeconds)"
            }.joined(separator: "\u{1e}")
            return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }

        init(projectID: UUID, repositoryPath: String, commands: [Command]) throws {
            guard repositoryPath.hasPrefix("/"), !repositoryPath.utf8.contains(0) else { throw Invalid.policy }
            let repositoryPath = Command.canonicalPath(repositoryPath)
            guard (1...8).contains(commands.count),
                  commands.reduce(0, { $0 + $1.timeoutSeconds }) <= 900,
                  commands.allSatisfy({ $0.executable != repositoryPath && !$0.executable.hasPrefix(repositoryPath + "/") })
            else { throw Invalid.policy }
            self.projectID = projectID
            self.repositoryPath = repositoryPath
            self.commands = commands
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let repositoryPath = try values.decode(String.self, forKey: .repositoryPath)
            let commands = try values.decode([Command].self, forKey: .commands)
            try self.init(
                projectID: values.decode(UUID.self, forKey: .projectID),
                repositoryPath: repositoryPath,
                commands: commands
            )
            guard self.repositoryPath == repositoryPath else { throw Invalid.policy }
        }
    }

    struct Candidate: Equatable, Sendable {
        let projectID: UUID
        let commit: String
        let targetCommit: String
        let remote: String
        let targetBranch: String

        init(projectID: UUID, commit: String, targetCommit: String, remote: String, targetBranch: String) throws {
            guard (commit.utf8.count == 40 || commit.utf8.count == 64),
                  commit.utf8.count == targetCommit.utf8.count,
                  [commit, targetCommit].allSatisfy({ hash in
                      hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                  }),
                  !remote.trimmed.isEmpty, !targetBranch.trimmed.isEmpty,
                  [remote, targetBranch].allSatisfy({ value in
                      value.utf8.count <= 4096 && value.unicodeScalars.allSatisfy {
                          !CharacterSet.controlCharacters.contains($0)
                      }
                  })
            else { throw Invalid.candidate }
            self.projectID = projectID
            self.commit = commit
            self.targetCommit = targetCommit
            self.remote = remote
            self.targetBranch = targetBranch
        }
    }

    struct Result: Equatable, Sendable {
        let command: Command
        let exitCode: Int32
        let output: String
        let errorOutput: String
    }

    struct Evidence: Equatable, Sendable {
        let candidate: Candidate
        let policy: Policy
        let results: [Result]
        let recordedAt: Date

        var failedResult: Result? { results.first { $0.exitCode != 0 } }

        func permits(candidate: Candidate, policy: Policy) -> Bool {
            self.candidate == candidate && self.policy == policy && candidate.projectID == policy.projectID
                && results.map(\.command) == policy.commands && failedResult == nil
        }
    }
}
