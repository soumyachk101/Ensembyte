/**
 * [INPUT]: অস্থায়ী CLI, কৃত্রিম লগইন আর ব্যর্থ অনুরোধের বার্তা।
 * [OUTPUT]: CLI-এর অসম্পূর্ণ লগইন, প্রোভাইডারের সাইন-ইন, workspace ক্রেডিটের মেয়াদ আর অ্যাকাউন্ট বদলের সীমা যাচাই করে।
 * [POS]: ProviderRegistry থেকে ভুল অ্যাকাউন্টে তথ্য যাওয়া পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

@MainActor
final class ProviderBoundaryTests: XCTestCase {
    func testWorkspaceDenialKeepsSiblingBlockedWithoutGrantingResetScope() throws {
        let fixture = try AutoSwitchAccountTests.MultiAccountFixture(accountSpecs: [("one", 0), ("two", 0), ("other", 0)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let accounts = fixture.accounts
        for (i, account) in accounts.enumerated() {
            let file = URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: "auth.json")
            let workspace = i == 2 ? "independent" : "company"
            try JSONSerialization.data(withJSONObject: ["tokens": ["account_id": workspace]]).write(to: file)
            registry.recordAccountAuth(.signedIn("person-\(i)@example.test"),
                                       from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
            let limits = try XCTUnwrap(CodexSession.parsePlanLimits([
                "ordinaryUsageAllowed": true, "rateLimits": ["primary": ["usedPercent": 0]]
            ]))
            registry.recordAccountUsage(limits, from: try XCTUnwrap(registry.beginAccountRead(account, kind: .usage)))
        }
        let denied = try XCTUnwrap(CodexSession.parsePlanLimits([
            "rateLimitReachedType": "workspace_owner_credits_depleted",
            "rateLimits": ["primary": ["usedPercent": 0]]
        ]))
        registry.recordAccountUsage(denied, from: try XCTUnwrap(registry.beginAccountRead(accounts[0], kind: .usage)))
        let sibling = registry.accountState(accounts[1].id)
        XCTAssertTrue(sibling.isLimitReached)
        XCTAssertEqual(sibling.limits?.workspaceCreditsDepleted, true)
        XCTAssertNil(sibling.limits?.resetBinding.workspace)
        XCTAssertEqual(sibling.peakPercent, 0)
        XCTAssertFalse(registry.accountState(accounts[2].id).isLimitReached)
        XCTAssertEqual(registry.healthyAlternateAccount(for: .codex, excluding: accounts[0].id)?.id, accounts[2].id)
        let cleared = try XCTUnwrap(CodexSession.parsePlanLimits([
            "ordinaryUsageAllowed": true, "rateLimits": ["primary": ["usedPercent": 0]]
        ]))
        registry.recordAccountUsage(cleared, from: try XCTUnwrap(registry.beginAccountRead(accounts[0], kind: .usage)))
        XCTAssertFalse(registry.accountState(accounts[1].id).isLimitReached)
    }

    func testEveryProviderUsesOnlyItsSupportedMetersAndHomes() {
        let kinds = ProviderKind.allCases
        XCTAssertEqual(Set(kinds.filter(\.supportsAccounts)), [.codex, .claude, .grok])
        XCTAssertEqual(Set(kinds.filter(\.acceptsAPIKey)), [.deepseek, .meta, .zai, .commandcode])
        XCTAssertEqual(Set(kinds.filter { PlanLimitsReader.exposesLimits($0) }),
                       [.codex, .claude, .zai, .pi, .omp, .antigravity, .copilot, .commandcode])
        XCTAssertEqual(Set(kinds.filter { CreditsReader.exposesCredits($0) }), [.deepseek, .commandcode])
        XCTAssertEqual(Set(kinds.filter { !PlanLimitsReader.exposesLimits($0) && !CreditsReader.exposesCredits($0) }),
                       [.cursor, .opencode, .opencodeGo, .devin, .grok, .meta])
    }

    func testDirectDenialResolvesLateWorkspaceAndExpiresWithoutPoisoningTheMeter() throws {
        let fixture = try AutoSwitchAccountTests.MultiAccountFixture(accountSpecs: [("a", 0), ("b", 0)])
        defer { fixture.cleanUp() }
        let clock = TestClock()
        let registry = ProviderRegistry(settings: Keys(), accountObservationNow: { clock.now })
        let source = try XCTUnwrap(registry.accounts.account(fixture.accounts[0].id))
        let other = try XCTUnwrap(registry.accounts.account(fixture.accounts[1].id))
        func observe(_ account: ProviderAccount, _ workspace: JSONValue) throws {
            let limits = try XCTUnwrap(CodexSession.parsePlanLimits([
                "accountId": workspace, "ordinaryUsageAllowed": true,
                "rateLimits": ["primary": ["usedPercent": 0]]
            ]))
            let read = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
            registry.recordAccountUsage(limits, from: read)
        }
        registry.noteWorkspaceCreditDenial(for: source.id)
        XCTAssertTrue(registry.accountState(source.id).isLimitReached)
        XCTAssertNil(registry.accountState(source.id).usageObservedAt)
        XCTAssertFalse(registry.accountState(other.id).isLimitReached)
        try observe(other, "team")
        XCTAssertFalse(registry.accountState(other.id).isLimitReached)
        try observe(source, "team")
        XCTAssertTrue(registry.accountState(other.id).isLimitReached)
        try observe(other, .null)
        XCTAssertTrue(registry.accountState(other.id).isLimitReached)
        XCTAssertNil(registry.accountState(other.id).limits?.resetBinding.workspace)
        try observe(source, "elsewhere")
        XCTAssertFalse(registry.accountState(source.id).isLimitReached)
        XCTAssertTrue(registry.accountState(other.id).isLimitReached)
        clock.advance(by: AccountCooldownTracker.defaultCooldown - 1)
        try observe(other, "team")
        XCTAssertTrue(registry.accountState(other.id).isLimitReached)
        clock.advance(by: 1)
        XCTAssertFalse(registry.accountState(other.id).isLimitReached)
        XCTAssertEqual(registry.accountState(other.id).limits?.ordinaryUsageAllowed, true)
        XCTAssertNil(registry.accountState(other.id).limits?.problem)
    }

    func testWorkspaceDenialDoesNotMoveToAnUnrelatedLoginOrAnotherProvider() throws {
        let fixture = try AutoSwitchAccountTests.MultiAccountFixture(accountSpecs: [("a", 0)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[0]
        let auth = try XCTUnwrap(registry.beginAccountRead(account, kind: .auth))
        registry.recordAccountAuth(.signedIn("initial@example.test"), from: auth)
        registry.noteWorkspaceCreditDenial(for: account.id)
        XCTAssertTrue(registry.accountState(account.id).isLimitReached)
        let next = try XCTUnwrap(registry.beginAccountRead(account, kind: .auth))
        registry.recordAccountAuth(.signedIn("other@example.test"), from: next)
        XCTAssertFalse(registry.accountState(account.id).isLimitReached)
        XCTAssertNil(registry.accountState(account.id).limits)
        let claude = try XCTUnwrap(registry.accounts.activeAccount(for: .claude))
        registry.noteWorkspaceCreditDenial(for: claude.id)
        XCTAssertFalse(registry.accountState(claude.id).isLimitReached)
    }

    func testCodexLoginWorkspaceChangeRetiresOldUsageWithoutSpendingPermission() throws {
        let fixture = try AutoSwitchAccountTests.MultiAccountFixture(accountSpecs: [("a", 0)])
        defer { fixture.cleanUp() }
        let registry = fixture.app.providers
        let account = fixture.accounts[0]
        let file = URL(fileURLWithPath: try XCTUnwrap(account.home)).appending(path: "auth.json")
        let claims = try JSONSerialization.data(withJSONObject: [
            "https://api.openai.com/auth": ["chatgpt_account_id": "first"]
        ]).base64EncodedString()
        func login(_ tokens: [String: String]) throws {
            try JSONSerialization.data(withJSONObject: ["tokens": tokens]).write(to: file)
            registry.recordAccountAuth(.signedIn("one@example.test"),
                                       from: try XCTUnwrap(registry.beginAccountRead(account, kind: .auth)))
        }
        try login(["id_token": "fixture.\(claims).placeholder"])
        XCTAssertEqual(registry.accountState(account.id).codexWorkspace,
                       ProviderAccountPrincipal(provider: .codex, subject: "first"))
        let stale = try XCTUnwrap(registry.beginAccountRead(account, kind: .usage))
        registry.noteWorkspaceCreditDenial(for: account.id)
        try login(["account_id": "second", "id_token": "fixture.\(claims).placeholder"])
        registry.recordAccountUsage(PlanLimits(windows: [], limitReached: true), from: stale)
        let changed = registry.accountState(account.id)
        XCTAssertFalse(changed.isLimitReached)
        XCTAssertNil(changed.limits)
        XCTAssertEqual(changed.codexWorkspace, ProviderAccountPrincipal(provider: .codex, subject: "second"))
        try login(["account_id": "first"])
        XCTAssertTrue(registry.accountState(account.id).isLimitReached)
    }

    func testProviderFailureRequiresAccountScopedEvidence() {
        for message in ["Request size limit reached", "Output token limit reached", "Tool execution limit reached",
                        "Unable to check usage limits", "Usage limit", "usage limit check exceeded timeout",
                        "Connection limit reached", "Max context length exceeded", "Request was rate limited",
                        "Usage limit unavailable: refresh token expired", "Insufficient permissions for usage limits"] {
            XCTAssertFalse(UsageLimitSignal.matches(message), message)
            XCTAssertFalse(UsageLimitSignal.explicitRefusal(message), message)
        }
        for message in ["usage_limit_exceeded", "rate_limit_exceeded", "insufficient_quota",
                        "Weekly usage limit reached", "You've hit your limit", "You've hit your weekly limit",
                        "Your account's rate limit has been exceeded", "RESOURCE_EXHAUSTED", "Quota exceeded",
                        "You have exhausted your capacity", "credit balance is too low", "Workspace credits depleted"] {
            XCTAssertTrue(UsageLimitSignal.explicitRefusal(message), message)
        }
        let structured = CodexSession.errorMessage(["message": "Usage limit", "codexErrorInfo": "usageLimitExceeded"])
        XCTAssertTrue(UsageLimitSignal.explicitRefusal(structured))
    }

    func testCLISignInEvidenceAndOpenCodePlanSeparation() async throws {
        let root = try TemporaryTestWorkspace()
        defer { root.cleanUp() }
        let cli = try root.writeCLI("""
            #!/bin/sh
            printf '%s\\n' "$ANSWER"
            exit "$CODE"
            """)
        for (provider, text, code, expected): (ProviderKind, String, Int, ProviderStatus.Auth) in [
            (.cursor, "Logged in as dev", 0, .signedIn("dev")),
            (.cursor, "Logged in as dev\nConnection failed", 1, .unknown),
            (.cursor, "Not logged in", 1, .signedOut),
            (.devin, "Logged in\nName: Dev", 0, .signedIn("Dev")),
            (.devin, "Logged in as dev", 0, .signedIn(nil)),
            (.devin, "Status: Logged in\nName: Dev", 0, .signedIn("Dev")),
            (.devin, "Unable to determine whether logged in", 1, .unknown),
            (.devin, "Unable to determine whether logged in", 0, .unknown),
            (.devin, "Cannot tell if user is not logged in", 1, .unknown),
            (.devin, "Not logged in", 1, .signedOut),
            (.opencode, "│  ● OpenCode api\n│  ● OpenCode Go oauth", 0, .signedIn("OpenCode")),
            (.opencodeGo, "│  ● OpenCode api\n│  ● OpenCode Go oauth", 0, .signedIn("OpenCode Go")),
            (.opencodeGo, "● OpenCode api", 0, .signedOut),
            (.opencode, "● OpenCode Go oauth", 0, .signedOut),
            (.opencodeGo, "● OpenCode Go test api", 0, .signedOut),
            (.opencode, "0 credentials", 0, .signedOut),
            (.opencode, "Timeout reading credentials", 0, .unknown),
            (.opencodeGo, "", 0, .unknown),
            (.opencode, "● OpenCode api", 1, .unknown)
        ] {
            var env = root.environment
            env["ANSWER"] = text
            env["CODE"] = String(code)
            let result = await ProviderRegistry.auth(provider, cli, env)
            XCTAssertEqual(result, expected, "\(provider.rawValue) \(text)")
        }
    }

    func testGrokAuthReadDoesNotAcceptPartialMetadataAsLogin() async throws {
        let root = try TemporaryTestWorkspace()
        defer { root.cleanUp() }
        let file = root.directory.appending(path: "auth.json")
        for (body, expected): (String, ProviderStatus.Auth) in [
            ("{}", .signedOut), ("{", .unknown), (#"{"version":1}"#, .unknown),
            (#"{"metadata":{"version":1}}"#, .unknown),
            (#"{"default":{"error":"timeout"}}"#, .unknown),
            (#"{"default":{"email":" ","first_name":" ","access_token":" "}}"#, .unknown),
            (#"{"default":{"access_token":true}}"#, .unknown),
            (#"{"default":{"access_token":"redacted"}}"#, .signedIn(nil)),
            (#"{"default":{"token":"redacted"}}"#, .signedIn(nil)),
            (#"{"default":{"first_name":"Dev"}}"#, .signedIn("Dev")),
            (#"{"default":{"email":"dev@example.test"}}"#, .signedIn("dev@example.test"))
        ] {
            try Data(body.utf8).write(to: file)
            let result = await ProviderRegistry.auth(.grok, root.directory, ["GROK_HOME": root.directory.path])
            XCTAssertEqual(result, expected)
        }
    }

    func testBankedResetControlsRequireTheDisplayedLoginAndRightScope() throws {
        var limits = PlanLimits(windows: [])
        XCTAssertFalse(limits.resetBinding.canSpend(.codex, id: "named"))
        XCTAssertFalse(limits.resetBinding.canSpend(.zai, id: "named"))
        limits.resetOwner = try XCTUnwrap(.init(provider: .codex, subject: "test-owner"))
        let personal = limits.resetBinding
        XCTAssertTrue(personal.canSpend(.codex, id: "named"))
        XCTAssertFalse(personal.canSpend(.codex, id: nil))
        limits.workspace = try XCTUnwrap(.init(provider: .codex, subject: "test-workspace"))
        XCTAssertTrue(limits.resetBinding.canSpend(.codex, id: nil))
        XCTAssertNotEqual(limits.resetBinding, personal)
        limits.resetKeyRevision = UUID()
        XCTAssertTrue(limits.resetBinding.canSpend(.zai, id: "named"))
        XCTAssertFalse(limits.resetBinding.canSpend(.zai, id: nil))
        XCTAssertFalse(limits.resetBinding.canSpend(.claude, id: "named"))
    }

    func testStaleNoticeCannotOfferStoppedThreadControls() {
        let live = UUID()
        XCTAssertTrue(LimitContinueTargetResolver.isCurrentNotice(nil, waitingID: nil))
        XCTAssertTrue(LimitContinueTargetResolver.isCurrentNotice(live, waitingID: live))
        XCTAssertFalse(LimitContinueTargetResolver.isCurrentNotice(live, waitingID: nil))
        XCTAssertFalse(LimitContinueTargetResolver.isCurrentNotice(UUID(), waitingID: live))
    }

    private final class Keys: ProviderSettings {
        var key = "fixture-a"
        var validation = ProviderStatus.Auth.signedIn(nil)
        var beforeSpend = true
        func isEnabled(_ provider: ProviderKind) -> Bool { true }
        func monitorsUpdates(_ provider: ProviderKind) -> Bool { false }
        func binaryPath(for provider: ProviderKind) -> String { "" }
        func lastModel(for provider: ProviderKind) -> String? { nil }
        func apiKey(for provider: ProviderKind) -> String { key }
    }

    func testSessionBindingRejectsRotationAndReuseOfTheOriginalKey() throws {
        let root = try TemporaryTestWorkspace()
        defer { root.cleanUp() }
        for kind in [ProviderKind.deepseek, .meta, .zai, .commandcode] {
            let keys = Keys()
            let registry = ProviderRegistry(settings: keys)
            let original = try XCTUnwrap(registry.credentialRevision(for: kind))
            XCTAssertEqual(original, registry.credentialRevision(for: kind))
            XCTAssertNil(registry.credentialRevision(for: .claude))
            let config = SessionConfiguration(provider: kind, executable: nil, workingDirectory: root.directory,
                                              environment: [:], resumeID: nil, resumeAt: nil, model: nil, effort: nil,
                                              runtimeMode: .supervised, interactionMode: .build, apiKey: keys.key, hydra: nil)
            let session: OpenAICompatibleSession? = switch kind {
            case .deepseek: DeepSeekSession(configuration: config)
            case .meta: MetaSession(configuration: config)
            case .zai: ZaiSession(configuration: config)
            default: nil
            }
            session?.isCredentialCurrent = { registry.credentialRevision(for: kind) == original }
            XCTAssertNoThrow(try session?.requireCurrentCredential())
            keys.key = "fixture-b"
            let next = registry.credentialRevision(for: kind)
            XCTAssertNotEqual(next, original)
            if let session { XCTAssertThrowsError(try session.requireCurrentCredential()) }
            keys.key = "fixture-a"
            let restored = registry.credentialRevision(for: kind)
            XCTAssertNotEqual(restored, next)
            XCTAssertNotEqual(restored, original)
            if let session { XCTAssertThrowsError(try session.requireCurrentCredential()) }
        }
    }

    private func settle(_ registry: ProviderRegistry) async throws {
        for _ in 0..<200 {
            if registry.loadingCredits.isEmpty && registry.loadingLimits.isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Meter reads did not finish")
    }

    func testKeyBackedCatalogDoesNotRestoreAnUnboundAccountAtLaunch() {
        let defaults = UserDefaults.standard
        let original = defaults.data(forKey: "providerModelCatalogs")
        defer { defaults.set(original, forKey: "providerModelCatalogs") }
        let settings = Keys()
        let registry = ProviderRegistry(settings: settings)
        for kind in [ProviderKind.deepseek, .meta, .zai, .commandcode] {
            registry.updateCatalog([ModelOption(id: "old-key-only", name: "Old")], for: kind)
        }
        settings.key = "fixture-b"
        let fresh = ProviderRegistry(settings: settings)
        for kind in [ProviderKind.deepseek, .meta, .zai, .commandcode] {
            XCTAssertFalse(fresh.models(for: kind).isEmpty)
            XCTAssertFalse(fresh.models(for: kind).contains { $0.id == "old-key-only" })
        }
    }

    func testCredentialRotationClearsOnlyTheAffectedProvider() async throws {
        let keys = Keys()
        let reads = ProviderMeterReads(
            validate: { _, _ in .signedIn(nil) },
            credits: { _, _ in ProviderCredits(total: 8, currency: "USD", isUsable: true) },
            limits: { _, _ in PlanLimits(windows: [.init(id: "monthly", title: "Monthly", percent: 17)]) }
        )
        let registry = ProviderRegistry(settings: keys, meterReads: reads)
        for kind in [ProviderKind.deepseek, .meta, .zai] { await registry.refresh(kind) }
        registry.refreshCredits(.commandcode)
        try await settle(registry)
        XCTAssertEqual(registry.credits[.deepseek]?.total, 8)
        XCTAssertEqual(registry.credits[.commandcode]?.total, 8)
        XCTAssertEqual(registry.planLimits[.zai]?.windows.first?.percent, 17)
        keys.key = "fixture-b"
        registry.credentialsChanged(.commandcode)
        XCTAssertNil(registry.credits[.commandcode])
        XCTAssertEqual(registry.credits[.deepseek]?.total, 8)
        keys.key = ""
        for kind in [ProviderKind.deepseek, .meta, .zai] {
            await registry.refresh(kind)
            XCTAssertEqual(registry.status(kind).auth, .signedOut)
        }
        XCTAssertNil(registry.credits[.deepseek])
        XCTAssertNil(registry.planLimits[.zai])
        XCTAssertNil(registry.planLimitsObservedAt(for: .zai))
    }

    func testTransientAPIProbeRetainsSameLoginButNeverBorrowsItForAnotherKey() async throws {
        for kind in [ProviderKind.deepseek, .meta, .zai] {
            let keys = Keys()
            let reads = ProviderMeterReads(
                validate: { _, _ in keys.validation },
                credits: { _, _ in ProviderCredits(total: 12, currency: "USD", isUsable: true) },
                limits: { _, _ in PlanLimits(windows: []) }
            )
            let registry = ProviderRegistry(settings: keys, meterReads: reads)
            await registry.refresh(kind)
            try await settle(registry)
            keys.validation = .unknown
            await registry.refresh(kind)
            XCTAssertEqual(registry.status(kind).auth, .signedIn(nil))
            keys.key = "fixture-b"
            await registry.refresh(kind)
            XCTAssertEqual(registry.status(kind).auth, .unknown)
            XCTAssertNil(registry.credits[kind])
            XCTAssertNil(registry.planLimits[kind])
            keys.validation = .signedOut
            await registry.refresh(kind)
            XCTAssertEqual(registry.status(kind).auth, .signedOut)
        }
    }

    func testNilRefreshClearsBothMetersAndReadsAgainWithoutWaitingForCache() async throws {
        let keys = Keys()
        var available = true
        let registry = ProviderRegistry(settings: keys, meterReads: .init(
            validate: { _, _ in .signedIn(nil) },
            credits: { _, _ in available ? .init(total: 0, currency: "USD", isUsable: false) : nil },
            limits: { _, _ in available ? .init(windows: [.init(id: "month", title: "Month", percent: 100)]) : nil }
        ))
        for attempt in 0...2 {
            available = attempt != 1
            registry.refreshCredits(.deepseek, force: attempt == 1)
            registry.refreshPlanLimits(.zai, force: attempt == 1)
            try await settle(registry)
            XCTAssertEqual(registry.credits[.deepseek] != nil, available)
            XCTAssertEqual(registry.planLimits[.zai] != nil, available)
            XCTAssertEqual(registry.planLimitsObservedAt(for: .zai) != nil, available)
        }
    }

    func testSpendSupersedesPendingReadsForTheSameKey() async throws {
        let keys = Keys()
        var balance: CheckedContinuation<ProviderCredits?, Never>?
        var limits: CheckedContinuation<PlanLimits?, Never>?
        let reads = ProviderMeterReads(
            validate: { _, _ in .signedIn(nil) },
            credits: { _, _ in
                if keys.beforeSpend { return await withCheckedContinuation { balance = $0 } }
                return .init(total: 15, currency: "USD", isUsable: true)
            },
            limits: { _, _ in
                if keys.beforeSpend { return await withCheckedContinuation { limits = $0 } }
                return .init(windows: [.init(id: "week", title: "Week", percent: 88)])
            }
        )
        let registry = ProviderRegistry(settings: keys, meterReads: reads)
        registry.refreshCredits(.commandcode)
        registry.refreshPlanLimits(.zai)
        for _ in 0..<200 where balance == nil || limits == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(balance)
        XCTAssertNotNil(limits)
        keys.beforeSpend = false
        registry.invalidateCredits(.commandcode)
        registry.invalidatePlanLimits(.zai)
        balance?.resume(returning: .init(total: 40, currency: "USD", isUsable: true))
        limits?.resume(returning: .init(windows: [.init(id: "week", title: "Week", percent: 21)]))
        try await settle(registry)
        registry.refreshCredits(.commandcode)
        registry.refreshPlanLimits(.zai)
        try await settle(registry)
        XCTAssertEqual(registry.credits[.commandcode]?.total, 15)
        XCTAssertEqual(registry.planLimits[.zai]?.windows.first?.percent, 88)
    }

    func testLateKeyResponsesCannotOverwriteNewerStatusOrBalance() async throws {
        let keys = Keys()
        var oldAuth: CheckedContinuation<ProviderStatus.Auth, Never>?
        var oldBalance: CheckedContinuation<ProviderCredits?, Never>?
        let reads = ProviderMeterReads(
            validate: { _, key in
                if key == "fixture-a" { return await withCheckedContinuation { oldAuth = $0 } }
                return .signedIn(nil)
            },
            credits: { _, key in
                if key == "fixture-a" { return await withCheckedContinuation { oldBalance = $0 } }
                return ProviderCredits(total: 45, currency: "USD", isUsable: true)
            },
            limits: { _, _ in nil }
        )
        let registry = ProviderRegistry(settings: keys, meterReads: reads)
        let first = Task { await registry.refresh(.deepseek) }
        registry.refreshCredits(.deepseek, force: true)
        for _ in 0..<200 where oldAuth == nil || oldBalance == nil { try await Task.sleep(for: .milliseconds(5)) }
        defer { oldAuth?.resume(returning: .unknown); oldBalance?.resume(returning: nil) }
        XCTAssertNotNil(oldAuth)
        XCTAssertNotNil(oldBalance)
        keys.key = "fixture-b"
        await registry.refresh(.deepseek)
        try await settle(registry)
        XCTAssertEqual(registry.credits[.deepseek]?.total, 45)
        oldAuth?.resume(returning: .signedOut)
        oldAuth = nil
        oldBalance?.resume(returning: ProviderCredits(total: 0, currency: "USD", isUsable: false))
        oldBalance = nil
        await first.value
        try await Task.sleep(for: .milliseconds(10))
        XCTAssertEqual(registry.status(.deepseek).auth, .signedIn(nil))
        XCTAssertEqual(registry.credits[.deepseek]?.total, 45)
        XCTAssertFalse(registry.loadingCredits.contains(.deepseek))
    }
}
