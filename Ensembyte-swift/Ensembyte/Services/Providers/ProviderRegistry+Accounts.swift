/**
 * [INPUT]: CLI-এর নিজস্ব হোম, লগইনের পরিচয় আর প্রোভাইডারের ব্যবহার।
 * [OUTPUT]: লগইনের পরিচয় আর কোটা পড়ে। একই workspace-এর অ্যাকাউন্টে টার্নের ক্রেডিট ত্রুটি ধরে রাখে। রিসেটের প্রমাণ আলাদা রাখে।
 * [POS]: চ্যাটের অ্যাকাউন্টের পর্যবেক্ষণ আর নতুন চ্যাটের ডিফল্ট নির্বাচন আলাদা রাখে।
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
    var lastAuthReadFailed = false
    fileprivate var codexLimitProblem: String?
    fileprivate(set) var codexWorkspace: ProviderAccountPrincipal?
    fileprivate var codexHomeWorkspace: ProviderAccountPrincipal?
    fileprivate var unscopedCreditDenialUntil: Date?
    var checkFailed: Bool { lastUsageReadFailed || lastAuthReadFailed || isWaitingForSignIn }
    var needsSignIn: Bool { auth == .signedOut || limits?.requiresSignIn == true }

    init(auth: ProviderStatus.Auth = .unknown) {
        self.auth = auth
    }
}

extension ProviderAccountState {
    @MainActor
    func canFinishSignIn(for provider: ProviderKind) -> Bool {
        guard case .signedIn = auth, !lastAuthReadFailed, !needsSignIn else { return false }
        return !PlanLimitsReader.exposesLimits(provider) || (limits != nil && !lastUsageReadFailed)
    }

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
                      !state.checkFailed,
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

    func usageAccount(for provider: ProviderKind, boundAccountID: UUID?) -> ProviderAccount? {
        let account = if let boundAccountID { accounts.account(boundAccountID) } else { accounts.activeAccount(for: provider) }
        guard let account, account.provider == provider, isLiveAccount(account) else { return nil }
        return account
    }

    func accountState(_ id: UUID) -> ProviderAccountState {
        guard let account = accounts.account(id), !removingAccounts.contains(id) else { return ProviderAccountState() }
        var state = accountStates[id] ?? ProviderAccountState()
        guard account.provider == .codex, !state.needsSignIn else { return state }
        let now = accountObservationNow()
        let workspaceBlocked = state.codexWorkspace.map { workspace in
            if let until = codexWorkspaceDenials[workspace], now < until { return true }
            return accountStates.contains { otherID, other in
                otherID != id && other.codexWorkspace == workspace &&
                other.limits?.workspaceCreditsDepleted == true && !other.needsSignIn &&
                !removingAccounts.contains(otherID) && accounts.account(otherID) != nil
            }
        } ?? false
        guard workspaceBlocked || state.unscopedCreditDenialUntil.map({ now < $0 }) == true else { return state }
        // মিটার যেমন আছে তেমনই থাকে। একই workspace-এর নিষেধ কেবল দেখানো ও অ্যাকাউন্ট নির্বাচনে প্রযোজ্য।
        var limits = state.limits ?? PlanLimits(windows: [])
        limits.limitReached = true
        limits.workspaceCreditsDepleted = true
        if !state.lastUsageReadFailed || limits.problem == nil { limits.problem = "This workspace is out of credits." }
        state.limits = limits
        return state
    }

    func noteWorkspaceCreditDenial(for accountID: UUID) {
        guard let account = accounts.account(accountID), account.provider == .codex,
              isLiveAccount(account), accountStates[accountID]?.auth != .signedOut else { return }
        let now = accountObservationNow()
        codexWorkspaceDenials = codexWorkspaceDenials.filter { now < $0.value }
        var state = accountStates[accountID] ?? ProviderAccountState()
        state.unscopedCreditDenialUntil = now.addingTimeInterval(AccountCooldownTracker.defaultCooldown)
        bindWorkspaceDenial(&state, at: now)
        accountStates[accountID] = state
    }

    // ত্রুটির পরে প্রথমবার পরিচয় পাওয়া গেলে একই সময়সীমা বাকি অ্যাকাউন্টেও প্রযোজ্য হয়।
    private func bindWorkspaceDenial(_ state: inout ProviderAccountState, at now: Date) {
        guard let until = state.unscopedCreditDenialUntil, let workspace = state.codexWorkspace else { return }
        state.unscopedCreditDenialUntil = nil
        if until > now { codexWorkspaceDenials[workspace] = max(until, codexWorkspaceDenials[workspace] ?? until) }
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
        var state = accountStates[account.id] ?? ProviderAccountState()
        state.lastAuthReadFailed = auth == .unknown
        guard auth != .unknown else {
            accountStates[account.id] = state
            return true
        }
        var email: String?
        var plan: String?
        var homeWorkspace: ProviderAccountPrincipal?
        if case .signedIn(let observedEmail) = auth {
            email = observedEmail
            if account.provider == .codex,
               let home = account.home ?? environment.flatMap({ account.provider.defaultAccountHome(in: $0) }) {
                let identity = ProviderAccountStore.codexIdentity(home: home)
                email = email ?? identity.email
                plan = identity.plan
                homeWorkspace = identity.workspace
            }
        }
        let previous = AutoSwitchPolicy.normalizedEmail(accounts.account(account.id)?.email)
        let current = AutoSwitchPolicy.normalizedEmail(email)
        let changedOwner = previous != nil && previous != current && (current != nil || account.provider == .grok)
        let changedWorkspace = state.codexHomeWorkspace != nil && homeWorkspace != nil && state.codexHomeWorkspace != homeWorkspace
        if auth == .signedOut || changedOwner || changedWorkspace {
            accountReads[account.id]?[.usage] = nil
            var cleared = ProviderAccountState()
            cleared.isChecking = state.isChecking
            cleared.isWaitingForSignIn = state.isWaitingForSignIn
            state = cleared
        }
        if let homeWorkspace {
            state.codexHomeWorkspace = homeWorkspace
            if state.codexWorkspace == nil { state.codexWorkspace = homeWorkspace }
            bindWorkspaceDenial(&state, at: observedAt)
        }
        state.auth = auth
        state.authObservedAt = observedAt
        state.appendSnapshot(at: observedAt)
        accountStates[account.id] = state
        if case .signedIn = auth { accounts.noteIdentity(account.id, email: email, plan: plan) }
        return true
    }

    func recordAccountUsage(_ limits: PlanLimits?, from read: ProviderAccountRead) {
        guard read.kind == .usage, !Task.isCancelled, isCurrentAccountRead(read) else { return }
        discardAccountRead(read)
        let id = read.account.id
        var state = accountStates[id] ?? ProviderAccountState()
        guard var limits else {
            state.lastUsageReadFailed = true
            accountStates[id] = state
            return
        }
        let observedAt = accountObservationNow()
        // নতুন চেক ব্যর্থ হলে পুরোনো কোটা দিয়ে সেই ত্রুটি ঢেকে দেওয়া যাবে না।
        state.lastUsageReadFailed = limits.requiresSignIn || (!limits.limitReached && limits.windows.isEmpty)
        if read.account.provider == .codex {
            if limits.ordinaryUsageAllowed == nil, let prior = state.limits, prior.limitReached,
               limits.workspace == nil || state.codexWorkspace == nil || limits.workspace == state.codexWorkspace {
                limits.limitReached = true
                if limits.resetOwner == nil { limits.workspace = limits.workspace ?? prior.workspace }
                limits.workspaceCreditsDepleted = limits.workspaceCreditsDepleted || prior.workspaceCreditsDepleted
                if !state.lastUsageReadFailed, prior.workspaceCreditsDepleted || limits.problem == nil {
                    limits.problem = state.codexLimitProblem ?? limits.problem
                }
            }
            if !state.lastUsageReadFailed || !limits.limitReached {
                state.codexLimitProblem = limits.limitReached ? limits.problem : nil
            }
            if let workspace = limits.workspace { state.codexWorkspace = workspace }
            bindWorkspaceDenial(&state, at: observedAt)
        }
        state.limits = limits
        state.usageObservedAt = limits.windows.contains { $0.percent.isFinite } ? observedAt : nil
        state.appendSnapshot(at: observedAt)
        accountStates[id] = state
        accounts.noteIdentity(id, email: nil, plan: limits.planName)
    }

    func readAccountAuth(
        _ account: ProviderAccount, executable: URL, environment: [String: String]
    ) async -> ProviderStatus.Auth? {
        if let task = authRefreshes[account.id] { return await task.value }
        guard let read = beginAccountRead(account, kind: .auth) else { return nil }
        let task = Task<ProviderStatus.Auth?, Never> {
            defer {
                authRefreshes[account.id] = nil
                discardAccountRead(read)
            }
            let auth = await Self.auth(account.provider, executable, environment)
            return recordAccountAuth(auth, from: read, environment: environment) ? auth : nil
        }
        authRefreshes[account.id] = task
        return await task.value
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
        await LoginEnvironment.load()
        let list = accounts.accounts(for: provider)
        await withTaskGroup(of: Void.self) { group in
            for account in list {
                group.addTask { await self.refreshAccount(account) }
            }
        }
        if !Task.isCancelled { accountsFetchedAt[provider] = accountObservationNow() }
    }

    func refreshUsageIfNeeded(_ account: ProviderAccount, force: Bool = false) {
        let state = accountState(account.id)
        if !force, !state.checkFailed, let fetched = state.usageObservedAt,
           (0..<60).contains(accountObservationNow().timeIntervalSince(fetched)) { return }
        Task { await refreshAccount(account) }
    }

    func refreshAccount(_ account: ProviderAccount) async {
        guard isLiveAccount(account) else { return }
        if let task = accountRefreshes[account.id] { return await task.value }
        accountStates[account.id, default: ProviderAccountState()].isChecking = true
        let task = Task {
            defer {
                accountStates[account.id]?.isChecking = false
                accountRefreshes[account.id] = nil
            }
            await LoginEnvironment.load()
            guard !Task.isCancelled else { return }
            guard isLiveAccount(account), let executable = executable(for: account.provider) else {
                accountStates[account.id]?.lastAuthReadFailed = true
                return
            }
            ProviderAccountStore.prepareHome(of: account, environment: LoginEnvironment.current)
            let environment = environment(for: account.provider, account: account)
            guard case .signedIn? = await readAccountAuth(account, executable: executable, environment: environment),
                  !Task.isCancelled, PlanLimitsReader.exposesLimits(account.provider),
                  let read = beginAccountRead(account, kind: .usage) else { return }
            defer { discardAccountRead(read) }
            let limits = await PlanLimitsReader.read(account.provider, executable: executable, environment: environment)
            recordAccountUsage(limits, from: read)
        }
        accountRefreshes[account.id] = task
        await task.value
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

    /// নতুন হোম তৈরি হলে watchSignIn সেই হোমেই টার্মিনালের লগইন চালায়।
    func addAccount(_ provider: ProviderKind) async -> ProviderAccount? {
        await LoginEnvironment.load()
        guard let account = accounts.addAccount(provider, environment: LoginEnvironment.current) else { return nil }
        accountStates[account.id] = ProviderAccountState(auth: .signedOut)
        return account
    }

    private func cancelAccountChecks(_ id: UUID) {
        accountReads[id] = nil
        accountRefreshes[id]?.cancel()
        authRefreshes[id]?.cancel()
    }

    /// একই হোমে আগের লগইন বৈধ থাকতে পারে। টার্মিনাল সফল হওয়ার পরের চেকই নতুন লগইন নিশ্চিত করে।
    func watchSignIn(
        _ account: ProviderAccount,
        timeout: Duration = .seconds(300),
        interval: Duration = .seconds(3),
        openTerminal: (String) -> Bool
    ) {
        guard isLiveAccount(account) else { return }
        let id = account.id
        accountSignInWatches.removeValue(forKey: id)?.cancel()
        cancelAccountChecks(id)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("login-\(UUID().uuidString)", isDirectory: true)
        let success = directory.appendingPathComponent("success")
        let failure = directory.appendingPathComponent("failure")
        let path = Self.quoteLoginPath(directory.path)
        let command = """
        if [ -d \(path) ]; then
            if \(Self.loginCommand(for: account)); then
                /bin/mkdir \(path)/success
            else
                /bin/mkdir \(path)/failure
                exit 1
            fi
        fi
        """
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
        } catch {
            accountStates[id, default: ProviderAccountState()].lastAuthReadFailed = true
            accountStates[id]?.isWaitingForSignIn = false
            return
        }
        guard openTerminal(command) else {
            try? FileManager.default.removeItem(at: directory)
            accountStates[id, default: ProviderAccountState()].lastAuthReadFailed = true
            accountStates[id]?.isWaitingForSignIn = false
            return
        }

        accountStates[id, default: ProviderAccountState()].isWaitingForSignIn = true
        let deadline = ContinuousClock.now.advanced(by: timeout)
        accountSignInWatches[id] = Task { [weak self] in
            var terminalCompleted = false
            var verified = false
            defer {
                try? FileManager.default.removeItem(at: directory)
                if !Task.isCancelled, let self, self.isLiveAccount(account) {
                    self.accountStates[id]?.isWaitingForSignIn = false
                    if !verified { self.accountStates[id]?.lastAuthReadFailed = true }
                    self.accountSignInWatches[id] = nil
                }
            }
            while !Task.isCancelled, ContinuousClock.now < deadline {
                try? await Task.sleep(for: min(interval, ContinuousClock.now.duration(to: deadline)))
                guard let self, !Task.isCancelled, self.isLiveAccount(account), ContinuousClock.now < deadline else { return }
                if !terminalCompleted {
                    if FileManager.default.fileExists(atPath: failure.path) { return }
                    guard FileManager.default.fileExists(atPath: success.path) else { continue }
                    terminalCompleted = true
                    // লগইন চলাকালে শুরু হওয়া চেক শেষ হওয়ার আগে একই হোমে আরেকটি CLI চালাই না।
                    let refresh = self.accountRefreshes[id]
                    let auth = self.authRefreshes[id]
                    self.cancelAccountChecks(id)
                    await refresh?.value
                    _ = await auth?.value
                    guard !Task.isCancelled, self.isLiveAccount(account), ContinuousClock.now < deadline else { return }
                    self.accountStates[id]?.lastAuthReadFailed = true
                    self.accountStates[id]?.lastUsageReadFailed = PlanLimitsReader.exposesLimits(account.provider)
                }
                guard self.executable(for: account.provider) != nil else { return }
                await self.refreshAccount(account)
                guard !Task.isCancelled, self.isLiveAccount(account), ContinuousClock.now < deadline else { return }
                guard self.accountState(id).canFinishSignIn(for: account.provider) else { continue }
                verified = true
                self.accountStates[id]?.isWaitingForSignIn = false
                if self.accounts.activeAccount(for: account.provider)?.id == id {
                    if !self.status(account.provider).isInstalled { await self.refresh(account.provider) }
                    if !Task.isCancelled, self.accounts.activeAccount(for: account.provider)?.id == id {
                        await self.loadCatalog(account.provider, force: true)
                    }
                }
                return
            }
        }
    }

    /// Signs the account's CLI out (which takes its Keychain item along) and deletes its
    /// home. The default account is the CLI's own home and is never removed.
    func removeAccount(_ account: ProviderAccount) async {
        guard !account.isDefault, isLiveAccount(account) else { return }
        removingAccounts.insert(account.id)
        defer { removingAccounts.remove(account.id) }
        cancelAccountChecks(account.id)
        accountStates[account.id] = nil
        accountSignInWatches[account.id]?.cancel()
        accountSignInWatches[account.id] = nil
        if ProviderAccountStore.ownsHome(of: account), let arguments = account.provider.logoutArguments, let executable = executable(for: account.provider) {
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
        let quoted = quoteLoginPath(home)
        let unset = ProviderAccountStore.isolatedAuthEnvironmentKeys(for: account.provider).map { "-u \($0)" }
        return (["/usr/bin/env"] + unset + ["\(variable)=\(quoted)", account.provider.loginCommand]).joined(separator: " ")
    }

    private static func quoteLoginPath(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
