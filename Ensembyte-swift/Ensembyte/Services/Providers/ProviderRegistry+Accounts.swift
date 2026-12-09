/**
 * [INPUT]: Uses account-specific CLI environments, native account metadata, and usage readers.
 * [OUTPUT]: Provides continuation principal probes, account observations with probe-failure and limit-reached tracking, normalized email deduplication, healthy alternate lookup, scoped manual selection sequences, bounded history, and account selection.
 * [POS]: Publishes auth and usage independently for the account that started each read.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct ProviderAccountRead {
    enum Kind: Hashable { case auth, usage }

    let account: ProviderAccount
    let kind: Kind
    let id: UUID
}

struct ProviderAccountSnapshot: Equatable, Sendable {
    enum Auth: String, Sendable {
        case unknown = "Auth unknown"
        case signedIn = "Signed in"
        case signedOut = "Signed out"

        init(_ auth: ProviderStatus.Auth) {
            switch auth {
            case .unknown: self = .unknown
            case .signedIn: self = .signedIn
            case .signedOut: self = .signedOut
            }
        }
    }

    struct Window: Equatable, Sendable {
        enum Kind: String, Sendable {
            case session = "5-hour"
            case daily = "Daily"
            case weekly = "Weekly"
            case monthly = "Monthly"
            case extra = "Extra"
            case other = "Usage"
        }

        let kind: Kind
        let percent: Double
        let resetsAt: Date?

        init(_ window: PlanLimits.Window) {
            if window.id.contains("extra") {
                kind = .extra
            } else if window.title.hasPrefix("5-hour") {
                kind = .session
            } else if window.title.hasPrefix("Daily") {
                kind = .daily
            } else if window.title.hasPrefix("Weekly") {
                kind = .weekly
            } else if window.title.hasPrefix("Monthly") {
                kind = .monthly
            } else {
                kind = .other
            }
            percent = window.percent
            resetsAt = window.resetsAt
        }
    }

    let observedAt: Date
    let authObservedAt: Date?
    let usageObservedAt: Date?
    let auth: Auth
    let windows: [Window]
}

/// What the last check of one account found.
struct ProviderAccountState: Equatable, Sendable {
    var auth: ProviderStatus.Auth = .unknown
    var authObservedAt: Date?
    var limits: PlanLimits?
    var usageObservedAt: Date?
    private(set) var history: [ProviderAccountSnapshot] = []
    var isChecking = false
    /// A sign-in was opened for this account and is being watched for.
    var isWaitingForSignIn = false
    /// Set when the latest usage probe returned nil so failover avoids stale low readings.
    var lastUsageReadFailed = false

    init(auth: ProviderStatus.Auth = .unknown) {
        self.auth = auth
    }
}

extension ProviderAccountState {
    var isLimitReached: Bool {
        limits?.limitReached == true
    }

    var isExhausted: Bool {
        isLimitReached || (peakPercent.map { $0 >= 95 } ?? false)
    }

    /// The fullest window the account reports, in percent; nil before any usage was read.
    var peakPercent: Double? {
        limits?.windows.filter { !$0.id.contains("extra") && $0.percent.isFinite }.map(\.percent).max()
    }

    mutating func appendSnapshot(at observedAt: Date) {
        let auth = ProviderAccountSnapshot.Auth(auth)
        let windows = (limits?.windows ?? []).filter { $0.percent.isFinite }.map(ProviderAccountSnapshot.Window.init)
        if let last = history.last, last.auth == auth, last.windows == windows { return }
        history.append(ProviderAccountSnapshot(
            observedAt: observedAt,
            authObservedAt: authObservedAt,
            usageObservedAt: usageObservedAt,
            auth: auth,
            windows: windows
        ))
        if history.count > 24 { history.removeFirst(history.count - 24) }
    }
}

extension ProviderRegistry {
    /// An account at or past this share of any window is close to its limit.
    static let nearLimitPercent: Double = 90

    private func normalizedEmails(for account: ProviderAccount) -> Set<String> {
        var emails = Set<String>()
        if let email = AutoSwitchPolicy.normalizedEmail(account.email) {
            emails.insert(email)
        }
        if case .signedIn(let authEmail) = accountState(account.id).auth,
           let normalized = AutoSwitchPolicy.normalizedEmail(authEmail) {
            emails.insert(normalized)
        }
        return emails
    }

    func sharesIdentity(_ candidate: ProviderAccount, with otherAccountID: UUID?) -> Bool {
        guard let otherAccountID else { return false }
        if candidate.id == otherAccountID { return true }
        guard let otherAccount = accounts.account(otherAccountID) else { return false }
        let candidateEmails = normalizedEmails(for: candidate)
        guard !candidateEmails.isEmpty else { return false }
        return !candidateEmails.isDisjoint(with: normalizedEmails(for: otherAccount))
    }

    /// Another signed-in account with room to spare while the one in use is close to its
    /// limit: the one with the most headroom.
    func accountWithHeadroom(
        for provider: ProviderKind,
        excluding excludedID: UUID? = nil,
        coolingDown: (UUID) -> Bool = { _ in false }
    ) -> ProviderAccount? {
        guard let active = accounts.activeAccount(for: provider) else { return nil }
        let targetID = excludedID ?? active.id
        if targetID == active.id {
            let activeState = accountState(active.id)
            let activeNearLimit = activeState.isLimitReached
                || (activeState.peakPercent.map { $0 >= Self.nearLimitPercent } ?? false)
            guard activeNearLimit else { return nil }
        }
        return healthyAlternateAccount(for: provider, excluding: targetID, coolingDown: coolingDown)
    }

    /// Picks the signed-in non-excluded account with the lowest fresh peak usage (`< nearLimitPercent`).
    func healthyAlternateAccount(
        for provider: ProviderKind,
        excluding excludedID: UUID? = nil,
        coolingDown: (UUID) -> Bool = { _ in false }
    ) -> ProviderAccount? {
        guard provider.supportsAccounts else { return nil }
        let now = accountObservationNow()
        let exposesLimits = PlanLimitsReader.exposesLimits(provider)
        return accounts.accounts(for: provider)
            .filter { account in
                !sharesIdentity(account, with: excludedID)
            }
            .compactMap { account -> (ProviderAccount, Double)? in
                let state = accountState(account.id)
                guard case .signedIn = state.auth,
                      !state.lastUsageReadFailed,
                      !state.isLimitReached,
                      !coolingDown(account.id) else { return nil }
                if exposesLimits {
                    guard let observedAt = state.usageObservedAt,
                          observedAt <= now.addingTimeInterval(AutoSwitchPolicy.maxClockSkewTolerance),
                          now.timeIntervalSince(observedAt) <= AutoSwitchPolicy.maxUsageAge,
                          let peak = state.peakPercent,
                          peak.isFinite,
                          peak >= 0,
                          peak < Self.nearLimitPercent else {
                        return nil
                    }
                    return (account, peak)
                }
                return (account, 0)
            }
            .min { $0.1 < $1.1 }?.0
    }

    func accountState(_ id: UUID) -> ProviderAccountState {
        guard accounts.account(id) != nil, !removingAccounts.contains(id) else { return ProviderAccountState() }
        return accountStates[id] ?? ProviderAccountState()
    }

    func isLiveAccount(_ account: ProviderAccount) -> Bool {
        guard !removingAccounts.contains(account.id), let stored = accounts.account(account.id) else { return false }
        return stored.provider == account.provider && stored.home == account.home && stored.addedAt == account.addedAt
    }

    func beginAccountRead(_ account: ProviderAccount, kind: ProviderAccountRead.Kind) -> ProviderAccountRead? {
        guard isLiveAccount(account) else { return nil }
        guard kind != .usage || accountState(account.id).auth != .signedOut else { return nil }
        let read = ProviderAccountRead(account: account, kind: kind, id: UUID())
        accountReads[account.id, default: [:]][kind] = read.id
        return read
    }

    func isCurrentAccountRead(_ read: ProviderAccountRead) -> Bool {
        accountReads[read.account.id]?[read.kind] == read.id && isLiveAccount(read.account)
    }

    func discardAccountRead(_ read: ProviderAccountRead) {
        guard accountReads[read.account.id]?[read.kind] == read.id else { return }
        accountReads[read.account.id]?[read.kind] = nil
    }

    @discardableResult
    func recordAccountAuth(
        _ auth: ProviderStatus.Auth, from read: ProviderAccountRead, environment: [String: String]? = nil
    ) -> Bool {
        guard read.kind == .auth, !Task.isCancelled, isCurrentAccountRead(read) else { return false }
        discardAccountRead(read)
        let account = read.account
        let observedAt = accountObservationNow()
        var state = accountState(account.id)
        state.auth = auth
        state.authObservedAt = observedAt
        if auth == .signedOut {
            accountReads[account.id]?[.usage] = nil
            state.limits = nil
            state.usageObservedAt = nil
            state.lastUsageReadFailed = false
        }
        state.appendSnapshot(at: observedAt)
        accountStates[account.id] = state
        if case .signedIn(let email) = auth {
            if account.provider == .codex,
               let home = account.home ?? environment.flatMap({ account.provider.defaultAccountHome(in: $0) }) {
                let identity = ProviderAccountStore.codexIdentity(home: home)
                accounts.noteIdentity(account.id, email: email ?? identity.email, plan: identity.plan)
            } else {
                accounts.noteIdentity(account.id, email: email, plan: nil)
            }
        }
        return true
    }

    func recordAccountUsage(_ limits: PlanLimits?, from read: ProviderAccountRead) {
        guard read.kind == .usage, !Task.isCancelled, isCurrentAccountRead(read) else { return }
        discardAccountRead(read)
        let id = read.account.id
        var state = accountState(id)
        guard let limits else {
            state.lastUsageReadFailed = true
            accountStates[id] = state
            return
        }
        let observedAt = accountObservationNow()
        state.limits = limits
        state.lastUsageReadFailed = false
        state.usageObservedAt = limits.windows.contains { $0.percent.isFinite } ? observedAt : nil
        state.appendSnapshot(at: observedAt)
        accountStates[id] = state
        accounts.noteIdentity(id, email: nil, plan: limits.planName)
    }

    private func readAccountAuth(
        _ account: ProviderAccount, executable: URL, environment: [String: String]
    ) async -> ProviderStatus.Auth? {
        guard let read = beginAccountRead(account, kind: .auth) else { return nil }
        defer { discardAccountRead(read) }
        let auth = await Self.auth(account.provider, executable, environment)
        return recordAccountAuth(auth, from: read, environment: environment) ? auth : nil
    }

    /// Capture the login using the executable, environment, and directory of the session launch.
    func continuationPrincipal(
        for account: ProviderAccount, executable: URL, environment: [String: String], directory: URL
    ) async -> ProviderAccountPrincipal? {
        guard isLiveAccount(account), !Task.isCancelled else { return nil }
        let principal = await Self.probeContinuationPrincipal(
            for: account, executable: executable, environment: environment, directory: directory
        )
        guard isLiveAccount(account), !Task.isCancelled else { return nil }
        return principal
    }

    /// A fresh provider observation must match the principal already bound to the session.
    func confirmsContinuationAccount(
        _ account: ProviderAccount, matching expected: ProviderAccountPrincipal? = nil, directory: URL? = nil
    ) async -> Bool {
        guard let expected, let directory, isLiveAccount(account),
              let executable = executable(for: account.provider) else { return false }
        let principal = await continuationPrincipal(
            for: account, executable: executable,
            environment: environment(for: account.provider, account: account), directory: directory
        )
        return principal == expected
    }

    static func probeContinuationPrincipal(
        for account: ProviderAccount, executable: URL, environment: [String: String], directory: URL
    ) async -> ProviderAccountPrincipal? {
        guard account.provider == .codex, !Task.isCancelled,
              ProviderAccountStore.hasScopedContinuationHome(account, in: environment) else { return nil }
        let process = StdioProcess(executable: executable, arguments: ["app-server"], directory: directory, environment: environment)
        let connection = JSONRPCConnection(process: process, sendsVersion: false)
        defer { connection.close() }
        do {
            try connection.start()
            _ = try await connection.request("initialize", [
                "clientInfo": ["name": "ensembyte-code", "title": "Ensembyte", "version": .string(AppInfo.version)],
                "capabilities": ["experimentalApi": true],
            ], timeout: .seconds(5))
            connection.notify("initialized")
            let status = try await connection.request("account/read", ["refreshToken": false], timeout: .seconds(5))
            return Task.isCancelled ? nil : codexContinuationPrincipal(fromAccountStatus: status)
        } catch {
            return nil
        }
    }

    static func codexContinuationPrincipal(fromAccountStatus status: JSONValue) -> ProviderAccountPrincipal? {
        guard status["account"]?["type"]?.string == "chatgpt",
              let subject = status["userId"]?.string else { return nil }
        return ProviderAccountPrincipal(provider: .codex, subject: subject)
    }

    /// Checks every account of a provider: who it is signed in as and, for providers that
    /// report them, its usage windows. Accounts are read side by side, each in its own home.
    /// Unforced, a check within the last minute is served as it is: the usage popover asks
    /// every time it opens.
    func refreshAccounts(_ provider: ProviderKind, force: Bool = true) async {
        guard provider.supportsAccounts else { return }
        if !force, let fetched = accountsFetchedAt[provider], accountObservationNow().timeIntervalSince(fetched) < 60 { return }
        // The timestamp is stamped before the sweep, which is what makes the "fresh within
        // a minute" guard on the next ask work; while the sweep is out, a second call for
        // the same provider awaits it here rather than stamping again and starting an
        // unbounded parallel sweep.
        if loadingAccounts.contains(provider) {
            while loadingAccounts.contains(provider), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
            }
            return
        }
        loadingAccounts.insert(provider)
        defer { loadingAccounts.remove(provider) }
        accountsFetchedAt[provider] = accountObservationNow()
        await LoginEnvironment.load()
        let list = accounts.accounts(for: provider)
        await withTaskGroup(of: Void.self) { group in
            for account in list {
                group.addTask { await self.refreshAccount(account) }
            }
        }
    }

    func refreshAccount(_ account: ProviderAccount) async {
        guard isLiveAccount(account), !accountState(account.id).isChecking,
              let executable = executable(for: account.provider) else { return }
        accountStates[account.id, default: ProviderAccountState()].isChecking = true
        defer { accountStates[account.id]?.isChecking = false }

        ProviderAccountStore.prepareHome(of: account, environment: LoginEnvironment.current)
        let environment = environment(for: account.provider, account: account)
        guard await readAccountAuth(account, executable: executable, environment: environment) != nil,
              PlanLimitsReader.exposesLimits(account.provider),
              let read = beginAccountRead(account, kind: .usage) else { return }
        defer { discardAccountRead(read) }
        let limits = await PlanLimitsReader.read(account.provider, executable: executable, environment: environment)
        recordAccountUsage(limits, from: read)
    }

    func recordManualSelection(
        _ account: ProviderAccount,
        scopedProjectID: UUID? = nil,
        scopedThreadID: UUID? = nil
    ) {
        accountSelectionGeneration &+= 1
        lastManualSelection[account.provider] = ManualAccountSelection(
            generation: accountSelectionGeneration,
            accountID: account.id,
            scopedProjectID: scopedProjectID,
            scopedThreadID: scopedThreadID
        )
        accountSelectionChangedAt[account.provider] = accountObservationNow()
    }

    /// Makes `account` the one new sessions and heads of its provider start on. Running
    /// sessions keep the account they started with.
    func useAccount(
        _ account: ProviderAccount,
        scopedProjectID: UUID? = nil,
        scopedThreadID: UUID? = nil
    ) {
        guard isLiveAccount(account) else { return }
        let changedActive = accounts.activeAccount(for: account.provider)?.id != account.id
        if changedActive {
            accounts.select(account.id)
        }
        recordManualSelection(account, scopedProjectID: scopedProjectID, scopedThreadID: scopedThreadID)
        guard changedActive else { return }
        Task {
            await refresh(account.provider)
            refreshPlanLimits(account.provider, force: true)
            await loadCatalog(account.provider, force: true)
        }
    }

    /// Makes a fresh home for a new account; the caller opens its sign-in
    /// (`loginCommand(for:)`) and hands it to `watchSignIn`.
    func addAccount(_ provider: ProviderKind) async -> ProviderAccount? {
        await LoginEnvironment.load()
        guard let account = accounts.addAccount(provider, environment: LoginEnvironment.current) else { return nil }
        accountStates[account.id] = ProviderAccountState(auth: .signedOut)
        return account
    }

    /// Watches an account whose sign-in was just opened until the login lands (five
    /// minutes at most; Refresh picks up a later one).
    func watchSignIn(_ account: ProviderAccount) {
        guard isLiveAccount(account) else { return }
        accountSignInWatches[account.id]?.cancel()
        accountStates[account.id, default: ProviderAccountState()].isWaitingForSignIn = true
        accountSignInWatches[account.id] = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.accountStates[account.id]?.isWaitingForSignIn = false
                    self?.accountSignInWatches[account.id] = nil
                }
            }
            let deadline = Date.now.addingTimeInterval(300)
            while !Task.isCancelled, Date.now < deadline {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !Task.isCancelled, self.isLiveAccount(account),
                      let executable = self.executable(for: account.provider) else { return }
                let environment = self.environment(for: account.provider, account: account)
                if case .signedIn? = await self.readAccountAuth(account, executable: executable, environment: environment) {
                    self.accountStates[account.id]?.isWaitingForSignIn = false
                    await self.refreshAccount(account)
                    if !Task.isCancelled, self.accounts.activeAccount(for: account.provider)?.id == account.id {
                        await self.refresh(account.provider)
                        if self.accounts.activeAccount(for: account.provider)?.id == account.id {
                            self.refreshPlanLimits(account.provider)
                        }
                    }
                    return
                }
            }
        }
    }

    /// Signs the account's CLI out (which takes its Keychain item along) and deletes its
    /// home. The default account is the CLI's own home and is never removed.
    func removeAccount(_ account: ProviderAccount) async {
        guard !account.isDefault, isLiveAccount(account) else { return }
        removingAccounts.insert(account.id)
        defer { removingAccounts.remove(account.id) }
        accountReads[account.id] = nil
        accountStates[account.id] = nil
        accountSignInWatches[account.id]?.cancel()
        accountSignInWatches[account.id] = nil
        if let arguments = account.provider.logoutArguments, let executable = executable(for: account.provider) {
            _ = try? await Shell.run(executable, arguments, environment: environment(for: account.provider, account: account), timeout: 20)
        }
        let wasActive = accounts.activeAccount(for: account.provider)?.id == account.id
        accounts.remove(account.id)
        guard wasActive else { return }
        await refresh(account.provider)
        refreshPlanLimits(account.provider, force: true)
    }

    /// The login command with the account's home in front of it: the prefix wins over
    /// whatever the login shell exports.
    static func loginCommand(for account: ProviderAccount) -> String {
        guard let home = account.home, let variable = account.provider.accountHomeVariable else {
            return account.provider.loginCommand
        }
        let quoted = "'" + home.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "\(variable)=\(quoted) \(account.provider.loginCommand)"
    }
}
