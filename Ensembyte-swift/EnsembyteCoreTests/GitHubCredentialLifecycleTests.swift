/**
 * [INPUT]: Uses GitHubConnection, GitHubAPI, GitHubAppAuth, GitHubCredentials, and Shell.
 * [OUTPUT]: Covers credential storage, expiry, rejection, and replacement with local fixtures.
 * [POS]: Runs in EnsembyteCoreTests without live HTTP, Keychain, or GitHub CLI credentials.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

final class GitHubCredentialLifecycleTests: XCTestCase {
    @MainActor
    func testDeviceExpiryRoundTripsAndLegacyTokenRemainsReadable() async throws {
        let fixture = Fixture()
        fixture.storage.values[GitHubCredentials.account] = "fixture-legacy-user"
        XCTAssertEqual(try fixture.credentials.storedToken()?.value, "fixture-legacy-user")
        XCTAssertNil(try fixture.credentials.storedToken()?.expiresAt)

        let api = fixture.api { request in
            XCTAssertEqual(request.url?.path, "/login/oauth/access_token")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return Self.response(request, body: #"{"access_token":"fixture-device-token","expires_in":60}"#)
        }
        let code = GitHubDeviceCode(deviceCode: "fixture-device-code", userCode: "TEST-CODE",
                                    verificationURI: URL(string: "https://github.com/login/device")!,
                                    expiresIn: 90, interval: 5)
        let token = try await api.awaitDeviceToken(code, sleep: { _ in })
        XCTAssertEqual(token.expiresAt, fixture.now.addingTimeInterval(60))
        try fixture.credentials.store(token)
        XCTAssertEqual(try fixture.credentials.storedToken(), token)

        fixture.now = fixture.now.addingTimeInterval(60)
        let connection = fixture.connection(api: fixture.api { request in
            XCTFail("An expired credential reached \(request.url!.path).")
            return Self.response(request, status: 401)
        })
        connection.start()
        XCTAssertFalse(connection.isConnected)
        XCTAssertTrue(fixture.currentOverlay.isEmpty)
        XCTAssertNil(try fixture.credentials.storedToken())
    }

    @MainActor
    func testMissingAppKeySkipsLegacyCacheAndHTTP() async {
        let fixture = Fixture()
        fixture.storage.values["GitHub Bot App Token"] =
            #"{"byInstallation":{"7":{"token":"fixture-legacy-bot","expiresAt":4102444800}}}"#
        let app = fixture.appAuth(api: fixture.api { request in
            XCTFail("A missing App key reached \(request.url!.path).")
            return Self.response(request, status: 401)
        })
        do {
            _ = try await app.installationAccessToken(id: 7)
            XCTFail("A missing App key produced an installation credential.")
        } catch {
            XCTAssertEqual(error as? GitHubError, .appKeyMissing)
        }
        XCTAssertEqual(fixture.storage.reads, [GitHubAppAuth.keychainKeyAccount])
    }

    @MainActor
    func testInstallationCacheScopesKeyAndInstallationAndHonorsExpiry() async throws {
        let fixture = Fixture()
        var requests = 0
        let api = fixture.api { request in
            requests += 1
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-jwt")
            let install = request.url!.pathComponents.dropLast().last!
            let expiry = ISO8601DateFormatter().string(from: fixture.now.addingTimeInterval(600))
            return Self.response(request, body: """
                {"token":"fixture-bot-\(install)-\(requests)","expires_at":"\(expiry)"}
                """)
        }
        let app = fixture.appAuth(api: api)
        try app.setKeychainKey("fixture-key-a")
        let first = try await app.installationAccessToken(id: 7)
        let second = try await app.installationAccessToken(id: 8)
        let cached = try await fixture.appAuth(api: api).installationAccessToken(id: 7)
        XCTAssertEqual(first, cached)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(requests, 2)

        fixture.now = fixture.now.addingTimeInterval(600)
        let renewed = try await app.installationAccessToken(id: 7)
        XCTAssertNotEqual(renewed, first)
        try app.setKeychainKey("fixture-key-b")
        let replaced = try await app.installationAccessToken(id: 7)
        XCTAssertNotEqual(replaced, renewed)
        try app.setKeychainKey("fixture-key-a")
        let restoredKey = try await app.installationAccessToken(id: 7)
        XCTAssertNotEqual(restoredKey, renewed)
        XCTAssertEqual(requests, 5)
    }

    @MainActor
    func testStoredToken401ClearsOnlyItsStorageAndOverlay() async throws {
        let fixture = Fixture()
        try fixture.credentials.store(.init(value: "fixture-stored-user"))
        fixture.storage.values["GitHub Update Token"] = "fixture-update"
        fixture.storage.values["DeepSeek API Key"] = "fixture-provider"
        let api = fixture.api { request in
            if request.url?.path == "/user" {
                return Self.response(request, body: Self.userJSON)
            }
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-stored-user")
            return Self.response(request, status: 401)
        }
        let connection = fixture.connection(api: api)
        connection.start()
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-stored-user")
        await connection.loadRepositories(force: true)

        XCTAssertFalse(connection.isConnected)
        XCTAssertNil(try fixture.credentials.storedToken())
        XCTAssertEqual(fixture.storage.values["GitHub Update Token"], "fixture-update")
        XCTAssertEqual(fixture.storage.values["DeepSeek API Key"], "fixture-provider")
        XCTAssertTrue(fixture.currentOverlay.isEmpty)
    }

    @MainActor
    func testCLICredential401PreservesCLIConfigurationAndStoredToken() async throws {
        let fixture = Fixture()
        fixture.storage.values["fixture-cli-config"] = "fixture-cli"
        try fixture.credentials.store(.init(value: "fixture-stored-user"))
        let api = fixture.api { request in
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-cli")
            return request.url?.path == "/user"
                ? Self.response(request, body: Self.userJSON)
                : Self.response(request, status: 401)
        }
        let connection = fixture.connection(api: api)
        await connection.useGitHubCLI()
        XCTAssertEqual(connection.source, .githubCLI)
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-cli")
        let writes = fixture.storage.writes
        await connection.loadRepositories(force: true)

        XCTAssertFalse(connection.isConnected)
        XCTAssertEqual(try fixture.credentials.storedToken()?.value, "fixture-stored-user")
        XCTAssertEqual(fixture.storage.values["fixture-cli-config"], "fixture-cli")
        XCTAssertEqual(fixture.storage.writes, writes)
        XCTAssertFalse(fixture.defaults.bool(forKey: "GitHubCLIDeclined"))
        XCTAssertTrue(fixture.currentOverlay.isEmpty)
    }

    @MainActor
    func testStale401CannotClearReplacementCredential() async throws {
        let fixture = Fixture()
        let gate = ResponseGate()
        let api = fixture.api { request in
            if request.url?.path == "/user" { return Self.response(request, body: Self.userJSON) }
            await gate.pause()
            return Self.response(request, status: 401)
        }
        let connection = fixture.connection(api: api)
        await connection.connect(token: "fixture-old-user")
        let oldRequest = Task { await connection.loadRepositories(force: true) }
        await gate.waitUntilPaused()
        await connection.connect(token: "fixture-new-user")
        gate.resume()
        await oldRequest.value

        XCTAssertTrue(connection.isConnected)
        XCTAssertEqual(try fixture.credentials.storedToken()?.value, "fixture-new-user")
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-new-user")
    }

    @MainActor
    func testAppKeyRemovalDiscardsInflightBotAndRestoresHumanOverlay() async throws {
        let fixture = Fixture()
        let gate = ResponseGate()
        let api = fixture.api { request in
            if request.url?.path == "/user" { return Self.response(request, body: Self.userJSON) }
            await gate.pause()
            return Self.response(request, body: Self.botJSON)
        }
        let app = fixture.appAuth(api: api)
        let connection = fixture.connection(api: api, appAuth: app)
        await connection.connect(token: "fixture-human")
        try app.setKeychainKey("fixture-app-key")
        connection.botInstallationID = 7
        let task = Task { await connection.connectBot() }
        await gate.waitUntilPaused()
        connection.removeBotKey()
        gate.resume()
        await task.value

        XCTAssertFalse(connection.botConnected)
        XCTAssertFalse(try app.hasStoredKey())
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-human")
        XCTAssertNil(fixture.currentOverlay["GIT_AUTHOR_NAME"])
        XCTAssertFalse(fixture.storage.writes.contains { $0 != GitHubAppAuth.keychainKeyAccount && $0 != GitHubCredentials.account
            && fixture.storage.values[$0] != nil })
    }

    @MainActor
    func testBotOverlayFallsBackAtExpiryAndOnKeyRemoval() async throws {
        let fixture = Fixture()
        let api = fixture.api { request in
            if request.url?.path == "/user" { return Self.response(request, body: Self.userJSON) }
            return Self.response(request, body: Self.botJSON)
        }
        let app = fixture.appAuth(api: api)
        let connection = fixture.connection(api: api, appAuth: app)
        await connection.connect(token: "fixture-human")
        try app.setKeychainKey("fixture-app-key")
        connection.botInstallationID = 7
        await connection.connectBot()
        XCTAssertTrue(connection.botConnected)
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-bot")
        XCTAssertNotNil(fixture.currentOverlay["GIT_AUTHOR_NAME"])

        fixture.now = Self.botExpiry
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-human")
        XCTAssertNil(fixture.currentOverlay["GIT_AUTHOR_NAME"])
        connection.removeBotKey()
        XCTAssertFalse(connection.botConnected)
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-human")
    }

    @MainActor
    func testInstallationListRejectionDiscardsCachedBotToken() async throws {
        let fixture = Fixture()
        var mints = 0
        let api = fixture.api { request in
            if request.url?.path == "/app/installations" {
                return Self.response(request, status: 401)
            }
            mints += 1
            return Self.response(request, body: Self.botJSON)
        }
        let app = fixture.appAuth(api: api)
        try app.setKeychainKey("fixture-app-key")
        _ = try await app.installationAccessToken(id: 7)
        do {
            _ = try await app.listInstallations()
            XCTFail("The rejected installation request should fail.")
        } catch {
            XCTAssertEqual(error as? GitHubError, .unauthorized)
        }
        _ = try await app.installationAccessToken(id: 7)
        XCTAssertEqual(mints, 2, "A rejected app credential must invalidate the cached token.")
    }

    @MainActor
    func testStaleInstallationListRejectionKeepsReplacementKeyCache() async throws {
        let fixture = Fixture()
        let gate = ResponseGate()
        var mints = 0
        let api = fixture.api { request in
            if request.url?.path == "/app/installations" {
                await gate.pause()
                return Self.response(request, status: 401)
            }
            mints += 1
            return Self.response(request, body: Self.botJSON)
        }
        let app = fixture.appAuth(api: api)
        try app.setKeychainKey("fixture-previous-key")
        let oldRequest = Task { try await app.listInstallations() }
        await gate.waitUntilPaused()
        try app.setKeychainKey("fixture-replacement-key")
        _ = try await app.installationAccessToken(id: 7)
        gate.resume()
        do {
            _ = try await oldRequest.value
            XCTFail("A rejection from a replaced key must be treated as stale.")
        } catch {
            XCTAssertEqual(error as? GitHubError, .credentialChanged)
        }
        _ = try await app.installationAccessToken(id: 7)
        XCTAssertEqual(mints, 1)
    }

    @MainActor
    func testUnrelatedSubprocessDoesNotInheritAppGitHubCredential() async throws {
        LoginEnvironment.setOverlay { _ in GitHubCredentials.humanOverlay(token: "fixture-child-token") }
        defer { LoginEnvironment.setOverlay { _ in [:] } }
        let result = try await Shell.run(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", #"test "$GH_TOKEN" != fixture-child-token"#])
        XCTAssertTrue(result.succeeded)
    }

    @MainActor
    func testConcurrentCacheReadsKeepInstallationIdentity() async throws {
        let fixture = Fixture()
        var mints = 0
        let api = fixture.api { request in
            mints += 1
            let installationID = request.url!.pathComponents[3]
            let body = "{\"token\":\"fixture-bot-\(installationID)\",\"expires_at\":\"2030-01-01T00:00:00Z\"}"
            return Self.response(request, body: body)
        }
        let app = fixture.appAuth(api: api)
        try app.setKeychainKey("fixture-app-key")
        for id in 1...4 {
            _ = try await app.installationAccessToken(id: id)
        }

        let mismatches = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<2_000 {
                let id = index % 4 + 1
                group.addTask {
                    let token = try? await app.installationAccessToken(id: id)
                    return token?.value != "fixture-bot-\(id)"
                }
            }
            var count = 0
            for await mismatch in group where mismatch {
                count += 1
            }
            return count
        }
        XCTAssertEqual(mismatches, 0)
        XCTAssertEqual(mints, 4)
    }

    @MainActor
    func testOfflineValidationKeepsUnexpiredStoredCredential() async throws {
        let fixture = Fixture()
        let token = GitHubAccessToken(value: "fixture-offline-user", expiresAt: fixture.now.addingTimeInterval(600))
        try fixture.credentials.store(token)
        let gate = ResponseGate()
        let connection = fixture.connection(api: fixture.api { _ in
            await gate.pause()
            throw URLError(.notConnectedToInternet)
        })
        let validation = connection.start()
        await gate.waitUntilPaused()
        gate.resume()
        await validation?.value
        XCTAssertTrue(connection.isConnected)
        XCTAssertEqual(try fixture.credentials.storedToken(), token)
        XCTAssertEqual(fixture.currentOverlay["GH_TOKEN"], "fixture-offline-user")
    }

    private static let userJSON = #"{"id":123,"login":"fixture-user"}"#
    private static let botJSON = #"{"token":"fixture-bot","expires_at":"2030-01-01T00:00:00Z"}"#
    private static let botExpiry = Date(timeIntervalSince1970: 1_893_456_000)

    private static func response(_ request: URLRequest, status: Int = 200, body: String = "{}") -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    @MainActor
    private final class Fixture {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let storage = MemoryStorage()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        var overlay: @Sendable (Date) -> [String: String] = { _ in [:] }

        var currentOverlay: [String: String] { overlay(now) }

        var credentials: GitHubCredentials {
            GitHubCredentials(storage: storage.adapter, cliToken: { self.storage.values["fixture-cli-config"] })
        }

        func api(transport: @escaping GitHubAPI.Transport) -> GitHubAPI {
            GitHubAPI(now: { self.now }, transport: transport)
        }

        func appAuth(api: GitHubAPI) -> GitHubAppAuth {
            GitHubAppAuth(storage: storage.adapter, api: api, now: { self.now }, sign: { _, _ in "fixture-jwt" })
        }

        func connection(api: GitHubAPI, appAuth: GitHubAppAuth? = nil) -> GitHubConnection {
            defaults.set(true, forKey: "GitHubCLIDeclined")
            return GitHubConnection(api: api, credentials: credentials, appAuth: appAuth ?? self.appAuth(api: api),
                                    defaults: defaults, now: { self.now }, setOverlay: { self.overlay = $0 })
        }
    }

    @MainActor
    private final class MemoryStorage {
        var values: [String: String] = [:]
        var reads: [String] = []
        var writes: [String] = []

        var adapter: GitHubCredentialStorage {
            GitHubCredentialStorage(read: { account in
                self.reads.append(account)
                return self.values[account]
            }, write: { account, value in
                self.writes.append(account)
                self.values[account] = value
            })
        }
    }

    @MainActor
    private final class ResponseGate {
        private var paused: CheckedContinuation<Void, Never>?
        private var observer: CheckedContinuation<Void, Never>?

        func pause() async {
            await withCheckedContinuation {
                paused = $0
                observer?.resume()
                observer = nil
            }
        }

        func waitUntilPaused() async {
            guard paused == nil else { return }
            await withCheckedContinuation { observer = $0 }
        }

        func resume() {
            paused?.resume()
            paused = nil
        }
    }
}
