/**
 * [INPUT]: অস্থায়ী CLI, আলাদা হোম আর AutoSwitchAccountTests-এর একাধিক অ্যাকাউন্ট।
 * [OUTPUT]: টার্মিনালের সাইন-ইন, মালিক বদল, workspace-এর নিষেধের পরে কোটার পাঠ আর CLI বন্ধ হলে অ্যাকাউন্ট বদল যাচাই করে।
 * [POS]: আসল লগইন ছাড়াই ProviderRegistry থেকে ThreadRuntime পর্যন্ত পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

@MainActor
final class AccountRecoveryTests: XCTestCase {
    typealias Fixture = AutoSwitchAccountTests.MultiAccountFixture

    func testWorkspaceTurnDenialBlocksSharedAccountsEvenAfterEmptyUsageRefresh() async throws {
        let fixture = try Fixture(accountSpecs: [("source", 0), ("same", 0), ("other", 15)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        let registry = app.providers
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = fixture.accounts[0], sibling = fixture.accounts[1], other = fixture.accounts[2]
        for account in [source, sibling] { try mark(account, "workspace-id", "shared") }
        let runtime = try await fixture.makeRuntime(account: source)
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        await registry.refreshAccounts(.codex)
        XCTAssertEqual(registry.healthyAlternateAccount(for: .codex, excluding: source.id)?.id, sibling.id)
        runtime.rehearseTurn("continue")
        runtime.rehearse(.turnCompleted(status: .failed, error:
            "Your workspace is out of credits. Ask your workspace owner to refill in order to continue."))
        let stopped = await fixture.eventually { !runtime.isRunning && runtime.lastTurnHitLimit }
        XCTAssertTrue(stopped)
        await registry.refreshAccounts(.codex)
        for account in [source, sibling] {
            let state = registry.accountState(account.id)
            XCTAssertTrue(state.isLimitReached)
            XCTAssertTrue(state.limits?.workspaceCreditsDepleted == true)
            XCTAssertTrue(state.limits?.problem?.contains("out of credits") == true)
            XCTAssertFalse(state.needsSignIn)
            XCTAssertEqual(state.peakPercent, 0)
        }
        XCTAssertFalse(registry.accountState(other.id).isLimitReached)
        XCTAssertEqual(registry.healthyAlternateAccount(for: .codex, excluding: source.id)?.id, other.id)
        XCTAssertEqual(registry.planLimits[.codex]?.workspaceCreditsDepleted, true)
    }

    func testCLIStatusRequiresExplicitEvidence() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI("""
            #!/bin/sh
            printf '%s\\n' "$ANSWER"
            exit "$RESULT"
            """)
        for (provider, answer, code, expected): (ProviderKind, String, Int, ProviderStatus.Auth) in [
            (.codex, "Logged in using ChatGPT", 0, .signedIn(nil)),
            (.codex, "API key configured - fixture", 0, .signedIn(nil)),
            (.codex, "Not logged in", 1, .signedOut),
            (.codex, "error loading config: database is locked", 1, .unknown),
            (.codex, "Could not tell whether logged in", 0, .unknown),
            (.codex, "", 0, .unknown),
            (.claude, #"{"loggedIn":false}"#, 1, .signedOut),
            (.claude, #"{"error":"timeout"}"#, 1, .unknown),
            (.claude, #"{"loggedIn":true,"email":"test@example.test"}"#, 0, .signedIn("test@example.test"))
        ] {
            var env = workspace.environment
            env["ANSWER"] = answer
            env["RESULT"] = String(code)
            let result = await ProviderRegistry.auth(provider, cli, env)
            XCTAssertEqual(result, expected, answer)
        }
    }

    func testExistingHomeRepairsOnlySharedPrivateLinksAndKeepsLocalFiles() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let source = workspace.directory.appending(path: "default")
        let files = FileManager.default
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        let fixture = try Fixture(accountSpecs: [("isolation", 0)])
        defer { fixture.cleanUp() }
        let store = fixture.app.providers.accounts
        let env = ["CODEX_HOME": source.path]
        let account = try XCTUnwrap(store.addAccount(.codex, environment: env))
        defer { store.remove(account.id) }
        let home = URL(fileURLWithPath: try XCTUnwrap(account.home))
        for name in ["auth.lock", "auth.json.lock", "ipc", "skills", "auth.json", "app-server-control"] {
            try Data("source".utf8).write(to: source.appending(path: name))
        }
        for name in ["auth.lock", "auth.json.lock", "ipc"] {
            try files.createSymbolicLink(at: home.appending(path: name), withDestinationURL: source.appending(path: name))
        }
        try Data("local".utf8).write(to: home.appending(path: "auth.json"))
        for _ in 0..<2 { ProviderAccountStore.prepareHome(of: account, environment: env) }
        for name in ["auth.lock", "auth.json.lock", "ipc", "app-server-control"] {
            XCTAssertFalse(files.fileExists(atPath: home.appending(path: name).path), name)
            XCTAssertEqual(try Data(contentsOf: source.appending(path: name)), Data("source".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "auth.json")), Data("local".utf8))
        XCTAssertEqual(try Data(contentsOf: home.appending(path: "skills")), Data("source".utf8))
    }

    func testAddedGrokDoesNotInheritTheShellAccountOrOverrideTheDefault() {
        let inherited = ["XAI_API_KEY": "fixture", "GROK_API_KEY": "fixture", "PATH": "/bin"]
        var isolated = inherited
        let extra = ProviderAccount(provider: .grok, home: "/fixture/other")
        ProviderAccountStore.apply(extra, to: &isolated)
        XCTAssertEqual(isolated, ["GROK_HOME": "/fixture/other", "PATH": "/bin"])
        let login = ProviderRegistry.loginCommand(for: extra)
        XCTAssertTrue(login.contains("-u XAI_API_KEY"))
        XCTAssertTrue(login.contains("-u GROK_API_KEY"))
        var original = inherited
        ProviderAccountStore.apply(ProviderAccount(provider: .grok, home: nil), to: &original)
        XCTAssertEqual(original, inherited)
    }

    func testRemovingMisboundRecordCannotDeleteAnotherAccountHome() throws {
        let root = try TemporaryTestWorkspace()
        defer { root.cleanUp() }
        let url = root.directory.appending(path: "accounts.json")
        let ownerStore = ProviderAccountStore(url: url)
        let owner = try XCTUnwrap(ownerStore.addAccount(.grok, environment: ["GROK_HOME": root.directory.path]))
        defer { ownerStore.remove(owner.id) }
        let home = URL(fileURLWithPath: try XCTUnwrap(owner.home))
        let sentinel = home.appending(path: "fixture-local")
        try Data("original".utf8).write(to: sentinel)
        var book = ownerStore.book
        let duplicate = ProviderAccount(provider: .grok, home: owner.home)
        book.accounts.append(duplicate)
        try JSONEncoder().encode(book).write(to: url)
        let reloaded = ProviderAccountStore(url: url)
        reloaded.remove(duplicate.id)
        XCTAssertNil(reloaded.account(duplicate.id))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("original".utf8))
        XCTAssertNotNil(reloaded.account(owner.id))
    }

    func testTerminalLoginUsesSameIsolationAsSessionAndQuotesHome() async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI("""
            #!/bin/sh
            [ "$CODEX_HOME" = "$EXPECTED" ] && [ -z "$OPENAI_API_KEY$CODEX_API_KEY$OPENAI_BASE_URL" ] && [ "$1" = login ]
            """)
        try FileManager.default.moveItem(at: cli, to: workspace.directory.appending(path: "codex"))
        let account = ProviderAccount(provider: .codex, home: "/tmp/fixture's account")
        var env = workspace.environment
        env["PATH"] = workspace.directory.path + ":/usr/bin:/bin"
        env["EXPECTED"] = account.home
        for key in ProviderAccountStore.isolatedAuthEnvironmentKeys(for: .codex) { env[key] = "override" }
        let result = try await Shell.run(URL(fileURLWithPath: "/bin/sh"),
                                         ["-c", ProviderRegistry.loginCommand(for: account)], environment: env)
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(ProviderRegistry.loginCommand(for: .init(provider: .codex, home: nil)), "codex login")
    }

    func testUnknownProbeKeepsLastObservationButDisallowsAutomaticUse() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 2), ("b", 15)])
        defer { fixture.cleanUp() }
        let account = fixture.accounts[0]
        let registry = fixture.app.providers
        await registry.refreshAccount(account)
        let initial = registry.accountState(account.id)
        let read = try XCTUnwrap(registry.beginAccountRead(account, kind: .auth))
        registry.recordAccountAuth(.unknown, from: read)
        let state = registry.accountState(account.id)
        XCTAssertEqual(state.auth, initial.auth)
        XCTAssertEqual(state.authObservedAt, initial.authObservedAt)
        XCTAssertEqual(state.limits, initial.limits)
        XCTAssertNil(registry.healthyAlternateAccount(for: .codex, excluding: fixture.accounts[1].id))
        await registry.refreshAccount(account)
        XCTAssertEqual(registry.healthyAlternateAccount(for: .codex, excluding: fixture.accounts[1].id)?.id, account.id)
        let late = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
        registry.recordAccountAuth(.signedOut, from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
        registry.recordAccountUsage(initial.limits, from: late)
        XCTAssertNil(registry.accountState(account.id).limits)
    }

    func testLoginChangeInvalidatesOldReadAndHistory() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 5)])
        defer { fixture.cleanUp() }
        let account = fixture.accounts[0]
        let registry = fixture.app.providers
        registry.recordAccountAuth(.signedIn("one@example.test"), from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
        await registry.refreshAccount(account)
        let old = registry.accountState(account.id)
        XCTAssertEqual(old.peakPercent, 5)
        let read = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
        registry.recordAccountAuth(.signedIn("two@example.test"), from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
        registry.recordAccountUsage(old.limits, from: read)
        let state = registry.accountState(account.id)
        XCTAssertNil(state.limits)
        XCTAssertTrue(state.history.allSatisfy { $0.windows.isEmpty })
        XCTAssertNil(registry.accounts.account(account.id)?.plan)
    }

    func testCodexLimitDenialSurvivesUnknownPermissionAndLowUsageUntilConfirmed() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 5)])
        defer { fixture.cleanUp() }
        let account = fixture.accounts[0]
        let registry = fixture.app.providers
        for (permission, expected): (JSONValue, Bool) in [(false, true), (.null, true), (true, false)] {
            let limits = CodexSession.parsePlanLimits([
                "ordinaryUsageAllowed": permission, "rateLimits": ["primary": ["usedPercent": 1]]
            ])
            registry.recordAccountUsage(limits, from: try XCTUnwrap(registry.beginAccountRead(account, kind: .usage)))
            XCTAssertEqual(registry.accountState(account.id).isLimitReached, expected)
        }
    }

    func testUnknownPermissionKeepsWorkspaceAndReasonUntilTheDenialClears() throws {
        let fixture = try Fixture(accountSpecs: [("a", 1)])
        defer { fixture.cleanUp() }
        let account = fixture.accounts[0]
        let registry = fixture.app.providers
        func observe(_ response: JSONValue) throws -> PlanLimits {
            let read = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
            registry.recordAccountUsage(CodexSession.parsePlanLimits(response), from: read)
            return try XCTUnwrap(registry.accountState(account.id).limits)
        }

        let denial = try observe([
            "accountId": "shared", "ordinaryUsageAllowed": false,
            "rateLimits": ["rateLimitReachedType": "workspace_owner_credits_depleted"]
        ])
        let workspace = try XCTUnwrap(denial.workspace)
        let reason = try XCTUnwrap(denial.problem)
        for id: JSONValue in ["shared", .null] {
            let partial = try observe([
                "accountId": id, "ordinaryUsageAllowed": .null, "rateLimits": ["primary": ["usedPercent": 1]]
            ])
            XCTAssertEqual(partial.windows.first?.percent, 1)
            XCTAssertTrue(partial.limitReached)
            XCTAssertTrue(partial.workspaceCreditsDepleted)
            XCTAssertEqual(partial.workspace, workspace)
            XCTAssertEqual(partial.problem, reason)
        }
        let allowed = try observe([
            "accountId": "shared", "ordinaryUsageAllowed": true, "rateLimits": ["primary": ["usedPercent": 1]]
        ])
        XCTAssertFalse(allowed.limitReached)
        XCTAssertFalse(allowed.workspaceCreditsDepleted)
        XCTAssertNil(allowed.problem)
    }

    func testCachedDenialDoesNotMaskFailedChecksOrKeepExpiredLoginMessage() throws {
        let fixture = try Fixture(accountSpecs: [("a", 5)])
        defer { fixture.cleanUp() }
        let account = fixture.accounts[0]
        let registry = fixture.app.providers
        func observe(_ limits: PlanLimits?) throws -> ProviderAccountState {
            let read = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
            registry.recordAccountUsage(limits, from: read)
            return registry.accountState(account.id)
        }

        let denial = try observe(CodexSession.parsePlanLimits([
            "accountId": "shared", "ordinaryUsageAllowed": false,
            "rateLimitReachedType": "workspace_owner_credits_depleted"
        ]))
        let reason = try XCTUnwrap(denial.limits?.problem)
        let failed = try observe(PlanLimits(planName: nil, windows: [], problem: "Usage unavailable."))
        XCTAssertTrue(failed.lastUsageReadFailed)
        XCTAssertTrue(failed.isLimitReached)
        let expired = try observe(PlanLimits(planName: nil, windows: [], problem: "Sign in again.", requiresSignIn: true))
        XCTAssertTrue(expired.needsSignIn)
        let recovered = try observe(CodexSession.parsePlanLimits([
            "accountId": "shared", "ordinaryUsageAllowed": .null, "rateLimits": ["primary": ["usedPercent": 1]]
        ]))
        XCTAssertFalse(recovered.needsSignIn)
        XCTAssertFalse(recovered.checkFailed)
        XCTAssertTrue(recovered.isLimitReached)
        XCTAssertEqual(recovered.limits?.problem, reason)
        XCTAssertEqual(recovered.peakPercent, 1)
    }

    func testOnlyExplicitRefusalsSupplyMissingTurnSignals() {
        for message in ["Usage limit", "Check usage limits", "Failed to read usage limits", "Token expired"] {
            XCTAssertFalse(UsageLimitSignal.explicitRefusal(message))
        }
        for message in ["Usage limit reached", "Your workspace is out of credits.", "insufficient_quota", "Your credit balance is too low"] {
            XCTAssertTrue(UsageLimitSignal.explicitRefusal(message))
        }
    }

    func testResetChoicesStayBoundedAndValidateTheDisplayedCreditAtUseTime() throws {
        let limits = try XCTUnwrap(CodexSession.parsePlanLimits([
            "rateLimits": [:], "rateLimitResetCredits": [
                "availableCount": 1000000000,
                "credits": [
                    ["id": "unlisted-0", "expiresAt": 2000000000],
                    ["id": "unlisted-0"],
                    ["id": "old", "expiresAt": 1000000000],
                    ["id": "used", "status": "redeemed"]
                ]
            ]
        ]))
        let credits = try XCTUnwrap(limits.resetCredits)
        let now = Date(timeIntervalSince1970: 1900000000)
        XCTAssertEqual(credits.availableCount, 1000000000)
        XCTAssertEqual(credits.choices(at: now).map { $0?.id }, ["unlisted-0", nil])
        XCTAssertTrue(credits.canUse("unlisted-0", at: now))
        XCTAssertFalse(credits.canUse("unlisted-0", at: Date(timeIntervalSince1970: 2000000000)))
        XCTAssertFalse(credits.canUse("old", at: now))
        XCTAssertFalse(credits.canUse("used", at: now))
        XCTAssertTrue(credits.canUse(nil, at: now))
        var empty = credits
        empty.availableCount = 0
        XCTAssertTrue(empty.choices(at: now).isEmpty)
        XCTAssertFalse(empty.canUse(nil, at: now))
        empty.availableCount = 1
        XCTAssertFalse(empty.canUse(nil, at: now))
    }

    func testCreditSignalsAndResetCountsAreIndependent() throws {
        for code in ["workspace_member_credits_depleted", "workspace_owner_credits_depleted",
                     "insufficient credits", "Your credit balance is too low", "You have run out of credits"] {
            XCTAssertTrue(UsageLimitSignal.matches(code), code)
        }
        for text in ["Failed to read usage limits", "context window limit reached", "Retrying due to server overload",
                     "Could not refresh your token", "Your credit balance is available"] {
            XCTAssertFalse(UsageLimitSignal.matches(text), text)
        }
        let denied = try XCTUnwrap(CodexSession.parsePlanLimits([
            "rateLimitReachedType": "workspace_owner_credits_depleted",
            "rateLimitResetCredits": ["availableCount": 2], "rateLimits": [:]
        ]))
        XCTAssertTrue(denied.limitReached)
        XCTAssertEqual(denied.resetCredits?.availableCount, 2)
        let unlimited = try XCTUnwrap(CodexSession.parsePlanLimits([
            "ordinaryUsageAllowed": true,
            "rateLimits": ["credits": ["hasCredits": false], "primary": ["usedPercent": 3]]
        ]))
        XCTAssertFalse(unlimited.limitReached)
    }

    func testRevokedLoginIsNotAQuotaProblemAndOtherSlotRemainsUsable() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 7), ("b", 15)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let first = fixture.accounts[0]
        try mark(first, "scenario", "revoked")
        await registry.refreshAccounts(.codex)
        let state = registry.accountState(first.id)
        XCTAssertTrue(state.lastUsageReadFailed)
        XCTAssertFalse(state.isLimitReached)
        XCTAssertTrue(state.limits?.problem?.contains("Sign in") == true)
        XCTAssertEqual(registry.accountState(fixture.accounts[1].id).peakPercent, 15)
        try mark(first, "scenario", "normal")
        await registry.refreshAccount(first)
        XCTAssertEqual(registry.accountState(first.id).peakPercent, 7)
        XCTAssertFalse(registry.accountState(first.id).lastUsageReadFailed)
    }

    func testFirstRequestRejectedBeforeTurnStartedSkipsSameDepletedWorkspace() async throws {
        try await checkSwitch(scenario: "reject", expectedIndex: 2)
    }

    func testNestedStartRefusalSkipsTheDepletedWorkspace() async throws {
        try await checkSwitch(scenario: "nested-reject", expectedIndex: 2)
    }

    func testStructuredUsageErrorWithoutEnglishMessageSwitchesOnce() async throws {
        try await checkSwitch(scenario: "structured", expectedIndex: 1)
    }

    func testOverlappingAccountAndPanelReadsJoinAndPublishOnce() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 5)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[0]
        let home = URL(fileURLWithPath: try XCTUnwrap(account.home))
        let gate = home.appending(path: ".hold-usage-read")
        try Data().write(to: gate)
        let task = Task { await registry.refreshAccount(account) }
        let began = await fixture.eventually { FileManager.default.fileExists(atPath: home.appending(path: ".usage-read-started").path) }
        XCTAssertTrue(began)
        registry.refreshPlanLimits(.codex, force: true)
        var secondReading: Double?
        let other = Task {
            await registry.refreshAccount(account)
            secondReading = registry.accountState(account.id).peakPercent
        }
        await Task.yield()
        try FileManager.default.removeItem(at: gate)
        await task.value
        await other.value
        let done = await fixture.eventually { !registry.loadingLimits.contains(.codex) && !registry.accountState(account.id).isChecking }
        XCTAssertTrue(done)
        XCTAssertEqual(secondReading, 5)
        let reads = try String(contentsOf: home.appending(path: ".fixture-reads"), encoding: .utf8)
        XCTAssertEqual(reads, "read\n")
    }

    func testSignInReadinessRequiresUsageOnlyForProvidersThatReportIt() {
        var state = ProviderAccountState(auth: .signedIn("fixture@example.test"))
        state.isWaitingForSignIn = true
        XCTAssertTrue(state.canFinishSignIn(for: .grok))
        XCTAssertFalse(state.canFinishSignIn(for: .claude))
        XCTAssertFalse(state.canFinishSignIn(for: .codex))
        state.limits = PlanLimits(planName: nil, windows: [], limitReached: true)
        XCTAssertTrue(state.canFinishSignIn(for: .codex))
        state.limits = PlanLimits(planName: nil, windows: [
            .init(id: "session", title: "Current", percent: 1, resetsAt: nil)
        ])
        XCTAssertTrue(state.canFinishSignIn(for: .claude))
        state.lastUsageReadFailed = true
        XCTAssertFalse(state.canFinishSignIn(for: .claude))
        state.lastAuthReadFailed = true
        XCTAssertFalse(state.canFinishSignIn(for: .grok))
        state.lastAuthReadFailed = false
        state.auth = .unknown
        XCTAssertFalse(state.canFinishSignIn(for: .grok))
    }

    func testTerminalReLoginWaitsForCompletionThenReadsNewOwnerOrSameOwner() async throws {
        let fixture = try Fixture(accountSpecs: [("active", 0), ("login", 0)], provider: .grok)
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[1]
        let file = URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: "auth.json")
        try Data(#"{"default":{"email":"original@example.test"}}"#.utf8).write(to: file)
        await registry.refreshAccount(account)
        XCTAssertEqual(registry.accountState(account.id).auth, .signedIn("original@example.test"))
        for _ in 0..<2 {
            var command = ""
            registry.watchSignIn(account, interval: .milliseconds(20)) { command = $0; return true }
            defer { registry.accountSignInWatches[account.id]?.cancel() }
            await registry.refreshAccount(account)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(registry.accountState(account.id).isWaitingForSignIn)
            XCTAssertNil(registry.healthyAlternateAccount(for: .grok, excluding: fixture.accounts[0].id))
            let stale = try XCTUnwrap(registry.beginAccountRead(account, kind: .auth))
            try Data(#"{"default":{"email":"replacement@example.test"}}"#.utf8).write(to: file)
            try await runFixtureLogin(command, account: account)
            let finished = await fixture.eventually { registry.accountSignInWatches[account.id] == nil }
            XCTAssertTrue(finished)
            XCTAssertFalse(registry.accountState(account.id).checkFailed)
            XCTAssertEqual(registry.accounts.account(account.id)?.email, "replacement@example.test")
            XCTAssertFalse(registry.recordAccountAuth(.signedOut, from: stale))
        }
    }

    func testFailedTimedOutAndSupersededLoginCannotReleaseNewWatch() async throws {
        let fixture = try Fixture(accountSpecs: [("active", 0), ("login", 0)], provider: .grok)
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[1]
        let file = URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: "auth.json")
        try Data(#"{"default":{"email":"original@example.test"}}"#.utf8).write(to: file)
        await registry.refreshAccount(account)
        defer { registry.accountSignInWatches[account.id]?.cancel() }
        registry.watchSignIn(account) { _ in false }
        XCTAssertFalse(registry.accountState(account.id).isWaitingForSignIn)
        XCTAssertTrue(registry.accountState(account.id).checkFailed)
        registry.watchSignIn(account, timeout: .milliseconds(80), interval: .milliseconds(10)) { _ in true }
        let timeout = await fixture.eventually { registry.accountSignInWatches[account.id] == nil }
        XCTAssertTrue(timeout)
        XCTAssertTrue(registry.accountState(account.id).checkFailed)
        var failed = ""
        registry.watchSignIn(account, interval: .milliseconds(20)) { failed = $0; return true }
        try await runFixtureLogin(failed, account: account, exitCode: 1)
        let stopped = await fixture.eventually { registry.accountSignInWatches[account.id] == nil }
        XCTAssertTrue(stopped)
        XCTAssertTrue(registry.accountState(account.id).checkFailed)
        XCTAssertFalse(registry.accountState(account.id).isWaitingForSignIn)
        var first = ""
        var replacement = ""
        registry.watchSignIn(account, interval: .milliseconds(20)) { first = $0; return true }
        let old = try XCTUnwrap(registry.accountSignInWatches[account.id])
        registry.watchSignIn(account, interval: .milliseconds(20)) { replacement = $0; return true }
        XCTAssertNotEqual(first, replacement)
        await old.value
        try await runFixtureLogin(first, account: account)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(registry.accountState(account.id).isWaitingForSignIn)
        try await runFixtureLogin(replacement, account: account)
        let done = await fixture.eventually { registry.accountSignInWatches[account.id] == nil }
        XCTAssertTrue(done)
        XCTAssertFalse(registry.accountState(account.id).checkFailed)
    }

    func testGrokTokenOnlyLoginDropsOldIdentityAndDuplicateExclusion() async throws {
        let fixture = try Fixture(accountSpecs: [("one", 0), ("two", 0)], provider: .grok)
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[1]
        let email = "old@example.test"
        for entry in fixture.accounts {
            registry.accounts.noteIdentity(entry.id, email: email, plan: "Old plan")
            registry.recordAccountAuth(.signedIn(email), from: try XCTUnwrap(registry.beginAccountRead(entry, kind: .auth)))
        }
        XCTAssertTrue(registry.sharesIdentity(account, with: fixture.accounts[0].id))
        registry.recordAccountAuth(.unknown, from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
        XCTAssertEqual(registry.accounts.account(account.id)?.email, email)
        let file = URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: "auth.json")
        try Data(#"{"default":{"access_token":"redacted"}}"#.utf8).write(to: file)
        await registry.refreshAccount(account)
        XCTAssertEqual(registry.accountState(account.id).auth, .signedIn(nil))
        let current = try XCTUnwrap(registry.accounts.account(account.id))
        XCTAssertNil(current.email)
        XCTAssertNil(current.plan)
        XCTAssertFalse(registry.sharesIdentity(current, with: fixture.accounts[0].id))
        XCTAssertEqual(registry.healthyAlternateAccount(for: .grok, excluding: fixture.accounts[0].id)?.id, current.id)
    }

    private func runFixtureLogin(_ command: String, account: ProviderAccount, exitCode: Int = 0) async throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let cli = try workspace.writeCLI("""
            #!/bin/sh
            [ "$1" = login ] || exit 2
            [ "$CODEX_HOME$GROK_HOME" = "$EXPECTED" ] || exit 3
            exit \(exitCode)
            """)
        try FileManager.default.moveItem(at: cli, to: workspace.directory.appending(path: account.provider.rawValue))
        var env = workspace.environment
        env["PATH"] = workspace.directory.path
        env["EXPECTED"] = account.home
        _ = try await Shell.run(URL(fileURLWithPath: "/bin/sh"), ["-c", command], environment: env)
    }

    func testSignInIgnoresAnInFlightUsageReadAndWaitsForVerifiedUsage() async throws {
        let fixture = try Fixture(accountSpecs: [("default", 11), ("login", 5)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[1]
        let home = URL(fileURLWithPath: try XCTUnwrap(account.home))
        let gate = home.appending(path: ".hold-usage-read")
        try Data().write(to: gate)
        let old = Task { await registry.refreshAccount(account) }
        let started = await fixture.eventually {
            FileManager.default.fileExists(atPath: home.appending(path: ".usage-read-started").path)
        }
        XCTAssertTrue(started)
        try mark(account, "usage", "null")
        var command = ""
        registry.watchSignIn(account, interval: .milliseconds(500)) { command = $0; return true }
        defer { registry.accountSignInWatches[account.id]?.cancel() }
        try await runFixtureLogin(command, account: account)
        try FileManager.default.removeItem(at: gate)
        await old.value
        XCTAssertFalse(registry.accountState(account.id).history.contains { !$0.windows.isEmpty })
        let firstCheck = await fixture.eventually {
            let state = registry.accountState(account.id)
            return state.lastUsageReadFailed && !state.isChecking
        }
        XCTAssertTrue(firstCheck)
        XCTAssertTrue(registry.accountState(account.id).isWaitingForSignIn)
        try fixture.setUsagePercent(accountIndex: 1, percent: 61)
        let finished = await fixture.eventually { !registry.accountState(account.id).isWaitingForSignIn }
        XCTAssertTrue(finished)
        let state = registry.accountState(account.id)
        XCTAssertFalse(state.checkFailed)
        XCTAssertEqual(state.peakPercent, 61)
        XCTAssertEqual(state.history.flatMap(\.windows).map(\.percent), [61])
        XCTAssertNil(registry.accountState(fixture.accounts[0].id).usageObservedAt)
        XCTAssertEqual(try String(contentsOf: home.appending(path: ".fixture-reads"), encoding: .utf8), "read\nread\nread\n")
    }

    func testFreshPrincipalRequiredWhenSlotWasReplacedBetweenHandoffs() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 100), ("b", 1), ("c", 20)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        for expected in [1, 2] {
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Review fixture")
            session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(500)))
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))
            let completed = await fixture.eventually { runtime.turns.count == 2 && !runtime.isRunning }
            XCTAssertTrue(completed)
            XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[expected].id)
            XCTAssertEqual(runtime.turns.last?.status, .completed)
            try mark(fixture.accounts[1], "owner", "a")
        }
    }

    func testProviderRefusalOnCompletedEventWithNoPriorSignalStillSwitches() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 100), ("b", 20)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = true
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Continue fixture")
        runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))
        let completed = await fixture.eventually { runtime.turns.count == 2 && !runtime.isRunning }
        XCTAssertTrue(completed)
        XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[0].home))
        XCTAssertEqual(try String(contentsOf: home.appending(path: ".fixture-reads"), encoding: .utf8), "read\n")
    }

    func testExitWithExplicitWorkspaceRefusalSwitchesOnce() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 8), ("b", 3), ("c", 15)])
        defer { fixture.cleanUp() }
        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false
        for account in fixture.accounts.prefix(2) { try mark(account, "workspace-id", "same") }
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Continue fixture")
        runtime.markLastTurnDispatchedForTesting()
        runtime.rehearse(.exited(error: "Your workspace is out of credits."))
        let completed = await fixture.eventually { runtime.turns.count >= 2 && !runtime.isRunning }
        XCTAssertTrue(completed)
        XCTAssertEqual(runtime.turns.map(\.status), [.failed, .completed])
        XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[2].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)
    }

    func testExitWithRevokedLoginRechecksTheThreadAccountOnly() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 5), ("b", 1)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        let owner = fixture.accounts[0]
        let runtime = try await fixture.makeRuntime(account: owner)
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        try mark(owner, "scenario", "revoked")
        app.providers.accounts.select(fixture.accounts[1].id)
        runtime.rehearseTurn("Continue fixture")
        runtime.markLastTurnDispatchedForTesting()
        runtime.rehearse(.exited(error: "Your refresh token was revoked."))
        let refreshed = await fixture.eventually {
            !runtime.isRunning && app.providers.accountState(owner.id).needsSignIn
        }
        XCTAssertTrue(refreshed)
        XCTAssertNil(app.providers.accountState(fixture.accounts[1].id).usageObservedAt)
        XCTAssertEqual(runtime.thread?.providerAccountID, owner.id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    func testUnrelatedExitAndExitAfterCompletedTurnNeverSwitch() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 100), ("b", 20)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        for completed in [false, true] {
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Continue fixture")
            runtime.markLastTurnDispatchedForTesting()
            if completed {
                runtime.rehearse(.turnCompleted(status: .completed, error: nil, identity: nil))
            }
            runtime.rehearse(.exited(error: completed ? "Your workspace is out of credits." : "Could not read usage limits."))
            let finished = await fixture.eventually { !runtime.isRunning && !app.autoContinue.hasPendingWork(for: runtime.threadID) }
            XCTAssertTrue(finished)
            XCTAssertEqual(runtime.turns.map(\.status), [completed ? .completed : .failed])
            XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[0].id)
            XCTAssertNil(runtime.continuationCheckpoint)
            XCTAssertNil(app.autoContinue.outcomes[runtime.threadID])
        }
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    func testPanelUsesThreadOwnerAndRefusesRemovedOrWrongAccountReset() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 1), ("b", 40)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let first = fixture.accounts[0]
        let second = fixture.accounts[1]
        registry.accounts.select(second.id)
        XCTAssertEqual(registry.usageAccount(for: .codex, boundAccountID: first.id)?.id, first.id)
        XCTAssertEqual(registry.usageAccount(for: .codex, boundAccountID: nil)?.id, second.id)
        XCTAssertNil(registry.usageAccount(for: .claude, boundAccountID: first.id))
        registry.accounts.remove(first.id)
        XCTAssertNil(registry.usageAccount(for: .codex, boundAccountID: first.id))
        for id in [first.id, second.id, nil] {
            do {
                _ = try await registry.consumeResetCredit(.codex, "missing", accountID: id)
                XCTFail("A reset must be scoped to its original observation")
            } catch is ResetCreditError {
                XCTAssertNil(registry.redeemingReset)
            } catch {
                XCTFail("Unexpected reset dispatch")
            }
        }
    }

    func testWorkspaceRefusalStopsResetBeforeCodexCanSpendIt() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[0]
        let auth = try XCTUnwrap(registry.beginAccountRead(account, kind: .auth))
        registry.recordAccountAuth(.signedIn("owner@example.test"), from: auth)
        var limits = try XCTUnwrap(CodexSession.parsePlanLimits([
            "accountId": "shared", "ordinaryUsageAllowed": true,
            "rateLimits": ["primary": ["usedPercent": 0]],
            "rateLimitResetCredits": ["availableCount": 1]
        ]))
        limits.resetOwner = try XCTUnwrap(ProviderAccountPrincipal(provider: .codex, subject: "owner"))
        registry.recordAccountUsage(limits, from: try XCTUnwrap(registry.beginAccountRead(account, kind: .usage)))
        registry.noteWorkspaceCreditDenial(for: account.id)
        do {
            _ = try await registry.consumeResetCredit(.codex, nil, accountID: account.id, displayed: limits.resetBinding)
            XCTFail("Workspace credits cannot be replenished with a rate-limit reset.")
        } catch ResetCreditError.rejected(let reason) {
            XCTAssertTrue(reason.contains("workspace"))
        }
        XCTAssertNil(registry.redeemingReset)
    }

    func testAnonymousPermissionCannotEndACodexCooldown() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 100), ("b", 1), ("c", 25)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        for sourceIndex in [0, 1] {
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[sourceIndex])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Continue fixture")
            session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(500)))
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))
            let completed = await fixture.eventually { runtime.turns.count == 2 && !runtime.isRunning }
            XCTAssertTrue(completed)
            XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[sourceIndex + 1].id)
            try fixture.setUsagePercent(accountIndex: 0, percent: 2)
            try mark(fixture.accounts[0], "scenario", "unknown")
        }
    }

    private func checkSwitch(scenario: String, expectedIndex: Int) async throws {
        let fixture = try Fixture(accountSpecs: [("a", 8), ("b", 3), ("c", 15)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        try mark(fixture.accounts[0], "scenario", scenario)
        for account in fixture.accounts.prefix(2) { try mark(account, "workspace-id", "same") }
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        runtime.draft.text = "Review fixture"
        runtime.send()
        let completed = await fixture.eventually { runtime.turns.count >= 2 && !runtime.isRunning }
        XCTAssertTrue(completed)
        XCTAssertEqual(runtime.turns.map(\.status), [.failed, .completed])
        XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[expectedIndex].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), expectedIndex == 1 ? 1 : 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), expectedIndex == 2 ? 1 : 0)
    }

    private func mark(_ account: ProviderAccount, _ key: String, _ value: String) throws {
        try Data((value + "\n").utf8).write(to: URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: ".fixture-" + key))
    }
}
