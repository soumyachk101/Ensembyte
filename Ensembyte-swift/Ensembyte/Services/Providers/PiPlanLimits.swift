/**
 * [INPUT]: Pi-এর OAuth সেশন আর Claude ও Codex-এর ব্যবহার।
 * [OUTPUT]: প্রোভাইডারভিত্তিক আইডি, ব্যবহারের হার আর রিসেটের সময়।
 * [POS]: Pi-এর সব সক্রিয় সেশনের কোটা একত্র করে। Claude-এর হিসাব PlanLimitsReader পড়ে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// The subscription windows Pi itself reports for the providers it is signed into.
/// Pi keeps those providers' OAuth tokens in `<config>/auth.json`, so the usage
/// panel can show the same windows Pi's own TUI shows without owning the logins.
enum PiPlanLimits {
    private static let anthropicUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let codexUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    /// Every OAuth login Pi holds that still has a live token, in sorted provider order.
    static func read(environment: [String: String]) async -> PlanLimits? {
        let file = PiCLI.configDirectory(environment: environment).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: file),
              let json = JSONValue.parse(data),
              let object = json.object else { return nil }
        var windows: [PlanLimits.Window] = []
        var names: [String] = []
        for key in object.keys.sorted() {
            guard let entry = object[key],
                  entry["type"]?.string == "oauth",
                  let token = entry["access"]?.string, !token.isEmpty else { continue }
            // An expired token buys nothing from the usage endpoint, so it is skipped.
            if let expires = entry["expires"]?.double,
               Date(timeIntervalSince1970: expires / 1_000) < Date.now {
                continue
            }
            let limits: PlanLimits?
            if key == "anthropic" {
                limits = await readAnthropic(token: token)
            } else if key == "openai-codex" || key == "openai" {
                limits = await readCodex(token: token, provider: key)
            } else {
                continue
            }
            guard let limits else { continue }
            windows.append(contentsOf: limits.windows)
            if let name = limits.planName { names.append(name) }
        }
        guard !windows.isEmpty else { return nil }
        return PlanLimits(planName: names.isEmpty ? nil : names.joined(separator: " · "), windows: windows)
    }

    /// Anthropic's OAuth usage endpoint answers the same shape Claude Code reads itself.
    private static func readAnthropic(token: String) async -> PlanLimits? {
        var request = URLRequest(url: anthropicUsageURL, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = JSONValue.parse(data),
              var limits = PlanLimitsReader.parseClaudeUsage(json, limits: json["limits"]?.array ?? [], planName: nil, titlePrefix: "Claude") else {
            return nil
        }
        limits.planName = json["subscription_type"]?.string.flatMap(PlanLimitsReader.planName).map { "Claude \($0)" } ?? "Claude"
        return limits
    }

    /// The usage payload behind ChatGPT's quota display, with its primary and secondary windows.
    private static func readCodex(token: String, provider: String) async -> PlanLimits? {
        var request = URLRequest(url: codexUsageURL, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The endpoint scopes quota to the account, which only the token's own claim names.
        if let accountID = codexAccountID(token: token), !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = JSONValue.parse(data) else { return nil }
        return codexLimits(json, provider: provider)
    }

    static func codexLimits(_ json: JSONValue, provider: String, now: Date = .now) -> PlanLimits? {
        let rateLimit = json["rate_limit"] ?? json
        let windows = [
            codexWindow(id: "\(provider)-primary", raw: rateLimit["primary_window"], now: now),
            codexWindow(id: "\(provider)-secondary", raw: rateLimit["secondary_window"], now: now),
        ].compactMap { $0 }
        guard !windows.isEmpty else { return nil }
        let name = json["plan_type"]?.string.flatMap(PlanLimitsReader.codexPlanName).map { "Codex \($0)" } ?? "Codex"
        return PlanLimits(planName: name, windows: windows)
    }

    private static func codexWindow(id: String, raw: JSONValue?, now: Date) -> PlanLimits.Window? {
        guard let raw, let percent = raw["used_percent"]?.double,
              (0...Double(Int32.max)).contains(percent),
              let windowSeconds = raw["limit_window_seconds"]?.int,
              (60...Int(Int32.max)).contains(windowSeconds) else { return nil }
        let resetsAt: Date? = {
            if let resetAt = raw["reset_at"]?.double, resetAt > 0 {
                let seconds = resetAt > 10_000_000_000 ? resetAt / 1_000 : resetAt
                if seconds <= Date.distantFuture.timeIntervalSince1970 {
                    return Date(timeIntervalSince1970: seconds)
                }
            }
            if let after = raw["reset_after_seconds"]?.double, (0...Double(Int32.max)).contains(after) {
                return now.addingTimeInterval(after)
            }
            return nil
        }()
        return PlanLimits.Window(
            id: id,
            title: "Codex · " + PlanLimitsReader.windowTitle(minutes: windowSeconds / 60),
            percent: percent,
            resetsAt: resetsAt
        )
    }

    /// The account id lives in the token payload's OpenAI auth claim, so no extra call is needed to find it.
    private static func codexAccountID(token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let json = JSONValue.parse(data) else { return nil }
        return json["https://api.openai.com/auth"]?["chatgpt_account_id"]?.string
    }
}
