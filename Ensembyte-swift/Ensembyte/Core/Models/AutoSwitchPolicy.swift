/**
 * [INPUT]: Uses ProviderAccount, ProviderStatus, and ContinuationHandoffIntent sanitization.
 * [OUTPUT]: Selects eligible fallback accounts with freshness, backend limit-reached checks, and principal/email deduplication, tracks rate-limit cooldowns, and builds sanitized multi-turn handoffs with follow-up and unmerged-checkout awareness without ping-pong loops.
 * [POS]: Pure Core policy layer backing AutoContinue automatic and manual account failover.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

/// Immutable candidate snapshot evaluated when choosing an alternate provider account.
struct AutoSwitchCandidate: Equatable, Sendable {
    let account: ProviderAccount
    let auth: ProviderStatus.Auth
    let peakPercent: Double?
    let usageObservedAt: Date?
    let exhausted: Bool
    let lastUsageReadFailed: Bool
    let principal: ProviderAccountPrincipal?
    let reservedCount: Int
    let limitReached: Bool

    init(
        account: ProviderAccount,
        auth: ProviderStatus.Auth,
        peakPercent: Double?,
        usageObservedAt: Date?,
        exhausted: Bool,
        lastUsageReadFailed: Bool = false,
        principal: ProviderAccountPrincipal? = nil,
        reservedCount: Int = 0,
        limitReached: Bool = false
    ) {
        self.account = account
        self.auth = auth
        self.peakPercent = peakPercent
        self.usageObservedAt = usageObservedAt
        self.exhausted = exhausted
        self.lastUsageReadFailed = lastUsageReadFailed
        self.principal = principal
        self.reservedCount = max(0, reservedCount)
        self.limitReached = limitReached
    }
}

/// Tracks per-account rate-limit cooldowns and guards against clearing them from stale usage reads.
struct AccountCooldownTracker: Sendable {
    static let defaultCooldown: TimeInterval = 15 * 60
    static let minimumCooldown: TimeInterval = 10
    static let maxCooldown: TimeInterval = 24 * 60 * 60

    private struct Entry: Sendable {
        let markedAt: Date
        let until: Date
    }

    private var entries: [UUID: Entry] = [:]

    mutating func markLimited(_ accountID: UUID, resetsAt: Date?, now: Date, margin: TimeInterval = 60) {
        let rawUntil: Date
        if let resetsAt, resetsAt.timeIntervalSinceReferenceDate.isFinite, resetsAt > now {
            rawUntil = resetsAt.addingTimeInterval(max(0, margin))
        } else {
            rawUntil = now.addingTimeInterval(Self.defaultCooldown)
        }
        let minDate = now.addingTimeInterval(Self.minimumCooldown)
        let maxDate = now.addingTimeInterval(Self.maxCooldown)
        let clamped = min(max(rawUntil, minDate), maxDate)
        if let existing = entries[accountID], existing.until > clamped, existing.markedAt <= now {
            entries[accountID] = Entry(markedAt: now, until: existing.until)
            return
        }
        entries[accountID] = Entry(markedAt: now, until: clamped)
    }

    mutating func clearIfRecovered(
        _ accountID: UUID,
        peakPercent: Double?,
        usageObservedAt: Date?,
        recoveryThreshold: Double = 90
    ) {
        guard let entry = entries[accountID],
              let usageObservedAt, usageObservedAt > entry.markedAt,
              let peakPercent, peakPercent.isFinite, peakPercent >= 0, peakPercent < recoveryThreshold else {
            return
        }
        entries.removeValue(forKey: accountID)
    }

    func isLimited(_ accountID: UUID, at now: Date) -> Bool {
        guard let entry = entries[accountID] else { return false }
        return now < entry.until
    }

    mutating func pruneExpired(at now: Date) {
        entries = entries.filter { now < $0.value.until }
    }
}

/// Deterministic account-selection and hop-limit rules for automatic account failover.
enum AutoSwitchPolicy {
    static let maxHopCount = 4
    static let maxEligiblePeakPercent: Double = 95
    static let maxUsageAge: TimeInterval = 5 * 60
    static let maxClockSkewTolerance: TimeInterval = 60

    static func normalizedEmail(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    static func selectFallback(
        for provider: ProviderKind,
        sourceAccountID: UUID,
        visitedAccountIDs: [UUID],
        candidates: [AutoSwitchCandidate],
        exposesLimits: Bool,
        now: Date,
        sourcePrincipal: ProviderAccountPrincipal? = nil,
        visitedPrincipals: Set<ProviderAccountPrincipal> = [],
        sourceEmail: String? = nil,
        visitedEmails: Set<String> = []
    ) -> ProviderAccount? {
        guard provider.supportsAccounts, visitedAccountIDs.count < maxHopCount else { return nil }
        let excludedIDs = Set(visitedAccountIDs).union([sourceAccountID])
        var excludedPrincipals = visitedPrincipals
        if let sourcePrincipal { excludedPrincipals.insert(sourcePrincipal) }
        var excludedEmails = Set(visitedEmails.compactMap(normalizedEmail))
        if let normalizedSource = normalizedEmail(sourceEmail) { excludedEmails.insert(normalizedSource) }
        for candidate in candidates where excludedIDs.contains(candidate.account.id) {
            if let principal = candidate.principal { excludedPrincipals.insert(principal) }
            if let email = normalizedEmail(candidate.account.email) { excludedEmails.insert(email) }
            if case .signedIn(let authEmail) = candidate.auth, let normalizedAuthEmail = normalizedEmail(authEmail) {
                excludedEmails.insert(normalizedAuthEmail)
            }
        }

        var eligible: [(index: Int, score: Double, peak: Double, account: ProviderAccount)] = []
        for (index, candidate) in candidates.enumerated() {
            let account = candidate.account
            guard account.provider == provider,
                  !excludedIDs.contains(account.id),
                  case .signedIn(let authEmail) = candidate.auth,
                  !candidate.exhausted,
                  !candidate.limitReached,
                  !candidate.lastUsageReadFailed else {
                continue
            }
            if let principal = candidate.principal, excludedPrincipals.contains(principal) {
                continue
            }
            if let accountEmail = normalizedEmail(account.email), excludedEmails.contains(accountEmail) {
                continue
            }
            if let authEmail = normalizedEmail(authEmail), excludedEmails.contains(authEmail) {
                continue
            }
            let effectivePeak: Double
            if exposesLimits {
                guard let observedAt = candidate.usageObservedAt,
                      observedAt <= now.addingTimeInterval(maxClockSkewTolerance),
                      now.timeIntervalSince(observedAt) <= maxUsageAge,
                      let peak = candidate.peakPercent,
                      peak.isFinite,
                      peak >= 0,
                      peak < maxEligiblePeakPercent else {
                    continue
                }
                effectivePeak = peak
            } else {
                effectivePeak = 0
            }
            let burstPenalty = Double(min(candidate.reservedCount, 4)) * 20.0
            eligible.append((index: index, score: effectivePeak + burstPenalty, peak: effectivePeak, account: account))
        }
        guard !eligible.isEmpty else { return nil }
        let sorted = eligible.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.peak != rhs.peak { return lhs.peak < rhs.peak }
            return lhs.index < rhs.index
        }
        return sorted.first?.account
    }
}

/// Builds bounded, secret-free objectives and deduplicated hop chains for automatic handoffs.
enum AutoSwitchDraftBuilder {
    private static let fallbackObjective = "Continue the task from where the previous account hit its usage limit."
    private static let remainingText = "Resume the interrupted task seamlessly and finish any remaining steps."

    static func objective(
        fromSourcePrompt prompt: String?,
        earlierPrompt: String? = nil,
        assistantSummary: String? = nil,
        threadTitle: String,
        extraPrompt: String? = nil,
        attachmentCount: Int = 0,
        unmergedFiles: Int = 0,
        excluding secrets: [String] = []
    ) -> String {
        let trimmedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedEarlier = earlierPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedSummary = assistantSummary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExtra = extraPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var parts: [String] = []
        if !trimmedEarlier.isEmpty, trimmedEarlier != trimmedPrompt {
            parts.append("Initial goal: \(String(String.UnicodeScalarView(trimmedEarlier.unicodeScalars.prefix(400))))")
        }
        if !trimmedPrompt.isEmpty {
            parts.append(trimmedEarlier.isEmpty || trimmedEarlier == trimmedPrompt ? trimmedPrompt : "Latest request: \(trimmedPrompt)")
        } else if !trimmedTitle.isEmpty {
            parts.append(trimmedTitle)
        }
        if !trimmedSummary.isEmpty {
            parts.append("Latest progress: \(String(String.UnicodeScalarView(trimmedSummary.unicodeScalars.prefix(350))))")
        }
        if !trimmedExtra.isEmpty, trimmedExtra != trimmedPrompt {
            let suffix = attachmentCount > 0
                ? " (\(attachmentCount == 1 ? "1 attached file" : "\(attachmentCount) attached files"))"
                : ""
            parts.append("Follow-up request: \(String(String.UnicodeScalarView(trimmedExtra.unicodeScalars.prefix(500))))\(suffix)")
        } else if trimmedExtra.isEmpty, attachmentCount > 0 {
            parts.append("Follow-up request: Inspect the \(attachmentCount == 1 ? "1 attached file" : "\(attachmentCount) attached files") and continue.")
        }
        if unmergedFiles > 0 {
            parts.append("Workspace state: \(unmergedFiles == 1 ? "1 unmerged modified file is" : "\(unmergedFiles) unmerged modified files are") present in the checkout.")
        }
        let candidate = parts.joined(separator: "\n")
        guard !candidate.isEmpty else { return fallbackObjective }
        let cleaned = ContinuationHandoffIntent.sanitized(candidate, excluding: secrets)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, containsInformativeText(cleaned) else { return fallbackObjective }
        return String(String.UnicodeScalarView(cleaned.unicodeScalars.prefix(1_500)))
    }

    static func remainingWork(
        completedTools _: Int,
        followUpText: String? = nil,
        unmergedFiles: Int = 0,
        excluding secrets: [String] = []
    ) -> String {
        var base = remainingText
        if unmergedFiles > 0 {
            let noun = unmergedFiles == 1 ? "1 unmerged modified file stays" : "\(unmergedFiles) unmerged modified files stay"
            base += " \(noun) in the checkout; verify and integrate pending workspace edits before finishing."
        }
        guard let followUp = followUpText?.trimmingCharacters(in: .whitespacesAndNewlines), !followUp.isEmpty else {
            return base
        }
        let cleaned = ContinuationHandoffIntent.sanitized(followUp, excluding: secrets)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, containsInformativeText(cleaned) else {
            return base
        }
        let bounded = String(String.UnicodeScalarView(cleaned.unicodeScalars.prefix(800)))
        return "\(base) Queued follow-up requests: \(bounded)"
    }

    static func mergedVisitedAccounts(sourceAccountID: UUID, existing: [UUID]) -> [UUID] {
        var result: [UUID] = []
        result.reserveCapacity(min(ContinuationHandoffIntent.maxVisitedAccounts, existing.count + 1))
        for id in existing where id != sourceAccountID && !result.contains(id) {
            result.append(id)
        }
        result.append(sourceAccountID)
        if result.count > ContinuationHandoffIntent.maxVisitedAccounts {
            result.removeFirst(result.count - ContinuationHandoffIntent.maxVisitedAccounts)
        }
        return result
    }

    private static let redactedPlaceholderRegex = try? NSRegularExpression(
        pattern: #"(?i)\b[A-Z0-9_.-]+\s*[:=]\s*\[redacted(?:\s+path)?\]"#
    )

    private static func containsInformativeText(_ cleaned: String) -> Bool {
        let withoutKeys: String
        if let regex = Self.redactedPlaceholderRegex {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            withoutKeys = regex.stringByReplacingMatches(in: cleaned, range: range, withTemplate: "")
        } else {
            withoutKeys = cleaned
        }
        let stripped = withoutKeys
            .replacingOccurrences(of: "[redacted path]", with: "")
            .replacingOccurrences(of: "[redacted]", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.count >= 4
    }
}
