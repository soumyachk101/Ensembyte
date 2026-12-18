/**
 * [INPUT]: omp usage-এর অ্যাকাউন্ট, সময় আর কোটার হিসাব।
 * [OUTPUT]: সময়সীমার মধ্যে পাওয়া বৈধ ব্যবহার আর রিসেটের সময়।
 * [POS]: একই ইমেলের একাধিক অ্যাকাউন্ট আর আলাদা সময়সীমার মিটার পৃথক রাখে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// The subscription windows omp itself reports (`omp usage --json`) for every account it is
/// signed into, so the usage panel shows the same windows omp's own `/usage` does.
enum OmpPlanLimits {
    /// omp serves a last-good report for up to 24 h when the network fails; a window that old
    /// would read as live, so anything fetched longer ago than this is dropped.
    private static let maxReportAge: TimeInterval = 6 * 3_600

    private static let providerNames = [
        "anthropic": "Claude", "openai-codex": "Codex", "github-copilot": "Copilot",
        "google-gemini-cli": "Gemini", "google-antigravity": "Gemini", "zai": "Z.ai", "commandcode": "Command Code",
    ]

    /// Nil when omp is missing, fails, or has no usage to report (an API-key-only login), so the
    /// panel shows nothing instead of a login prompt.
    static func read(executable: URL, environment: [String: String]) async -> PlanLimits? {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? LoginEnvironment.homeDirectory
        // Cold, omp needs the network to refresh its 5-minute cache.
        guard let result = try? await Shell.run(
            executable,
            ["usage", "--json", "--no-extensions"],
            in: URL(fileURLWithPath: home),
            environment: environment,
            timeout: 45
        ), result.succeeded else { return nil }
        let text = String(decoding: result.stdout, as: UTF8.self)
        guard let start = text.firstIndex(of: "{"), let payload = JSONValue.parse(String(text[start...])) else { return nil }
        return windows(from: payload)
    }

    /// The pure mapping from omp's usage payload; `now` is a parameter so a harness can pin it.
    nonisolated static func windows(from payload: JSONValue, now: Date = .now) -> PlanLimits? {
        struct Row {
            var window: PlanLimits.Window
            var provider: String
            var account: String
            var accountLabel: String
        }
        var rows: [Row] = []
        var occurrences: [String: Int] = [:]
        var names: [String] = []
        for (index, report) in (payload["reports"]?.array ?? []).enumerated() {
            guard let provider = report["provider"]?.string,
                  let limits = report["limits"]?.array, !limits.isEmpty else { continue }
            if let timestamp = report["fetchedAt"] {
                guard let fetched = date(milliseconds: timestamp),
                      (0...maxReportAge).contains(now.timeIntervalSince(fetched)) else { continue }
            }
            let metadata = report["metadata"]
            let email = metadata?["email"]?.string?.nilIfEmpty
            let account = metadata?["accountId"]?.string?.trimmed.nilIfEmpty ?? email ?? String(index)
            let label = email.map { String($0.split(separator: "@").first ?? "") } ?? "account \(index + 1)"
            let prefix = providerNames[provider] ?? (provider.prefix(1).uppercased() + provider.dropFirst())
            var kept = 0
            for limit in limits {
                guard let id = limit["id"]?.string,
                      var window = window(from: limit, id: "\(provider)|\(account)|\(id)", prefix: prefix, now: now) else { continue }
                let key = "\(window.id)|\(window.title)"
                occurrences[key, default: 0] += 1
                window.id = "\(key)|\(occurrences[key, default: 0])"
                rows.append(Row(window: window, provider: provider, account: account, accountLabel: label))
                kept += 1
            }
            if kept > 0, let name = planName(provider: provider, metadata: metadata), !names.contains(name) {
                names.append(name)
            }
        }
        guard !rows.isEmpty else { return nil }

        // Two accounts of one provider would otherwise show identical titles.
        var accounts: [String: Set<String>] = [:]
        var labels: [String: Set<String>] = [:]
        for row in rows {
            accounts[row.window.title + "\u{0}" + row.provider, default: []].insert(row.account)
            labels[row.provider + "\u{0}" + row.accountLabel, default: []].insert(row.account)
        }
        for index in rows.indices {
            let row = rows[index]
            guard accounts[row.window.title + "\u{0}" + row.provider, default: []].count > 1 else { continue }
            let matches = labels[row.provider + "\u{0}" + row.accountLabel, default: []]
            var label = row.accountLabel
            if matches.count > 1, let position = matches.sorted().firstIndex(of: row.account) {
                label += " \(position + 1)"
            }
            rows[index].window.title += " (\(label))"
        }
        return PlanLimits(planName: names.isEmpty ? nil : names.joined(separator: " · "), windows: rows.map(\.window))
    }

    private nonisolated static func window(from limit: JSONValue, id: String, prefix: String, now: Date) -> PlanLimits.Window? {
        let amount = limit["amount"]
        let unit = amount?["unit"]?.string ?? "unknown"
        func counter(_ key: String) -> Double? {
            guard let value = amount?[key]?.double, value >= 0, value < Double(Int.max) else { return nil }
            return value
        }
        let used = counter("used")
        let maximum = counter("limit").flatMap { $0 > 0 ? $0 : nil }
        let fraction: Double
        if limit["status"]?.string == "exhausted" {
            fraction = 1
        } else if let value = counter("usedFraction") {
            fraction = value
        } else if let used, let maximum {
            fraction = used / maximum
        } else if unit == "percent", let used {
            fraction = used / 100
        } else if let remaining = counter("remainingFraction"), remaining <= 1 {
            fraction = 1 - remaining
        } else {
            return nil
        }
        guard fraction.isFinite else { return nil }

        let window = limit["window"]
        let minutes = window?["durationMs"]?.double.flatMap { Int(exactly: ($0 / 60_000).rounded(.down)) }
        var title = minutes.flatMap { $0 > 0 ? PlanLimitsReader.windowTitle(minutes: $0) : nil }
            ?? limit["label"]?.string.map { $0.hasPrefix(prefix + " ") ? String($0.dropFirst(prefix.count + 1)) : $0 } ?? "Usage limit"
        let scope = limit["scope"]
        if let extra = (scope?["tier"]?.string ?? scope?["modelId"]?.string)?.nilIfEmpty,
           !title.localizedCaseInsensitiveContains(extra) {
            title += " · \(extra)"
        }

        var detail: [String] = []
        if unit != "percent", unit != "unknown", let used, let maximum {
            detail.append(unit == "usd"
                ? String(format: "$%.2f / $%.2f", used, maximum)
                : "\(number(used)) / \(number(maximum)) \(unit)")
        }
        if let notes = limit["notes"]?.array?.compactMap(\.string).filter({ !$0.isEmpty }), !notes.isEmpty { detail.append(contentsOf: notes) }

        let resetsAt = date(milliseconds: window?["resetsAt"])
        return PlanLimits.Window(
            id: id,
            title: "\(prefix) · \(title)",
            percent: min(fraction, 1) * 100,
            resetsAt: resetsAt.flatMap { $0 > now ? $0 : nil },
            detail: detail.isEmpty ? nil : detail.joined(separator: " · ")
        )
    }

    private nonisolated static func planName(provider: String, metadata: JSONValue?) -> String? {
        let raw = (metadata?["planType"]?.string ?? metadata?["plan"]?.string ?? metadata?["currentTierName"]?.string)?.nilIfEmpty
        switch provider {
        case "openai-codex": return PlanLimitsReader.codexPlanName(raw).map { "Codex \($0)" }
        case "github-copilot": return PlanLimitsReader.planName(raw).map { "Copilot \($0)" }
        case "zai": return PlanLimitsReader.planName(raw).map { "Coding Plan \($0)" }
        case "commandcode": return CommandCodeAPI.planName(raw)
        case "google-gemini-cli", "google-antigravity": return raw
        default: return nil
        }
    }

    private nonisolated static func date(milliseconds: JSONValue?) -> Date? {
        guard let value = milliseconds?.double, value > 0,
              value / 1_000 <= Date.distantFuture.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: value / 1_000)
    }

    private nonisolated static func number(_ value: Double) -> String {
        if let integer = Int(exactly: value) { return String(integer) }
        return String(format: "%.1f", value)
    }
}
