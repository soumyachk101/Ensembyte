/**
 * [INPUT]: Codex account/rateLimits/read-এর উত্তর।
 * [OUTPUT]: অ্যাকাউন্টের অনুমতি, workspace-এর হ্যাশ, ব্যবহারের সময়সীমা আর reset ক্রেডিট।
 * [POS]: একই উত্তরের কোটা আর সঞ্চিত reset আলাদা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

extension CodexSession {
    nonisolated static func parsePlanLimits(_ result: JSONValue) -> PlanLimits? {
        let primary = result["rateLimits"]
        let buckets = result["rateLimitsByLimitId"]?.object ?? [:]
        var ids = buckets.keys.sorted()
        let mainID = primary?["limitId"]?.string ?? "codex"
        if let primary, !primary.isNull, buckets[mainID] == nil { ids.insert(mainID, at: 0) }
        let permission = result["ordinaryUsageAllowed"]?.bool
        var windows: [PlanLimits.Window] = []
        var plan = primary?["planType"]?.string
        var blocked = permission == false
        var depleted = false

        func observe(_ value: JSONValue?) {
            if let reason = value?["rateLimitReachedType"]?.string?.trimmed, !reason.isEmpty {
                blocked = true
                if UsageLimitSignal.workspaceDepleted(reason) { depleted = true }
            }
            if value?["spendControlReached"]?.bool == true { blocked = true }
        }
        observe(result)
        observe(primary)
        for id in ids {
            guard let snapshot = buckets[id] ?? primary else { continue }
            observe(snapshot)
            plan = plan ?? snapshot["planType"]?.string
            for key in ["primary", "secondary"] {
                guard let window = snapshot[key], let percent = window["usedPercent"]?.double,
                      percent.isFinite, percent >= 0, percent <= Double(Int32.max) else { continue }
                var title = PlanLimitsReader.windowTitle(minutes: window["windowDurationMins"]?.int)
                if ids.count > 1, let name = snapshot["limitName"]?.string { title += " · \(name)" }
                windows.append(.init(id: "\(id)-\(key)", title: title, percent: percent,
                                     resetsAt: resetDate(window["resetsAt"])))
            }
        }
        let problem: String? = if depleted {
            "This workspace is out of credits."
        } else if blocked {
            "Codex reports a usage or spending limit on this account."
        } else if windows.isEmpty {
            "Codex reported no usage windows for this account."
        } else { nil }
        return PlanLimits(
            planName: PlanLimitsReader.codexPlanName(plan), windows: windows,
            resetCredits: parseResetCredits(result["rateLimitResetCredits"] ?? result["rate_limit_reset_credits"]),
            problem: problem, limitReached: blocked, ordinaryUsageAllowed: permission,
            workspace: result["accountId"]?.string.flatMap { ProviderAccountPrincipal(provider: .codex, subject: $0) },
            workspaceCreditsDepleted: depleted
        )
    }

    /// The banked resets in a rate-limits answer: a count, plus the credits it described that are still spendable.
    nonisolated private static func parseResetCredits(_ raw: JSONValue?) -> PlanLimits.ResetCredits? {
        guard let raw, let count = raw["availableCount"]?.int ?? raw["available_count"]?.int else { return nil }
        let credits = (raw["credits"]?.array ?? []).compactMap { credit -> PlanLimits.ResetCredit? in
            guard let id = credit["id"]?.string, !id.isEmpty else { return nil }
            let status = credit["status"]?.string
            guard status == nil || status == "available" || status == "unknown" else { return nil }
            return PlanLimits.ResetCredit(
                id: id,
                title: credit["title"]?.string,
                detail: credit["description"]?.string,
                expiresAt: resetDate(credit["expiresAt"] ?? credit["expires_at"])
            )
        }
        return PlanLimits.ResetCredits(availableCount: max(0, count), credits: credits)
    }

    /// Epoch seconds or milliseconds (anything above 1e10 is milliseconds), or an ISO 8601 string.
    nonisolated private static func resetDate(_ value: JSONValue?) -> Date? {
        guard let value else { return nil }
        if let number = value.double ?? value.string.flatMap(Double.init) {
            guard number > 0 else { return nil }
            return Date(timeIntervalSince1970: number > 10_000_000_000 ? number / 1_000 : number)
        }
        guard let text = value.string else { return nil }
        return ISO8601.date(from: text)
    }
}
