/**
 * [INPUT]: Uses Foundation for GitHub payloads, expiry dates, repository URLs, and diagnostic text.
 * [OUTPUT]: Defines GitHub identities, repositories, credentials, repository references, and safe errors.
 * [POS]: Core models shared by the Git service and GitHub views.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct GitHubUser: Codable, Equatable, Sendable {
    let id: Int
    let login: String
    let name: String?
    let avatarURL: URL?

    private enum CodingKeys: String, CodingKey {
        case id, login, name
        case avatarURL = "avatar_url"
    }
}

struct GitHubRepository: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let fullName: String
    let ownerLogin: String
    let description: String?
    let isPrivate: Bool
    let isFork: Bool
    let defaultBranch: String?
    let htmlURL: URL
    let pushedAt: Date?

    private struct Owner: Codable {
        let login: String
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, owner, description
        case fullName = "full_name"
        case isPrivate = "private"
        case isFork = "fork"
        case defaultBranch = "default_branch"
        case htmlURL = "html_url"
        case pushedAt = "pushed_at"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        fullName = try values.decode(String.self, forKey: .fullName)
        ownerLogin = try values.decode(Owner.self, forKey: .owner).login
        description = try values.decodeIfPresent(String.self, forKey: .description)
        isPrivate = try values.decode(Bool.self, forKey: .isPrivate)
        isFork = try values.decode(Bool.self, forKey: .isFork)
        defaultBranch = try values.decodeIfPresent(String.self, forKey: .defaultBranch)
        htmlURL = try values.decode(URL.self, forKey: .htmlURL)
        pushedAt = try values.decodeIfPresent(Date.self, forKey: .pushedAt)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(fullName, forKey: .fullName)
        try values.encode(Owner(login: ownerLogin), forKey: .owner)
        try values.encodeIfPresent(description, forKey: .description)
        try values.encode(isPrivate, forKey: .isPrivate)
        try values.encode(isFork, forKey: .isFork)
        try values.encodeIfPresent(defaultBranch, forKey: .defaultBranch)
        try values.encode(htmlURL, forKey: .htmlURL)
        try values.encodeIfPresent(pushedAt, forKey: .pushedAt)
    }
}

struct GitHubDeviceCode: Equatable, Sendable {
    let deviceCode: String
    let userCode: String
    let verificationURI: URL
    let expiresIn: Int
    let interval: Int
}

struct GitHubAccessToken: Codable, Equatable, Sendable {
    let value: String
    let expiresAt: Date?

    init(value: String, expiresAt: Date? = nil) {
        self.value = value
        self.expiresAt = expiresAt
    }

    func isUsable(at now: Date) -> Bool {
        !value.isEmpty && (expiresAt.map { $0 > now } ?? true)
    }
}

enum GitHubTokenSource: String, Codable, Sendable {
    case ensembyte, githubCLI, bot
}

/// One installation of the Ensembyte GitHub App, from `GET /app/installations`.
struct GitHubAppInstallation: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let owner: String

    private struct Account: Codable {
        let login: String
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        owner = try values.decode(Account.self, forKey: .account).login
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(Account(login: owner), forKey: .account)
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case account = "account"
    }
}

enum GitHubRepoReference {
    static func fullName(from text: String) -> String? {
        var path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var allowsExtraPath = false
        if path.hasPrefix("git@github.com:") {
            path = String(path.dropFirst("git@github.com:".count))
        } else if path.hasPrefix("https://") {
            guard let url = URLComponents(string: path), url.host == "github.com",
                  url.user == nil, url.password == nil, url.port == nil else { return nil }
            path = String(url.path.dropFirst())
            allowsExtraPath = true
        } else if path.hasPrefix("github.com/") {
            path = String(path.dropFirst("github.com/".count))
            allowsExtraPath = true
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, allowsExtraPath || parts.count == 2 else { return nil }
        let owner = String(parts[0])
        var repo = String(parts[1])
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard !owner.isEmpty, !repo.isEmpty,
              owner.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              repo.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return "\(owner)/\(repo)"
    }
}

enum GitHubError: LocalizedError, Equatable {
    case unauthorized, denied, expired, notFound
    case appKeyMissing, appKeyInvalid, credentialChanged, credentialExpired, keychain
    case network(Int?)
    case http(Int, String)
    case invalidResponse
    case cloneFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "GitHub did not accept the sign-in."
        case .denied: "The sign-in was cancelled on GitHub."
        case .expired: "The code expired. Try again."
        case .notFound: "That repository was not found, or your account cannot see it."
        case .appKeyMissing: "Save the Ensembyte GitHub App’s private key in Source Control settings to connect the bot."
        case .appKeyInvalid: "Enter a valid RSA private key for the Ensembyte GitHub App."
        case .credentialChanged: "The GitHub credential changed. Connect again."
        case .credentialExpired: "Your GitHub sign-in expired. Connect again."
        case .keychain: "Ensembyte could not access the GitHub credential in Keychain. Unlock your Keychain and try again."
        case let .network(code):
            code.map { "Could not reach GitHub (network error \($0))." } ?? "Could not reach GitHub."
        case let .http(code, message): "GitHub answered \(code): \(Self.redact(message))"
        case .invalidResponse: "GitHub sent an answer Ensembyte could not read."
        case let .cloneFailed(message): Self.redact(message)
        }
    }

    private static let redactionRules: [(regex: NSRegularExpression, template: String)] = {
        let patterns: [(String, String)] = [
            (#"(?i)\b((?:proxy[-_ ]?)?authorization)["']?\s*[:=][^\r\n]*"#, "$1: [redacted]"),
            (#"(?i)\b(Bearer|Basic)\s+[^\s,;"']+"#, "$1 [redacted]"),
            (#"(://)[^/\s<>"']+@"#, "$1"),
            (#"(?i)\b((?:access[_-]?token|oauth[_-]?token|github[_-]?token|gh[_-]?token|token|password)=)[^&\s<>"']+"#, "$1[redacted]"),
            (#"\b(?:github_pat_|gh[pousr]_)[A-Za-z0-9_]+|\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "[redacted]"),
        ]
        return patterns.compactMap { pattern, replacement in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, replacement)
        }
    }()

    static func redact(_ message: String, secrets: [String] = []) -> String {
        var redacted = message
        for secret in secrets where !secret.isEmpty {
            redacted = redacted.replacingOccurrences(of: secret, with: "[redacted]")
            if let encoded = secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
                redacted = redacted.replacingOccurrences(of: encoded, with: "[redacted]", options: .caseInsensitive)
            }
        }
        return Self.redactionRules.reduce(redacted) { result, rule in
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            return rule.regex.stringByReplacingMatches(in: result, range: range, withTemplate: rule.template)
        }
    }
}
