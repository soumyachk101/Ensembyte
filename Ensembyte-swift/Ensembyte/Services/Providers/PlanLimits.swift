/**
 * [INPUT]: প্রোভাইডারের usage আর reset-এর উত্তর।
 * [OUTPUT]: Claude-এর যাচাই করা ব্যবহার, মেয়াদ যাচাই করা reset, ক্রেডিট, reset-এর মালিক, সরাসরি অনুমতি, লগইন ব্যর্থতা আর workspace-এর অস্থায়ী পরিচয়।
 * [POS]: প্রোভাইডারভেদে আলাদা তথ্যকে অ্যাকাউন্টের একবারের পর্যবেক্ষণে রূপ দেয়।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import CryptoKit
import Foundation

/// A provider's subscription limits: each rolling window, how much of it is used and when it resets.
struct PlanLimits: Sendable, Equatable {
    struct Window: Sendable, Equatable, Identifiable {
        var id: String
        var title: String
        var percent: Double
        var resetsAt: Date?
        var detail: String? = nil
    }

    var planName: String?
    var windows: [Window]
    var resetCredits: ResetCredits? = nil
    /// Why the read filled no windows, in the provider's own words; shown in place of the bars so an expired login never reads as an unchanged number.
    var problem: String? = nil
    /// Set when the backend explicitly denies ordinary usage or reports workspace/spend credit exhaustion even below 95%.
    var limitReached: Bool = false
    var ordinaryUsageAllowed: Bool?
    var workspace: ProviderAccountPrincipal?
    var resetOwner: ProviderAccountPrincipal?
    var resetKeyRevision: UUID?
    var resetBinding: ResetBinding {
        ResetBinding(owner: resetOwner, workspace: workspace, revision: resetKeyRevision)
    }

    struct ResetBinding: Hashable, Sendable {
        let owner: ProviderAccountPrincipal?
        let workspace: ProviderAccountPrincipal?
        let revision: UUID?

        func canSpend(_ provider: ProviderKind, id: String?) -> Bool {
            switch provider {
            case .codex: owner != nil && (workspace != nil || id != nil)
            case .zai: revision != nil && id != nil
            default: false
            }
        }
    }

    var workspaceCreditsDepleted = false
    var requiresSignIn = false

    /// One reset Codex has banked for the account. `title` and `detail` are the app-server's own words when it gives any.
    struct ResetCredit: Sendable, Equatable, Identifiable {
        var id: String
        var title: String?
        var detail: String?
        var expiresAt: Date?
    }

    /// Codex only: resets the account has banked, each spendable to clear the active windows. `credits` can be shorter than `availableCount` when the app-server reported only a total.
    struct ResetCredits: Sendable, Equatable {
        var availableCount: Int
        var credits: [ResetCredit]

        // আইডি ছাড়া সব reset একই অনুরোধ পাঠায়। মোট সংখ্যা যতই হোক, একটিই দেখাই।
        func choices(at now: Date) -> [ResetCredit?] {
            guard availableCount > 0 else { return [] }
            var ids = Set<String>()
            var options: [ResetCredit?] = []
            for credit in credits where ids.insert(credit.id).inserted {
                guard credit.expiresAt.map({ $0 > now }) ?? true else { continue }
                options.append(credit)
            }
            if availableCount > ids.count { options.append(nil) }
            return options
        }

        func canUse(_ id: String?, at now: Date) -> Bool {
            choices(at: now).contains { $0?.id == id }
        }
    }

    /// What the app-server answered when a reset was spent.
    enum ResetOutcome: String, Sendable, Equatable {
        case reset, nothingToReset, noCredit, alreadyRedeemed
        /// The reset was accepted but the meters had not cleared by the confirm deadline.
        case pending

        var message: String {
            switch self {
            case .reset: "Usage was reset."
            case .nothingToReset: "There was no active usage to reset."
            case .noCredit: "No banked resets are left."
            case .alreadyRedeemed: "That reset was already used."
            case .pending: "Reset accepted — the meters haven't caught up yet."
            }
        }
    }
}

/// Why a banked reset could not be spent.
enum ResetCreditError: LocalizedError {
    case codexUnavailable
    case unknownOutcome
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .codexUnavailable: "Codex CLI not found."
        case .unknownOutcome: "Codex returned an unknown reset result."
        case .rejected(let message): message
        }
    }
}

@MainActor
enum PlanLimitsReader {
    /// Codex, Claude, Antigravity, Copilot, Command Code, Z.ai, Pi and omp report plan limits.
    /// Pi and omp report the limits of the providers they are signed into. Cursor,
    /// OpenCode, Grok, DeepSeek, Meta and Devin expose none.
    static func exposesLimits(_ provider: ProviderKind) -> Bool {
        provider == .codex || provider == .claude || provider == .antigravity || provider == .copilot || provider == .commandcode || provider == .zai || provider == .pi || provider == .omp
    }

    static func read(_ provider: ProviderKind, executable: URL, environment: [String: String]) async -> PlanLimits? {
        switch provider {
        case .codex: try? await CodexSession.readPlanLimits(executable: executable, environment: environment)
        case .claude: await readClaude(executable: executable, environment: environment)
        case .antigravity: try? await AntigravitySession.readPlanLimits(executable: executable, environment: environment)
        case .copilot: try? await CopilotSession.readPlanLimits(executable: executable, environment: environment)
        case .commandcode: await CommandCodeAPI.planLimits(environment: environment)
        case .pi: await PiPlanLimits.read(environment: environment)
        case .omp: await OmpPlanLimits.read(executable: executable, environment: environment)
        case .cursor, .opencode, .opencodeGo, .grok, .deepseek, .meta, .zai, .devin: nil
        }
    }

    /// API-key subscriptions read their windows from the API instead of a CLI.
    static func read(_ provider: ProviderKind, apiKey: String) async -> PlanLimits? {
        switch provider {
        case .zai: await ZaiAPI.planLimits(apiKey: apiKey)
        default: nil
        }
    }

    nonisolated static func windowTitle(minutes: Int?) -> String {
        guard let minutes else { return "Usage limit" }
        switch minutes {
        case 300: return "5-hour limit"
        case 1_440: return "Daily"
        case 10_080: return "Weekly"
        case 40_320...44_640: return "Monthly"
        default:
            return minutes % 1_440 == 0 ? "\(minutes / 1_440)-day limit" : "\(max(1, minutes / 60))-hour limit"
        }
    }

    nonisolated static func planName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw.prefix(1).uppercased() + raw.dropFirst()
    }

    /// Codex's plan names the way OpenAI sells them. The `pro` account type is the $200 Pro
    /// tier, whose limits are 20x Plus's, and `prolite` is its $100 sibling at 5x (the ChatGPT
    /// help article names them "Pro $200 (Pro 20x)" and "Pro $100"); plan types only Codex
    /// spells get the wording its own CLI uses. Anything else falls back to `planName(_:)`.
    nonisolated static func codexPlanName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        switch raw.trimmed.lowercased() {
        case "pro": return "Pro 20x"
        case "prolite", "pro lite": return "Pro 5x"
        case "ent26", "hc": return "Enterprise"
        case "self_serve_business_prolite": return "Business Premium"
        case "self_serve_business_usage_based": return "Business"
        case "enterprise_cbp_automation": return "Enterprise (Automation)"
        case "enterprise_cbp_usage_based": return "Enterprise"
        case "education": return "Edu"
        case "edu_plus": return "Edu Plus"
        case "edu_pro": return "Edu Pro"
        default: return planName(raw)
        }
    }

    // MARK: - Claude

    /// Claude Code's own OAuth usage endpoint first, the way it reads limits itself; the CLI's
    /// `get_usage` control request when no stored login can be read.
    private static func readClaude(executable: URL, environment: [String: String]) async -> PlanLimits? {
        if let limits = await readClaudeUsageEndpoint(executable: executable, environment: environment) {
            return limits
        }
        return await readClaudeFromCLI(executable: executable, environment: environment)
    }

    private struct ClaudeLogin {
        let accessToken: String
        let expiresAt: Date?
        let subscriptionType: String?
        let rateLimitTier: String?

        /// "Max (20x)" from `max` and `default_claude_max_20x`.
        var planName: String? {
            guard var name = PlanLimitsReader.planName(subscriptionType) else { return nil }
            if let tier = rateLimitTier?.range(of: #"\d+x"#, options: .regularExpression) {
                name += " (\(rateLimitTier![tier]))"
            }
            return name
        }
    }

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// The Keychain item Claude Code keeps its login in: `Claude Code-credentials`, with the
    /// first eight hex digits of the SHA-256 of `CLAUDE_CONFIG_DIR` after it when the home
    /// is relocated, so every config home is its own login.
    nonisolated static func claudeKeychainService(configDirectory: String?) -> String {
        guard let configDirectory else { return "Claude Code-credentials" }
        let digest = SHA256.hash(data: Data(configDirectory.precomposedStringWithCanonicalMapping.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "Claude Code-credentials-" + hex.prefix(8)
    }

    private static func readClaudeUsageEndpoint(executable: URL, environment: [String: String]) async -> PlanLimits? {
        guard var login = await claudeLogin(environment: environment) else { return nil }
        // A token about to expire is refreshed by the CLI, which owns the single-use refresh token.
        if let expiresAt = login.expiresAt, expiresAt < Date.now.addingTimeInterval(300) {
            await refreshClaudeLogin(executable: executable, environment: environment)
            guard let refreshed = await claudeLogin(environment: environment) else { return nil }
            login = refreshed
        }
        var response = await fetchClaudeUsage(token: login.accessToken)
        if response?.status == 401 || response?.status == 403 {
            await refreshClaudeLogin(executable: executable, environment: environment)
            guard let refreshed = await claudeLogin(environment: environment), refreshed.accessToken != login.accessToken else {
                return nil
            }
            login = refreshed
            response = await fetchClaudeUsage(token: login.accessToken)
        }
        guard let response, response.status == 200, let json = JSONValue.parse(response.data) else { return nil }
        return parseClaudeUsage(json, limits: json["limits"]?.array ?? [], planName: login.planName)
    }

    /// The stored Claude Code login: `.credentials.json`, or the macOS Keychain item the CLI writes.
    private static func claudeLogin(environment: [String: String]) async -> ClaudeLogin? {
        // A relocated home is a login of its own (an added account): its file and its
        // Keychain item only, never the default login's, or every account reads one usage.
        let configured = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let directories = configured.map { [$0] } ?? [(LoginEnvironment.homeDirectory as NSString).appendingPathComponent(".claude")]
        let keychainService = claudeKeychainService(configDirectory: configured)
        for directory in directories {
            let file = URL(fileURLWithPath: directory).appendingPathComponent(".credentials.json")
            if let data = try? Data(contentsOf: file), let login = parseLogin(data) {
                return login
            }
        }

        let security = URL(fileURLWithPath: "/usr/bin/security")
        var attempts: [[String]] = []
        if let user = environment["USER"] ?? environment["LOGNAME"], !user.isEmpty {
            attempts.append(["find-generic-password", "-s", keychainService, "-a", user, "-w"])
        }
        attempts.append(["find-generic-password", "-s", keychainService, "-w"])
        for arguments in attempts {
            guard let result = try? await Shell.run(security, arguments, environment: environment, timeout: 5),
                  result.succeeded else { continue }
            let text = result.output.trimmed
            let data = text.hasPrefix("{") ? Data(text.utf8) : (hexDecoded(text) ?? Data(text.utf8))
            if let login = parseLogin(data) {
                return login
            }
        }
        return nil
    }

    private static func parseLogin(_ data: Data) -> ClaudeLogin? {
        guard let oauth = JSONValue.parse(data)?["claudeAiOauth"],
              let token = oauth["accessToken"]?.string, !token.isEmpty else { return nil }
        return ClaudeLogin(
            accessToken: token,
            expiresAt: oauth["expiresAt"]?.double.map { Date(timeIntervalSince1970: $0 / 1_000) },
            subscriptionType: oauth["subscriptionType"]?.string,
            rateLimitTier: oauth["rateLimitTier"]?.string
        )
    }

    private static func hexDecoded(_ text: String) -> Data? {
        guard text.count.isMultiple(of: 2), text.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    private static func refreshClaudeLogin(executable: URL, environment: [String: String]) async {
        _ = try? await Shell.run(executable, ["auth", "status"], environment: environment, timeout: 20)
    }

    private static func fetchClaudeUsage(token: String) async -> (status: Int, data: Data)? {
        var request = URLRequest(url: usageURL, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }

    /// Claude reports limits through the `get_usage` control request, so a short-lived session asks for them.
    private static func readClaudeFromCLI(executable: URL, environment: [String: String]) async -> PlanLimits? {
        let process = StdioProcess(
            executable: executable,
            arguments: ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"],
            directory: FileManager.default.temporaryDirectory,
            environment: environment
        )
        do {
            try process.start()
        } catch {
            return nil
        }
        // Ending the process finishes the message stream, which is what bounds a request that never answers.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(20))
            process.terminate()
        }
        defer {
            watchdog.cancel()
            process.terminate()
        }
        process.send(["type": "control_request", "request_id": "ensembyte-code-init", "request": ["subtype": "initialize", "hooks": .null]])
        for await message in process.messages {
            guard message["type"]?.string == "control_response" else { continue }
            let response = message["response"] ?? .null
            switch response["request_id"]?.string {
            case "ensembyte-code-init":
                process.send(["type": "control_request", "request_id": "ensembyte-code-usage", "request": ["subtype": "get_usage"]])
            case "ensembyte-code-usage":
                let usage = response["response"] ?? .null
                let rateLimits = usage["rate_limits"] ?? .null
                return parseClaudeUsage(rateLimits, limits: rateLimits["limits"]?.array ?? [], planName: planName(usage["subscription_type"]?.string))
            default:
                continue
            }
        }
        return nil
    }

    /// The `limits` rows (session, weekly, weekly per model), falling back to the top-level
    /// `five_hour` and `seven_day` windows, plus extra usage when it is turned on.
    nonisolated static func parseClaudeUsage(_ root: JSONValue, limits: [JSONValue], planName: String?, titlePrefix: String? = nil) -> PlanLimits? {
        func usagePercent(_ value: JSONValue?) -> Double? {
            guard let percent = value?.double, (0...Double(Int32.max)).contains(percent) else { return nil }
            return percent
        }
        var windows = limits.enumerated().compactMap { index, limit -> PlanLimits.Window? in
            guard let percent = usagePercent(limit["percent"]) else { return nil }
            let kind = limit["kind"]?.string ?? ""
            let group = self.planName(limit["group"]?.string) ?? "Usage"
            let scope = limit["scope"]?["model"]?["display_name"]?.string
            let baseTitle = switch kind {
            case "session": "5-hour limit"
            case "weekly_all": "Weekly · all models"
            default: scope.map { "\(group) · \($0)" } ?? group
            }
            let title = titlePrefix.map { "\($0) · \(baseTitle)" } ?? baseTitle
            let idPrefix = titlePrefix.map { $0.lowercased() + "-" } ?? ""
            return PlanLimits.Window(
                id: "\(idPrefix)\(kind)-\(index)",
                title: title,
                percent: percent,
                resetsAt: limit["resets_at"]?.string.flatMap(parseDate)
            )
        }
        if windows.isEmpty {
            for (key, title) in [("five_hour", "5-hour limit"), ("seven_day", "Weekly · all models")] {
                guard let window = root[key], let percent = usagePercent(window["utilization"]) else { continue }
                let fullTitle = titlePrefix.map { "\($0) · \(title)" } ?? title
                let idPrefix = titlePrefix.map { $0.lowercased() + "-" } ?? ""
                windows.append(PlanLimits.Window(id: "\(idPrefix)\(key)", title: fullTitle, percent: percent, resetsAt: window["resets_at"]?.string.flatMap(parseDate)))
            }
        }
        if let extra = root["extra_usage"], extra["is_enabled"]?.bool == true, let percent = usagePercent(extra["utilization"]) {
            let title = titlePrefix.map { "\($0) · Extra usage" } ?? "Extra usage"
            let idPrefix = titlePrefix.map { $0.lowercased() + "-" } ?? ""
            windows.append(PlanLimits.Window(id: "\(idPrefix)extra-usage", title: title, percent: percent, resetsAt: nil))
        }
        guard !windows.isEmpty else { return nil }
        return PlanLimits(planName: planName, windows: windows)
    }

    /// Claude writes microsecond timestamps, which the ISO 8601 parser does not take, so the fraction is dropped.
    nonisolated static func parseDate(_ text: String) -> Date? {
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601.date(from: trimmed)
    }
}
