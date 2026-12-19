/**
 * [INPUT]: চ্যাটের মালিক, প্রোভাইডার আর অ্যাকাউন্টের সর্বশেষ চেক।
 * [OUTPUT]: ব্যবহৃত শতাংশ, workspace ক্রেডিটের বাধা, লগইন, আবার চেক করা আর পরিচয় আর workspace যাচাই করা reset।
 * [POS]: চ্যাট আর সেটিংসে একই অ্যাকাউন্টের ফল আর কাজ একসঙ্গে রাখে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

struct PlanLimitsView: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind
    var boundAccountID: UUID? = nil

    static func usageText(_ percent: Double) -> String {
        guard percent.isFinite, percent >= 0 else { return "Unknown" }
        return percent.formatted(.number.precision(.fractionLength(0))) + "% used"
    }

    var body: some View {
        let registry = model.providers
        let account = registry.usageAccount(for: provider, boundAccountID: boundAccountID)
        let state = account.map { registry.accountState($0.id) }
        let limits = provider.supportsAccounts ? state?.limits : registry.planLimits[provider]
        let isLoading = state?.isChecking ?? registry.loadingLimits.contains(provider)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(verbatim: limits?.planName.map { "Plan usage limits · \($0)" } ?? "Plan usage limits")
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.secondaryText)
                Spacer(minLength: 8)
                if isLoading {
                    ProgressView().controlSize(.mini)
                }
            }
            if let account, registry.accounts.accounts(for: provider).count > 1 {
                Text(verbatim: account.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .padding(.top, 4)
            }
            if let account, let state, state.needsSignIn || state.checkFailed {
                HStack {
                    Text(state.needsSignIn ? "Sign in again to this account." : "Couldn’t verify current usage.")
                        .font(.system(size: 12))
                    Spacer()
                    Button(state.needsSignIn ? "Sign in" : "Retry") {
                        if state.needsSignIn { model.openLogin(for: account) }
                        else { registry.refreshUsageIfNeeded(account, force: true) }
                    }
                    .disabled(isLoading || state.isWaitingForSignIn)
                    .controlSize(.small)
                }
                .padding(.top, 10)
            } else if provider.supportsAccounts && account == nil {
                Text("This chat’s account is unavailable.").padding(.top, 8)
            } else if let limits {
                ForEach(limits.windows) { window in
                    LimitRow(window: window)
                        .padding(.top, 14)
                }
                // The rule sits between the windows and the banked resets, so only where
                // both are there: a plan with no resets to bank used to end on a line to nothing.
                if let credits = limits.resetCredits, !limits.workspaceCreditsDepleted {
                    if !limits.windows.isEmpty {
                        Divider()
                            .padding(.top, 14)
                    }
                    BankedResetsView(provider: provider, accountID: account?.id, credits: credits, binding: limits.resetBinding)
                        .id(limits.resetBinding)
                        .id(account?.id)
                        .padding(.top, 14)
                }
                if let problem = limits.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12))
                        .foregroundStyle(Chrome.warning)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 12)
                }
            } else if !isLoading {
                Text(verbatim: "\(provider.displayName) did not report plan limits.")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.top, 8)
            }
        }
        .task(id: account?.id) {
            if let account { registry.refreshUsageIfNeeded(account) }
            else if !provider.supportsAccounts { registry.refreshPlanLimits(provider) }
        }
        .animation(Chrome.panelSlide, value: limits)
    }
}

/// A pay-as-you-go balance: what is left of the credit the API key is billed against, as one
/// settings row. The title and its note on the left, the amount and the dashboard's top-up
/// page on the right; a balance that is gone reads in the danger colour and says so in the
/// note. Shared by the usage popover and Settings, Providers.
struct CreditsView: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind

    var body: some View {
        let registry = model.providers
        let credits = registry.credits[provider]
        let isLoading = registry.loadingCredits.contains(provider)
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Remaining credits")
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.primaryText)
                if let note = note(for: credits, isLoading: isLoading) {
                    Text(verbatim: note)
                        .font(.system(size: 11))
                        .foregroundStyle(Chrome.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 10) {
                if isLoading {
                    ProgressView().controlSize(.mini)
                }
                if let credits {
                    Text(verbatim: credits.amountText)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(credits.isDepleted ? Chrome.danger : Chrome.primaryText)
                        .lineLimit(1)
                }
                if let topUpURL = CreditsReader.topUpURL(provider) {
                    Link("Top up", destination: topUpURL)
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
            }
        }
        .animation(.easeOut(duration: 0.15), value: credits)
    }

    /// The line under the title: the top-up and grant split while there is credit, the
    /// consequence once there is none, and what happened when nothing came back.
    private func note(for credits: ProviderCredits?, isLoading: Bool) -> String? {
        guard let credits else {
            return isLoading ? nil : "\(provider.displayName) did not report a balance."
        }
        if credits.isDepleted {
            return "\(provider.displayName) declines turns until the balance is topped up."
        }
        return credits.breakdownText
    }
}

private struct LimitRow: View {
    let window: PlanLimits.Window

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(verbatim: window.title)
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let resetsAt = window.resetsAt {
                    Text(verbatim: "Resets \(Self.resetText(resetsAt))")
                        .font(.system(size: 12))
                        .foregroundStyle(Chrome.secondaryText)
                        .lineLimit(1)
                }
                Text(verbatim: PlanLimitsView.usageText(window.percent))
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .monospacedDigit()
            }
            if let detail = window.detail {
                Text(verbatim: detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
            UsageBar(fraction: window.percent / 100, tint: Self.tint(for: window.percent), label: window.title)
        }
    }

    private static func tint(for percent: Double) -> Color {
        if percent >= 90 { return Chrome.danger }
        if percent >= 75 { return Chrome.warning }
        return Chrome.accent
    }

    /// "in 3 hr 34 min" within a day, a weekday and time within a week, and a date beyond that.
    static func resetText(_ date: Date, now: Date = .now) -> String {
        let seconds = max(0, date.timeIntervalSince(now))
        if seconds < 86_400 {
            let hours = Int(seconds) / 3_600
            let minutes = Int(seconds) % 3_600 / 60
            return hours > 0 ? "in \(hours) hr \(minutes) min" : "in \(max(1, minutes)) min"
        }
        if seconds < 6 * 86_400 {
            return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}

/// One banked reset, moved out of the view so both views can name it.
fileprivate struct BankedResetRowModel: Identifiable {
    var id: String
    var credit: PlanLimits.ResetCredit?
}

/// প্রতিটি স্বতন্ত্র reset আর আইডি ছাড়া ব্যবহারের একটিমাত্র বোতাম দেখায়।
private struct BankedResetsView: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind
    let accountID: UUID?
    let credits: PlanLimits.ResetCredits
    let binding: PlanLimits.ResetBinding

    fileprivate enum Phase: Equatable {
        case idle
        case confirming(String)
        case applying(String)
        case done(PlanLimits.ResetOutcome)
        case failed(String)
    }

    @State private var phase: Phase = .idle
    @State private var settle: Task<Void, Never>?

    var body: some View {
        let choices = credits.choices(at: .now)
        let rows = choices.filter { binding.canSpend(provider, id: $0?.id) }.map { credit in
            BankedResetRowModel(id: credit.map { "credit-" + $0.id } ?? "unlisted", credit: credit)
        }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(verbatim: "Banked resets")
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.primaryText)
                Text(verbatim: "· \(countText)")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .contentTransition(.numericText())
            }
            // One line to a screen reader too, "Banked resets, 2 available".
            .accessibilityElement(children: .combine)
            if choices.count != rows.count {
                Text("Refresh usage to verify the account before using a reset.")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.top, 6)
            }
            statusLine
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                BankedResetRow(
                    row: row,
                    index: index,
                    several: rows.count > 1,
                    phase: phase,
                    onConfirm: { phase = .confirming(row.id) },
                    onCancel: { phase = .idle },
                    onUse: { spend(row) }
                )
                .padding(.top, 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(Chrome.panelSlide, value: phase)
        .animation(Chrome.panelSlide, value: credits)
        .onDisappear { settle?.cancel() }
    }

    /// The outcome once a reset was spent, the error when it failed; nothing while idle.
    @ViewBuilder private var statusLine: some View {
        switch phase {
        case .done(let outcome):
            HStack(spacing: 5) {
                Image(systemName: outcome == .reset ? "checkmark.circle.fill" : "info.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(outcome == .reset ? Chrome.success : Chrome.secondaryText)
                    .symbolEffect(.bounce, value: phase)
                Text(verbatim: outcome.message)
                    .font(.system(size: 11))
                    .foregroundStyle(outcome == .reset ? Chrome.success : Chrome.secondaryText)
            }
            .padding(.top, 4)
            .transition(.blurReplace)
        case .failed(let message):
            Text(verbatim: message)
                .font(.system(size: 11))
                .foregroundStyle(Chrome.danger)
                .padding(.top, 4)
                .transition(.blurReplace)
        default:
            EmptyView()
        }
    }

    private var countText: String {
        switch credits.availableCount {
        case 0: "None available yet"
        case 1: "1 available"
        default: "\(credits.availableCount) available"
        }
    }

    private func spend(_ row: BankedResetRowModel) {
        phase = .applying(row.id)
        settle?.cancel()
        settle = Task {
            do {
                try Task.checkCancellation()
                let outcome = try await model.providers.consumeResetCredit(provider, row.credit?.id, accountID: accountID, displayed: binding)
                phase = .done(outcome)
            } catch {
                phase = .failed(error.localizedDescription)
            }
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            phase = .idle
        }
    }
}

/// One banked reset: its title and expiry on the left; on the right the button that spends it,
/// which turns into a Cancel / Reset now pair before anything is sent, and into a spinner while
/// the app-server works.
private struct BankedResetRow: View {
    let row: BankedResetRowModel
    let index: Int
    let several: Bool
    let phase: BankedResetsView.Phase
    let onConfirm: () -> Void
    let onCancel: () -> Void
    let onUse: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.credit?.title ?? (several && row.credit != nil ? "Reset \(index + 1)" : "Reset"))
                    .font(.system(size: 13))
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                Text(verbatim: row.credit?.detail ?? expiryText)
                    .font(.system(size: 11))
                    .foregroundStyle(Chrome.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 12)
            control
        }
    }

    private var expiryText: String {
        guard let expiresAt = row.credit?.expiresAt else { return "No expiry reported" }
        if expiresAt <= .now { return "Expired" }
        return "Expires " + LimitRow.resetText(expiresAt)
    }

    @ViewBuilder private var control: some View {
        switch phase {
        case .confirming(let id) where id == row.id:
            HStack(spacing: 6) {
                Button("Cancel", action: onCancel).buttonStyle(.glass).controlSize(.small)
                Button("Reset now", action: onUse).buttonStyle(.glassProminent).controlSize(.small).tint(Chrome.accent)
            }
            .transition(.blurReplace)
        case .applying(let id) where id == row.id:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(verbatim: "Resetting…")
                    .font(.system(size: 12))
                    .foregroundStyle(Chrome.secondaryText)
            }
            .transition(.blurReplace)
        default:
            Button("Use reset", action: onConfirm).buttonStyle(.glass).controlSize(.small)
                .disabled(isApplying)
                .transition(.blurReplace)
        }
    }

    private var isApplying: Bool {
        if case .applying = phase { true } else { false }
    }
}

/// A thin capsule filled to a fraction, the bar under every limit and the context window.
struct UsageBar: View {
    let fraction: Double
    let tint: Color
    /// What the bar measures, for VoiceOver. The percentage on its own said nothing about
    /// which window or balance it belonged to.
    var label = "Used"

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Chrome.overlay(0.1))
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: max(fraction > 0 ? 5 : 0, proxy.size.width * min(max(fraction, 0), 1)))
            }
        }
        .frame(height: 5)
        .accessibilityElement()
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityValue(Text(verbatim: "\(Int((min(max(fraction, 0), 1) * 100).rounded()))% used"))
    }
}
