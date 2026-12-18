/**
 * [INPUT]: API কী, URLSession আর প্রোভাইডারের JSON উত্তর।
 * [OUTPUT]: মডেল তালিকা, লগইনের অবস্থা, ব্যবহার আর reset কার্ড।
 * [POS]: খালি মিটারে কার্ড খরচ করে না। ফল জানতে প্রতিটি অনুরোধের আগে ও পরে একই চাবি যাচাই করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// Minimal OpenAI-compatible HTTP client for api.z.ai (GLM Coding Plan).
/// Chat streaming itself lives in ZaiSession; this covers the
/// lightweight calls (key validation, model catalog, plan limits) the registry needs.
enum ZaiAPI {
    static let baseURL = URL(string: "https://api.z.ai/api/coding/paas/v4")!
    static let chatURL = baseURL.appendingPathComponent("chat/completions")
    static let modelsURL = baseURL.appendingPathComponent("models")
    static let quotaURL = URL(string: "https://api.z.ai/api/monitor/usage/quota/limit")!
    static let resetListURL = URL(string: "https://api.z.ai/api/biz/customer-package-reset/list?targetType=PERSONAL")!
    static let resetUseURL = URL(string: "https://api.z.ai/api/biz/customer-package-reset/use")!

    static let zaiEfforts = ["low", "high", "max"]

    static let contextWindow = 1_000_000
    static let maxOutputTokens = 128_000

    static func validate(apiKey: String, session: URLSession = .shared) async -> ProviderStatus.Auth {
        await OpenAICompatibleSession.validateKey(apiKey, modelsURL: modelsURL, session: session)
    }

    static func listModels(apiKey: String) async throws -> [ModelOption] {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        var request = URLRequest(url: modelsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = JSONValue.parse(data) else { return [] }
        let ids = (json["data"]?.array ?? []).compactMap { $0["id"]?.string }
        guard !ids.isEmpty else { return [] }
        return ids.compactMap(Self.option(for:)).sorted { lhs, rhs in
            (lhs.isDefault ? 0 : 1, lhs.id) < (rhs.isDefault ? 0 : 1, rhs.id)
        }
    }

    /// Only the two 5.3 Coding Plan models are offered. Older GLM ids are routed
    /// to 5.3 by Z.ai, so they are not offered.
    static func option(for id: String) -> ModelOption? {
        switch id {
        case "glm-5.3":
            return ModelOption(id: id, name: "GLM-5.3", detail: "Best reasoning and coding · 1M context", efforts: zaiEfforts, defaultEffort: "max", isDefault: true)
        case "glm-5.3-flash":
            return ModelOption(id: id, name: "GLM-5.3 Flash", detail: "Fast, reads images · 1M context", efforts: zaiEfforts, defaultEffort: "max")
        default:
            // GLM-5.3-FlashX is on the account's model list but not in the Coding Plan
            // ("GLM-5.3-FlashX is not yet available on the plan", docs.z.ai/guides/vlm/
            // glm-5.3-flash), so every request for it is turned down with 1311 before a
            // single credit is spent. It is never offered, or a pair can be pointed at a
            // model that cannot answer.
            guard id.hasPrefix("glm-5.3"), !id.lowercased().contains("flashx") else { return nil }
            return ModelOption(id: id, name: id, efforts: zaiEfforts, defaultEffort: "max")
        }
    }

    /// Only Flash accepts images; the full model returns an error for them.
    static func isVisionModel(_ id: String?) -> Bool {
        guard let id else { return false }
        return id.contains("flash") || id.hasSuffix("v")
    }

    /// The Coding Plan's rolling windows from the monitor quota endpoint. Nil when the
    /// key is missing, rejected or the API is unreachable.
    static func planLimits(apiKey: String) async -> PlanLimits? {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, var limits = await quota(apiKey: key, session: .shared) else { return nil }
        limits.resetCredits = await resetCredits(apiKey: key)
        return limits
    }

    private static func quota(apiKey: String, session: URLSession) async -> PlanLimits? {
        var request = URLRequest(url: quotaURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = JSONValue.parse(data), json["success"]?.bool != false,
              json["code"]?.int == 200 || (json["code"] == nil && json["success"]?.bool == true)
        else { return nil }
        return limits(from: json)
    }

    static func limits(from json: JSONValue) -> PlanLimits? {
        let planName = PlanLimitsReader.planName(json["data"]?["level"]?.string).map { "Coding Plan \($0)" }
        let entries = json["data"]?["limits"]?.array ?? []
        var windows: [PlanLimits.Window] = []
        var creditIndex = 0
        var toolsIndex = 0
        for entry in entries {
            let type = entry["type"]?.string ?? ""
            let usage = ProviderCredits.number(entry["usage"])
            let current = ProviderCredits.number(entry["currentValue"])
            let counts: (used: Double, cap: Double)?
            if let current, current >= 0, let usage, usage > 0 {
                counts = (current, usage)
            } else {
                counts = nil
            }
            let reported = ProviderCredits.number(entry["percentage"]) ?? counts.map { $0.used / $0.cap * 100 }
            guard let reported, reported.isFinite, reported >= 0 else { continue }
            let percent = min(reported, 100)
            let resetsAt = ProviderCredits.number(entry["nextResetTime"]).flatMap {
                $0 > 0 ? Date(timeIntervalSince1970: $0 / 1_000) : nil
            }
            switch type {
            case "CREDIT_LIMIT", "TOKENS_LIMIT":
                let unit = exactInteger(entry["unit"])
                let minutesPerUnit: Double? = switch unit {
                case 3: 60
                case 4: 1_440
                case 6: 10_080
                case 5: 43_200
                default: nil
                }
                let minutes: Int? = minutesPerUnit.flatMap { factor in
                    guard let number = ProviderCredits.number(entry["number"]), number > 0 else { return nil }
                    return Int(exactly: number * factor)
                }
                let title: String
                if let minutes {
                    title = PlanLimitsReader.windowTitle(minutes: minutes)
                } else if creditIndex == 0 {
                    title = "5-hour limit"
                } else {
                    title = "Weekly"
                }
                // API-এর দেওয়া সময়সীমাই প্রমাণ। প্রদর্শনের নাম আর তালিকার ক্রম বদলাতে পারে।
                let id = minutes.map { "credit-\($0)-\(creditIndex)" } ?? "credit-\(creditIndex)"
                windows.append(PlanLimits.Window(
                    id: id,
                    title: title,
                    percent: percent,
                    resetsAt: resetsAt,
                    detail: counts.map { "\(formatCount($0.used)) of \(formatCount($0.cap)) credits" }
                ))
                creditIndex += 1
            case "TIME_LIMIT":
                windows.append(PlanLimits.Window(
                    id: "tools-\(toolsIndex)",
                    title: "Monthly · MCP tools",
                    percent: percent,
                    resetsAt: resetsAt,
                    detail: counts.map { "\(formatCount($0.used)) of \(formatCount($0.cap)) calls" }
                ))
                toolsIndex += 1
            default:
                continue
            }
        }
        guard !windows.isEmpty else { return nil }
        return PlanLimits(planName: planName, windows: windows)
    }

    /// The reset cards the account holds, one row per card: the 5-hour ones first, then
    /// the weekly ones. Nil when the list cannot be read, so the section stays hidden.
    static func resetCredits(apiKey: String, session: URLSession = .shared) async -> PlanLimits.ResetCredits? {
        var request = URLRequest(url: resetListURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = JSONValue.parse(data), json["code"]?.int == 200, json["success"]?.bool != false,
              let payload = json["data"] else { return nil }
        var credits: [PlanLimits.ResetCredit] = []
        var seen = Set<String>()
        var duplicates = Set<String>()
        for (key, type, title) in [("fiveHourResets", "FIVE_HOUR", "Resets the 5-hour limit"), ("weekResets", "WEEK", "Resets the weekly limit")] {
            for card in payload[key]?.array ?? [] {
                guard let record = exactInteger(card["recordId"]) else { continue }
                let id = "\(type):\(record)"
                guard seen.insert(id).inserted else {
                    duplicates.insert(id)
                    continue
                }
                guard card["available"]?.bool == true else { continue }
                let expiry: Date?
                if let raw = card["expireTime"], !raw.isNull {
                    guard let text = raw.string, let parsed = resetDate(text), parsed > .now else { continue }
                    expiry = parsed
                } else {
                    expiry = nil
                }
                credits.append(.init(id: id, title: title, detail: nil, expiresAt: expiry))
            }
        }
        credits.removeAll { duplicates.contains($0.id) }
        return PlanLimits.ResetCredits(availableCount: credits.count, credits: credits)
    }

    private static func exactInteger(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        if case .double(let number) = value { return Int(exactly: number) }
        return value.int
    }

    private static let resetMinutes = ["FIVE_HOUR": 300, "WEEK": 10_080]

    // শুধু দেখানো কার্ডের বর্তমান তথ্য মিললে খরচ করি। চাবি বদলালে চলতি অনুরোধ বাতিল।
    @MainActor
    static func consumeResetCredit(
        apiKey: String, creditID: String, session: URLSession = .shared,
        isCurrent: @MainActor () -> Bool, canSpend: @MainActor () -> Bool = { true }
    ) async throws -> PlanLimits.ResetOutcome {
        let parts = creditID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let unverified = ResetCreditError.rejected("Could not verify this Z.ai reset. Refresh usage and try again.")
        guard !apiKey.trimmed.isEmpty, parts.count == 2, resetMinutes[parts[0]] != nil, let record = Int(parts[1]),
              isCurrent(), canSpend(), !Task.isCancelled,
              let limits = await quota(apiKey: apiKey, session: session),
              let selected = resetWindow(limits, resetType: parts[0]),
              isCurrent(), canSpend(), !Task.isCancelled else { throw unverified }
        if isCleared(selected.percent) { return .nothingToReset }
        guard let fresh = await resetCredits(apiKey: apiKey, session: session),
              fresh.canUse(creditID, at: .now), isCurrent(), canSpend(), !Task.isCancelled else { throw unverified }
        var request = URLRequest(url: resetUseURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body: JSONValue = .object([
            "targetType": .string("PERSONAL"),
            "resetType": .string(parts[0]),
            "recordId": .int(record),
            "requestId": .string(UUID().uuidString.lowercased()),
        ])
        request.httpBody = body.data()
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let json = JSONValue.parse(data),
              json["code"]?.int == 200, json["success"]?.bool == true else {
            throw ResetCreditError.rejected("Z.ai did not confirm this reset. Refresh usage before trying again.")
        }
        return await confirmReset(apiKey: apiKey, resetType: parts[0], session: session, isCurrent: isCurrent)
    }

    // ব্যবহৃত কার্ড তালিকা থেকে সরে যায়। পরের প্রতিটি অনুরোধে শুধু চাবির পরিচয় মেলাই।
    @MainActor
    static func confirmReset(
        apiKey: String, resetType: String? = nil, session: URLSession = .shared,
        isCurrent: @MainActor () -> Bool = { true }
    ) async -> PlanLimits.ResetOutcome {
        let maxAttempts = 6
        for attempt in 0..<maxAttempts {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2)) }
            guard isCurrent(), !Task.isCancelled else { return .pending }
            let observation = await quota(apiKey: apiKey, session: session)
            guard isCurrent(), !Task.isCancelled else { return .pending }
            guard let limits = observation else { continue }
            if let resetType {
                if isWindowCleared(limits, resetType: resetType) { return .reset }
            } else if isWindowCleared(limits) {
                return .reset
            }
        }
        return .pending
    }

    private static func resetWindow(_ limits: PlanLimits, resetType: String) -> PlanLimits.Window? {
        guard let minutes = resetMinutes[resetType] else { return nil }
        let matching = limits.windows.filter { $0.id.hasPrefix("credit-\(minutes)-") }
        return matching.count == 1 ? matching.first : nil
    }

    static func isWindowCleared(_ limits: PlanLimits, resetType: String) -> Bool {
        guard let meter = resetWindow(limits, resetType: resetType) else { return false }
        return isCleared(meter.percent)
    }

    // যেকোনো মিটারের সাধারণ অবস্থা। নির্দিষ্ট কার্ডের জন্য সময়সীমাও যাচাই করতে হয়।
    static func isWindowCleared(_ limits: PlanLimits) -> Bool {
        limits.windows.contains { window in
            window.id.hasPrefix("credit-") && ZaiAPI.isCleared(window.percent)
        }
    }

    /// A cleared meter reads at or near zero.
    static func isCleared(_ percent: Double) -> Bool {
        (0...0.01).contains(percent)
    }

    /// Z.ai writes its card expiries as naive `yyyy-MM-dd HH:mm:ss` in the operator's zone.
    private static func resetDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: text)
    }

    private static let countFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    private static func formatCount(_ value: Double) -> String {
        countFormatter.string(from: NSNumber(value: value)) ?? "\(Int(value))"
    }
}
