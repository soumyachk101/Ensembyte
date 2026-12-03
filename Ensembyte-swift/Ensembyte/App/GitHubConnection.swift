/**
 * [INPUT]: Uses GitHubAPI, GitHubCredentials, GitHubAppAuth, and the login environment.
 * [OUTPUT]: Publishes GitHub connection state and installs date-checked human and bot overlays.
 * [POS]: Coordinates credential ownership, Keychain persistence, and GitHub UI in the App layer.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation
import Observation

@MainActor
@Observable
final class GitHubConnection {
    static let shared: GitHubConnection = {
        let api = GitHubAPI()
        return GitHubConnection(api: api, credentials: .local, appAuth: GitHubAppAuth(storage: .appKeychain, api: api),
                                defaults: .standard)
    }()

    enum Phase: Equatable {
        case checking, disconnected, connecting, awaitingBrowser(GitHubDeviceCode), connected
    }

    private(set) var phase: Phase = .checking
    private(set) var user: GitHubUser?
    private(set) var source: GitHubTokenSource?
    private(set) var repositories: [GitHubRepository] = []
    private(set) var cliIsSignedIn = false
    private(set) var cloningFullName: String?
    var errorMessage: String?

    private(set) var botInstallations: [GitHubAppInstallation] = []
    private(set) var botKeyConfigured = false
    private(set) var botUser: GitHubUser?
    private(set) var botErrorMessage: String?
    var botConnected: Bool { botUser != nil }

    private let api: GitHubAPI
    private let credentials: GitHubCredentials
    private let appAuth: GitHubAppAuth
    private let defaults: UserDefaults
    private let now: () -> Date
    private let setOverlay: (@escaping @Sendable (Date) -> [String: String]) -> Void

    private struct HumanSession: Equatable {
        let id = UUID()
        let token: GitHubAccessToken
        let source: GitHubTokenSource
    }

    @ObservationIgnored private var human: HumanSession?
    @ObservationIgnored private var bot: GitHubAccessToken?
    @ObservationIgnored private var signInTask: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var connectionGeneration = UUID()
    @ObservationIgnored private var botGeneration = UUID()
    private var repositoryLoad: UUID?
    private var storedBotInstallationID: Int?
    private var storedCloneDirectory: URL

    init(api: GitHubAPI, credentials: GitHubCredentials, appAuth: GitHubAppAuth,
         defaults: UserDefaults, now: @escaping () -> Date = Date.init,
         setOverlay: @escaping (@escaping @Sendable (Date) -> [String: String]) -> Void = { LoginEnvironment.setOverlay($0) }) {
        self.api = api
        self.credentials = credentials
        self.appAuth = appAuth
        self.defaults = defaults
        self.now = now
        self.setOverlay = setOverlay
        storedBotInstallationID = defaults.object(forKey: "GitHubBotInstallationID") as? Int
        if let path = defaults.string(forKey: "GitHubCloneDirectory") {
            storedCloneDirectory = URL(fileURLWithPath: path).standardizedFileURL
        } else {
            storedCloneDirectory = URL(fileURLWithPath: LoginEnvironment.homeDirectory).appendingPathComponent("Developer")
        }
    }

    var botInstallationID: Int? {
        get { storedBotInstallationID }
        set {
            guard storedBotInstallationID != newValue else { return }
            clearBotOverlay()
            storedBotInstallationID = newValue
            if let newValue {
                defaults.set(newValue, forKey: "GitHubBotInstallationID")
            } else {
                defaults.removeObject(forKey: "GitHubBotInstallationID")
            }
        }
    }

    var cloneDirectory: URL {
        get { storedCloneDirectory }
        set {
            storedCloneDirectory = newValue.standardizedFileURL
            defaults.set(storedCloneDirectory.path, forKey: "GitHubCloneDirectory")
        }
    }

    var isConnected: Bool { phase == .connected }
    var isLoadingRepositories: Bool { repositoryLoad != nil }
    var canSignInWithBrowser: Bool { !GitHubAPI.clientID.isEmpty }

    @discardableResult
    func start() -> Task<Void, Never>? {
        guard phase == .checking else { return nil }
        guard !CaptureRun.isEnabled else {
            phase = .disconnected
            return nil
        }
        let generation = connectionGeneration
        do {
            if let stored = try credentials.storedToken() {
                if stored.isUsable(at: now()) {
                    let session = HumanSession(token: stored, source: .ensembyte)
                    human = session
                    source = session.source
                    if let data = defaults.data(forKey: "GitHubUser") {
                        user = try? JSONDecoder().decode(GitHubUser.self, from: data)
                    }
                    phase = .connected
                    publishOverlay()
                    signInTask = Task { await validateStoredSession(session) }
                    return signInTask
                }
                try credentials.remove(ifMatching: stored)
                defaults.removeObject(forKey: "GitHubUser")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        if !defaults.bool(forKey: "GitHubCLIDeclined") {
            signInTask = Task { await connectCLI(generation: generation, reportFailure: false) }
            return signInTask
        }
        phase = .disconnected
        return nil
    }

    private func validateStoredSession(_ session: HumanSession) async {
        do {
            let account = try await api.user(token: session.token)
            guard !Task.isCancelled, human == session else { return }
            guard session.token.isUsable(at: now()) else {
                forgetHuman(session, error: .credentialExpired)
                return
            }
            remember(account, source: session.source)
        } catch GitHubError.unauthorized {
            guard !Task.isCancelled else { return }
            forgetHuman(session, error: .unauthorized)
        } catch GitHubError.credentialExpired {
            forgetHuman(session, error: .credentialExpired)
        } catch {
            // The saved account remains available while the token is unexpired.
        }
    }

    private func remember(_ account: GitHubUser, source: GitHubTokenSource) {
        user = account
        if source == .ensembyte, let data = try? JSONEncoder().encode(account) {
            defaults.set(data, forKey: "GitHubUser")
        }
    }

    private func finish(token: GitHubAccessToken, user: GitHubUser, source: GitHubTokenSource) throws {
        guard token.isUsable(at: now()) else { throw GitHubError.credentialExpired }
        if source == .ensembyte { try credentials.store(token) }
        human = HumanSession(token: token, source: source)
        self.source = source
        repositories = []
        repositoryLoad = nil
        remember(user, source: source)
        errorMessage = nil
        phase = .connected
        publishOverlay()
    }

    func signInWithBrowser() {
        guard canSignInWithBrowser else { return }
        let generation = beginSignIn()
        signInTask = Task {
            do {
                let code = try await api.startDeviceFlow()
                try Task.checkCancellation()
                guard connectionGeneration == generation else { return }
                phase = .awaitingBrowser(code)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code.userCode, forType: .string)
                NSWorkspace.shared.open(code.verificationURI)
                let token = try await api.awaitDeviceToken(code)
                let account = try await api.user(token: token)
                try Task.checkCancellation()
                guard connectionGeneration == generation else { return }
                try finish(token: token, user: account, source: .ensembyte)
            } catch {
                guard connectionGeneration == generation else { return }
                endSignIn()
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
        }
    }

    private func beginSignIn() -> UUID {
        cancelSignIn()
        phase = .connecting
        errorMessage = nil
        return connectionGeneration
    }

    private func endSignIn() {
        phase = human == nil ? .disconnected : .connected
    }

    func cancelSignIn() {
        signInTask?.cancel()
        signInTask = nil
        connectionGeneration = UUID()
        endSignIn()
    }

    func connect(token: String) async {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let generation = beginSignIn()
        let token = GitHubAccessToken(value: value)
        let previous = human
        do {
            let account = try await api.user(token: token)
            try Task.checkCancellation()
            guard connectionGeneration == generation else { return }
            try finish(token: token, user: account, source: .ensembyte)
        } catch {
            guard connectionGeneration == generation else { return }
            if let previous, previous.token.value == token.value, error as? GitHubError == .unauthorized {
                forgetHuman(previous, error: .unauthorized)
            } else {
                errorMessage = error.localizedDescription
            }
            endSignIn()
        }
    }

    func useGitHubCLI() async {
        let generation = beginSignIn()
        defaults.removeObject(forKey: "GitHubCLIDeclined")
        await connectCLI(generation: generation, reportFailure: true)
    }

    private func connectCLI(generation: UUID, reportFailure: Bool) async {
        let value = await credentials.cliToken()
        guard !Task.isCancelled, connectionGeneration == generation else { return }
        guard let value, !value.isEmpty else {
            endSignIn()
            cliIsSignedIn = false
            if reportFailure { errorMessage = "The GitHub CLI is not signed in. Run gh auth login first." }
            return
        }
        let token = GitHubAccessToken(value: value)
        let previous = human
        do {
            let account = try await api.user(token: token)
            guard !Task.isCancelled, connectionGeneration == generation else { return }
            try finish(token: token, user: account, source: .githubCLI)
            cliIsSignedIn = true
        } catch {
            guard !Task.isCancelled, connectionGeneration == generation else { return }
            if error as? GitHubError == .unauthorized {
                cliIsSignedIn = false
                if let previous, previous.source == .githubCLI, previous.token == token {
                    forgetHuman(previous, error: .unauthorized)
                }
            }
            endSignIn()
            if reportFailure { errorMessage = error.localizedDescription }
        }
    }

    func disconnect() {
        cancelSignIn()
        errorMessage = nil
        if let session = human {
            if session.source == .githubCLI { defaults.set(true, forKey: "GitHubCLIDeclined") }
            forgetHuman(session)
        }
        if bot != nil {
            disconnectBot()
        } else {
            clearBotOverlay()
        }
    }

    private func forgetHuman(_ session: HumanSession, error: GitHubError? = nil) {
        guard human == session else { return }
        errorMessage = error?.localizedDescription
        if session.source == .ensembyte {
            do { try credentials.remove(ifMatching: session.token) }
            catch { errorMessage = error.localizedDescription }
            defaults.removeObject(forKey: "GitHubUser")
        } else if error == .unauthorized {
            cliIsSignedIn = false
            GitHubAuth.invalidateOnAuthFailure()
        }
        human = nil
        user = nil
        source = nil
        repositories = []
        repositoryLoad = nil
        if phase == .connected { phase = .disconnected }
        publishOverlay()
    }

    private func publishOverlay() {
        let humanToken = human?.token
        let botToken = bot
        setOverlay { date in
            if let botToken, botToken.isUsable(at: date) {
                return GitHubCredentials.botOverlay(token: botToken.value)
            }
            if let humanToken, humanToken.isUsable(at: date) {
                return GitHubCredentials.humanOverlay(token: humanToken.value)
            }
            return [:]
        }

        expiryTask?.cancel()
        expiryTask = nil
        guard let nextExpiry = [humanToken?.expiresAt, botToken?.expiresAt].compactMap({ $0 }).min() else { return }
        let seconds = max(0, nextExpiry.timeIntervalSince(now()))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return }
            self?.expireCredentials()
        }
    }

    private func expireCredentials() {
        let date = now()
        if let bot, !bot.isUsable(at: date) {
            clearBotOverlay()
        }
        if let human, !human.token.isUsable(at: date) {
            forgetHuman(human, error: .credentialExpired)
        }
    }

    func refreshBotKeyStatus() {
        do {
            botKeyConfigured = try appAuth.hasStoredKey()
            if !botKeyConfigured, bot != nil { clearBotOverlay() }
        } catch {
            botKeyConfigured = false
            clearBotOverlay()
            botErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    func saveBotKey(_ pem: String) -> Bool {
        guard !pem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return changeBotKey(pem)
    }

    func removeBotKey() {
        changeBotKey(nil)
    }

    @discardableResult
    private func changeBotKey(_ pem: String?) -> Bool {
        do {
            try appAuth.setKeychainKey(pem)
            clearBotOverlay()
            botInstallations = []
            botKeyConfigured = pem != nil
            botErrorMessage = nil
            return true
        } catch {
            botErrorMessage = error.localizedDescription
            return false
        }
    }

    func loadBotInstallations() async {
        let generation = botGeneration
        botErrorMessage = nil
        do {
            let loaded = try await appAuth.listInstallations()
            guard !Task.isCancelled, botGeneration == generation else { return }
            botKeyConfigured = true
            botInstallations = loaded
            if let id = botInstallationID, !loaded.contains(where: { $0.id == id }) {
                botInstallationID = nil
            }
        } catch {
            guard !Task.isCancelled, botGeneration == generation else { return }
            reportBotError(error)
        }
    }

    func connectBot() async {
        if botInstallationID == nil, botInstallations.isEmpty {
            let generation = botGeneration
            await loadBotInstallations()
            guard !Task.isCancelled, botGeneration == generation else { return }
        }
        if botInstallations.count == 1, botInstallationID == nil {
            botInstallationID = botInstallations.first?.id
        }
        guard let id = botInstallationID else { return }
        let generation = UUID()
        botGeneration = generation
        botErrorMessage = nil
        do {
            let token = try await appAuth.installationAccessToken(id: id)
            guard !Task.isCancelled, botGeneration == generation else { return }
            guard token.isUsable(at: now()) else { throw GitHubError.credentialExpired }
            botKeyConfigured = true
            bot = token
            botUser = GitHubUser(id: GitHubAppIdentity.botUserID, login: GitHubAppIdentity.botLogin, name: nil, avatarURL: nil)
            publishOverlay()
        } catch {
            guard !Task.isCancelled, botGeneration == generation else { return }
            reportBotError(error)
        }
    }

    private func reportBotError(_ error: Error) {
        switch error as? GitHubError {
        case .appKeyMissing, .keychain:
            botKeyConfigured = false
            botInstallations = []
            clearBotOverlay()
        case .appKeyInvalid, .credentialChanged, .credentialExpired, .unauthorized, .notFound:
            clearBotOverlay()
        default:
            break
        }
        botErrorMessage = error.localizedDescription
    }

    func disconnectBot() {
        clearBotOverlay()
        botErrorMessage = nil
        guard let id = storedBotInstallationID else { return }
        do { try appAuth.removeBotToken(id: id) }
        catch { botErrorMessage = error.localizedDescription }
    }

    private func clearBotOverlay() {
        botGeneration = UUID()
        bot = nil
        botUser = nil
        publishOverlay()
    }

    func refreshCLIStatus() async {
        let generation = connectionGeneration
        let available = (await credentials.cliToken()) != nil
        guard connectionGeneration == generation else { return }
        cliIsSignedIn = available
    }

    func loadRepositories(force: Bool = false) async {
        expireCredentials()
        guard let session = human, repositoryLoad == nil, force || repositories.isEmpty else { return }
        let load = UUID()
        repositoryLoad = load
        defer { if repositoryLoad == load { repositoryLoad = nil } }
        do {
            let loaded = try await api.repositories(token: session.token)
            guard !Task.isCancelled, human == session else { return }
            guard session.token.isUsable(at: now()) else {
                forgetHuman(session, error: .credentialExpired)
                return
            }
            repositories = loaded
        } catch {
            guard !Task.isCancelled, human == session else { return }
            switch error as? GitHubError {
            case .unauthorized: forgetHuman(session, error: .unauthorized)
            case .credentialExpired: forgetHuman(session, error: .credentialExpired)
            default: errorMessage = error.localizedDescription
            }
        }
    }

    func clone(_ fullName: String, model: AppModel) async throws -> Project {
        let name = String(fullName.split(separator: "/").last ?? Substring(fullName))
        let directory = cloneDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var destination = directory.appendingPathComponent(name)
        cloningFullName = fullName
        defer { cloningFullName = nil }
        if FileManager.default.fileExists(atPath: destination.path) {
            if let origin = await GitHubClone.originURL(at: destination),
               GitHubRepoReference.fullName(from: origin)?.caseInsensitiveCompare(fullName) == .orderedSame {
                return model.addProject(at: destination)
            }
            var suffix = 2
            repeat {
                destination = directory.appendingPathComponent("\(name)-\(suffix)")
                suffix += 1
            } while FileManager.default.fileExists(atPath: destination.path)
        }
        expireCredentials()
        let account = user
        try await GitHubClone.clone(fullName, into: destination, token: human?.token)
        if let account {
            await GitHubClone.configureIdentity(at: destination, user: account)
        }
        return model.addProject(at: destination)
    }
}
