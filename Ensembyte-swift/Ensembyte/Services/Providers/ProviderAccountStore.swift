/**
 * [INPUT]: অ্যাকাউন্টের তালিকা, CLI-এর হোম আর লগইন পরিবেশ।
 * [OUTPUT]: সেশনের মালিক বাছে। Codex হোম থেকে workspace-এর হ্যাশ নেয়। Grok শুধু টোকেন দিলে পুরোনো পরিচয় সরায়। নিজের হোমের লক আর লগআউটের সীমানা যাচাই করে।
 * [POS]: সেশন আর টার্মিনালের জন্য অ্যাকাউন্টের নিজস্ব লগইন আলাদা রাখে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation

/// The accounts of every provider that takes more than one, and the home each one runs in.
/// The book is a small JSON file beside the library, never inside it, and holds no secret:
/// a login lives in its account's home (or the Keychain item the CLI keys to that home).
@MainActor
@Observable
final class ProviderAccountStore {
    private(set) var book = ProviderAccountBook()

    @ObservationIgnored private let url: URL

    /// Where added accounts keep their homes: the state folder, whose path has no spaces,
    /// so the variable reads the same in a Terminal command as in a launch.
    nonisolated static let homesDirectory = URL(fileURLWithPath: LoginEnvironment.homeDirectory)
        .appendingPathComponent(AppInfo.stateDirectoryName + "/accounts", isDirectory: true)

    init(url: URL = StoragePaths.root.appendingPathComponent("provider-accounts.json")) {
        self.url = url
        if !CaptureRun.isEnabled,
           let data = try? Data(contentsOf: url),
           let stored = try? JSONDecoder().decode(ProviderAccountBook.self, from: data) {
            book = stored
        }
        // Every provider that takes accounts starts with its CLI's own home, so the login
        // that was there before accounts is the first one and nothing changes for it.
        for provider in ProviderKind.allCases where provider.supportsAccounts {
            if !book.accounts.contains(where: { $0.provider == provider && $0.isDefault }) {
                let account = ProviderAccount(
                    id: Self.defaultAccountID(for: provider), provider: provider, home: nil, addedAt: .distantPast
                )
                book.accounts.insert(account, at: 0)
            }
        }
        // An active id whose account is gone falls back to the default.
        for (key, id) in book.active where !book.accounts.contains(where: { $0.id == id }) {
            book.active[key] = nil
        }
    }

    private static func defaultAccountID(for provider: ProviderKind) -> UUID {
        // Hash only the provider name. The ID must survive a missing account book.
        var bytes = Array(SHA256.hash(data: Data("ensembyte.default-provider-account.\(provider.rawValue)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    func accounts(for provider: ProviderKind) -> [ProviderAccount] {
        book.accounts
            .filter { $0.provider == provider }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.addedAt < rhs.addedAt
            }
    }

    func account(_ id: UUID) -> ProviderAccount? {
        book.accounts.first { $0.id == id }
    }

    /// The account new sessions of a provider start on; nil for providers without accounts.
    func activeAccount(for provider: ProviderKind) -> ProviderAccount? {
        guard provider.supportsAccounts else { return nil }
        let list = accounts(for: provider)
        if let id = book.active[provider.rawValue], let chosen = list.first(where: { $0.id == id }) { return chosen }
        return list.first
    }

    func accountForSession(_ provider: ProviderKind, boundAccountID: UUID?, resuming: Bool) throws -> ProviderAccount? {
        if let boundAccountID {
            guard let owner = account(boundAccountID), owner.provider == provider else {
                throw ProviderError.failed(
                    "This conversation’s \(provider.displayName) account was removed. Start a new chat to use another account."
                )
            }
            return owner
        }
        guard provider.supportsAccounts else { return nil }
        guard resuming else { return activeAccount(for: provider) }
        let configured = accounts(for: provider)
        guard configured.count == 1, let only = configured.first, only.isDefault else {
            throw ProviderError.failed(
                "This conversation predates account ownership. Confirm which \(provider.displayName) account owns it before resuming."
            )
        }
        return only
    }

    /// Conflicting shell credentials/gateway overrides stripped on isolated non-default profiles
    /// so added accounts authenticate with their scoped home credentials instead of shared shell tokens.
    nonisolated static func isolatedAuthEnvironmentKeys(for provider: ProviderKind) -> [String] {
        switch provider {
        case .claude:
            return [
                "ANTHROPIC_AUTH_TOKEN",
                "ANTHROPIC_API_KEY",
                "ANTHROPIC_BASE_URL",
                "CLAUDE_CODE_OAUTH_TOKEN",
                "CLAUDE_CODE_USE_BEDROCK",
                "CLAUDE_CODE_USE_VERTEX",
                "CLAUDE_CODE_USE_FOUNDRY",
            ]
        case .codex:
            return [
                "OPENAI_API_KEY",
                "CODEX_API_KEY",
                "OPENAI_BASE_URL",
            ]
        case .grok:
            return ["XAI_API_KEY", "GROK_API_KEY"]
        default:
            return []
        }
    }

    /// Points the CLI at the account's home. The default account leaves the environment
    /// as the login shell had it; isolated added accounts clear shell auth overrides.
    nonisolated static func apply(_ account: ProviderAccount?, to environment: inout [String: String]) {
        guard let account else { return }
        if !account.isDefault {
            for key in isolatedAuthEnvironmentKeys(for: account.provider) {
                environment.removeValue(forKey: key)
            }
        }
        guard let home = account.home, let variable = account.provider.accountHomeVariable else { return }
        environment[variable] = home
    }

    /// Check the actual launch environment before using it to read the account's principal.
    nonisolated static func hasScopedContinuationHome(_ account: ProviderAccount, in environment: [String: String]) -> Bool {
        guard let variable = account.provider.accountHomeVariable else { return false }
        let configuredHome = environment[variable]
        if let home = account.home {
            return home.hasPrefix("/") && configuredHome == home
        }
        if let configuredHome, !configuredHome.isEmpty {
            return configuredHome.hasPrefix("/")
        }
        return environment["HOME"]?.hasPrefix("/") == true
    }

    /// A fresh home for a new account of `provider`, ready for its sign-in.
    func addAccount(_ provider: ProviderKind, environment: [String: String]) -> ProviderAccount? {
        guard provider.supportsAccounts else { return nil }
        let id = UUID()
        let home = Self.homesDirectory
            .appendingPathComponent(provider.rawValue, isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        let account = ProviderAccount(id: id, provider: provider, home: home.path)
        Self.prepareHome(of: account, environment: environment)
        book.accounts.append(account)
        save()
        return account
    }

    func select(_ id: UUID) {
        guard let account = account(id) else { return }
        book.active[account.provider.rawValue] = account.isDefault ? nil : id
        save()
    }

    func rename(_ id: UUID, to name: String) {
        guard let index = book.accounts.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        book.accounts[index].name = trimmed.isEmpty ? nil : trimmed
        save()
    }

    /// Records who an account turned out to be, once a check has read it.
    func noteIdentity(_ id: UUID, email: String?, plan: String?) {
        guard let index = book.accounts.firstIndex(where: { $0.id == id }) else { return }
        var account = book.accounts[index]
        if account.provider == .grok, email == nil {
            account.email = nil
            account.plan = nil
        } else if let email, !email.isEmpty {
            if AutoSwitchPolicy.normalizedEmail(email) != AutoSwitchPolicy.normalizedEmail(account.email) {
                account.plan = nil
            }
            account.email = email
        }
        if let plan, !plan.isEmpty { account.plan = plan }
        guard account != book.accounts[index] else { return }
        book.accounts[index] = account
        save()
    }

    /// Drops an added account and deletes its home. The default account stays: it is the
    /// CLI's own home, which the app never deletes.
    func remove(_ id: UUID) {
        guard let account = account(id), let home = account.home else { return }
        book.accounts.removeAll { $0.id == id }
        if book.active[account.provider.rawValue] == id { book.active[account.provider.rawValue] = nil }
        save()
        // Only a home the app made is deleted. `removeItem` unlinks the shared entries'
        // symlinks; it never follows them into the default home.
        if Self.ownsHome(of: account) {
            try? FileManager.default.removeItem(atPath: home)
        }
    }

    /// Links every added account's home to what is new in the default home since the last
    /// look: a skill or a session folder made after the account was added.
    func refreshHomes(environment: [String: String]) {
        for account in book.accounts where !account.isDefault {
            Self.prepareHome(of: account, environment: environment)
        }
    }

    private func save() {
        guard !CaptureRun.isEnabled, let data = try? JSONEncoder().encode(book) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - Homes

    // লগআউট আর ফাইল মোছার আগে হোমের মালিকানা মিলিয়ে নাও।
    nonisolated static func ownsHome(of account: ProviderAccount) -> Bool {
        let parent = homesDirectory.appending(path: account.provider.rawValue)
        let expected = parent.appending(path: account.id.uuidString)
        guard account.provider.supportsAccounts, account.home == expected.path else { return false }
        return [parent, expected].allSatisfy {
            (try? FileManager.default.destinationOfSymbolicLink(atPath: $0.path)) == nil
        }
    }

    /// Links the default home's shared entries into the account's home, and gives a new
    /// Claude home a copy of the default `.claude.json` without the login in it, so its MCP
    /// servers and project trust come along while the account stays its own.
    nonisolated static func prepareHome(of account: ProviderAccount, environment: [String: String]) {
        guard let home = account.home, let source = account.provider.defaultAccountHome(in: environment) else { return }
        let manager = FileManager.default
        guard manager.fileExists(atPath: home), home != source else { return }
        let skip = account.provider.accountPrivateEntries
        // আগের সংস্করণের তৈরি লিংকটুকুই বাদ দাও। আসল ফাইল আর অন্য লিংক অক্ষত থাকে।
        guard ownsHome(of: account) else { return }
        for name in skip {
            let link = (home as NSString).appendingPathComponent(name)
            guard (try? manager.destinationOfSymbolicLink(atPath: link)) == (source as NSString).appendingPathComponent(name) else { continue }
            try? manager.removeItem(atPath: link)
        }
        let entries = (try? manager.contentsOfDirectory(atPath: source)) ?? []
        for entry in entries where !skip.contains(entry) {
            let link = (home as NSString).appendingPathComponent(entry)
            // An entry the CLI already made in the account's home (or replaced a link with)
            // stays as it is.
            guard (try? manager.destinationOfSymbolicLink(atPath: link)) == nil, !manager.fileExists(atPath: link) else { continue }
            try? manager.createSymbolicLink(atPath: link, withDestinationPath: (source as NSString).appendingPathComponent(entry))
        }
        if account.provider == .claude {
            seedClaudeConfig(home: home, environment: environment)
        }
    }

    /// Claude keeps its identity, MCP servers and project trust in `.claude.json`: the
    /// default's sits beside `~/.claude`, a relocated home's inside it.
    private nonisolated static func seedClaudeConfig(home: String, environment: [String: String]) {
        let target = (home as NSString).appendingPathComponent(".claude.json")
        guard !FileManager.default.fileExists(atPath: target) else { return }
        let source: String
        if let configured = environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            source = (configured as NSString).appendingPathComponent(".claude.json")
        } else {
            source = (LoginEnvironment.homeDirectory as NSString).appendingPathComponent(".claude.json")
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: source)),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        for key in ["oauthAccount", "userID", "primaryApiKey"] { root[key] = nil }
        guard let seeded = try? JSONSerialization.data(withJSONObject: root) else { return }
        FileManager.default.createFile(atPath: target, contents: seeded, attributes: [.posixPermissions: 0o600])
    }

    // MARK: - Identity

    /// Who a Codex home is signed in as, from the ChatGPT login's ID token in `auth.json`.
    /// A login kept in the Keychain instead reads as unknown and the row falls back to its name.
    nonisolated static func codexIdentity(home: String) -> (email: String?, plan: String?, workspace: ProviderAccountPrincipal?) {
        let file = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: file),
              let root = JSONValue.parse(data) else { return (nil, nil, nil) }
        let tokens = root["tokens"]
        let accountID = tokens?["account_id"]?.string
        // এটি কেবল একই workspace চেনার জন্য। Reset-এর মালিকানা CLI থেকেই যাচাই হয়।
        if let token = tokens?["id_token"]?.string, let claims = jwtClaims(token) {
            let auth = claims["https://api.openai.com/auth"]
            let workspace = (accountID ?? auth?["chatgpt_account_id"]?.string).flatMap {
                ProviderAccountPrincipal(provider: .codex, subject: $0)
            }
            return (claims["email"]?.string, PlanLimitsReader.codexPlanName(auth?["chatgpt_plan_type"]?.string), workspace)
        }
        if let key = root["OPENAI_API_KEY"]?.string, !key.isEmpty {
            return ("API key …\(key.suffix(4))", "API key", nil)
        }
        return (nil, nil, accountID.flatMap { ProviderAccountPrincipal(provider: .codex, subject: $0) })
    }

    private nonisolated static func jwtClaims(_ token: String) -> JSONValue? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while !payload.count.isMultiple(of: 4) { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return JSONValue.parse(data)
    }
}
