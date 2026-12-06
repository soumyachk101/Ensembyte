/**
 * [INPUT]: Uses ProviderAccount, ProviderStatus, and ContinuationHandoffIntent sanitization.
 * [OUTPUT]: Selects eligible fallback accounts, tracks usage-limit cooldowns, and builds sanitized objectives without ping-pong loops.
 * [POS]: Pure Core policy layer backing AutoContinue automatic account failover.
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

    static func selectFallback(
        for provider: ProviderKind,
        sourceAccountID: UUID,
        visitedAccountIDs: [UUID],
        candidates: [AutoSwitchCandidate],
        exposesLimits: Bool,
        now _: Date
    ) -> ProviderAccount? {
        guard provider.supportsAccounts, visitedAccountIDs.count < maxHopCount else { return nil }
        let excluded = Set(visitedAccountIDs).union([sourceAccountID])
        var eligible: [(index: Int, peak: Double, account: ProviderAccount)] = []
        for (index, candidate) in candidates.enumerated() {
            let account = candidate.account
            guard account.provider == provider,
                  !excluded.contains(account.id),
                  case .signedIn = candidate.auth,
                  !candidate.exhausted else {
                continue
            }
            let effectivePeak: Double
            if exposesLimits {
                guard let peak = candidate.peakPercent,
                      peak.isFinite,
                      peak >= 0,
                      peak < maxEligiblePeakPercent else {
                    continue
                }
                effectivePeak = peak
            } else {
                effectivePeak = 0
            }
            eligible.append((index: index, peak: effectivePeak, account: account))
        }
        guard !eligible.isEmpty else { return nil }
        let sorted = eligible.sorted { lhs, rhs in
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

    static func objective(fromSourcePrompt prompt: String?, threadTitle: String, excluding secrets: [String] = []) -> String {
        let trimmedPrompt = prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedTitle = threadTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmedPrompt.isEmpty ? trimmedTitle : trimmedPrompt
        guard !candidate.isEmpty else { return fallbackObjective }
        let cleaned = ContinuationHandoffIntent.sanitized(candidate, excluding: secrets)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, containsInformativeText(cleaned) else { return fallbackObjective }
        return String(String.UnicodeScalarView(cleaned.unicodeScalars.prefix(1_500)))
    }

    static func remainingWork(completedTools _: Int) -> String {
        remainingText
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

    private static func containsInformativeText(_ cleaned: String) -> Bool {
        let stripped = cleaned
            .replacingOccurrences(of: "[redacted]", with: "")
            .replacingOccurrences(of: "[redacted path]", with: "")
            .replacingOccurrences(of: "API_KEY:", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stripped.count >= 4
    }
}
