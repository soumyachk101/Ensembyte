/**
 * [INPUT]: Uses LimitContinueTargetResolver and the open chat’s account state for switch and continue actions.
 * [OUTPUT]: Renders default account selection, verified usage and login recovery, one-click switch-and-continue actions for stopped chats, freshness, reset times, and recent history.
 * [POS]: Adds account controls to the native plan usage panel.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import SwiftUI

/// The provider's accounts under its usage limits, for providers with more than one: a
/// compact row each with its session and week use, the one in use marked. A click moves
/// the provider to that account for new sessions. When the account in use is close to a limit
/// and another has room, a switch button leads the list.
struct UsageAccountSwitcher: View {
    @Environment(AppModel.self) private var model
    let provider: ProviderKind
    @State private var continuing = false

    var body: some View {
        let registry = model.providers
        let accounts = registry.accounts.accounts(for: provider)
        if accounts.count > 1 || accounts.contains(where: { registry.accountState($0.id).auth == .signedOut }) {
            let activeID = registry.accounts.activeAccount(for: provider)?.id
            let blocked = LimitContinueTargetResolver.blockedThread(for: provider, in: model)
            let target = blocked.flatMap {
                LimitContinueTargetResolver.preferredTarget(
                    for: provider, excluding: $0.providerAccountID, in: model, threadID: $0.id
                )
            }
            VStack(alignment: .leading, spacing: 0) {
                Divider().padding(.vertical, 14)
                Text(verbatim: "Accounts")
                    .font(.system(.body))
                    .foregroundStyle(Chrome.secondaryText)
                    .padding(.bottom, 6)
                if let blocked, let target {
                    Button {
                        continuing = true
                        Task {
                            defer { continuing = false }
                            if await model.autoContinue.continueStoppedThread(blocked.id, on: target.id) == nil {
                                model.showToast("Could not verify this account for the stopped chat. Refresh usage and try again.")
                            }
                        }
                    } label: {
                        Label("Continue open chat on \(target.title)", systemImage: "arrow.uturn.right.circle")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Chrome.accent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Chrome.accent.opacity(0.12)))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(continuing || model.autoContinue.isHandoffInFlight(for: blocked.id))
                    .help("Open a continuation thread on \(target.title) and send where this chat stopped")
                    .padding(.bottom, 6)
                } else if blocked == nil, let better = registry.accountWithHeadroom(
                    for: provider, coolingDown: { model.autoContinue.isAccountLimited($0) }
                ) {
                    Button {
                        LimitContinueTargetResolver.selectAccount(better, in: model)
                    } label: {
                        Label("Switch to \(better.title)", systemImage: "arrow.left.arrow.right")
                            .font(.system(.callout, weight: .medium))
                            .foregroundStyle(Chrome.warning)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Chrome.warning.opacity(0.12)))
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Use this account for new chats")
                    .padding(.bottom, 6)
                }
                ForEach(accounts) { account in
                    UsageAccountRow(account: account, isActive: account.id == activeID)
                }
            }
            .task(id: provider) {
                await registry.refreshAccounts(provider, force: false)
            }
        }
    }
}

private struct UsageAccountRow: View {
    @Environment(AppModel.self) private var model
    let account: ProviderAccount
    let isActive: Bool

    @State private var isHovered = false
    @State private var showsDetails = false

    var body: some View {
        let state = model.providers.accountState(account.id)
        let canSwitch = LimitContinueTargetResolver.canSelect(account, in: model)
        HStack(spacing: 6) {
            switchButton(state, canSwitch: canSwitch)
            Button {
                showsDetails.toggle()
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Chrome.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Account usage details")
            .accessibilityLabel(Text("Usage details for \(account.title)"))
            .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
                details(state)
            }
        }
        .padding(.horizontal, -6)
    }

    private func switchButton(_ state: ProviderAccountState, canSwitch: Bool) -> some View {
        Button {
            LimitContinueTargetResolver.selectAccount(account, in: model)
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .strokeBorder(isActive ? Chrome.accent : .clear, lineWidth: 1.5)
                    Circle()
                        .fill(Chrome.overlay(0.09))
                        .frame(width: 17, height: 17)
                    Text(verbatim: account.title.first.map { String($0).uppercased() } ?? "?")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(isActive ? Chrome.primaryText : Chrome.secondaryText)
                }
                .frame(width: 22, height: 22)
                Text(verbatim: account.title)
                    .foregroundStyle(Chrome.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isActive {
                    Text(verbatim: "Default")
                        .foregroundStyle(Chrome.accent)
                        .fixedSize()
                }
                Spacer(minLength: 8)
                if state.needsSignIn {
                    Text("Sign in").foregroundStyle(Chrome.warning)
                } else if state.checkFailed {
                    Text("Unverified").foregroundStyle(Chrome.secondaryText)
                } else if state.isLimitReached {
                    Text(state.limits?.workspaceCreditsDepleted == true ? "Workspace out of credits" : "Limit reached")
                        .foregroundStyle(Chrome.warning)
                } else if state.auth == .unknown, state.limits?.windows.isEmpty != false {
                    Text("Unknown")
                        .foregroundStyle(Chrome.secondaryText)
                } else {
                    usage(state.limits)
                }
            }
            .font(.system(.callout))
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Chrome.overlay(canSwitch && isHovered ? 0.06 : 0))
            )
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!canSwitch)
        .onHover { isHovered = $0 }
        .help(canSwitch ? "Use \(account.title) for \(account.provider.displayName)" : "")
    }

    private func details(_ state: ProviderAccountState) -> some View {
        let auth = state.authObservedAt == nil ? ProviderAccountSnapshot.Auth.unknown : .init(state.auth)
        let windows = (state.limits?.windows ?? []).filter { $0.percent.isFinite }
        return VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: account.title)
                .font(.system(.callout, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verbatim: auth.rawValue)
            Text("Auth checked \(observationTime(state.authObservedAt))")
            Text("Usage read \(observationTime(state.usageObservedAt))")
            if state.isWaitingForSignIn {
                Text("Waiting for sign-in…")
            } else if state.needsSignIn {
                Button("Sign in") { model.openLogin(for: account) }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
            if windows.isEmpty {
                Text("Usage and reset unknown")
            } else {
                ForEach(windows) { window in
                    Text("\(window.title) · \(PlanLimitsView.usageText(window.percent)) · Reset \(observationTime(window.resetsAt))")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !state.history.isEmpty {
                Divider()
                Text("Recent history")
                    .font(.system(.caption, weight: .semibold))
                ForEach(Array(state.history.suffix(4).reversed().enumerated()), id: \.offset) { _, snapshot in
                    let values = snapshot.windows.prefix(2).map { "\($0.kind.rawValue) \(PlanLimitsView.usageText($0.percent))" }
                    let summary = ([snapshot.auth.rawValue] + values).joined(separator: " · ")
                    Text("\(observationTime(snapshot.observedAt)) · \(summary)")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.system(.caption))
        .foregroundStyle(Chrome.secondaryText)
        .padding(12)
        .frame(width: 258, alignment: .leading)
    }

    private func observationTime(_ date: Date?) -> String {
        date?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? "unknown"
    }

    /// "S 42% used · W 91% used", a window near its limit in the warning colour.
    private func usage(_ limits: PlanLimits?) -> Text {
        let windows = (limits?.windows ?? []).filter { !$0.id.contains("extra") && $0.percent.isFinite }
        let session = windows.first { $0.title.hasPrefix("5-hour") }
        let week = windows.first { $0.title.hasPrefix("Weekly") }
        let picked: [(String, PlanLimits.Window)] = session != nil || week != nil
            ? [session.map { ("S", $0) }, week.map { ("W", $0) }].compactMap { $0 }
            : windows.prefix(2).map { ("", $0) }
        guard !picked.isEmpty else { return Text("Unknown").foregroundStyle(Chrome.secondaryText) }
        var line = Text(verbatim: "")
        for (index, (label, window)) in picked.enumerated() {
            if index > 0 {
                let separator = Text(verbatim: " · ").foregroundStyle(Chrome.secondaryText)
                line = Text("\(line)\(separator)")
            }
            let near = window.percent >= ProviderRegistry.nearLimitPercent
            let prefix = label.isEmpty ? "" : "\(label) "
            let value = Text(verbatim: "\(prefix)\(PlanLimitsView.usageText(window.percent))")
                .foregroundStyle(near ? Chrome.warning : Chrome.secondaryText)
            line = Text("\(line)\(value)")
        }
        return line.monospacedDigit()
    }
}
