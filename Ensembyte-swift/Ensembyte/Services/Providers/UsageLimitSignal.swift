/**
 * [INPUT]: CLI বার্তা আর Codex ত্রুটির কোড।
 * [OUTPUT]: কোটা, workspace ক্রেডিট আর বাতিল লগইন আলাদা করে। রিসেটের সময় পড়ে।
 * [POS]: সেশন আর রানটাইমে ব্যর্থ অনুরোধের কারণ চিহ্নিত করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// A provider saying the account's usage limit is spent, and when it comes back.
enum UsageLimitSignal {
    /// কোটা শেষের প্রমাণ চাই। ফাইল, টুল বা অনুরোধের আকারের সীমায় অ্যাকাউন্ট বদলাবে না।
    static func matches(_ text: String) -> Bool {
        let lower = text.lowercased().replacingOccurrences(of: "_", with: " ")
        guard !requiresSignIn(lower) else { return false }
        let signals = [
            "usage limit reached", "usage limit exceeded", "usage limit has been reached",
            "usage limit has been exceeded", "usage limit exhausted", "rate limit exceeded",
            "rate limit reached", "account's rate limit has been exceeded", "account's rate limit was exceeded",
            "quota exceeded", "quota exhausted", "quota will reset", "resource exhausted",
            "insufficient quota", "exceeded your current quota", "exceeded your quota",
            "hit your limit", "hit your weekly limit", "hit your daily limit", "hit your session limit",
            "hit a usage limit", "hit the usage limit", "hit your usage limit", "reached your usage limit", "exceeded your usage limit",
            "reached your credit limit", "reached your workspace credit limit", "workspace credit limit reached",
            "out of extra usage", "usage credits are required", "exhausted your capacity",
            "out of credits", "credits depleted", "insufficient credits", "credit balance is too low",
            "spend limit reached", "spend limit exceeded", "reached your spend limit",
            "reached your weekly limit", "reached your daily limit", "reached your session limit"
        ]
        return signals.contains(where: lower.contains)
    }

    static func explicitRefusal(_ text: String) -> Bool { matches(text) }

    static func workspaceDepleted(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("workspace is out of credits") || lower.contains("workspace_owner_credits_depleted")
            || lower.contains("workspace credits depleted") || lower.contains("workspace has run out of credits")
    }

    static func requiresSignIn(_ text: String) -> Bool {
        let lower = text.lowercased().replacingOccurrences(of: "_", with: " ")
        return lower.contains("token expired") || lower.contains("token has expired")
            || lower.contains("refresh token") && ["revoked", "expired", "already been used", "reused", "invalidated"]
                .contains(where: lower.contains)
    }

    /// The reset time an error message carries, when it does: a Unix timestamp after a bar
    /// ("usage limit reached|1757865600"), a clock time such as "resets 3pm" or "resets at
    /// 3:30 pm", taken as the next such time from now, or a wait (see `waitTime`) counted
    /// from now.
    static func resetTime(in text: String, now: Date = .now) -> Date? {
        if let match = text.range(of: #"\|\s*(\d{9,})"#, options: .regularExpression) {
            let digits = text[match].drop { !$0.isNumber }
            if let seconds = TimeInterval(digits) {
                // Some providers write milliseconds.
                return Date(timeIntervalSince1970: seconds > 1e11 ? seconds / 1_000 : seconds)
            }
        }
        if let match = text.range(of: #"(?i)resets?(?:\s+at)?\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)"#, options: .regularExpression) {
            let clock = String(text[match])
            let numbers = clock.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
            guard let hourText = numbers.first, var hour = Int(hourText) else { return nil }
            let minute = numbers.count > 1 ? Int(numbers[1]) ?? 0 : 0
            let isPM = clock.lowercased().hasSuffix("pm")
            if isPM, hour < 12 { hour += 12 }
            if !isPM, hour == 12 { hour = 0 }
            var calendar = Calendar.current
            if let zone = text.range(of: #"\(([A-Za-z_]+/[A-Za-z_]+)\)"#, options: .regularExpression),
               let timeZone = TimeZone(identifier: text[zone].trimmingCharacters(in: CharacterSet(charactersIn: "()"))) {
                calendar.timeZone = timeZone
            }
            let components = DateComponents(hour: hour, minute: minute)
            return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
        }
        return waitTime(in: text).map { now.addingTimeInterval($0) }
    }

    /// The wait an error message names, the longest when it names several: "retry-after-ms=1800000"
    /// or "Provider requested 90000ms wait" (omp's own phrasing), "Try again in ~158 min",
    /// "Please retry in 12s", "reset after 18h31m10s", "resets in 3 days".
    static func waitTime(in text: String) -> TimeInterval? {
        var waits: [TimeInterval] = []
        for pattern in [#"(?i)retry-after-ms\s*[:=]\s*(\d+)"#, #"(?i)provider requested\s+(\d+)\s*ms\s+wait"#] {
            if let match = text.range(of: pattern, options: .regularExpression),
               let milliseconds = TimeInterval(text[match].filter(\.isNumber)) {
                waits.append(milliseconds / 1_000)
            }
        }
        for pattern in [#"(?i)(?:try again|retry)\s+in\s+~?\s*([0-9][0-9a-z .]*)"#, #"(?i)resets?\s+(?:after|in)\s+([0-9][0-9a-z .]*)"#] {
            var rest = text[...]
            while let match = rest.range(of: pattern, options: .regularExpression) {
                if let seconds = duration(in: String(rest[match])) { waits.append(seconds) }
                rest = rest[match.upperBound...]
            }
        }
        return waits.max().flatMap { $0 > 0 ? $0 : nil }
    }

    /// "18h31m10s", "2 hours 5 min", "3 days", "158 min", "12s": the units add up. A bare
    /// number carries no unit and so no duration, and `ms` is not minutes plus seconds.
    private static func duration(in text: String) -> TimeInterval? {
        let units: [(String, TimeInterval)] = [("d", 86_400), ("h", 3_600), ("m", 60), ("s", 1)]
        var total: TimeInterval = 0
        var found = false
        var rest = text.lowercased()[...]
        while let match = rest.range(of: #"([0-9]+(?:\.[0-9]+)?)\s*(days?|d|hours?|hrs?|h|minutes?|mins?|m(?!s)|seconds?|secs?|s)(?![a-z])"#, options: .regularExpression) {
            let piece = rest[match]
            let digits = piece.prefix { $0.isNumber || $0 == "." }
            let unit = piece.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
            if let amount = TimeInterval(digits), let scale = units.first(where: { unit.hasPrefix($0.0) })?.1 {
                total += amount * scale
                found = true
            }
            rest = rest[match.upperBound...]
        }
        return found ? total : nil
    }

    /// "3:31 PM" today, "tomorrow at 9:00 AM" or "Thursday at 9:00 AM" further out.
    static func format(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return time }
        if calendar.isDateInTomorrow(date) { return "tomorrow at \(time)" }
        if let week = calendar.date(byAdding: .day, value: 6, to: .now), date < week {
            return "\(date.formatted(.dateTime.weekday(.wide))) at \(time)"
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
