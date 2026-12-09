/**
 * [INPUT]: Uses GitHub Core models, Foundation HTTP, APIKeychain, MergeRequestLink, and the login shell.
 * [OUTPUT]: Provides GitHub REST/auth requests, pull request creation/lookup with secret redaction, user token persistence, process overlays, and cloning.
 * [POS]: Git service boundary for GitHub HTTPS, Keychain tokens, and Git diagnostics.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

@MainActor
struct GitHubAPI {
    typealias Transport = @MainActor (URLRequest) async throws -> (Data, URLResponse)

    private let now: () -> Date
    private let transport: Transport

    init(now: @escaping () -> Date = Date.init, transport: @escaping Transport = GitHubAPI.send) {
        self.now = now
        self.transport = transport
    }

    nonisolated static func sendUnisolated(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await URLSession.shared.data(for: request, delegate: GitHubRedirects())
    }

    private static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await sendUnisolated(request)
    }

    private final class GitHubRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        nonisolated func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            guard let url = request.url, GitHubAPI.isGitHubHTTPS(url),
                  url.host == response.url?.host else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }
    }

    private nonisolated static func isGitHubHTTPS(_ url: URL) -> Bool {
        url.scheme == "https" && (url.port == nil || url.port == 443)
            && url.user == nil && url.password == nil
            && (url.host == "api.github.com" || url.host == "github.com")
    }

    /// The Ensembyte GitHub App. Device flow needs no client secret.
    nonisolated static let clientID = GitHubAppIdentity.clientID
    static let scopes = "repo read:org workflow"

    func user(token: GitHubAccessToken) async throws -> GitHubUser {
        guard token.isUsable(at: now()) else { throw GitHubError.credentialExpired }
        return try await request(URL(string: "https://api.github.com/user")!, token: token.value)
    }

    func repositories(token: GitHubAccessToken) async throws -> [GitHubRepository] {
        var repositories: [GitHubRepository] = []
        for page in 1...10 {
            let url = URL(string: "https://api.github.com/user/repos?per_page=100&sort=pushed&affiliation=owner,collaborator,organization_member&page=\(page)")!
            guard token.isUsable(at: now()) else { throw GitHubError.credentialExpired }
            let batch: [GitHubRepository] = try await request(url, token: token.value)
            repositories.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return repositories
    }

    func startDeviceFlow() async throws -> GitHubDeviceCode {
        let response: DeviceResponse = try await request(
            URL(string: "https://github.com/login/device/code")!,
            form: ["client_id": Self.clientID, "scope": Self.scopes]
        )
        return GitHubDeviceCode(deviceCode: response.device_code, userCode: response.user_code,
                                verificationURI: response.verification_uri, expiresIn: response.expires_in,
                                interval: response.interval)
    }

    func awaitDeviceToken(
        _ code: GitHubDeviceCode, sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> GitHubAccessToken {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(code.expiresIn))
        var interval = max(1, code.interval)
        while clock.now < deadline {
            let remaining = clock.now.duration(to: deadline)
            try await sleep(min(.seconds(interval), remaining))
            guard clock.now < deadline else { throw GitHubError.expired }
            let requestedAt = now()
            let response: TokenResponse = try await request(
                URL(string: "https://github.com/login/oauth/access_token")!,
                form: ["client_id": Self.clientID, "device_code": code.deviceCode,
                       "grant_type": "urn:ietf:params:oauth:grant-type:device_code"]
            )
            guard clock.now < deadline else { throw GitHubError.expired }
            if let value = response.access_token, !value.isEmpty {
                let token = GitHubAccessToken(value: value, expiresAt: response.expires_in.map {
                    requestedAt.addingTimeInterval(TimeInterval($0))
                })
                guard token.isUsable(at: now()) else { throw GitHubError.credentialExpired }
                return token
            }
            switch response.error {
            case "authorization_pending": continue
            case "slow_down": interval += 5
            case "expired_token": throw GitHubError.expired
            case "access_denied": throw GitHubError.denied
            default: throw GitHubError.invalidResponse
            }
        }
        throw GitHubError.expired
    }

    private struct DeviceResponse: Decodable {
        let device_code: String
        let user_code: String
        let verification_uri: URL
        let expires_in: Int
        let interval: Int
    }

    private struct TokenResponse: Decodable {
        let access_token: String?
        let expires_in: Int?
        let error: String?
    }

    func request<Value: Decodable>(
        _ url: URL, token: String? = nil, form: [String: String]? = nil
    ) async throws -> Value {
        try Task.checkCancellation()
        guard Self.isGitHubHTTPS(url) else { throw GitHubError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("Ensembyte", forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        if let form {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            let body = form.sorted { $0.key < $1.key }.map { key, value in
                "\(key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\(value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
            }.joined(separator: "&")
            request.httpBody = Data(body.utf8)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw GitHubError.network((error as? URLError)?.errorCode)
        }
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        switch response.statusCode {
        case 200..<300: break
        case 401: throw GitHubError.unauthorized
        case 404: throw GitHubError.notFound
        default:
            throw GitHubError.http(response.statusCode, HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do { return try decoder.decode(Value.self, from: data) }
        catch { throw GitHubError.invalidResponse }
    }

    typealias SendableTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct PullRequestResponse: Decodable {
        let html_url: URL
    }

    private struct PullRequestErrorPayload: Decodable {
        struct Detail: Decodable { let message: String? }
        let message: String?
        let errors: [Detail]?

        var summary: String? {
            let details = (errors ?? []).compactMap(\.message).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !details.isEmpty { return details.joined(separator: "; ") }
            let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed?.isEmpty == false ? trimmed : nil
        }
    }

    /// Creates a GitHub pull request over HTTPS, resolving already-open PRs cleanly on HTTP 422.
    nonisolated static func createPullRequest(
        ownerRepo: String,
        title: String,
        body: String,
        head: String,
        base: String,
        token: String,
        transport: SendableTransport = GitHubAPI.sendUnisolated
    ) async throws -> URL {
        guard let verifiedRepo = GitHubRepoReference.fullName(from: "https://github.com/\(ownerRepo)"),
              let url = URL(string: "https://api.github.com/repos/\(verifiedRepo)/pulls"),
              isGitHubHTTPS(url) else {
            throw GitHubError.invalidResponse
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Ensembyte", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode([
            "title": title,
            "body": body,
            "head": head,
            "base": base,
        ])

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw GitHubError.network((error as? URLError)?.errorCode)
        }
        guard let http = response as? HTTPURLResponse, data.count <= 1_048_576 else { throw GitHubError.invalidResponse }
        if (200..<300).contains(http.statusCode) {
            guard let created = try? JSONDecoder().decode(PullRequestResponse.self, from: data),
                  isPullRequestURL(created.html_url, forOwnerRepo: verifiedRepo) else {
                throw GitHubError.invalidResponse
            }
            return created.html_url
        }

        let apiError = try? JSONDecoder().decode(PullRequestErrorPayload.self, from: data)
        let rawDetail = apiError?.summary ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        let boundedDetail = String(rawDetail.prefix(800))
        let detail = GitHubError.redact(boundedDetail, secrets: [token])
        if http.statusCode == 422, detail.lowercased().contains("already exist"),
           let existing = try? await findOpenPullRequestURL(
               ownerRepo: verifiedRepo, head: head, base: base, token: token, transport: transport
           ) {
            return existing
        }
        switch http.statusCode {
        case 401: throw GitHubError.unauthorized
        case 404: throw GitHubError.notFound
        default: throw GitHubError.http(http.statusCode, detail)
        }
    }

    nonisolated private static func isPullRequestURL(_ url: URL, forOwnerRepo ownerRepo: String) -> Bool {
        guard isGitHubHTTPS(url), url.host?.lowercased() == "github.com",
              MergeRequestLink(url: url)?.forge == .github else {
            return false
        }
        let repoParts = ownerRepo.split(separator: "/").map(String.init)
        let linkParts = url.pathComponents.filter { $0 != "/" }
        guard repoParts.count == 2, linkParts.count >= 4 else { return false }
        return linkParts[0].caseInsensitiveCompare(repoParts[0]) == .orderedSame
            && linkParts[1].caseInsensitiveCompare(repoParts[1]) == .orderedSame
    }

    nonisolated private static func findOpenPullRequestURL(
        ownerRepo: String,
        head: String,
        base: String,
        token: String,
        transport: SendableTransport
    ) async throws -> URL? {
        guard let owner = ownerRepo.split(separator: "/").first.map(String.init),
              var components = URLComponents(string: "https://api.github.com/repos/\(ownerRepo)/pulls") else {
            return nil
        }
        let qualifiedHead = head.contains(":") ? head : "\(owner):\(head)"
        components.queryItems = [
            URLQueryItem(name: "state", value: "open"),
            URLQueryItem(name: "head", value: qualifiedHead),
            URLQueryItem(name: "base", value: base),
        ]
        guard let url = components.url, isGitHubHTTPS(url) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("Ensembyte", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count <= 1_048_576,
              let prs = try? JSONDecoder().decode([PullRequestResponse].self, from: data) else {
            return nil
        }
        return prs.first { isPullRequestURL($0.html_url, forOwnerRepo: ownerRepo) }?.html_url
    }
}

@MainActor
struct GitHubCredentialStorage {
    var read: (String) throws -> String?
    var write: (String, String?) throws -> Void

    static let keychain = keychain(service: AppInfo.name)
    static let appKeychain = keychain(service: "Ensembyte")

    private static func keychain(service: String) -> Self {
        Self(read: { account in
            guard !CaptureRun.isEnabled else { return nil }
            do { return try APIKeychain.readChecked(account, service: service) }
            catch { throw GitHubError.keychain }
        }, write: { account, value in
            guard !CaptureRun.isEnabled else { throw GitHubError.keychain }
            let succeeded: Bool
            if let value {
                succeeded = APIKeychain.set(value, account: account, service: service)
            } else {
                succeeded = APIKeychain.deleteChecked(account, service: service)
            }
            guard succeeded else { throw GitHubError.keychain }
        })
    }
}

struct GitHubCredentials {
    static let account = "GitHub Token"
    private static let tokenPrefix = "ensembyte-github-token-v1:"

    let storage: GitHubCredentialStorage
    let cliToken: @MainActor () async -> String?

    init(storage: GitHubCredentialStorage, cliToken: @escaping @MainActor () async -> String?) {
        self.storage = storage
        self.cliToken = cliToken
    }

    @MainActor
    static let local = Self(storage: .keychain, cliToken: readCLIToken)

    @MainActor
    func storedToken() throws -> GitHubAccessToken? {
        guard let raw = try storage.read(Self.account), !raw.isEmpty else { return nil }
        guard raw.hasPrefix(Self.tokenPrefix) else { return GitHubAccessToken(value: raw) }
        let data = Data(raw.dropFirst(Self.tokenPrefix.count).utf8)
        guard let token = try? JSONDecoder().decode(GitHubAccessToken.self, from: data) else {
            throw GitHubError.keychain
        }
        return token
    }

    @MainActor
    func store(_ token: GitHubAccessToken) throws {
        let data = try JSONEncoder().encode(token)
        try storage.write(Self.account, Self.tokenPrefix + String(decoding: data, as: UTF8.self))
    }

    @MainActor
    func remove(ifMatching token: GitHubAccessToken) throws {
        guard try storedToken() == token else { return }
        try storage.write(Self.account, nil)
    }

    private static func readCLIToken() async -> String? {
        guard !CaptureRun.isEnabled else { return nil }
        // Resolve the user's gh account independently of the token Ensembyte injects into Git.
        var environment = LoginEnvironment.withoutOverlay
        environment["GH_TOKEN"] = nil
        environment["GITHUB_TOKEN"] = nil
        guard let result = try? await Shell.run(tool: "gh", ["auth", "token", "--hostname", "github.com"],
                                                in: URL(fileURLWithPath: LoginEnvironment.homeDirectory),
                                                environment: environment, timeout: 8),
              result.succeeded, !result.trimmedOutput.isEmpty else { return nil }
        return result.trimmedOutput
    }

    /// Supplies the credential helper and token for app-owned GitHub operations.
    static func environment(token: String) -> [String: String] {
        [
            "GH_TOKEN": token,
            "GIT_CONFIG_COUNT": "2",
            "GIT_CONFIG_KEY_0": "credential.https://github.com.helper",
            "GIT_CONFIG_VALUE_0": "",
            "GIT_CONFIG_KEY_1": "credential.https://github.com.helper",
            "GIT_CONFIG_VALUE_1": "!f() { test \"$1\" = get || return 0; echo username=x-access-token; echo \"password=$GH_TOKEN\"; }; f",
        ]
    }

    /// The stored overlay for a signed-in person. Author variables are absent,
    /// so the commit stays theirs. LoginEnvironment adds the co-author hook.
    static func humanOverlay(token: String) -> [String: String] {
        environment(token: token)
    }

    /// The stored overlay while ensembyte[bot] is connected: the credential
    /// block plus the bot's author and committer. The login environment is
    /// not copied, so disconnect can drop the author by storing `humanOverlay`.
    static func botOverlay(token: String) -> [String: String] {
        environment(token: token).merging(botAuthorIdentity()) { _, new in new }
    }

    /// The four variables that author and commit as ensembyte[bot]. Only the bot overlay carries them.
    static func botAuthorIdentity() -> [String: String] {
        [
            "GIT_AUTHOR_NAME": GitHubAppIdentity.botLogin,
            "GIT_AUTHOR_EMAIL": GitHubAppIdentity.botNoreply,
            "GIT_COMMITTER_NAME": GitHubAppIdentity.botLogin,
            "GIT_COMMITTER_EMAIL": GitHubAppIdentity.botNoreply,
        ]
    }
}

enum GitHubClone {
    static func clone(_ fullName: String, into destination: URL, token: GitHubAccessToken?) async throws {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var environment = LoginEnvironment.gitHub
        if let token, token.isUsable(at: Date()) {
            environment.merge(GitHubCredentials.environment(token: token.value)) { _, new in new }
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        let result: ShellResult
        do {
            result = try await Shell.run(LoginEnvironment.git,
                                         ["clone", "--", "https://github.com/\(fullName).git", destination.path],
                                         in: parent, environment: environment, timeout: 1800)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitHubError.cloneFailed("Git could not start the clone.")
        }
        guard result.succeeded else {
            let secrets = ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"]
                .compactMap { environment[$0] }
            let safeOutput = GitHubError.redact(result.errorOutput, secrets: secrets)
            let message = safeOutput.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .last { !$0.isEmpty } ?? "git clone failed (exit \(result.status))"
            throw GitHubError.cloneFailed(message)
        }
    }

    static func configureIdentity(at repository: URL, user: GitHubUser) async {
        guard let result = try? await Shell.run(LoginEnvironment.git, ["config", "--global", "user.email"], in: repository),
              result.trimmedOutput.isEmpty else { return }
        _ = try? await Shell.run(LoginEnvironment.git, ["config", "user.name", user.name ?? user.login], in: repository)
        _ = try? await Shell.run(LoginEnvironment.git,
                                 ["config", "user.email", "\(user.id)+\(user.login)@users.noreply.github.com"], in: repository)
    }

    static func originURL(at directory: URL) async -> String? {
        guard let result = try? await Shell.run(LoginEnvironment.git, ["remote", "get-url", "origin"], in: directory),
              result.succeeded, !result.trimmedOutput.isEmpty else { return nil }
        return result.trimmedOutput
    }
}
