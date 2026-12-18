/**
 * [INPUT]: CLI-এর status, মডেল তালিকা, API key যাচাই আর ক্রেডিটের পাঠক।
 * [OUTPUT]: প্রোভাইডারভেদে যাচাই করা লগইন। Devin-এর স্পষ্ট স্ট্যাটাস আর Grok-এর পরিচয় বা টোকেন দেখে।
 * [POS]: ProviderRegistry আর অ্যাকাউন্টের নিজস্ব চেক একই নিয়মে লগইন বোঝে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

@MainActor
struct ProviderMeterReads {
    var validate: @MainActor (ProviderKind, String) async -> ProviderStatus.Auth = { kind, key in
        switch kind {
        case .deepseek: await DeepSeekAPI.validate(apiKey: key)
        case .meta: await MetaAPI.validate(apiKey: key)
        case .zai: await ZaiAPI.validate(apiKey: key)
        default: .unknown
        }
    }
    var credits: @MainActor (ProviderKind, String) async -> ProviderCredits? = {
        await CreditsReader.read($0, apiKey: $1)
    }
    var limits: @MainActor (ProviderKind, String) async -> PlanLimits? = {
        await PlanLimitsReader.read($0, apiKey: $1)
    }
}

extension ProviderRegistry {
    static func auth(_ provider: ProviderKind, _ executable: URL, _ environment: [String: String]) async -> ProviderStatus.Auth {
        switch provider {
        case .codex:
            guard let result = try? await Shell.run(executable, ["login", "status"], environment: environment, timeout: 20) else {
                return .unknown
            }
            let lines = TextCleanup.stripANSI(result.output + "\n" + result.errorOutput)
                .lowercased().split(whereSeparator: \.isNewline).map { String($0).trimmed }
            if lines.contains("not logged in") || lines.contains("not logged in.") { return .signedOut }
            guard result.succeeded, lines.contains(where: {
                $0 == "logged in" || $0.hasPrefix("logged in using ") || $0.hasPrefix("logged in as ")
                    || $0.hasPrefix("api key configured")
            }) else { return .unknown }
            return .signedIn(nil)
        case .claude:
            guard let result = try? await Shell.run(executable, ["auth", "status"], environment: environment, timeout: 20),
                  let json = JSONValue.parse(result.stdout), let loggedIn = json["loggedIn"]?.bool else { return .unknown }
            if !loggedIn { return .signedOut }
            return result.succeeded ? .signedIn(json["email"]?.string) : .unknown
        case .cursor:
            guard let result = try? await Shell.run(executable, ["status"], environment: environment, timeout: 20) else {
                return .unknown
            }
            let text = TextCleanup.stripANSI(result.output + result.errorOutput)
            if result.succeeded, let match = text.firstMatch(of: #/Logged in as (\S+)/#) { return .signedIn(String(match.output.1)) }
            return text.localizedCaseInsensitiveContains("not logged in") ? .signedOut : .unknown
        case .devin:
            guard let result = try? await Shell.run(executable, ["auth", "status"], environment: environment, timeout: 20) else {
                return .unknown
            }
            let text = TextCleanup.stripANSI(result.output + "\n" + result.errorOutput)
            let prefix = #"(?im)^\s*(?:[✓✔✗✘✅❌]\s*)?(?:(?:status|error):\s*)?(?:you(?: are|'re) (?:currently )?)?"#
            if text.range(of: prefix + #"not logged in\b"#, options: .regularExpression) != nil { return .signedOut }
            guard result.succeeded,
                  text.range(of: prefix + #"logged in\b"#, options: .regularExpression) != nil else { return .unknown }
            return .signedIn(Self.devinAccount(from: text))
        case .antigravity:
            return await AntigravitySession.authStatus(executable: executable, environment: environment)
        case .copilot:
            return await CopilotSession.authStatus(executable: executable, environment: environment)
        case .commandcode:
            return await CommandCodeAPI.authStatus(executable: executable, environment: environment)
        case .pi:
            return await PiCLI.authStatus(executable: executable, environment: environment)
        case .omp:
            return await OmpCLI.authStatus(executable: executable, environment: environment)
        case .opencode, .opencodeGo:
            guard let result = try? await Shell.run(executable, ["auth", "list"], environment: environment, timeout: 20), result.succeeded else { return .unknown }
            let text = TextCleanup.stripANSI(result.output + result.errorOutput)
            let credentialText = text.components(separatedBy: "\n").prefix { !$0.contains("Environment") }.joined(separator: "\n")
            let credentials = credentialText.components(separatedBy: "\n").compactMap { line -> String? in
                let trimmed = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "│┃")))
                guard trimmed.hasPrefix("\u{25CF}") else { return nil }
                var name = trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
                for suffix in [" api", " oauth"] where name.lowercased().hasSuffix(suffix) {
                    name = String(name.dropLast(suffix.count))
                }
                return name.isEmpty ? nil : name
            }
            // Go carries its own credential in the one auth file; Zen is the bare "opencode" credential,
            // not just whatever line happens to be first.
            let name = provider == .opencodeGo
                ? credentials.first { $0.localizedCaseInsensitiveCompare("opencode go") == .orderedSame }
                : credentials.first { $0.localizedCaseInsensitiveCompare("opencode") == .orderedSame }
            if let name { return .signedIn(name) }
            let emptyList = credentialText.range(of: #"(?i)\b0\s+credentials?\b"#, options: .regularExpression) != nil
            return emptyList || !credentials.isEmpty ? .signedOut : .unknown
        case .grok:
            let home = provider.defaultAccountHome(in: environment) ?? (LoginEnvironment.homeDirectory as NSString).appendingPathComponent(".grok")
            let url = URL(fileURLWithPath: home).appendingPathComponent("auth.json")
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                // An added account's home without a login yet is signed out, not unknown.
                let isAccountHome = environment["GROK_HOME"].map { !$0.isEmpty } ?? false
                return isAccountHome && !FileManager.default.fileExists(atPath: url.path) ? .signedOut : .unknown
            }
            guard !root.isEmpty else { return .signedOut }
            let entries = root.values.compactMap { $0 as? [String: Any] }
            for field in ["email", "first_name"] {
                if let name = entries.lazy.compactMap({ ($0[field] as? String)?.trimmed }).first(where: { !$0.isEmpty }) {
                    return .signedIn(name)
                }
            }
            let tokenFields = ["access_token", "accessToken", "refresh_token", "refreshToken", "token", "api_key", "apiKey"]
            let hasToken = entries.contains { entry in
                tokenFields.contains { (entry[$0] as? String)?.trimmed.isEmpty == false }
            }
            return hasToken ? .signedIn(nil) : .unknown
        case .deepseek, .meta, .zai:
            return .unknown
        }
    }

    /// The `Name:` line of `devin auth status`, so Settings reads "Signed in as …".
    private static func devinAccount(from text: String) -> String? {
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmed
            guard trimmed.lowercased().hasPrefix("name:") else { continue }
            let name = trimmed.dropFirst("name:".count).trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
        return nil
    }
}
