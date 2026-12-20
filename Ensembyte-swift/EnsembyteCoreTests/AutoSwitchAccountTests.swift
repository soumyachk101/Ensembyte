/**
 * [INPUT]: Uses AutoSwitchPolicy, AccountCooldownTracker, AutoSwitchDraftBuilder, AutoContinue, AppModel, ThreadRuntime, and isolated multi-account Codex, Claude and Grok CLI fixtures.
 * [OUTPUT]: Verifies fallback selection, cooldowns, per-request hop limits, Continue targets, recovered login checks, composer edits during handoff, wake and restart after undo, replay and ping-pong prevention, secret sanitization, settings persistence, same-thread transcript and sidebar continuity, checkpoint controls, multi-window reset timing, and lossless queued work across account handoffs.
 * [POS]: Exercises provider limit recovery and verifies manual Send independently of the automatic switch settings.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class AutoSwitchAccountTests: XCTestCase {
    // MARK: - Unit Tests (Policy, Cooldowns, Draft Builder, Codable)

    func testSelectFallbackPicksSignedInAccountWithMostHeadroomIgnoringSourceAndVisited() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let first = ProviderAccount(id: UUID(), provider: .codex, home: nil, name: "First", email: nil, plan: nil, addedAt: now)
        let second = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/codex-2", name: "Second", email: nil, plan: nil, addedAt: now)
        let third = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/codex-3", name: "Third", email: nil, plan: nil, addedAt: now)

        let candidates: [AutoSwitchCandidate] = [
            .init(account: first, auth: .signedIn(nil), peakPercent: 100, usageObservedAt: now, exhausted: true),
            .init(account: second, auth: .signedIn(nil), peakPercent: 65, usageObservedAt: now, exhausted: false),
            .init(account: third, auth: .signedIn(nil), peakPercent: 22, usageObservedAt: now, exhausted: false),
        ]

        let selected = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: first.id,
            visitedAccountIDs: [first.id],
            candidates: candidates,
            exposesLimits: true,
            now: now
        )
        XCTAssertEqual(selected?.id, third.id)

        let nextAfterThirdLimited = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: third.id,
            visitedAccountIDs: [first.id, third.id],
            candidates: candidates,
            exposesLimits: true,
            now: now
        )
        XCTAssertEqual(nextAfterThirdLimited?.id, second.id)

        let exhaustedChain = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: second.id,
            visitedAccountIDs: [first.id, third.id, second.id],
            candidates: candidates,
            exposesLimits: true,
            now: now
        )
        XCTAssertNil(exhaustedChain)
    }

    func testSelectFallbackRejectsSignedOutUnknownHighUsageInvalidValuesAndDifferentProvider() {
        let now = Date(timeIntervalSinceReferenceDate: 2_000)
        let source = ProviderAccount(id: UUID(), provider: .claude, home: nil, name: "Source", addedAt: now)
        let signedOut = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c2", name: "SignedOut", addedAt: now)
        let unknown = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c3", name: "Unknown", addedAt: now)
        let nearlyFull = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c4", name: "NearlyFull", addedAt: now)
        let nanUsage = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c5", name: "NaN", addedAt: now)
        let negativeUsage = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c6", name: "Negative", addedAt: now)
        let missingUsage = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c7", name: "NilUsage", addedAt: now)
        let wrongProvider = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/x1", name: "Codex", addedAt: now)
        let cooledDown = ProviderAccount(id: UUID(), provider: .claude, home: "/tmp/c8", name: "Cooldown", addedAt: now)

        let candidates: [AutoSwitchCandidate] = [
            .init(account: signedOut, auth: .signedOut, peakPercent: 5, usageObservedAt: now, exhausted: false),
            .init(account: unknown, auth: .unknown, peakPercent: 5, usageObservedAt: now, exhausted: false),
            .init(account: nearlyFull, auth: .signedIn(nil), peakPercent: 95, usageObservedAt: now, exhausted: false),
            .init(account: nanUsage, auth: .signedIn(nil), peakPercent: .nan, usageObservedAt: now, exhausted: false),
            .init(account: negativeUsage, auth: .signedIn(nil), peakPercent: -5, usageObservedAt: now, exhausted: false),
            .init(account: missingUsage, auth: .signedIn(nil), peakPercent: nil, usageObservedAt: now, exhausted: false),
            .init(account: wrongProvider, auth: .signedIn(nil), peakPercent: 5, usageObservedAt: now, exhausted: false),
            .init(account: cooledDown, auth: .signedIn(nil), peakPercent: 5, usageObservedAt: now, exhausted: true),
        ]

        XCTAssertNil(AutoSwitchPolicy.selectFallback(
            for: .claude,
            sourceAccountID: source.id,
            visitedAccountIDs: [source.id],
            candidates: candidates,
            exposesLimits: true,
            now: now
        ))

        // Provider without PlanLimits (Grok) still requires signedIn & non-exhausted status.
        let grokSource = ProviderAccount(id: UUID(), provider: .grok, home: nil, addedAt: now)
        let grokReady = ProviderAccount(id: UUID(), provider: .grok, home: "/tmp/g2", addedAt: now)
        let grokUnknown = ProviderAccount(id: UUID(), provider: .grok, home: "/tmp/g3", addedAt: now)
        let pickedGrok = AutoSwitchPolicy.selectFallback(
            for: .grok,
            sourceAccountID: grokSource.id,
            visitedAccountIDs: [grokSource.id],
            candidates: [
                .init(account: grokUnknown, auth: .unknown, peakPercent: nil, usageObservedAt: nil, exhausted: false),
                .init(account: grokReady, auth: .signedIn(nil), peakPercent: nil, usageObservedAt: nil, exhausted: false),
            ],
            exposesLimits: false,
            now: now
        )
        XCTAssertEqual(pickedGrok?.id, grokReady.id)

        // Single-account providers never support account switching.
        XCTAssertNil(AutoSwitchPolicy.selectFallback(
            for: .cursor,
            sourceAccountID: source.id,
            visitedAccountIDs: [],
            candidates: [.init(account: missingUsage, auth: .signedIn(nil), peakPercent: 10, usageObservedAt: now, exhausted: false)],
            exposesLimits: false,
            now: now
        ))
    }

    func testSelectFallbackEnforcesMaxHopCap() {
        let now = Date(timeIntervalSinceReferenceDate: 3_000)
        let source = ProviderAccount(id: UUID(), provider: .codex, home: nil, addedAt: now)
        let fresh = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/c-fresh", addedAt: now)
        let visited = (0..<AutoSwitchPolicy.maxHopCount).map { _ in UUID() }

        let result = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: source.id,
            visitedAccountIDs: visited,
            candidates: [.init(account: fresh, auth: .signedIn(nil), peakPercent: 0, usageObservedAt: now, exhausted: false)],
            exposesLimits: true,
            now: now
        )
        XCTAssertNil(result)
    }

    func testCooldownTrackerRespectsResetBoundsAndIgnoresStaleUsageRecovery() {
        var tracker = AccountCooldownTracker()
        let start = Date(timeIntervalSinceReferenceDate: 5_000)
        let accountID = UUID()

        // Invalid past or non-finite reset falls back cleanly to defaultCooldown.
        tracker.markLimited(accountID, resetsAt: start.addingTimeInterval(-30), now: start)
        XCTAssertTrue(tracker.isLimited(accountID, at: start.addingTimeInterval(AccountCooldownTracker.defaultCooldown - 5)))
        XCTAssertFalse(tracker.isLimited(accountID, at: start.addingTimeInterval(AccountCooldownTracker.defaultCooldown + 5)))

        // Huge reset date caps at maxCooldown.
        tracker.markLimited(accountID, resetsAt: start.addingTimeInterval(AccountCooldownTracker.maxCooldown * 10), now: start)
        XCTAssertTrue(tracker.isLimited(accountID, at: start.addingTimeInterval(AccountCooldownTracker.maxCooldown - 5)))
        XCTAssertFalse(tracker.isLimited(accountID, at: start.addingTimeInterval(AccountCooldownTracker.maxCooldown + 5)))

        // Stale usage reading (before or at exhaustion time) must NOT clear active cooldown.
        tracker.markLimited(accountID, resetsAt: start.addingTimeInterval(600), now: start)
        tracker.clearIfRecovered(accountID, peakPercent: 12, usageObservedAt: start)
        XCTAssertTrue(tracker.isLimited(accountID, at: start.addingTimeInterval(100)))

        // High peak usage after exhaustion also keeps cooldown active.
        tracker.clearIfRecovered(accountID, peakPercent: 95, usageObservedAt: start.addingTimeInterval(5))
        XCTAssertTrue(tracker.isLimited(accountID, at: start.addingTimeInterval(100)))

        // Fresh usage observation strictly after exhaustion with healthy headroom clears cooldown.
        tracker.clearIfRecovered(accountID, peakPercent: 18, usageObservedAt: start.addingTimeInterval(10))
        XCTAssertFalse(tracker.isLimited(accountID, at: start.addingTimeInterval(100)))
    }

    func testDraftBuilderSanitizesSecretsAndBoundsVisitedAccounts() {
        let secretOnly = "API_KEY=super-secret-value-12345 /Users/alice/private/file.txt"
        let objectiveFromSecret = AutoSwitchDraftBuilder.objective(fromSourcePrompt: secretOnly, threadTitle: "   ")
        XCTAssertFalse(objectiveFromSecret.isEmpty)
        XCTAssertFalse(objectiveFromSecret.contains("super-secret-value-12345"))
        XCTAssertFalse(objectiveFromSecret.contains("/Users/alice/private/file.txt"))

        let titleFallback = AutoSwitchDraftBuilder.objective(fromSourcePrompt: "   ", threadTitle: "Fix streaming crash")
        XCTAssertEqual(titleFallback, "Fix streaming crash")

        let sourceID = UUID()
        let existing = (0..<ContinuationHandoffIntent.maxVisitedAccounts).map { _ in UUID() }
        let merged = AutoSwitchDraftBuilder.mergedVisitedAccounts(sourceAccountID: sourceID, existing: existing)
        XCTAssertEqual(merged.count, ContinuationHandoffIntent.maxVisitedAccounts)
        XCTAssertEqual(merged.last, sourceID)
        XCTAssertEqual(Set(merged).count, ContinuationHandoffIntent.maxVisitedAccounts)
    }

    func testSameThreadHandoffRequiresAutoStartAndSurvivesRoundTrip() throws {
        let origin = UUID()
        let checkpoint = UUID()
        let sourceAccount = UUID()
        let replacement = UUID()
        func intent(autoStart: Bool) -> ContinuationHandoffIntent? {
            .init(sourceThreadID: origin, sourceCheckpointID: checkpoint, destinationThreadID: origin,
                  destinationAccountID: replacement, destinationProvider: .codex, draftText: "Finish the task",
                  autoStart: autoStart, visitedAccountIDs: [sourceAccount])
        }

        XCTAssertNil(intent(autoStart: false))
        let automatic = try XCTUnwrap(intent(autoStart: true))
        XCTAssertEqual(try JSONDecoder().decode(ContinuationHandoffIntent.self,
                                                from: JSONEncoder().encode(automatic)), automatic)
    }

    func testHandoffIntentCodableDefaultsAndRejectsLoopingVisitedAccounts() throws {
        let sourceThreadID = UUID()
        let checkpointID = UUID()
        let destThreadID = UUID()
        let srcAccount = UUID()
        let destAccount = UUID()

        // Legacy payload without autoStart / visitedAccountIDs decodes with safe defaults.
        let legacyJSON: [String: Any] = [
            "sourceThreadID": sourceThreadID.uuidString,
            "sourceCheckpointID": checkpointID.uuidString,
            "destinationThreadID": destThreadID.uuidString,
            "destinationAccountID": destAccount.uuidString,
            "destinationProvider": ProviderKind.codex.rawValue,
            "draftText": "Continue work",
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let decodedLegacy = try JSONDecoder().decode(ContinuationHandoffIntent.self, from: legacyData)
        XCTAssertFalse(decodedLegacy.autoStart)
        XCTAssertTrue(decodedLegacy.visitedAccountIDs.isEmpty)

        // Destination already in visitedAccountIDs fails closed.
        XCTAssertNil(ContinuationHandoffIntent(
            sourceThreadID: sourceThreadID,
            sourceCheckpointID: checkpointID,
            destinationThreadID: destThreadID,
            destinationAccountID: destAccount,
            destinationProvider: .codex,
            draftText: "Continue work",
            autoStart: true,
            visitedAccountIDs: [srcAccount, destAccount]
        ))

        let loopingJSON: [String: Any] = [
            "sourceThreadID": sourceThreadID.uuidString,
            "sourceCheckpointID": checkpointID.uuidString,
            "destinationThreadID": destThreadID.uuidString,
            "destinationAccountID": destAccount.uuidString,
            "destinationProvider": ProviderKind.codex.rawValue,
            "draftText": "Continue work",
            "autoStart": true,
            "visitedAccountIDs": [srcAccount.uuidString, destAccount.uuidString],
        ]
        var docPayload: [String: Any] = [
            "threadID": destThreadID.uuidString,
            "handoffDraft": loopingJSON,
        ]
        let docData = try JSONSerialization.data(withJSONObject: docPayload)
        let decodedDoc = try JSONDecoder().decode(ThreadDocument.self, from: docData)
        XCTAssertNil(decodedDoc.handoffDraft)
        docPayload.removeAll()
    }

    @MainActor
    func testAutoSwitchSettingDefaultsFalseAndPersists() throws {
        let suiteName = "AutoSwitchAccountTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = AppSettings(defaults: defaults)
        XCTAssertFalse(initial.autoSwitchAccountOnLimit)

        initial.autoSwitchAccountOnLimit = true
        let reloaded = AppSettings(defaults: defaults)
        XCTAssertTrue(reloaded.autoSwitchAccountOnLimit)
    }

    func testUsageLimitSignalMatchesWorkspaceCreditsAndQuotaMessages() {
        XCTAssertTrue(UsageLimitSignal.matches(
            "Your workspace is out of credits. Ask your workspace owner to refill in order to continue."
        ))
        XCTAssertTrue(UsageLimitSignal.matches("You've reached your workspace credit limit"))
        XCTAssertTrue(UsageLimitSignal.matches("Workspace credits depleted until billing cycle"))
        XCTAssertTrue(UsageLimitSignal.matches("You exceeded your current quota, please check your plan"))
        XCTAssertFalse(UsageLimitSignal.matches(""))
        XCTAssertFalse(UsageLimitSignal.matches("The Internet connection appears to be offline."))
        XCTAssertFalse(UsageLimitSignal.matches("Index out of bounds during workspace build"))
    }

    func testCodexPlanLimitsDetectsDisallowedUsageAndDepletedWorkspaceCredits() {
        let depletedJSON: JSONValue = [
            "ordinaryUsageAllowed": false,
            "rateLimitReachedType": "workspace_member_credits_depleted",
            "rateLimits": [
                "limitId": "codex",
                "planType": "team",
                "spendControlReached": false,
                "primary": ["usedPercent": 12, "windowDurationMins": 300, "resetsAt": 1_800_003_600],
                "secondary": ["usedPercent": 4, "windowDurationMins": 10_080, "resetsAt": 1_800_600_000],
            ],
        ]
        let depleted = CodexSession.parsePlanLimits(depletedJSON)
        XCTAssertEqual(depleted?.limitReached, true)

        let healthyJSON: JSONValue = [
            "ordinaryUsageAllowed": true,
            "rateLimitReachedType": .null,
            "rateLimits": [
                "limitId": "codex",
                "planType": "team",
                "spendControlReached": false,
                "primary": ["usedPercent": 0, "windowDurationMins": 300, "resetsAt": 1_800_003_600],
            ],
        ]
        let healthy = CodexSession.parsePlanLimits(healthyJSON)
        XCTAssertEqual(healthy?.limitReached, false)

        let spendCapJSON: JSONValue = [
            "ordinaryUsageAllowed": true,
            "rateLimits": [
                "planType": "team",
                "spendControlReached": true,
                "primary": ["usedPercent": 5, "windowDurationMins": 300, "resetsAt": 1_800_003_600],
            ],
        ]
        let spendCapped = CodexSession.parsePlanLimits(spendCapJSON)
        XCTAssertEqual(spendCapped?.limitReached, true)
    }

    func testSelectFallbackRejectsLimitReachedFlagEvenWhenPeakPercentIsLow() {
        let now = Date(timeIntervalSinceReferenceDate: 12_000)
        let source = ProviderAccount(id: UUID(), provider: .codex, home: nil, name: "Source", email: "a@example.com", addedAt: now)
        let depletedLowPercent = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/d1", name: "Depleted", email: "b@example.com", addedAt: now)
        let healthy = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/d2", name: "Healthy", email: "c@example.com", addedAt: now)

        let candidates: [AutoSwitchCandidate] = [
            .init(account: source, auth: .signedIn(source.email), peakPercent: 100, usageObservedAt: now, exhausted: true),
            .init(account: depletedLowPercent, auth: .signedIn(depletedLowPercent.email), peakPercent: 0, usageObservedAt: now, exhausted: false, limitReached: true),
            .init(account: healthy, auth: .signedIn(healthy.email), peakPercent: 25, usageObservedAt: now, exhausted: false, limitReached: false),
        ]

        let picked = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: source.id,
            visitedAccountIDs: [source.id],
            candidates: candidates,
            exposesLimits: true,
            now: now
        )
        XCTAssertEqual(picked?.id, healthy.id)
    }

    func testDraftBuilderSupportsExtraPromptAndUnmergedCheckoutNoteSafely() {
        let objective = AutoSwitchDraftBuilder.objective(
            fromSourcePrompt: "Verify release pipeline",
            threadTitle: "Release",
            extraPrompt: "continue with sk-ant-api03-secretvalue12345",
            unmergedFiles: 3
        )
        XCTAssertTrue(objective.contains("Verify release pipeline"))
        XCTAssertTrue(objective.contains("Follow-up request: continue with"))
        XCTAssertFalse(objective.contains("sk-ant-api03-secretvalue12345"))

        let remaining = AutoSwitchDraftBuilder.remainingWork(
            completedTools: 2,
            followUpText: nil,
            unmergedFiles: 3
        )
        XCTAssertTrue(remaining.contains("3 unmerged modified files"))
    }

    // MARK: - Integration Tests (AutoContinue + AppModel + ThreadRuntime + Storage)

    @MainActor
    func testAutomaticSwitchRecordsReplacementReplyOnceInOriginalTranscript() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 18)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false
        fixture.app.settings.chimeWhenFinished = true
        let prevObserver = SoundCuePlayer.onPlay
        let prevMuted = SoundCuePlayer.isAudioMuted
        defer {
            SoundCuePlayer.onPlay = prevObserver
            SoundCuePlayer.isAudioMuted = prevMuted
            SoundCuePlayer.resetCooldownsForTesting()
        }
        SoundCuePlayer.isAudioMuted = true
        SoundCuePlayer.resetCooldownsForTesting()
        var cues: [SoundCueKind] = []
        SoundCuePlayer.onPlay = { cues.append($0) }

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Identify the lexer states")
        runtime.rehearse(.messageCompleted(id: "reply-82", text: "There are three states."))
        runtime.rehearse(.turnCompleted(status: .completed, error: nil))
        let firstTurnFinished = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(firstTurnFinished)
        let originalItems = runtime.entries.map(\.item)
        runtime.rehearseTurn("Refactor the lexer state machine")
        let originalTurns = runtime.turns.map(\.id)
        let originalThreads = fixture.app.threads.map(\.id)
        runtime.draft.text = "An unsent edit"

        let reset = Date.now.addingTimeInterval(900)
        session.onEvent?(.usageLimit(resetsAt: reset))
        runtime.rehearse(.turnCompleted(status: .failed, error: "You've hit your usage limit", identity: nil))

        let handedOff = await fixture.eventually {
            if case .handedOff? = fixture.app.autoContinue.outcomes[runtime.threadID] { return true }
            return false
        }
        XCTAssertTrue(handedOff)
        XCTAssertEqual(cues.filter { $0 == .accountSwitched }.count, 1)
        XCTAssertFalse(cues.contains(.usageLimit), "Successful auto-switch should emit .accountSwitched without double-firing .usageLimit")

        guard case .handedOff(let destinationID)? = fixture.app.autoContinue.outcomes[runtime.threadID] else {
            return XCTFail("Expected .handedOff outcome")
        }
        XCTAssertEqual(destinationID, runtime.threadID)
        XCTAssertEqual(fixture.app.selectedThreadID, runtime.threadID)
        XCTAssertEqual(fixture.app.providers.accounts.activeAccount(for: .codex)?.id, fixture.accounts[1].id)

        let completed = await fixture.eventually {
            runtime.turns.count == 3 && !runtime.isRunning && runtime.turns.last?.status == .completed
        }
        XCTAssertTrue(completed)
        await fixture.app.autoContinue.reconcile([runtime.threadID])
        XCTAssertEqual(fixture.app.thread(runtime.threadID)?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(fixture.app.thread(runtime.threadID)?.providerSessionID, "fixture-s-82")
        XCTAssertEqual(fixture.app.threads.map(\.id), originalThreads)
        XCTAssertEqual(Array(runtime.turns.map(\.id).prefix(2)), originalTurns)
        XCTAssertEqual(Array(runtime.entries.map(\.item).prefix(originalItems.count)), originalItems)
        XCTAssertTrue(runtime.sentPrompts.contains("Refactor the lexer state machine"))
        XCTAssertEqual(runtime.draft.text, "An unsent edit")
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        let persisted = await Storage.readDocument(runtime.threadID)
        let document = try XCTUnwrap(persisted?.document)
        XCTAssertEqual(document.threadID, runtime.threadID)
        XCTAssertEqual(document.turns.map(\.id), runtime.turns.map(\.id))
        XCTAssertEqual(document.handoffVisitedAccountIDs, [fixture.accounts[0].id])
        XCTAssertNil(document.handoffDraft)
        let replies = document.items.filter {
            if case .assistant(let message) = $0.content { return message.text == "Reply from account 82" }
            return false
        }
        XCTAssertEqual(replies.count, 1)
        XCTAssertEqual(replies.first?.turnID, runtime.turns.last?.id)
    }

    @MainActor
    func testClaudeAndGrokResumeInSameThreadWithOneReplacementSend() async throws {
        for provider in [ProviderKind.claude, .grok] {
            let fixture = try MultiAccountFixture(accountSpecs: [("source", 100), ("next", 12)], provider: provider)
            defer { fixture.cleanUp() }
            let app = fixture.app
            app.settings.autoSwitchAccountOnLimit = false
            app.settings.autoContinueAfterLimit = false
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let threads = app.threads.map(\.id)
            app.updateThread(runtime.threadID) {
                $0.providerSessionID = "fixture-source"
                $0.hasCustomTitle = true
            }
            // Claude-এর Keychain বা OAuth পড়ার দরকার নেই। Grok কোনো usage window দেয় না।
            let engine = AutoContinue(app: app, refreshAccounts: { kind in
                XCTAssertEqual(kind, provider)
                for (index, account) in fixture.accounts.enumerated() {
                    let registry = app.providers
                    guard let auth = registry.beginAccountRead(account, kind: .auth) else { return XCTFail() }
                    registry.recordAccountAuth(.signedIn("user-\(index)@example.test"), from: auth)
                    if provider == .claude, let usage = registry.beginAccountRead(account, kind: .usage) {
                        let window = PlanLimits.Window(id: "session", title: "Session", percent: index == 0 ? 100 : 12, resetsAt: nil)
                        registry.recordAccountUsage(PlanLimits(planName: nil, windows: [window]), from: usage)
                    }
                }
            })
            runtime.rehearseTurn("Finish the migration")
            let sourceTurn = try XCTUnwrap(runtime.turns.last?.id)
            XCTAssertEqual(runtime.limitOwner?.accountID, fixture.accounts[0].id)
            app.settings.autoSwitchAccountOnLimit = true
            engine.noteLimit(runtime.threadID, resetsAt: nil)
            XCTAssertTrue(engine.shouldInterceptFailedTurnForLimit(runtime.threadID), provider.rawValue)
            app.settings.autoSwitchAccountOnLimit = false
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
            let stopped = await fixture.eventually { !runtime.isRunning }
            XCTAssertTrue(stopped)
            app.settings.autoSwitchAccountOnLimit = true
            XCTAssertTrue(engine.turnFinished(runtime.threadID, status: .failed, continues: false))
            let completed = await fixture.eventually {
                !runtime.isRunning && runtime.turns.count == 2 && runtime.turns.last?.status == .completed
            }
            XCTAssertTrue(completed, provider.rawValue)
            await engine.reconcile([runtime.threadID])
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
            XCTAssertEqual(app.thread(runtime.threadID)?.providerAccountID, fixture.accounts[1].id)
            XCTAssertEqual(app.threads.map(\.id), threads)
            XCTAssertEqual(runtime.turns.first?.id, sourceTurn)
            XCTAssertEqual(runtime.handoffVisitedAccountIDs, [fixture.accounts[0].id])
            let saved = await Storage.readDocument(runtime.threadID)
            let document = try XCTUnwrap(saved?.document)
            let replies = document.items.filter {
                if case .assistant(let message) = $0.content { return message.text == "Migration complete" }
                return false
            }
            XCTAssertEqual(replies.count, 1)
            XCTAssertEqual(replies.first?.turnID, runtime.turns.last?.id)
        }
    }

    @MainActor
    func testChainedSecondLimitSwitchesToThirdAccountWithoutPingPongBackToFirst() async throws {
        // Account 0 resets usage dynamically back to 5% on refresh, yet MUST NOT be revisited in the same chain!
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 10), ("95", 25)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let runtime1 = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session1 = try await runtime1.codexSessionForVoice()
        fixture.persistSession(session1, runtime: runtime1)
        runtime1.rehearseTurn("Step 1 prompt")

        session1.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        runtime1.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))

        let firstSwitchDone = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime1.threadID] {
                let r = fixture.app.runtime(for: dest)
                return r.turns.count == 2 && !r.isRunning
            }
            return false
        }
        XCTAssertTrue(firstSwitchDone)
        guard case .handedOff(let thread2ID)? = fixture.app.autoContinue.outcomes[runtime1.threadID] else {
            return XCTFail("Expected first handoff")
        }
        XCTAssertEqual(thread2ID, runtime1.threadID)
        XCTAssertEqual(fixture.app.thread(thread2ID)?.providerAccountID, fixture.accounts[1].id)

        // Make account 0 appear low-usage on disk again; visitedAccountIDs must still block ping-pong back to account 0!
        try fixture.setUsagePercent(accountIndex: 0, percent: 5)
        try fixture.setUsagePercent(accountIndex: 1, percent: 100)

        let runtime2 = fixture.app.runtime(for: thread2ID)
        let session2 = try await runtime2.codexSessionForVoice()
        fixture.persistSession(session2, runtime: runtime2)
        runtime2.rehearseTurn("Step 2 prompt")

        session2.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        runtime2.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))

        let secondSwitchDone = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[thread2ID] {
                let r = fixture.app.runtime(for: dest)
                return r.turns.count == 4 && !r.isRunning
            }
            return false
        }
        XCTAssertTrue(secondSwitchDone)
        guard case .handedOff(let thread3ID)? = fixture.app.autoContinue.outcomes[thread2ID] else {
            return XCTFail("Expected second handoff to account 2")
        }
        XCTAssertEqual(thread3ID, runtime1.threadID)
        XCTAssertEqual(fixture.app.thread(thread3ID)?.providerAccountID, fixture.accounts[2].id)
        XCTAssertEqual(
            fixture.app.runtime(for: thread3ID).handoffVisitedAccountIDs,
            [fixture.accounts[0].id, fixture.accounts[1].id]
        )
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)

        // Now hit limit on thread 3 with no unvisited healthy account remaining -> stops cleanly without spawning thread 4.
        let countBeforeStop = fixture.app.threads.count
        let runtime3 = fixture.app.runtime(for: thread3ID)
        let session3 = try await runtime3.codexSessionForVoice()
        fixture.persistSession(session3, runtime: runtime3)
        runtime3.rehearseTurn("Step 3 prompt")
        session3.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        runtime3.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))

        let noFallbackNoticed = await fixture.eventually {
            runtime3.entries.contains {
                if case .notice(let n) = $0.item.content {
                    return n.message.contains("no other") || n.message.contains("manual continuation")
                }
                return false
            }
        }
        XCTAssertTrue(noFallbackNoticed)
        XCTAssertEqual(fixture.app.threads.count, countBeforeStop)
    }

    @MainActor
    func testAutoSwitchDisabledOrAllExhaustedFallsBackCleanlyWithoutSwitching() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 99)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = true

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Stay on account 0 wait")

        let countBefore = fixture.app.threads.count
        let reset = Date.now.addingTimeInterval(600)
        session.onEvent?(.usageLimit(resetsAt: reset))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit", identity: nil))

        let scheduledSameAccount = await fixture.eventually {
            fixture.app.autoContinue.resumesAt[runtime.threadID] != nil
        }
        XCTAssertTrue(scheduledSameAccount)
        XCTAssertEqual(fixture.app.threads.count, countBefore)
        _ = await fixture.app.autoContinue.cancelWait(runtime.threadID)
    }

    @MainActor
    func testWaitNoticeKeepsItsTurnAndCancellationIDAcrossSave() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("a", 100)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = true
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Keep the wait cancellable")
        session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(900)))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
        let scheduled = await fixture.eventually { app.autoContinue.resumesAt[runtime.threadID] != nil }
        XCTAssertTrue(scheduled)
        let checkpoint = try XCTUnwrap(runtime.continuationCheckpoint)
        let linked = runtime.entries.filter { entry in
            guard case .notice(let notice) = entry.item.content else { return false }
            return notice.limit == LimitNotice(threadID: runtime.threadID, checkpointID: checkpoint.id)
        }
        XCTAssertEqual(linked.count, 1)
        XCTAssertEqual(linked.first?.turnID, checkpoint.sourceTurnID)
        XCTAssertFalse(runtime.entries.contains { runtime.isLatestLimitNoticeEntry($0.id) })
        runtime.saveNow()
        let saved = await Storage.readDocument(runtime.threadID)
        XCTAssertTrue(saved?.document.items.contains { item in
            guard item.turnID == checkpoint.sourceTurnID, case .notice(let notice) = item.content else { return false }
            return notice.limit?.checkpointID == checkpoint.id
        } == true)
        let cancelled = await app.autoContinue.cancelWait(runtime.threadID, checkpointID: checkpoint.id)
        XCTAssertTrue(cancelled)
        XCTAssertNil(app.autoContinue.resumesAt[runtime.threadID])
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
    }

    @MainActor
    func testContinuationWaitsForLastBlockingWindowButNotUnusedWindows() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("a", 100)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = true
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[0].home))
        let requested = Int(Date.now.timeIntervalSince1970) + 1800
        for (secondary, deadline) in [(100, requested + 7200), (10, requested)] {
            let response = """
            {"rateLimits":{"primary":{"usedPercent":100,"resetsAt":\(requested)},"secondary":{"usedPercent":\(secondary),"resetsAt":\(requested + 7200)}}}
            """
            try Data(response.utf8).write(to: home.appending(path: ".fixture-windows"))
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Resume when the account is ready")
            session.onEvent?(.usageLimit(resetsAt: nil))
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
            let scheduled = await fixture.eventually { app.autoContinue.resumesAt[runtime.threadID] != nil }
            XCTAssertTrue(scheduled)
            XCTAssertEqual(app.autoContinue.resumesAt[runtime.threadID], Date(timeIntervalSince1970: Double(deadline) + AutoContinue.margin))
            _ = await app.autoContinue.cancelWait(runtime.threadID)
        }
    }

    @MainActor
    func testUnmergedQueuedWorkStaysOnSourceAndNeverGoesToAnotherAccount() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("a", 100), ("b", 5)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = true
        let file = fixture.projectURL.appending(path: "notes.txt")
        try Data("private".utf8).write(to: file)
        let attachment = Attachment(name: "notes.txt", path: file.path, mimeType: "text/plain")
        for (text, attachments): (String, [Attachment]) in [
            ("", [attachment]), ("Inspect these notes", [attachment]),
            (String(repeating: "x", count: 801), []), ("Review /tmp/omitted.txt", []), ("ok", [])
        ] {
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Check the migration")
            runtime.enqueueFollowUp(text: text, attachments: attachments)
            let queued = runtime.followUps
            session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(900)))
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
            let stopped = await fixture.eventually {
                !runtime.isRunning && (!app.autoContinue.hasPendingWork(for: runtime.threadID)
                    || app.autoContinue.resumesAt[runtime.threadID] != nil)
            }
            XCTAssertTrue(stopped)
            XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[0].id)
            XCTAssertEqual(runtime.followUps, queued)
            XCTAssertNil(app.autoContinue.resumesAt[runtime.threadID])
            XCTAssertTrue(runtime.entries.contains { entry in
                if case .notice(let note) = entry.item.content { return note.message.localizedCaseInsensitiveContains("queued") }
                return false
            })
            runtime.saveNow()
            let saved = await Storage.readDocument(runtime.threadID)
            XCTAssertEqual(saved?.document.followUps.map(\.id), queued.map(\.id))
        }
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testQueuedEditDuringUsageSweepIsNotConsumedOrForwarded() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("a", 100), ("b", 5)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Check the migration")
        runtime.enqueueFollowUp(text: "First request", attachments: [])
        let id = try XCTUnwrap(runtime.followUps.first?.id)
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[1].home))
        let hold = home.appending(path: ".hold-usage-read")
        try Data().write(to: hold)
        defer { try? FileManager.default.removeItem(at: hold) }
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
        let began = await fixture.eventually { FileManager.default.fileExists(atPath: home.appending(path: ".usage-read-started").path) }
        XCTAssertTrue(began)
        runtime.updateFollowUp(id, text: "Changed while switching", attachments: [])
        try FileManager.default.removeItem(at: hold)
        let finished = await fixture.eventually { !runtime.isRunning && !app.autoContinue.hasPendingWork(for: runtime.threadID) }
        XCTAssertTrue(finished)
        XCTAssertEqual(runtime.thread?.providerAccountID, fixture.accounts[0].id)
        XCTAssertEqual(runtime.followUps.map(\.text), ["Changed while switching"])
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testManualHandoffLeavesQueuedItemsOnOriginalThread() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("a", 100), ("b", 5)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = true
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Review the current change")
        runtime.enqueueFollowUp(text: "Keep this separate", attachments: [])
        let queued = runtime.followUps
        runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        let idle = await fixture.eventually { !runtime.isRunning && !app.autoContinue.hasPendingWork(for: runtime.threadID) }
        XCTAssertTrue(idle)
        let destination = await app.autoContinue.continueStoppedThread(runtime.threadID, on: fixture.accounts[1].id)
        let target = app.runtime(for: try XCTUnwrap(destination))
        let finished = await fixture.eventually { target.turns.count == 1 && !target.isRunning }
        XCTAssertTrue(finished)
        XCTAssertEqual(runtime.followUps, queued)
        XCTAssertFalse(target.sentPrompts.joined().contains("Keep this separate"))
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testAutoSwitchSkipsHydraHeadAndDeletePreservesSharedWorktree() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 15)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        let lead = try await fixture.makeRuntime(account: fixture.accounts[0])
        let headThread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(headThread.id) {
            $0.parentThreadID = lead.threadID
            $0.providerAccountID = fixture.accounts[0].id
            $0.hydra = HydraHeadInfo(index: 0, task: "Head task", kind: .ensembyte, origin: .delegated)
        }
        let headRuntime = fixture.app.runtime(for: headThread.id)
        await headRuntime.ensureLoaded()
        headRuntime.rehearseTurn("Head prompt")
        fixture.app.autoContinue.noteLimit(headThread.id, resetsAt: Date.now.addingTimeInterval(300))
        XCTAssertFalse(fixture.app.autoContinue.turnFinished(headThread.id, status: .failed, continues: false))

        // Shared non-Hydra worktree reference check when source thread is deleted.
        let sharedDir = try TemporaryTestWorkspace()
        defer { sharedDir.cleanUp() }
        let source = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        let destination = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(source.id) { $0.worktreePath = sharedDir.directory.path }
        fixture.app.updateThread(destination.id) { $0.worktreePath = sharedDir.directory.path }
        fixture.app.delete(source.id, removeWorktree: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedDir.directory.path))
    }

    @MainActor
    func testInterruptedAutoStartHandoffRecoversAndStartsOnceDuringReconcile() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Resume interrupted task cleanly")
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit", identity: nil))
        let idle = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(idle)

        let sourceTurn = try XCTUnwrap(runtime.turns.last?.id)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        var checkpoint = ContinuationCheckpoint(
            id: UUID(), sourceTurnID: sourceTurn, provider: .codex, accountID: owner.accountID,
            providerSessionID: owner.providerSessionID, waitDeadline: nil, expiresAt: nil, principal: owner.principal
        )
        let destID = UUID()
        let intent = try XCTUnwrap(ContinuationHandoffIntent(
            sourceThreadID: runtime.threadID,
            sourceCheckpointID: checkpoint.id,
            destinationThreadID: destID,
            destinationAccountID: fixture.accounts[1].id,
            destinationProvider: .codex,
            draftText: "Objective: Resume interrupted task cleanly",
            autoStart: true,
            visitedAccountIDs: [fixture.accounts[0].id]
        ))
        XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
        let wroteCheckpoint = await runtime.writeContinuation(checkpoint, replacing: runtime.continuationCheckpoint)
        XCTAssertTrue(wroteCheckpoint)

        await fixture.app.autoContinue.reconcile([runtime.threadID])
        let startedOnce = await fixture.eventually {
            let dest = fixture.app.runtime(for: destID)
            return dest.turns.count == 1 && !dest.isRunning && dest.turns.last?.status == .completed
        }
        XCTAssertTrue(startedOnce)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)

        // Second reconcile pass must be idempotent and never replay the turn.
        await fixture.app.autoContinue.reconcile([runtime.threadID, destID])
        XCTAssertEqual(fixture.app.runtime(for: destID).turns.count, 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testRecoveredGrokHandoffRequiresConfirmedLoginEvenAfterCachedSuccess() async throws {
        for sameThread in [true, false] {
            let fixture = try MultiAccountFixture(accountSpecs: [("source", 100), ("next", 0)], provider: .grok)
            defer { fixture.cleanUp() }
            let app = fixture.app
            let (source, intent) = try await savePendingHandoff(fixture, sameThread: sameThread)
            let target = fixture.accounts[1]
            if !sameThread {
                let auth = try XCTUnwrap(app.providers.beginAccountRead(target, kind: .auth))
                app.providers.recordAccountAuth(.signedIn("saved@example.test"), from: auth)
            }
            let recovery = AutoContinue(app: app, refreshAccounts: { provider in
                XCTAssertEqual(provider, .grok)
                guard let auth = app.providers.beginAccountRead(target, kind: .auth) else { return XCTFail() }
                app.providers.recordAccountAuth(.unknown, from: auth)
            })
            await recovery.reconcile([source.threadID])
            let destination = app.runtime(for: intent.destinationThreadID)
            await destination.ensureLoaded()
            XCTAssertTrue(destination.hasHandoffDraft)
            XCTAssertTrue(destination.entries.contains {
                if case .notice(let notice) = $0.item.content { return notice.level == .warning }
                return false
            })
            XCTAssertEqual(destination.draft.text, intent.draftText)
            XCTAssertTrue(destination.turns.allSatisfy { $0.status == .failed })
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        }
    }

    @MainActor
    func testWakeAfterBlockedLoginHoldsEditedHandoffDrafts() async throws {
        enum Edit { case text, attachment, cleared, duringRefresh, unchanged }
        for (sameThread, edit) in [(false, Edit.text), (false, .attachment), (false, .cleared),
                                   (false, .duringRefresh), (true, .duringRefresh), (false, .unchanged)] {
            let fixture = try MultiAccountFixture(accountSpecs: [("source", 100), ("next", 0)], provider: .grok)
            defer { fixture.cleanUp() }
            let app = fixture.app
            let (source, intent) = try await savePendingHandoff(fixture, sameThread: sameThread)
            let target = fixture.accounts[1]
            let blocked = AutoContinue(app: app, refreshAccounts: { _ in
                guard let auth = app.providers.beginAccountRead(target, kind: .auth) else { return XCTFail() }
                app.providers.recordAccountAuth(.unknown, from: auth)
            })
            await blocked.reconcile([source.threadID])
            let destination = app.runtime(for: intent.destinationThreadID)
            await destination.ensureLoaded()
            XCTAssertTrue(destination.hasHandoffDraft)
            XCTAssertEqual(destination.draft.text, intent.draftText)
            let file = Attachment(name: "review.txt", path: fixture.projectURL.appending(path: "review.txt").path,
                                  mimeType: "text/plain")
            var expected = destination.draft
            switch edit {
            case .text: expected.text = "Replace the original request"
            case .attachment: expected.attachments = [file]
            case .cleared: expected = ComposerDraft()
            case .duringRefresh: expected.text = "Changed during sign-in"
            case .unchanged: break
            }
            let revised = expected
            if edit != .duringRefresh { destination.draft = revised }
            let recovery = AutoContinue(app: app, refreshAccounts: { _ in
                guard let auth = app.providers.beginAccountRead(target, kind: .auth) else { return XCTFail() }
                app.providers.recordAccountAuth(.signedIn("target@example.test"), from: auth)
                if edit == .duringRefresh { destination.draft = revised }
            })
            await recovery.reconcile([source.threadID], afterWake: true)
            await recovery.reconcile([source.threadID], afterWake: true)
            if edit == .unchanged {
                let done = await fixture.eventually { !destination.isRunning && destination.turns.last?.status == .completed }
                XCTAssertTrue(done)
                XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
                XCTAssertTrue(destination.draft.isEmpty)
                XCTAssertFalse(destination.hasHandoffDraft)
                let saved = await Storage.readDocument(destination.threadID)
                let document = try XCTUnwrap(saved?.document)
                XCTAssertEqual(document.turns.map(\.id), destination.turns.map(\.id))
                XCTAssertNil(document.handoffDraft)
                XCTAssertNil(document.continuationCheckpoint?.approvedHandoff)
            } else {
                XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0, "\(edit)")
                XCTAssertEqual(destination.turns.count, sameThread ? 1 : 0)
                XCTAssertTrue(destination.hasHandoffDraft)
                XCTAssertEqual(destination.draft, revised)
            }
        }
    }

    @MainActor
    func testUndoOfRecoveredDraftEditStillRequiresManualSendAfterWake() async throws {
        try await exerciseEditedHandoffAfterUndo(reopen: false)
    }

    @MainActor
    func testReopeningEditedHandoffAfterUndoOnlySendsTheNewManualRequest() async throws {
        try await exerciseEditedHandoffAfterUndo(reopen: true)
    }

    @MainActor
    private func exerciseEditedHandoffAfterUndo(reopen: Bool) async throws {
        enum Edit: CaseIterable { case text, clear, attachment }
        for sameThread in [false, true] {
            for edit in Edit.allCases {
                let fixture = try MultiAccountFixture(accountSpecs: [("source", 100), ("next", 0)], provider: .grok)
                defer { fixture.cleanUp() }
                let app = fixture.app
                let (source, intent) = try await savePendingHandoff(fixture, sameThread: sameThread)
                let target = fixture.accounts[1]
                let blocked = AutoContinue(app: app, refreshAccounts: { _ in
                    guard let read = app.providers.beginAccountRead(target, kind: .auth) else { return XCTFail() }
                    app.providers.recordAccountAuth(.unknown, from: read)
                })
                await blocked.reconcile([source.threadID])
                let destination = app.runtime(for: intent.destinationThreadID)
                await destination.ensureLoaded()
                let original = destination.draft
                XCTAssertEqual(original.text, intent.draftText)
                XCTAssertTrue(destination.hasHandoffDraft)
                destination.draft.text = original.text
                XCTAssertFalse(destination.handoffRequiresManualSend)
                switch edit {
                case .text: destination.draft.text += " revised"
                case .clear: destination.draft.text = ""
                case .attachment:
                    let file = fixture.projectURL.appending(path: "context.txt")
                    try Data("Fixture context".utf8).write(to: file)
                    destination.draft.attachments = [Attachment(name: "context.txt", path: file.path, mimeType: "text/plain")]
                }
                XCTAssertTrue(destination.handoffRequiresManualSend)
                let immediate = await Storage.readDocument(destination.threadID)
                XCTAssertEqual(immediate?.document.handoffRequiresManualSend, true)
                // Undo একই আইডি আর আগের লেখা ফেরায়। স্বয়ংক্রিয় পাঠানোর সম্মতি ফেরায় না।
                destination.draft = original
                XCTAssertEqual(destination.draft.id, original.id)
                XCTAssertFalse(destination.canSendHandoffTurn(intent), "\(edit), same thread \(sameThread)")

                let model: AppModel
                if reopen {
                    destination.saveNow()
                    let persisted = await Storage.readDocument(destination.threadID)
                    XCTAssertNotNil(persisted?.document.handoffDraft)
                    destination.cancelPersistence()
                    if source !== destination { source.cancelPersistence() }
                    model = AppModel()
                    let loaded = await model.loadLocalLibrary()
                    XCTAssertTrue(loaded)
                    model.settings.setBinaryPath(app.settings.binaryPath(for: .grok), for: .grok)
                    model.settings.autoSwitchAccountOnLimit = true
                } else {
                    model = app
                }
                let restored = model.runtime(for: intent.destinationThreadID)
                await restored.ensureLoaded()
                defer {
                    if reopen {
                        restored.cancelPersistence()
                        restored.stopSession()
                    }
                }
                if reopen { XCTAssertFalse(restored === destination) }
                XCTAssertTrue(restored.hasHandoffDraft)
                XCTAssertTrue(restored.handoffRequiresManualSend)
                if reopen { XCTAssertTrue(restored.draft.isEmpty) }
                XCTAssertFalse(restored.canSendHandoffTurn(intent))
                let verified = try XCTUnwrap(model.providers.accounts.account(target.id))
                let login = try XCTUnwrap(model.providers.beginAccountRead(verified, kind: .auth))
                model.providers.recordAccountAuth(.signedIn("target@example.test"), from: login)
                let recovery = AutoContinue(app: model, refreshAccounts: { _ in
                    guard let read = model.providers.beginAccountRead(verified, kind: .auth) else { return XCTFail() }
                    model.providers.recordAccountAuth(.signedIn("target@example.test"), from: read)
                })
                await recovery.reconcile([source.threadID], afterWake: true)
                XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
                XCTAssertEqual(restored.turns.count, sameThread ? 1 : 0)
                XCTAssertFalse(restored.canSendHandoffTurn(intent))
                guard reopen else { continue }
                XCTAssertTrue(restored.hasHandoffDraft)
                XCTAssertFalse(restored.isRunning)
                let manual = "Only send this newly reviewed request"
                restored.draft.text = manual
                restored.send()
                let completed = await fixture.eventually { !restored.isRunning && restored.turns.last?.status == .completed }
                XCTAssertTrue(completed)
                await recovery.reconcile([source.threadID], afterWake: true)
                XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
                XCTAssertEqual(restored.sentPrompts.last, manual)
                XCTAssertFalse(restored.sentPrompts.contains(intent.draftText))
                XCTAssertFalse(restored.hasHandoffDraft)
                XCTAssertFalse(restored.handoffRequiresManualSend)
                let saved = await Storage.readDocument(restored.threadID)
                let document = try XCTUnwrap(saved?.document)
                XCTAssertNil(document.handoffDraft)
                XCTAssertNil(document.handoffRequiresManualSend)
                XCTAssertEqual(document.turns.count, sameThread ? 2 : 1)
            }
        }
    }

    @MainActor
    func testManualContinueOnlyClearsTheSubmittedComposerDraft() async throws {
        for edit in [false, true] {
            let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
            defer { fixture.cleanUp() }
            let app = fixture.app
            app.settings.autoSwitchAccountOnLimit = false
            app.settings.autoContinueAfterLimit = false
            let source = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await source.codexSessionForVoice()
            fixture.persistSession(session, runtime: source)
            source.rehearseTurn("Migrate a service")
            source.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
            let stopped = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
            XCTAssertTrue(stopped)
            let submitted = ComposerDraft(text: "Review the changes")
            source.draft = submitted
            let updated = ComposerDraft(text: "Next request", attachments: [
                Attachment(name: "new.txt", path: fixture.projectURL.appending(path: "new.txt").path, mimeType: "text/plain")
            ])
            let handoff = Task { @MainActor in
                await app.autoContinue.continueStoppedThread(
                    source.threadID, on: fixture.accounts[1].id, submitting: submitted
                )
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !app.autoContinue.isHandoffInFlight(for: source.threadID), ContinuousClock.now < deadline {
                await Task.yield()
            }
            XCTAssertTrue(app.autoContinue.isHandoffInFlight(for: source.threadID))
            if edit { source.draft = updated }
            let result = await handoff.value
            let destinationID = try XCTUnwrap(result)
            let destination = app.runtime(for: destinationID)
            let done = await fixture.eventually { !destination.isRunning && destination.turns.last?.status == .completed }
            XCTAssertTrue(done)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
            let saved = await Storage.readDocument(destinationID)
            let document = try XCTUnwrap(saved?.document)
            XCTAssertEqual(document.turns.map(\.id), destination.turns.map(\.id))
            XCTAssertNil(document.handoffDraft)
            XCTAssertNil(document.continuationCheckpoint?.approvedHandoff)
            if edit { XCTAssertEqual(source.draft, updated) } else { XCTAssertTrue(source.draft.isEmpty) }
            XCTAssertTrue(destination.sentPrompts.contains { $0.contains(submitted.text) && !$0.contains(updated.text) })
        }
    }

    @MainActor
    func testRestartWithManualAttachmentsRequiresReviewWithoutSendingPartialPrompt() async throws {
        for legacy in [false, true] {
            let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
            defer { fixture.cleanUp() }
            let (source, intent) = try await savePendingHandoff(fixture, sameThread: false, attachments: true, legacy: legacy)
            await fixture.app.autoContinue.reconcile([source.threadID])
            let destination = fixture.app.runtime(for: intent.destinationThreadID)
            await destination.ensureLoaded()
            XCTAssertTrue(destination.hasHandoffDraft)
            XCTAssertEqual(destination.draft.text, intent.draftText)
            XCTAssertTrue(destination.draft.attachments.isEmpty)
            XCTAssertTrue(destination.entries.contains {
                if case .notice(let notice) = $0.item.content { return notice.message.localizedCaseInsensitiveContains("reattach") }
                return false
            })
            await fixture.app.autoContinue.reconcile([source.threadID])
            XCTAssertTrue(destination.turns.isEmpty)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        }
    }

    @MainActor
    private func savePendingHandoff(
        _ fixture: MultiAccountFixture, sameThread: Bool, attachments: Bool = false, legacy: Bool = false
    ) async throws -> (ThreadRuntime, ContinuationHandoffIntent) {
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        app.updateThread(runtime.threadID) { $0.providerSessionID = "fixture-source" }
        runtime.rehearseTurn("Review the migration")
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
        let stopped = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(stopped)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        var checkpoint = ContinuationCheckpoint(
            id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id), provider: owner.provider,
            accountID: owner.accountID, providerSessionID: owner.providerSessionID, waitDeadline: nil, expiresAt: nil
        )
        let draft = legacy ? "Objective: Review the migration\nFollow-up request: Inspect the 1 attached file and continue."
                           : "Objective: Review the migration"
        var intent = try XCTUnwrap(ContinuationHandoffIntent(
            sourceThreadID: runtime.threadID, sourceCheckpointID: checkpoint.id,
            destinationThreadID: sameThread ? runtime.threadID : UUID(),
            destinationAccountID: fixture.accounts[1].id, destinationProvider: owner.provider,
            draftText: draft, autoStart: true, visitedAccountIDs: [fixture.accounts[0].id]
        ))
        if attachments {
            let data = try JSONEncoder().encode(intent)
            var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            stored["requiresAttachmentReview"] = legacy ? nil : true
            intent = try JSONDecoder().decode(ContinuationHandoffIntent.self, from: JSONSerialization.data(withJSONObject: stored))
        }
        XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
        let saved = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)
        app.settings.autoSwitchAccountOnLimit = true
        return (runtime, intent)
    }

    @MainActor
    func testContinuePickerSkipsVisitedActiveAccountAndHonorsHopCap() async throws {
        for capped in [false, true] {
            let fixture = try MultiAccountFixture(accountSpecs: [("31", 2), ("82", 100), ("95", 20)])
            defer { fixture.cleanUp() }
            let app = fixture.app
            let visited = [fixture.accounts[0].id] + (capped ? (1..<AutoSwitchPolicy.maxHopCount).map { _ in UUID() } : [])
            try fixture.setUsagePercent(accountIndex: 1, percent: 10)
            let runtime = try await recoverSameThreadSwitch(fixture, visited: visited)
            app.selectedThreadID = runtime.threadID
            app.providers.accounts.select(fixture.accounts[0].id)
            for index in [0, 2] {
                let account = fixture.accounts[index]
                let auth = try XCTUnwrap(app.providers.beginAccountRead(account, kind: .auth))
                app.providers.recordAccountAuth(.signedIn("user-\(index)@example.test"), from: auth)
                let read = try XCTUnwrap(app.providers.beginAccountRead(account, kind: .usage))
                let window = PlanLimits.Window(id: "5h", title: "Session", percent: index == 0 ? 2 : 20, resetsAt: nil)
                app.providers.recordAccountUsage(PlanLimits(planName: nil, windows: [window]), from: read)
            }
            let target = LimitContinueTargetResolver.preferredTarget(
                for: .codex, excluding: fixture.accounts[1].id, in: app
            )
            XCTAssertEqual(target?.id, capped ? nil : fixture.accounts[2].id)
            app.providers.accounts.select(fixture.accounts[1].id)
            let fallback = LimitContinueTargetResolver.preferredTarget(
                for: .codex, excluding: fixture.accounts[1].id, in: app
            )
            XCTAssertEqual(fallback?.id, capped ? nil : fixture.accounts[2].id)
        }
    }

    @MainActor
    func testReconcilePendingSameThreadSwitchStartsReplacementOnce() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
        defer { fixture.cleanUp() }
        _ = try await recoverSameThreadSwitch(fixture, visited: [fixture.accounts[0].id])
    }

    @MainActor
    func testOnlyANewComposerSendCanReuseRecoveredAccountAfterHopCap() async throws {
        for queued in [true, false] {
            let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
            defer { fixture.cleanUp() }

            let visited = (1..<AutoSwitchPolicy.maxHopCount).map { _ in UUID() } + [fixture.accounts[0].id]
            let runtime = try await recoverSameThreadSwitch(fixture, visited: visited)
            try fixture.setUsagePercent(accountIndex: 0, percent: 2)
            try fixture.setUsagePercent(accountIndex: 1, percent: 100)
            let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[1].home))
            try Data("reject\n".utf8).write(to: home.appending(path: ".fixture-scenario"))
            if queued {
                runtime.enqueueFollowUp(text: "Queued follow-up", attachments: [])
            } else {
                runtime.draft.text = "Start an independent task"
                runtime.send()
            }
            let settled = await fixture.eventually {
                !runtime.isRunning && runtime.turns.count >= 3 && (
                    runtime.continuationCheckpoint?.state == .waiting || runtime.turns.last?.status == .completed
                )
            }
            XCTAssertTrue(settled)
            XCTAssertEqual(runtime.turns.count, queued ? 3 : 4)
            XCTAssertEqual(runtime.turns.last?.status, queued ? .failed : .completed)
            XCTAssertEqual(fixture.app.thread(runtime.threadID)?.providerAccountID, fixture.accounts[queued ? 1 : 0].id)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), queued ? 0 : 1)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 2)
            let persisted = await Storage.readDocument(runtime.threadID)
            XCTAssertEqual(persisted?.document.handoffVisitedAccountIDs, queued ? visited : [fixture.accounts[1].id])
        }
    }

    @MainActor
    func testFreshComposerSendPreservesBothRepliesWhenProviderReusesAnItemID() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 12)])
        defer { fixture.cleanUp() }
        let runtime = try await recoverSameThreadSwitch(fixture, visited: [fixture.accounts[0].id])
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[1].home))
        try Data("reuse-item\n".utf8).write(to: home.appending(path: ".fixture-scenario"))
        runtime.draft.text = "Write another reply"
        runtime.send()
        let completed = await fixture.eventually {
            !runtime.isRunning && runtime.turns.count == 3 && runtime.turns.last?.status == .completed
        }
        XCTAssertTrue(completed)
        let persisted = await Storage.readDocument(runtime.threadID)
        let document = try XCTUnwrap(persisted?.document)
        let replies = document.items.filter {
            if case .assistant(let message) = $0.content { return message.text == "Reply from account 82" }
            return false
        }
        XCTAssertEqual(replies.compactMap(\.turnID), Array(runtime.turns.suffix(2).map(\.id)))
        XCTAssertEqual(Set(replies.map(\.id)).count, 2)
        XCTAssertEqual(document.handoffVisitedAccountIDs, [fixture.accounts[1].id])
    }

    @MainActor
    private func recoverSameThreadSwitch(_ fixture: MultiAccountFixture, visited: [UUID]) async throws -> ThreadRuntime {
        fixture.app.settings.autoSwitchAccountOnLimit = false
        fixture.app.settings.autoContinueAfterLimit = false
        let origin = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await origin.codexSessionForVoice()
        fixture.persistSession(session, runtime: origin)
        origin.rehearseTurn("Recover this turn")
        origin.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
        let stopped = await fixture.eventually { !origin.isRunning }
        XCTAssertTrue(stopped)
        let owner = try XCTUnwrap(origin.continuationOwner)
        let sourceTurn = try XCTUnwrap(origin.turns.last?.id)
        var checkpoint = ContinuationCheckpoint(
            id: UUID(), sourceTurnID: sourceTurn, provider: .codex, accountID: owner.accountID,
            providerSessionID: owner.providerSessionID, waitDeadline: nil, expiresAt: nil, principal: owner.principal
        )
        let intent = try XCTUnwrap(ContinuationHandoffIntent(
            sourceThreadID: origin.threadID, sourceCheckpointID: checkpoint.id, destinationThreadID: origin.threadID,
            destinationAccountID: fixture.accounts[1].id, destinationProvider: .codex, draftText: "Recover this turn",
            autoStart: true, visitedAccountIDs: visited
        ))
        XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
        let saved = await origin.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)
        fixture.app.settings.autoSwitchAccountOnLimit = true
        let threadIDs = fixture.app.threads.map(\.id)
        await fixture.app.autoContinue.reconcile([origin.threadID])
        let completed = await fixture.eventually { !origin.isRunning && origin.turns.last?.status == .completed }
        XCTAssertTrue(completed)
        await fixture.app.autoContinue.reconcile([origin.threadID])
        XCTAssertEqual(origin.turns.count, 2)
        XCTAssertEqual(origin.turns.first?.id, sourceTurn)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertEqual(fixture.app.threads.map(\.id), threadIDs)
        XCTAssertEqual(origin.handoffVisitedAccountIDs, visited)
        return origin
    }

    func testSelectFallbackRejectsStaleUsageProbeFailuresAndDuplicateIdentities() {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let source = ProviderAccount(id: UUID(), provider: .codex, home: nil, name: "Source", email: "alice@example.com", addedAt: now)
        let staleAccount = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/s1", name: "Stale", email: "stale@example.com", addedAt: now)
        let probeFailed = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/s2", name: "Failed", email: "failed@example.com", addedAt: now)
        let dupEmail = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/s3", name: "DupEmail", email: "  ALICE@example.com ", addedAt: now)
        let dupPrincipal = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/s4", name: "DupPrincipal", email: "other-alias@example.com", addedAt: now)
        let sharedPrincipal = ProviderAccountPrincipal(provider: .codex, subject: "sub-123")
        let healthy = ProviderAccount(id: UUID(), provider: .codex, home: "/tmp/s5", name: "Healthy", email: "bob@example.com", addedAt: now)
        let healthyPrincipal = ProviderAccountPrincipal(provider: .codex, subject: "sub-456")

        let staleDate = now.addingTimeInterval(-(AutoSwitchPolicy.maxUsageAge + 30))
        let candidates: [AutoSwitchCandidate] = [
            .init(account: staleAccount, auth: .signedIn(staleAccount.email), peakPercent: 5, usageObservedAt: staleDate, exhausted: false),
            .init(account: probeFailed, auth: .signedIn(probeFailed.email), peakPercent: 5, usageObservedAt: now, exhausted: false, lastUsageReadFailed: true),
            .init(account: dupEmail, auth: .signedIn(dupEmail.email), peakPercent: 5, usageObservedAt: now, exhausted: false),
            .init(account: dupPrincipal, auth: .signedIn(dupPrincipal.email), peakPercent: 5, usageObservedAt: now, exhausted: false, principal: sharedPrincipal),
            .init(account: healthy, auth: .signedIn(healthy.email), peakPercent: 40, usageObservedAt: now, exhausted: false, principal: healthyPrincipal),
        ]

        let selected = AutoSwitchPolicy.selectFallback(
            for: .codex,
            sourceAccountID: source.id,
            visitedAccountIDs: [source.id],
            candidates: candidates,
            exposesLimits: true,
            now: now,
            sourcePrincipal: sharedPrincipal,
            sourceEmail: source.email
        )
        XCTAssertEqual(selected?.id, healthy.id)
    }

    func testDraftBuilderStripsRedactedKeysAndCoversAWSSecretsAndConnectionURLs() {
        let envSecret = "AWS_SECRET_KEY=super-secret-value-123 PASSWORD=hunter2!"
        let envObjective = AutoSwitchDraftBuilder.objective(fromSourcePrompt: envSecret, threadTitle: "   ")
        XCTAssertFalse(envObjective.contains("AWS_SECRET_KEY"))
        XCTAssertFalse(envObjective.contains("PASSWORD"))
        XCTAssertFalse(envObjective.contains("hunter2"))

        let awsPrompt = "Inspect AKIA1234567890ABCDEF and postgres://admin:s3cr3t@db.internal:5432/app right now"
        let sanitizedAWS = ContinuationHandoffIntent.sanitized(awsPrompt)
        XCTAssertFalse(sanitizedAWS.contains("AKIA1234567890ABCDEF"))
        XCTAssertFalse(sanitizedAWS.contains("postgres://admin:s3cr3t@db.internal:5432/app"))
    }

    func testTimelineDocumentDeduplicatesAndBoundsVisitedAccountIDs() throws {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let payload: [String: Any] = [
            "threadID": UUID().uuidString,
            "handoffVisitedAccountIDs": [a.uuidString, a.uuidString, b.uuidString, a.uuidString, c.uuidString],
        ]
        let doc = try JSONDecoder().decode(ThreadDocument.self, from: JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(doc.handoffVisitedAccountIDs, [a, b, c])
    }

    @MainActor
    func testQueuedFollowUpsDoNotRunOnExhaustedAccountDuringAutoSwitch() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 15)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Initial migration step")
        runtime.enqueueFollowUp(text: "Then verify schema checksums", attachments: [])

        session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))

        let handedOff = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
                let destRuntime = fixture.app.runtime(for: dest)
                return destRuntime.turns.count == 2 && !destRuntime.isRunning
            }
            return false
        }
        XCTAssertTrue(handedOff)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertTrue(runtime.followUps.isEmpty)
        if case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
            let destRuntime = fixture.app.runtime(for: destID)
            let userTexts = destRuntime.entries.compactMap { entry -> String? in
                if case .user(let msg) = entry.item.content { return msg.text }
                return nil
            }
            XCTAssertTrue(userTexts.joined(separator: "\n").contains("Then verify schema checksums"))
        }
    }

    @MainActor
    func testNavigationDuringAutomaticSwitchKeepsFocusAndRoutesReplyToOrigin() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 15)])
        defer { fixture.cleanUp() }
        fixture.app.settings.autoSwitchAccountOnLimit = true
        let other = try await fixture.makeRuntime(account: fixture.accounts[0])
        let origin = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await origin.codexSessionForVoice()
        fixture.persistSession(session, runtime: origin)
        let originalIDs = fixture.app.threads.map(\.id)
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[1].home))
        let hold = home.appending(path: ".hold-usage-read")
        try Data().write(to: hold)
        defer { try? FileManager.default.removeItem(at: hold) }

        origin.rehearseTurn("Continue the background task")
        session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        origin.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached"))
        let switching = await fixture.eventually {
            FileManager.default.fileExists(atPath: home.appending(path: ".usage-read-started").path)
        }
        XCTAssertTrue(switching)
        XCTAssertTrue(fixture.app.autoContinue.isHandoffInFlight(for: origin.threadID))
        fixture.app.selectedThreadID = other.threadID
        try FileManager.default.removeItem(at: hold)

        let completed = await fixture.eventually { origin.turns.last?.status == .completed && !origin.isRunning }
        XCTAssertTrue(completed)
        XCTAssertEqual(fixture.app.selectedThreadID, other.threadID)
        XCTAssertEqual(fixture.app.providers.accounts.activeAccount(for: .codex)?.id, fixture.accounts[0].id)
        XCTAssertEqual(fixture.app.thread(origin.threadID)?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(fixture.app.threads.map(\.id), originalIDs)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertEqual(origin.entries.filter {
            if case .assistant(let message) = $0.item.content { return message.text == "Reply from account 82" }
            return false
        }.count, 1)
        XCTAssertTrue(other.entries.isEmpty)
    }

    @MainActor
    func testBackgroundLimitPreservesActiveSelectionAndSkipsHydraLeadWithRunningHeads() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 15)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let background = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await background.codexSessionForVoice()
        fixture.persistSession(session, runtime: background)

        let activeThread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        XCTAssertEqual(fixture.app.selectedThreadID, activeThread.id)

        background.rehearseTurn("Background work item")
        session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        background.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))

        let handedOff = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[background.threadID] {
                return fixture.app.runtime(for: dest).turns.count == 2 && !fixture.app.runtime(for: dest).isRunning
            }
            return false
        }
        XCTAssertTrue(handedOff)
        XCTAssertEqual(fixture.app.selectedThreadID, activeThread.id)

        // A Hydra lead with an active running head must NOT auto-switch away from its team.
        let lead = try await fixture.makeRuntime(account: fixture.accounts[0])
        let leadSession = try await lead.codexSessionForVoice()
        fixture.persistSession(leadSession, runtime: lead)
        let runningHead = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(runningHead.id) {
            $0.parentThreadID = lead.threadID
            $0.hydra = HydraHeadInfo(index: 0, task: "Running head", kind: .ensembyte, origin: .delegated)
        }
        lead.rehearseTurn("Coordinate heads")
        fixture.app.autoContinue.noteLimit(lead.threadID, resetsAt: Date.now.addingTimeInterval(300))
        XCTAssertFalse(fixture.app.autoContinue.turnFinished(lead.threadID, status: .failed, continues: false))
    }

    @MainActor
    func testReconcileSkipsAutoStartWhenDestinationAccountIsDepletedAndNoteLimitAloneDoesNotCooldown() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 15)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        // Simulate a non-limit completion after a transient/spurious noteLimit: must NOT poison account 0.
        try fixture.setUsagePercent(accountIndex: 0, percent: 10)
        runtime.rehearseTurn("Completed cleanly")
        session.onEvent?(.usageLimit(resetsAt: Date.now.addingTimeInterval(600)))
        runtime.rehearse(.turnCompleted(status: .completed, error: nil, identity: nil))
        let idle1 = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(idle1)
        XCTAssertFalse(fixture.app.autoContinue.isAccountLimited(fixture.accounts[0].id))

        // Persist an autoStart checkpoint, then deplete destination account 1 before reconcile runs.
        runtime.rehearseTurn("Interrupted auto-start check")
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit", identity: nil))
        let idle2 = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(idle2)

        let sourceTurn = try XCTUnwrap(runtime.turns.last?.id)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        var checkpoint = ContinuationCheckpoint(
            id: UUID(), sourceTurnID: sourceTurn, provider: .codex, accountID: owner.accountID,
            providerSessionID: owner.providerSessionID, waitDeadline: nil, expiresAt: nil, principal: owner.principal
        )
        let destID = UUID()
        let intent = try XCTUnwrap(ContinuationHandoffIntent(
            sourceThreadID: runtime.threadID,
            sourceCheckpointID: checkpoint.id,
            destinationThreadID: destID,
            destinationAccountID: fixture.accounts[1].id,
            destinationProvider: .codex,
            draftText: "Objective: Interrupted auto-start check",
            autoStart: true,
            visitedAccountIDs: [fixture.accounts[0].id]
        ))
        XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
        let wroteCheckpoint = await runtime.writeContinuation(checkpoint, replacing: runtime.continuationCheckpoint)
        XCTAssertTrue(wroteCheckpoint)

        try fixture.setUsagePercent(accountIndex: 1, percent: 99)
        await fixture.app.autoContinue.reconcile([runtime.threadID])
        let destRuntime = fixture.app.runtime(for: destID)
        await destRuntime.ensureLoaded()
        XCTAssertTrue(destRuntime.turns.isEmpty)
        XCTAssertTrue(destRuntime.hasHandoffDraft)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    // MARK: - Step 4 Hardening TDD Tests

    @MainActor
    func testConcurrentManualHandoffsForSameThreadSerializeAndAvoidDuplicates() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0), ("95", 0)])
        defer { fixture.cleanUp() }

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Serialize duplicate click protection")
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "You've hit your usage limit", identity: nil))
        let idle = await fixture.eventually { !runtime.isRunning && runtime.lastTurnHitLimit }
        XCTAssertTrue(idle)

        let threadID = runtime.threadID
        let target1 = fixture.accounts[1].id
        let target2 = fixture.accounts[2].id
        async let firstCall = fixture.app.autoContinue.continueStoppedThread(threadID, on: target1, userPrompt: "continue 1")
        async let secondCall = fixture.app.autoContinue.continueStoppedThread(threadID, on: target2, userPrompt: "continue 2")
        let results = await [firstCall, secondCall]

        let created = results.compactMap { $0 }
        XCTAssertEqual(created.count, 1, "Only one concurrent continueStoppedThread call may succeed, got \(results)")
        let firstDest = try XCTUnwrap(created.first)
        let done = await fixture.eventually {
            let dest = fixture.app.runtime(for: firstDest)
            return dest.turns.count == 1 && !dest.isRunning && dest.turns.last?.status == .completed
        }
        XCTAssertTrue(done)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1) + fixture.sentTurns(accountIndex: 2), 1)
        XCTAssertFalse(fixture.app.autoContinue.isHandoffInFlight(for: threadID))
    }

    @MainActor
    func testHydraUnmergedHeadsCarryOverThroughHandoffWithoutSiblingBlocking() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        let srcFile = fixture.projectURL.appending(path: "shared-landing.txt")
        try Data("initial\n".utf8).write(to: srcFile)
        try await Git(fixture.projectURL.path).run(["init"])
        try await Git(fixture.projectURL.path).run(["config", "user.email", "test@example.test"])
        try await Git(fixture.projectURL.path).run(["config", "user.name", "Test"])
        try await Git(fixture.projectURL.path).run(["add", "shared-landing.txt"])
        try await Git(fixture.projectURL.path).run(["commit", "-m", "init"])

        let lead = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.app.updateThread(lead.threadID) {
            $0.hydraEnabled = true
            $0.worktreePath = fixture.projectURL.path
        }
        let session = try await lead.codexSessionForVoice()
        fixture.persistSession(session, runtime: lead)

        // Head finished cleanly with unmerged edit on shared-landing.txt.
        try Data("from head\n".utf8).write(to: srcFile)
        let head = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(head.id) {
            $0.parentThreadID = lead.threadID
            $0.lastStatus = .completed
            var info = HydraHeadInfo(index: 0, task: "Update landing", kind: .ensembyte, origin: .delegated)
            info.status = .completed
            var landing = HydraLanding()
            landing.files = [HydraLanding.File(path: "shared-landing.txt", additions: 1, deletions: 1)]
            info.landing = landing
            $0.hydra = info
        }

        lead.rehearseTurn("Finish integration")
        lead.rehearse(.notice(Notice(level: .error, message: "Your workspace is out of credits.")))
        lead.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))
        let idle = await fixture.eventually { !lead.isRunning && lead.lastTurnHitLimit }
        XCTAssertTrue(idle)

        let rawDestID = await fixture.app.autoContinue.continueStoppedThread(lead.threadID, on: fixture.accounts[1].id)
        let destID = try XCTUnwrap(rawDestID)
        let destRuntime = fixture.app.runtime(for: destID)
        let destDone = await fixture.eventually {
            destRuntime.turns.count == 1 && !destRuntime.isRunning && destRuntime.turns.last?.status == .completed
        }
        XCTAssertTrue(destDone)

        let destThread = try XCTUnwrap(fixture.app.thread(destID))
        XCTAssertEqual(destThread.handoffSourceThreadID, lead.threadID)
        XCTAssertGreaterThan(fixture.app.hydraUnmergedFileCount(of: destID), 0)

        let ancestors = fixture.app.handoffAncestors(of: destID)
        XCTAssertTrue(ancestors.contains(lead.threadID))
        let work = await fixture.app.hydraWorkForTesting(of: destID)
        XCTAssertTrue(work.paths.contains("shared-landing.txt"))
        XCTAssertFalse(work.unverified.contains("shared-landing.txt"))
    }

    @MainActor
    func testManualSwitchOnSendPreservesAttachmentsIncludingAttachmentOnlyDraft() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        let samplePath = fixture.projectURL.appending(path: "spec.txt")
        try Data("important context\n".utf8).write(to: samplePath)
        let attachment = Attachment(name: "spec.txt", path: samplePath.path, mimeType: "text/plain")

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Check attached file")
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))
        let stopped = await fixture.eventually { !runtime.isRunning && runtime.lastTurnHitLimit }
        XCTAssertTrue(stopped)

        fixture.app.providers.useAccount(
            fixture.accounts[1],
            scopedProjectID: fixture.project.id,
            scopedThreadID: runtime.threadID
        )
        runtime.draft.text = ""
        runtime.draft.attachments = [attachment]
        runtime.send()

        let handedOff = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
                let r = fixture.app.runtime(for: dest)
                return r.turns.count == 1 && !r.isRunning && r.turns.last?.status == .completed
            }
            return false
        }
        XCTAssertTrue(handedOff)
        guard case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[runtime.threadID] else {
            return XCTFail("Expected attachment-only manual switch to hand off")
        }
        let destRuntime = fixture.app.runtime(for: destID)
        let sentAttachments = destRuntime.entries.compactMap { entry -> [Attachment]? in
            if case .user(let msg) = entry.item.content { return msg.attachments }
            return nil
        }.flatMap { $0 }
        XCTAssertEqual(sentAttachments, [attachment])
        let intent = try XCTUnwrap(runtime.continuationCheckpoint?.approvedHandoff)
        let encoded = try JSONEncoder().encode(intent)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(stored["requiresAttachmentReview"] as? Bool, true)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(attachment.path))
    }

    @MainActor
    func testManualSwitchAndHeadroomRejectSameEmailStaleUsageAndFailClosedProbe() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0), ("95", 0)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = false
        fixture.app.settings.autoContinueAfterLimit = false

        // Accounts 0 and 1 share the same email; Account 2 has stale/missing usage in headroom check.
        fixture.app.providers.accounts.noteIdentity(fixture.accounts[0].id, email: "Soumya@Example.com", plan: "team")
        fixture.app.providers.accounts.noteIdentity(fixture.accounts[1].id, email: "  soumya@example.com ", plan: "team")
        fixture.app.providers.accounts.noteIdentity(fixture.accounts[2].id, email: "second@example.com", plan: "team")

        let read0 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[0], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 100, resetsAt: nil),
        ], limitReached: true), from: read0)
        let read1 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[1], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 0, resetsAt: nil),
        ], limitReached: false), from: read1)
        // Account 2 is signedIn with NO usageObservedAt yet -> healthyAlternateAccount MUST NOT synthesize 85%!
        let auth2 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[2], kind: .auth))
        fixture.app.providers.recordAccountAuth(.signedIn("second@example.com"), from: auth2)
        let auth1 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[1], kind: .auth))
        fixture.app.providers.recordAccountAuth(.signedIn("soumya@example.com"), from: auth1)

        XCTAssertNil(
            fixture.app.providers.healthyAlternateAccount(for: .codex, excluding: fixture.accounts[0].id),
            "Same-email alternate and unmeasured usage account must both be excluded"
        )

        // Now give account 2 fresh low usage, verify same-email account 1 is still filtered in UI resolver.
        let read2 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[2], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 5, resetsAt: nil),
        ], limitReached: false), from: read2)
        let targets = LimitContinueTargetResolver.eligibleTargets(
            for: .codex, excluding: fixture.accounts[0].id, in: fixture.app
        )
        XCTAssertEqual(targets.map(\.id), [fixture.accounts[2].id])

        // Probe failure on account 2 (failing account/read) must fail closed when source had a Codex principal.
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        fixture.app.updateThread(runtime.threadID) {
            $0.providerAccountPrincipal = ProviderAccountPrincipal(provider: .codex, subject: "fixture-principal-31")
        }
        runtime.rehearseTurn("Fail-closed probe test")
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))
        let idle = await fixture.eventually { !runtime.isRunning && runtime.lastTurnHitLimit }
        XCTAssertTrue(idle)

        let home2 = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[2].home))
        try Data("1\n".utf8).write(to: home2.appending(path: ".fixture-fail-principal"))
        let beforeActiveID = fixture.app.providers.accounts.activeAccount(for: .codex)?.id
        let aborted = await fixture.app.autoContinue.continueStoppedThread(runtime.threadID, on: fixture.accounts[2].id)
        XCTAssertNil(aborted)
        XCTAssertEqual(fixture.app.providers.accounts.activeAccount(for: .codex)?.id, beforeActiveID)
    }

    @MainActor
    func testManualSwitchScopesToProjectAndUsesMonotonicGeneration() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        let projectBWorkspace = try TemporaryTestWorkspace()
        defer { projectBWorkspace.cleanUp() }
        let projectB = fixture.app.addProject(at: projectBWorkspace.directory)
        defer { fixture.app.removeProject(projectB) }

        let runtimeA = try await fixture.makeRuntime(account: fixture.accounts[0])
        let sessionA = try await runtimeA.codexSessionForVoice()
        fixture.persistSession(sessionA, runtime: runtimeA)
        runtimeA.rehearseTurn("Project A task")
        sessionA.onEvent?(.usageLimit(resetsAt: nil))
        runtimeA.rehearse(.turnCompleted(status: .failed, error: "You've hit your usage limit", identity: nil))
        let stoppedA = await fixture.eventually { !runtimeA.isRunning && runtimeA.lastTurnHitLimit }
        XCTAssertTrue(stoppedA)

        // Switching account scoped to Project B must NOT hijack Project A's runtimeA!
        let threadB = try XCTUnwrap(fixture.app.newThread(in: projectB, workspace: .local))
        fixture.app.selectedThreadID = threadB.id
        fixture.app.providers.useAccount(
            fixture.accounts[1],
            scopedProjectID: projectB.id,
            scopedThreadID: threadB.id
        )
        XCTAssertNil(runtimeA.manualSwitchTargetAfterLimit())

        // Reselect Project A's thread and switch scoped to Project A -> works via monotonic generation even if wall clock skews backward.
        fixture.app.selectedThreadID = runtimeA.threadID
        fixture.app.providers.useAccount(
            fixture.accounts[1],
            scopedProjectID: fixture.project.id,
            scopedThreadID: runtimeA.threadID
        )
        XCTAssertEqual(runtimeA.manualSwitchTargetAfterLimit(), fixture.accounts[1].id)
    }

    func testIsolatedAccountEnvironmentStripsShellAuthOverridesWhileDefaultPreservesThem() {
        let baseEnv: [String: String] = [
            "PATH": "/usr/bin",
            "ANTHROPIC_AUTH_TOKEN": "shared-gateway-token",
            "ANTHROPIC_API_KEY": "shared-anthropic-key",
            "ANTHROPIC_BASE_URL": "https://proxy.example.test",
            "CLAUDE_CODE_OAUTH_TOKEN": "shared-oauth",
            "OPENAI_API_KEY": "shared-openai-key",
            "CODEX_API_KEY": "shared-codex-key",
            "OPENAI_BASE_URL": "https://openai-proxy.example.test",
        ]

        let defaultClaude = ProviderAccount(provider: .claude, home: nil)
        var defaultClaudeEnv = baseEnv
        ProviderAccountStore.apply(defaultClaude, to: &defaultClaudeEnv)
        XCTAssertEqual(defaultClaudeEnv["ANTHROPIC_AUTH_TOKEN"], "shared-gateway-token")
        XCTAssertEqual(defaultClaudeEnv["ANTHROPIC_BASE_URL"], "https://proxy.example.test")

        let secondaryClaude = ProviderAccount(provider: .claude, home: "/tmp/claude-second")
        var secondaryClaudeEnv = baseEnv
        ProviderAccountStore.apply(secondaryClaude, to: &secondaryClaudeEnv)
        XCTAssertEqual(secondaryClaudeEnv["CLAUDE_CONFIG_DIR"], "/tmp/claude-second")
        for key in ProviderAccountStore.isolatedAuthEnvironmentKeys(for: .claude) {
            XCTAssertNil(secondaryClaudeEnv[key], "Expected \(key) stripped for non-default Claude account")
        }
        XCTAssertEqual(secondaryClaudeEnv["OPENAI_API_KEY"], "shared-openai-key")

        let secondaryCodex = ProviderAccount(provider: .codex, home: "/tmp/codex-second")
        var secondaryCodexEnv = baseEnv
        ProviderAccountStore.apply(secondaryCodex, to: &secondaryCodexEnv)
        XCTAssertEqual(secondaryCodexEnv["CODEX_HOME"], "/tmp/codex-second")
        for key in ProviderAccountStore.isolatedAuthEnvironmentKeys(for: .codex) {
            XCTAssertNil(secondaryCodexEnv[key], "Expected \(key) stripped for non-default Codex account")
        }
    }

    @MainActor
    func testWarningLimitNoticeRecognizedAndDeduplicatedInLastTurnOnly() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        for index in 0..<40 {
            runtime.rehearseTurn("Completed prior turn \(index)")
            runtime.rehearse(.turnCompleted(status: .completed, error: nil, identity: nil))
            let ok = await fixture.eventually { !runtime.isRunning }
            XCTAssertTrue(ok)
        }

        runtime.rehearseTurn("Turn ending on warning rate limit")
        runtime.rehearse(.notice(Notice(level: .warning, message: "Claude hit a usage limit. It resets at 5:00 PM.")))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Request failed", identity: nil))
        let idle = await fixture.eventually { !runtime.isRunning && runtime.turns.last?.status == .failed }
        XCTAssertTrue(idle)
        XCTAssertTrue(runtime.lastTurnHitLimit)

        let warningNoticeID = try XCTUnwrap(runtime.entries.last(where: {
            if case .notice(let n) = $0.item.content {
                return n.level == .warning && n.message.contains("Claude hit a usage limit")
            }
            return false
        })?.id)
        XCTAssertTrue(runtime.isLatestLimitNoticeEntry(warningNoticeID))

        // If both a warning limit notice and a trailing error limit notice arrive in the same failed turn,
        // only the latest carries the CTA.
        runtime.rehearseTurn("Second turn with warning and error limit notices")
        runtime.rehearse(.notice(Notice(level: .warning, message: "Claude hit a usage limit. It resets at 5:00 PM.")))
        let secondWarningID = try XCTUnwrap(runtime.entries.last?.id)
        runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))
        let idle2 = await fixture.eventually { !runtime.isRunning && runtime.turns.last?.status == .failed }
        XCTAssertTrue(idle2)
        let errorNoticeID = try XCTUnwrap(runtime.entries.last(where: {
            if case .notice(let n) = $0.item.content {
                return n.level == .error && n.message == "Usage limit reached"
            }
            return false
        })?.id)
        XCTAssertFalse(runtime.isLatestLimitNoticeEntry(secondWarningID))
        XCTAssertTrue(runtime.isLatestLimitNoticeEntry(errorNoticeID))
    }

    @MainActor
    func testPickerFiltersCooldownFailedReadAndExhaustedAccounts() throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 10), ("95", 98)])
        defer { fixture.cleanUp() }

        for (index, account) in fixture.accounts.enumerated() {
            let auth = try XCTUnwrap(fixture.app.providers.beginAccountRead(account, kind: .auth))
            fixture.app.providers.recordAccountAuth(.signedIn("user\(index)@example.com"), from: auth)
        }
        let read0 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[0], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 100, resetsAt: nil),
        ], limitReached: true), from: read0)
        // Account 1 looks low in registry cache, yet failed latest usage read -> excluded.
        let read1Healthy = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[1], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 10, resetsAt: nil),
        ], limitReached: false), from: read1Healthy)
        let read1Fail = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[1], kind: .usage))
        fixture.app.providers.recordAccountUsage(nil, from: read1Fail)

        // Account 2 is >= 95% (exhausted).
        let read2 = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[2], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 98, resetsAt: nil),
        ], limitReached: false), from: read2)

        XCTAssertNil(fixture.app.providers.accountWithHeadroom(for: .codex, coolingDown: { _ in false }))
        XCTAssertTrue(LimitContinueTargetResolver.eligibleTargets(
            for: .codex, excluding: fixture.accounts[0].id, in: fixture.app
        ).isEmpty)
        XCTAssertNil(LimitContinueTargetResolver.preferredTarget(
            for: .codex, excluding: fixture.accounts[0].id, in: fixture.app
        ))

        // Recover account 1 on disk, then mark it cooled down in AutoContinue -> headroom lookup still rejects it.
        let read1Recover = try XCTUnwrap(fixture.app.providers.beginAccountRead(fixture.accounts[1], kind: .usage))
        fixture.app.providers.recordAccountUsage(PlanLimits(planName: "team", windows: [
            .init(id: "5h", title: "5-hour limit", percent: 5, resetsAt: nil),
        ], limitReached: false), from: read1Recover)
        let limitedID = fixture.accounts[1].id
        XCTAssertNil(fixture.app.providers.accountWithHeadroom(for: .codex, coolingDown: { $0 == limitedID }))
    }

    // MARK: - Step 5: High-Concurrency User Load Simulation

    func testHighConcurrencyPolicyCooldownAndSanitizationLoadSimulation() async throws {
        let userCount = 2_500
        let now = Date(timeIntervalSinceReferenceDate: 20_000)
        let sourceID = UUID()
        let fallbackAccounts = (0..<8).map { index in
            ProviderAccount(
                id: UUID(),
                provider: .codex,
                home: "/tmp/load-\(index)",
                name: "Account-\(index)",
                email: "user\(index)@example.com",
                addedAt: now
            )
        }
        let principals = (0..<8).compactMap { ProviderAccountPrincipal(provider: .codex, subject: "sub-\($0)") }

        let start = ContinuousClock.now
        let completedCount = try await withThrowingTaskGroup(of: Bool.self) { group in
            for idx in 0..<userCount {
                group.addTask {
                    var tracker = AccountCooldownTracker()
                    let targetAccount = fallbackAccounts[idx % fallbackAccounts.count]
                    tracker.markLimited(sourceID, resetsAt: now.addingTimeInterval(Double(60 + (idx % 600))), now: now)
                    if idx % 5 == 0 {
                        tracker.clearIfRecovered(targetAccount.id, peakPercent: 12, usageObservedAt: now.addingTimeInterval(5))
                    }

                    let candidates: [AutoSwitchCandidate] = fallbackAccounts.enumerated().map { offset, account in
                        AutoSwitchCandidate(
                            account: account,
                            auth: .signedIn(account.email),
                            peakPercent: Double((offset * 11 + idx) % 90),
                            usageObservedAt: now,
                            exhausted: account.id == sourceID,
                            principal: principals[offset],
                            reservedCount: (idx + offset) % 3
                        )
                    }
                    guard let chosen = AutoSwitchPolicy.selectFallback(
                        for: .codex,
                        sourceAccountID: sourceID,
                        visitedAccountIDs: [sourceID],
                        candidates: candidates,
                        exposesLimits: true,
                        now: now
                    ) else {
                        return false
                    }

                    let objective = AutoSwitchDraftBuilder.objective(
                        fromSourcePrompt: "Run shard \(idx) migration sk-ant-api03-secretvalue123456 AKIA1234567890ABCDEF",
                        earlierPrompt: "Deploy service cleanly",
                        assistantSummary: "Completed shard preparation \(idx)",
                        threadTitle: "Load Shard \(idx)"
                    )
                    guard !objective.contains("sk-ant"), !objective.contains("AKIA1234567890ABCDEF") else {
                        return false
                    }
                    let intent = ContinuationHandoffIntent(
                        sourceThreadID: UUID(),
                        sourceCheckpointID: UUID(),
                        destinationThreadID: UUID(),
                        destinationAccountID: chosen.id,
                        destinationProvider: .codex,
                        draftText: objective,
                        autoStart: true,
                        visitedAccountIDs: [sourceID],
                        destinationPrincipal: principals[fallbackAccounts.firstIndex(of: chosen) ?? 0]
                    )
                    guard let intent else { return false }
                    let encoded = try JSONEncoder().encode(intent.makeDestinationDocument())
                    let decoded = try JSONDecoder().decode(ThreadDocument.self, from: encoded)
                    return decoded.handoffDraft == intent && decoded.handoffVisitedAccountIDs == [sourceID]
                }
            }

            var successes = 0
            for try await ok in group {
                if ok { successes += 1 }
            }
            return successes
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(completedCount, userCount)
        XCTAssertLessThan(elapsed, .seconds(10))
    }

    @MainActor
    func testConcurrentBurstFailoverSpreadsLoadAcrossHealthyAccountsAndLinearizesRefresh() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 10), ("95", 20), ("99", 30)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let burstCount = 12
        var sourceRuntimes: [ThreadRuntime] = []
        sourceRuntimes.reserveCapacity(burstCount)
        for index in 0..<burstCount {
            let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
            let session = try await runtime.codexSessionForVoice()
            fixture.persistSession(session, runtime: runtime)
            runtime.rehearseTurn("Concurrent burst job #\(index)")
            sourceRuntimes.append(runtime)
        }

        // Trigger all 12 usage-limit failures simultaneously before any await completes.
        let reset = Date.now.addingTimeInterval(600)
        for runtime in sourceRuntimes {
            fixture.app.autoContinue.noteLimit(runtime.threadID, resetsAt: reset)
            runtime.rehearse(.turnCompleted(status: .failed, error: "Usage limit reached", identity: nil))
        }

        let allSwitchedAndCompleted = await fixture.eventually {
            sourceRuntimes.allSatisfy { source in
                guard case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[source.threadID] else {
                    return false
                }
                let dest = fixture.app.runtime(for: destID)
                return destID == source.threadID && dest.turns.count == 2 && !dest.isRunning && dest.turns.last?.status == .completed
            }
        }
        XCTAssertTrue(allSwitchedAndCompleted)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)

        let counts = [
            try fixture.sentTurns(accountIndex: 1),
            try fixture.sentTurns(accountIndex: 2),
            try fixture.sentTurns(accountIndex: 3),
        ]
        XCTAssertEqual(counts.reduce(0, +), burstCount)
        // Load-spreading reservation penalty ensures all 3 healthy accounts serve the concurrent burst.
        XCTAssertTrue(counts.allSatisfy { $0 >= 1 }, "Expected load spread across all 3 accounts, got \(counts)")
        // Linearizable sweep dedup avoids 12 full multi-account CLI sweeps during the same burst.
        let refreshes = fixture.app.autoContinue.autoSwitchRefreshCounts[.codex, default: 0]
        XCTAssertLessThan(refreshes, burstCount, "Expected burst refresh deduplication, got \(refreshes)")
    }

    func testHighConcurrencyManualSwitchIsolationAndDuplicateEmailLoadSimulation() async throws {
        let userCount = 3_000
        let now = Date(timeIntervalSinceReferenceDate: 30_000)
        let sourceID = UUID()
        let sameEmailID = UUID()
        let depletedID = UUID()
        let healthyIDs = (0..<6).map { _ in UUID() }

        let source = ProviderAccount(id: sourceID, provider: .codex, home: nil, name: "Source", email: "owner@example.com", addedAt: now)
        let sameEmail = ProviderAccount(id: sameEmailID, provider: .codex, home: "/tmp/dup", name: "Dup", email: "  OWNER@example.com ", addedAt: now)
        let depleted = ProviderAccount(id: depletedID, provider: .codex, home: "/tmp/dep", name: "Depleted", email: "depleted@example.com", addedAt: now)
        let healthy = healthyIDs.enumerated().map { idx, id in
            ProviderAccount(id: id, provider: .codex, home: "/tmp/h-\(idx)", name: "H-\(idx)", email: "h\(idx)@example.com", addedAt: now)
        }
        let allAccounts = [source, sameEmail, depleted] + healthy
        let sharedEnv: [String: String] = [
            "PATH": "/usr/bin",
            "ANTHROPIC_AUTH_TOKEN": "shell-token",
            "ANTHROPIC_BASE_URL": "https://gateway.example.test",
            "OPENAI_API_KEY": "shell-openai",
            "CODEX_API_KEY": "shell-codex",
        ]

        let claudeDefault = ProviderAccount(provider: .claude, home: nil)
        let claudeIsolated = ProviderAccount(provider: .claude, home: "/tmp/claude-iso")
        let codexIsolated = ProviderAccount(provider: .codex, home: "/tmp/codex-iso")

        let start = ContinuousClock.now
        let passed = try await withThrowingTaskGroup(of: Bool.self) { group in
            for idx in 0..<userCount {
                group.addTask {
                    var defaultEnv = sharedEnv
                    ProviderAccountStore.apply(claudeDefault, to: &defaultEnv)
                    guard defaultEnv["ANTHROPIC_AUTH_TOKEN"] == "shell-token" else { return false }

                    var claudeEnv = sharedEnv
                    ProviderAccountStore.apply(claudeIsolated, to: &claudeEnv)
                    guard claudeEnv["CLAUDE_CONFIG_DIR"] == "/tmp/claude-iso",
                          claudeEnv["ANTHROPIC_AUTH_TOKEN"] == nil,
                          claudeEnv["ANTHROPIC_BASE_URL"] == nil else { return false }

                    var codexEnv = sharedEnv
                    ProviderAccountStore.apply(codexIsolated, to: &codexEnv)
                    guard codexEnv["CODEX_HOME"] == "/tmp/codex-iso",
                          codexEnv["OPENAI_API_KEY"] == nil,
                          codexEnv["CODEX_API_KEY"] == nil else { return false }

                    let candidates = allAccounts.enumerated().map { offset, account in
                        AutoSwitchCandidate(
                            account: account,
                            auth: .signedIn(account.email),
                            peakPercent: account.id == depletedID ? 2 : Double((idx + offset * 7) % 85),
                            usageObservedAt: now,
                            exhausted: account.id == sourceID,
                            lastUsageReadFailed: false,
                            principal: ProviderAccountPrincipal(provider: .codex, subject: "sub-\(account.id.uuidString.prefix(8))"),
                            reservedCount: (idx + offset) % 2,
                            limitReached: account.id == depletedID
                        )
                    }
                    guard let chosen = AutoSwitchPolicy.selectFallback(
                        for: .codex,
                        sourceAccountID: sourceID,
                        visitedAccountIDs: [sourceID],
                        candidates: candidates,
                        exposesLimits: true,
                        now: now,
                        sourceEmail: source.email
                    ) else {
                        return false
                    }
                    return chosen.id != sameEmailID && chosen.id != depletedID && chosen.id != sourceID
                }
            }
            var ok = 0
            for try await result in group {
                if result { ok += 1 }
            }
            return ok
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(passed, userCount)
        XCTAssertLessThan(elapsed, .seconds(10))
    }

    @MainActor
    func testHighConcurrencyManualAndAutoFailoverContentionBurst() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 5), ("95", 10), ("99", 15)])
        defer { fixture.cleanUp() }

        let projectBWorkspace = try TemporaryTestWorkspace()
        defer { projectBWorkspace.cleanUp() }
        let projectB = fixture.app.addProject(at: projectBWorkspace.directory)
        defer { fixture.app.removeProject(projectB) }

        let threadCount = 12
        var runtimes: [ThreadRuntime] = []
        runtimes.reserveCapacity(threadCount)
        for index in 0..<threadCount {
            let r = try await fixture.makeRuntime(account: fixture.accounts[0])
            let s = try await r.codexSessionForVoice()
            fixture.persistSession(s, runtime: r)
            r.rehearseTurn("Contention thread #\(index)")
            r.rehearse(.notice(Notice(level: .warning, message: "Your workspace is out of credits.")))
            r.rehearse(.turnCompleted(status: .failed, error: "Request failed", identity: nil))
            let idle = await fixture.eventually { !r.isRunning && r.lastTurnHitLimit }
            XCTAssertTrue(idle)
            runtimes.append(r)
        }

        // Fire 3 colliding continuation attempts per thread simultaneously (36 concurrent manual calls across 12 threads)
        // plus concurrent scoped projectB useAccount mutations to stress locks & scoping together.
        let targets = [fixture.accounts[1].id, fixture.accounts[2].id, fixture.accounts[3].id]
        let threadIDs = runtimes.map(\.threadID)
        let app = fixture.app
        let projectBID = projectB.id
        let switchAccount1 = fixture.accounts[1]
        let switchAccount2 = fixture.accounts[2]
        let switchAccount3 = fixture.accounts[3]
        let switchAccounts = [switchAccount1, switchAccount2, switchAccount3]
        let tasks = threadIDs.enumerated().flatMap { index, sourceThreadID in
            (0..<3).map { attempt -> (Int, Task<UUID?, Never>) in
                let target = targets[(index + attempt) % targets.count]
                let scopedAccount = switchAccounts[index % switchAccounts.count]
                let task = Task { @MainActor in
                    if attempt == 0 {
                        app.providers.useAccount(
                            scopedAccount,
                            scopedProjectID: projectBID,
                            scopedThreadID: nil
                        )
                    }
                    return await app.autoContinue.continueStoppedThread(
                        sourceThreadID,
                        on: target,
                        userPrompt: "Concurrent rescue \(index)-\(attempt)"
                    )
                }
                return (index, task)
            }
        }
        var resultsByThread: [Int: [UUID]] = [:]
        for (index, task) in tasks {
            if let dest = await task.value {
                resultsByThread[index, default: []].append(dest)
            }
        }

        // Every thread must spawn AT MOST 1 and EXACTLY 1 destination thread across all 3 colliding callers.
        for index in 0..<threadCount {
            XCTAssertEqual(resultsByThread[index]?.count, 1, "Thread \(index) spawned duplicate destinations: \(String(describing: resultsByThread[index]))")
            XCTAssertFalse(fixture.app.autoContinue.isHandoffInFlight(for: runtimes[index].threadID))
            // ProjectB selection must never unblock ProjectA manual send auto-redirect on runtime[index].
            XCTAssertNil(runtimes[index].manualSwitchTargetAfterLimit())
        }

        let allDone = await fixture.eventually {
            runtimes.enumerated().allSatisfy { index, _ in
                guard let destID = resultsByThread[index]?.first else { return false }
                let dest = fixture.app.runtime(for: destID)
                return dest.turns.count == 1 && !dest.isRunning && dest.turns.last?.status == .completed
            }
        }
        XCTAssertTrue(allDone)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        let totalHealthySends = try fixture.sentTurns(accountIndex: 1) + fixture.sentTurns(accountIndex: 2) + fixture.sentTurns(accountIndex: 3)
        XCTAssertEqual(totalHealthySends, threadCount)
    }

    @MainActor
    func testAutoSwitchProceedsForIdleHydraLeadWithUnmergedHeadWork() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let lead = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.app.updateThread(lead.threadID) { $0.hydraEnabled = true }
        let session = try await lead.codexSessionForVoice()
        fixture.persistSession(session, runtime: lead)

        // Attach a finished Hydra head whose landed file edits are not yet merged (same as real /goal runs).
        let srcFile = fixture.projectURL.appending(path: "landing.txt")
        try Data("head edit\n".utf8).write(to: srcFile)
        let finishedHead = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(finishedHead.id) {
            $0.parentThreadID = lead.threadID
            $0.lastStatus = .completed
            var info = HydraHeadInfo(
                index: 0,
                task: "Finished head edit",
                kind: .ensembyte,
                origin: .delegated
            )
            info.status = .completed
            var landing = HydraLanding()
            landing.files = [HydraLanding.File(path: "landing.txt", additions: 1, deletions: 0)]
            info.landing = landing
            $0.hydra = info
        }
        XCTAssertGreaterThan(fixture.app.hydraUnmergedFileCount(of: lead.threadID), 0)
        XCTAssertEqual(fixture.app.runningHydraHeads(of: lead.threadID), 0)

        lead.rehearseTurn("Qualify project with finished heads")
        session.onEvent?(.usageLimit(resetsAt: nil))
        lead.rehearse(.turnCompleted(
            status: .failed,
            error: "Your workspace is out of credits. Ask your workspace owner to refill in order to continue.",
            identity: nil
        ))

        let handedOff = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[lead.threadID] {
                let r = fixture.app.runtime(for: dest)
                return dest == lead.threadID && r.turns.count == 2 && !r.isRunning && r.turns.last?.status == .completed
            }
            return false
        }
        XCTAssertTrue(handedOff)
        XCTAssertTrue(fixture.app.autoContinue.isAccountLimited(fixture.accounts[0].id))
        guard case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[lead.threadID] else {
            return XCTFail("Expected auto-switch on idle Hydra lead")
        }
        XCTAssertEqual(fixture.app.thread(destID)?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testWarmSessionDoesNotLockBlankThreadBeforeFirstTurnAfterManualSwitch() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }

        let thread = try XCTUnwrap(fixture.app.newThread(in: fixture.project, workspace: .local))
        fixture.app.updateThread(thread.id) {
            $0.provider = .codex
            $0.model = "fixture-model"
            $0.hydraEnabled = false
        }
        let runtime = fixture.app.runtime(for: thread.id)
        await runtime.ensureLoaded()

        // Simulate typing preview warmup on account 0 before pressing Send.
        runtime.warmSession()
        let warmed = await fixture.eventually { fixture.app.thread(thread.id) != nil && runtime.hasWarmSession }
        XCTAssertTrue(warmed)
        XCTAssertNil(fixture.app.thread(thread.id)?.providerAccountID)
        XCTAssertNil(fixture.app.thread(thread.id)?.providerSessionID)

        // User manually switches to account 1 (0% used) before pressing Send.
        fixture.app.providers.accounts.select(fixture.accounts[1].id)
        runtime.draft.text = "Start task on second account"
        runtime.send()

        let sent = await fixture.eventually {
            !runtime.isRunning && runtime.turns.count == 1 && runtime.turns.last?.status == .completed
        }
        XCTAssertTrue(sent)
        XCTAssertEqual(fixture.app.thread(thread.id)?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testColdSendAfterCreditFailureReadsTheFailureBeforeRouting() async throws {
        for editWhileLoading in [false, true] {
            let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
            defer { fixture.cleanUp() }
            let app = fixture.app
            app.settings.autoSwitchAccountOnLimit = false
            app.settings.autoContinueAfterLimit = false
            let source = try await fixture.makeRuntime(account: fixture.accounts[0])
            fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
            source.rehearseTurn("Inspect failed migration")
            source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
            let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
            XCTAssertTrue(idle)
            source.stopSession()
            app.selectedThreadID = nil
            XCTAssertTrue(app.releaseIdleRuntime(source.threadID))
            let alternate = fixture.accounts[1]
            app.providers.accounts.select(alternate.id)
            app.providers.recordManualSelection(alternate, scopedThreadID: source.threadID)
            let reopened = app.runtime(for: source.threadID)
            XCTAssertTrue(reopened.isLoadingHistory)
            reopened.draft.text = "continue"
            reopened.send()
            if editWhileLoading { reopened.draft.text = "Wait for review" }
            await reopened.ensureLoaded()
            if editWhileLoading {
                await Task.yield()
                XCTAssertEqual(reopened.draft.text, "Wait for review")
                XCTAssertFalse(reopened.isContinuingStoppedThread)
            } else {
                let done = await fixture.eventually {
                    if case .handedOff(let id)? = app.autoContinue.outcomes[source.threadID] {
                        let target = app.runtime(for: id)
                        return !target.isRunning && target.turns.last?.status == .completed
                    }
                    return !reopened.isRunning && reopened.turns.count > 1
                }
                XCTAssertTrue(done)
            }
            XCTAssertEqual(reopened.turns.count, 1)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), editWhileLoading ? 0 : 1)
        }
    }

    @MainActor
    func testCreditRefusalFromNoticeTriggersSwitchOnGenericFailure() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        source.rehearseTurn("Inspect failed migration")
        source.rehearse(.notice(Notice(level: .error, message: "Your workspace is out of credits.")))
        source.rehearse(.turnCompleted(status: .failed, error: "Request failed"))
        let idle = await fixture.eventually { !source.isRunning && !app.autoContinue.hasPendingWork(for: source.threadID) }
        XCTAssertTrue(idle)
        XCTAssertEqual(source.thread?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(source.turns.map(\.status), [.failed, .completed])
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testCreditRefusalHoldsQueuedWorkUntilManualReview() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        source.rehearseTurn("Inspect failed migration")
        source.enqueueFollowUp(text: "Keep the pending work", attachments: [])
        let queued = source.followUps
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        let idle = await fixture.eventually { !source.isRunning }
        XCTAssertTrue(idle)
        XCTAssertEqual(source.followUps, queued)
        source.sendFollowUpNow(try XCTUnwrap(queued.first?.id))
        XCTAssertEqual(source.followUps, queued)
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
    }

    @MainActor
    func testCreditFailureKeepsSelectionMadeDuringRequestForNextSend() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        source.rehearseTurn("Investigate the report")
        app.providers.useAccount(fixture.accounts[1], scopedProjectID: fixture.project.id, scopedThreadID: source.threadID)
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits. Ask your workspace owner to refill in order to continue."))
        let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
        XCTAssertTrue(idle)
        XCTAssertEqual(source.manualSwitchTargetAfterLimit(), fixture.accounts[1].id)
        source.draft.text = "continue"
        source.send()
        let done = await fixture.eventually {
            if case .handedOff(let id)? = app.autoContinue.outcomes[source.threadID] {
                let target = app.runtime(for: id)
                return !target.isRunning && target.turns.last?.status == .completed
            }
            return !source.isRunning && source.turns.count > 1
        }
        XCTAssertTrue(done)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(app.selectedThread?.providerAccountID, fixture.accounts[1].id)
    }

    @MainActor
    func testCreditFailureRejectsStaleAndSiblingSelectionsAndKeepsContinueDraft() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        let alternate = fixture.accounts[1]
        app.providers.accounts.select(alternate.id)
        app.providers.recordManualSelection(alternate, scopedThreadID: source.threadID)
        source.rehearseTurn("Review this patch")
        source.rehearse(.notice(Notice(level: .error, message: "Your workspace is out of credits.")))
        source.rehearse(.turnCompleted(status: .failed, error: "Request failed"))
        let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
        XCTAssertTrue(idle)
        XCTAssertNil(source.manualSwitchTargetAfterLimit())
        app.providers.recordManualSelection(alternate, scopedProjectID: fixture.project.id, scopedThreadID: UUID())
        XCTAssertNil(source.manualSwitchTargetAfterLimit())

        let file = Attachment(name: "notes.txt", path: fixture.projectURL.appending(path: "notes.txt").path, mimeType: "text/plain")
        let draft = ComposerDraft(text: "continue", attachments: [file])
        source.draft = draft
        app.providers.recordManualSelection(alternate, scopedProjectID: UUID())
        source.send()
        XCTAssertEqual(source.draft, draft)
        source.send()
        XCTAssertEqual(source.draft, draft)
        await Task.yield()
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testUnusableSelectedAccountDoesNotResendToOriginalChat() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        source.rehearseTurn("Review the changes")
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
        XCTAssertTrue(idle)
        let alternate = fixture.accounts[1]
        app.providers.accounts.select(alternate.id)
        app.providers.recordManualSelection(alternate, scopedThreadID: source.threadID)
        let auth = try XCTUnwrap(app.providers.beginAccountRead(alternate, kind: .auth))
        app.providers.recordAccountAuth(.signedOut, from: auth)
        let draft = ComposerDraft(text: "continue")
        source.draft = draft
        source.send()
        XCTAssertEqual(source.draft, draft)
        await Task.yield()
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testWorkspaceRetryNeedsAnAffirmativeUsageReadingAfterTheFailure() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        source.rehearseTurn("Check the project")
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitLimit }
        XCTAssertTrue(idle)
        let when = try XCTUnwrap(source.lastLimitFailureDate)
        var state = ProviderAccountState(auth: .signedIn("source@example.test"))
        let window = PlanLimits.Window(id: "5h", title: "Session", percent: 0, resetsAt: nil)
        state.limits = PlanLimits(planName: "team", windows: [window], ordinaryUsageAllowed: true)
        let submitted = ComposerDraft(text: "continue")
        source.draft = submitted
        let accountID = fixture.accounts[0].id
        state.usageObservedAt = when.addingTimeInterval(-10)
        app.providers.accountStates[accountID] = state
        source.send()
        XCTAssertEqual(source.draft, submitted)
        state.usageObservedAt = .now
        state.limits?.ordinaryUsageAllowed = nil
        app.providers.accountStates[accountID] = state
        source.send()
        XCTAssertEqual(source.draft, submitted)
        state.limits?.ordinaryUsageAllowed = true
        app.providers.accountStates[accountID] = state
        source.send()
        let done = await fixture.eventually { !source.isRunning && source.turns.last?.status == .completed }
        XCTAssertTrue(done)
        XCTAssertFalse(source.lastTurnHitLimit)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testWorkspaceRefusalWhileSendingQueuedItemNowRestoresItToFront() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        fixture.persistSession(try await source.codexSessionForVoice(), runtime: source)
        let file = Attachment(name: "spec.txt", path: fixture.projectURL.appending(path: "spec.txt").path, mimeType: "text/plain")
        source.rehearseTurn("Review the project")
        source.enqueueFollowUp(text: "Keep waiting", attachments: [])
        source.enqueueFollowUp(text: "Send now", attachments: [file])
        let next = try XCTUnwrap(source.followUps.last?.id)
        // ব্যর্থতার খবর এসেছে, তবে টার্ন বন্ধ করার কাজ MainActor-এ এখনও অপেক্ষা করছে।
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        source.sendFollowUpNow(next)
        let idle = await fixture.eventually { !source.isRunning }
        XCTAssertTrue(idle)
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(source.followUps.map(\.text), ["Send now", "Keep waiting"])
        XCTAssertEqual(source.followUps.first?.id, next)
        XCTAssertEqual(source.followUps.first?.attachments, [file])
        let saved = await Storage.readDocument(source.threadID)
        XCTAssertEqual(saved?.document.followUps.map(\.text), ["Send now", "Keep waiting"])
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
    }

    @MainActor
    func testWorkspaceRefusalStopsEditedResendBeforeRewindingHistory() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 0), ("82", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = false
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        source.rehearseTurn("Original request")
        source.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits."))
        let idle = await fixture.eventually { !source.isRunning && source.lastTurnHitWorkspaceLimit }
        XCTAssertTrue(idle)
        let id = try XCTUnwrap(source.turns.last?.id)
        let original = ComposerDraft(text: "Unrelated local draft")
        source.draft = original
        do {
            try await source.resend(id, text: "Edited request", attachments: [], restoreFiles: false)
            XCTFail("A refused chat must not erase the failure before choosing the sending account")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("account"))
        }
        XCTAssertEqual(source.turns.map(\.id), [id])
        XCTAssertTrue(source.lastTurnHitWorkspaceLimit)
        XCTAssertEqual(source.draft, original)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    @MainActor
    func testManualAccountSwitchAfterLimitRescuesStoppedChatOnSendAndClick() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0), ("95", 0)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = false
        fixture.app.settings.autoContinueAfterLimit = false

        // Scenario A: Chat stops on workspace credit limit with NO ContinuationCheckpoint, user switches via useAccount, then types "continue".
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Qualify production build")
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(
            status: .failed,
            error: "Your workspace is out of credits. Ask your workspace owner to refill in order to continue.",
            identity: nil
        ))
        let stopped = await fixture.eventually { !runtime.isRunning && runtime.turns.last?.status == .failed }
        XCTAssertTrue(stopped)
        XCTAssertTrue(runtime.lastTurnHitLimit)

        // Manual switch via ProviderRegistry.useAccount (same as clicking in UsageAccountSwitcher or Providers Settings).
        fixture.app.providers.useAccount(fixture.accounts[1])
        runtime.draft.text = "continue"
        runtime.send()

        let rescuedOnAccount1 = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
                let r = fixture.app.runtime(for: dest)
                return r.turns.count == 1 && !r.isRunning && r.turns.last?.status == .completed
            }
            return false
        }
        XCTAssertTrue(rescuedOnAccount1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        if case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
            XCTAssertEqual(fixture.app.thread(destID)?.providerAccountID, fixture.accounts[1].id)
            XCTAssertEqual(fixture.app.selectedThreadID, destID)
        }

        // Scenario B: Direct one-click continuation from limit notice / composer button onto account 2 works without checkpoint.
        let runtimeB = try await fixture.makeRuntime(account: fixture.accounts[0])
        let sessionB = try await runtimeB.codexSessionForVoice()
        fixture.persistSession(sessionB, runtime: runtimeB)
        runtimeB.rehearseTurn("Another stopped task")
        runtimeB.rehearse(.notice(Notice(level: .error, message: "Your workspace is out of credits. Ask your workspace owner to refill in order to continue.")))
        runtimeB.rehearse(.turnCompleted(status: .failed, error: nil, identity: nil))
        let stoppedB = await fixture.eventually { !runtimeB.isRunning && runtimeB.turns.last?.status == .failed }
        XCTAssertTrue(stoppedB)
        XCTAssertTrue(runtimeB.lastTurnHitLimit)

        let destB = await fixture.app.autoContinue.continueStoppedThread(runtimeB.threadID, on: fixture.accounts[2].id)
        let unwrappedDestB = try XCTUnwrap(destB)
        let doneB = await fixture.eventually {
            let r = fixture.app.runtime(for: unwrappedDestB)
            return r.turns.count == 1 && !r.isRunning && r.turns.last?.status == .completed
        }
        XCTAssertTrue(doneB)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)

        // Scenario C: Invalid / unsafe switch targets (e.g. non-limit failed turn or signed-out account) do not hand off on send().
        let nonLimitRuntime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let nonLimitSession = try await nonLimitRuntime.codexSessionForVoice()
        fixture.persistSession(nonLimitSession, runtime: nonLimitRuntime)
        nonLimitRuntime.rehearseTurn("Compile failed")
        nonLimitRuntime.rehearse(.turnCompleted(status: .failed, error: "Syntax error near line 4", identity: nil))
        let nonLimitIdle = await fixture.eventually { !nonLimitRuntime.isRunning }
        XCTAssertTrue(nonLimitIdle)
        XCTAssertFalse(nonLimitRuntime.lastTurnHitLimit)
        fixture.app.providers.useAccount(fixture.accounts[1])
        let badDest = await fixture.app.autoContinue.continueStoppedThread(runtimeB.threadID, on: UUID())
        XCTAssertNil(badDest)
    }

    @MainActor
    func testManualSendRefreshesStaleBlockedTargetAfterWorkspaceRefusal() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 0)])
        defer { fixture.cleanUp() }
        fixture.app.settings.autoSwitchAccountOnLimit = false
        fixture.app.settings.autoContinueAfterLimit = false

        try fixture.setLimitReached(accountIndex: 1, limitReached: true)
        await fixture.app.providers.refreshAccount(fixture.accounts[1])
        XCTAssertTrue(fixture.app.providers.accountState(fixture.accounts[1].id).isExhausted)
        try fixture.setLimitReached(accountIndex: 1, limitReached: false)

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Stopped")
        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))
        let stopped = await fixture.eventually { !runtime.isRunning && runtime.turns.last?.status == .failed }
        XCTAssertTrue(stopped)
        XCTAssertTrue(runtime.lastTurnHitWorkspaceLimit)
        fixture.app.providers.useAccount(fixture.accounts[1])
        runtime.draft.text = "continue"
        runtime.send()

        let rescued = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
                let result = fixture.app.runtime(for: dest)
                return !result.isRunning && result.turns.last?.status == .completed
            }
            return false
        }
        XCTAssertTrue(rescued)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    @MainActor
    func testAutoSwitchSkipsWorkspaceCreditDepletedAccountEvenAtLowPercent() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 5), ("95", 0)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false
        // Account 1 reports only 5% window usage, YET backend says ordinaryUsageAllowed = false / credits depleted!
        try fixture.setLimitReached(accountIndex: 1, limitReached: true)

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Pick truly healthy account")

        session.onEvent?(.usageLimit(resetsAt: nil))
        runtime.rehearse(.turnCompleted(status: .failed, error: "Your workspace is out of credits.", identity: nil))

        let switched = await fixture.eventually {
            if case .handedOff(let dest)? = fixture.app.autoContinue.outcomes[runtime.threadID] {
                return fixture.app.runtime(for: dest).turns.last?.status == .completed
            }
            return false
        }
        XCTAssertTrue(switched)
        guard case .handedOff(let destID)? = fixture.app.autoContinue.outcomes[runtime.threadID] else {
            return XCTFail("Expected skip of depleted account 1 onto account 2")
        }
        XCTAssertEqual(fixture.app.thread(destID)?.providerAccountID, fixture.accounts[2].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)
    }

    // MARK: - Multi-Account Subprocess Fixture

    @MainActor
    final class MultiAccountFixture {
        private let workspace: TemporaryTestWorkspace
        private let provider: ProviderKind
        let app: AppModel
        let accounts: [ProviderAccount]
        let project: Project
        var projectURL: URL { URL(fileURLWithPath: project.path) }
        private let previousAccountID: UUID?
        private let previousBinaryPath: String
        private let previousAutoContinue: Bool
        private let previousAutoSwitch: Bool
        private let previousNotifications: Bool
        private let previousProjectID: UUID?

        init(accountSpecs: [(tag: String, usagePercent: Int)], provider: ProviderKind = .codex) throws {
            let files = FileManager.default
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Multi-account tests require the isolated Swift test home.")
            }

            self.provider = provider
            let homeVariable = try XCTUnwrap(provider.accountHomeVariable)
            let workspace = try TemporaryTestWorkspace()
            if !files.fileExists(atPath: Storage.libraryURL.path) {
                try LibraryStore(root: Storage.root).save(Library())
            }
            let app = AppModel()
            let store = app.providers.accounts
            let previousAccountID = store.activeAccount(for: provider)?.id
            var added: [ProviderAccount] = []
            let executable: URL
            do {
                executable = try workspace.writeCLI(provider == .codex ? Self.cli : Self.replacementCLI)
                let emptyHome = workspace.directory.appending(path: "empty-account-home").path
                for (tag, usagePercent) in accountSpecs {
                    let account = try XCTUnwrap(store.addAccount(provider, environment: [homeVariable: emptyHome]))
                    added.append(account)
                    let homeURL = URL(fileURLWithPath: try XCTUnwrap(account.home))
                    try Data("\(tag)\n".utf8).write(to: homeURL.appending(path: ".fixture-owner"))
                    try Data("\(usagePercent)\n".utf8).write(to: homeURL.appending(path: ".fixture-usage"))
                }
            } catch {
                for account in added { store.remove(account.id) }
                workspace.cleanUp()
                throw error
            }

            self.workspace = workspace
            self.app = app
            self.accounts = added
            self.previousAccountID = previousAccountID
            previousBinaryPath = app.settings.binaryPath(for: provider)
            previousAutoContinue = app.settings.autoContinueAfterLimit
            previousAutoSwitch = app.settings.autoSwitchAccountOnLimit
            previousNotifications = app.settings.notifyWhenFinished
            previousProjectID = app.settings.lastProjectID
            project = app.addProject(at: workspace.directory)
            app.settings.setBinaryPath(executable.path, for: provider)
            app.settings.notifyWhenFinished = false
            store.select(added[0].id)
        }

        func makeRuntime(account: ProviderAccount) async throws -> ThreadRuntime {
            app.providers.accounts.select(account.id)
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            app.updateThread(thread.id) {
                $0.provider = account.provider
                $0.model = "fixture-model"
                $0.hydraEnabled = false
            }
            // প্রোভাইডার বদলালে AppModel পুরনো অ্যাকাউন্ট সরায়। নতুনটি তারপর বাঁধি।
            app.updateThread(thread.id) { $0.providerAccountID = account.id }
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            return runtime
        }

        func persistSession(_ session: CodexSession, runtime: ThreadRuntime) {
            app.updateThread(runtime.threadID) { $0.providerSessionID = session.voiceThreadID }
        }

        func setUsagePercent(accountIndex: Int, percent: Int) throws {
            let homeURL = URL(fileURLWithPath: try XCTUnwrap(accounts[accountIndex].home))
            try Data("\(percent)\n".utf8).write(to: homeURL.appending(path: ".fixture-usage"))
        }

        func setLimitReached(accountIndex: Int, limitReached: Bool) throws {
            let homeURL = URL(fileURLWithPath: try XCTUnwrap(accounts[accountIndex].home))
            try Data("\(limitReached ? "1" : "0")\n".utf8).write(to: homeURL.appending(path: ".fixture-limit-reached"))
        }

        func sentTurns(accountIndex: Int) throws -> Int {
            let homeURL = URL(fileURLWithPath: try XCTUnwrap(accounts[accountIndex].home))
            let path = homeURL.appending(path: ".fixture-sends")
            guard FileManager.default.fileExists(atPath: path.path) else { return 0 }
            return try String(contentsOf: path, encoding: .utf8).split(whereSeparator: \.isNewline).count
        }

        func eventually(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(20))
            }
            return condition()
        }

        func cleanUp() {
            app.removeProject(project)
            if let previousAccountID { app.providers.accounts.select(previousAccountID) }
            for account in accounts { app.providers.accounts.remove(account.id) }
            app.settings.setBinaryPath(previousBinaryPath, for: provider)
            app.settings.autoContinueAfterLimit = previousAutoContinue
            app.settings.autoSwitchAccountOnLimit = previousAutoSwitch
            app.settings.notifyWhenFinished = previousNotifications
            app.settings.lastProjectID = previousProjectID
            workspace.cleanUp()
        }

        private static let replacementCLI = #"""
        #!/bin/sh
        case "$1" in
            --help|--version) exit 0 ;;
            -p) home="$CLAUDE_CONFIG_DIR" ;;
            *) home="$GROK_HOME" ;;
        esac
        IFS= read -r owner < "${home:?}/.fixture-owner" || exit 2
        [ "$owner" = next ] || exit 3
        while IFS= read -r request; do
            case "$request" in
                *'"type":"control_request"'*)
                    id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"request_id":"([^"]+)".*/\1/p')
                    printf '{"type":"control_response","response":{"request_id":"%s","subtype":"success","response":{}}}\n' "$id"
                    continue ;;
                *'"type":"user"'*)
                    printf 'sent\n' >> "$home/.fixture-sends"
                    printf '{"type":"assistant","message":{"id":"answer","content":[{"type":"text","text":"Migration complete"}]}}\n'
                    printf '{"type":"result","subtype":"success","is_error":false}\n'
                    continue ;;
                *'"method":"initialize"'*) result='{"protocolVersion":1,"agentCapabilities":{}}' ;;
                *'"method":"session/new"'*) result='{"sessionId":"fixture-next"}' ;;
                *'"method":"session/prompt"'*)
                    printf 'sent\n' >> "$home/.fixture-sends"
                    printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"fixture-next","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Migration complete"}}}}\n'
                    result='{"stopReason":"end_turn"}' ;;
                *) result='{}' ;;
            esac
            id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$id" ] && printf '{"jsonrpc":"2.0","id":%s,"result":%s}\n' "$id" "$result"
        done
        """#

        private static let cli = #"""
        #!/bin/sh
        case "$1" in
            logout) exit 0 ;;
            --version) printf '1.0.0\n'; exit 0 ;;
        esac
        if [ "$1 $2" = 'login status' ]; then printf 'Logged in\n'; exit 0; fi
        [ "$1" = app-server ] || exit 2
        IFS= read -r account < "${CODEX_HOME:?}/.fixture-owner" || exit 3
        percent=$(cat "$CODEX_HOME/.fixture-usage" 2>/dev/null || echo "0")
        limit_flag=$(cat "$CODEX_HOME/.fixture-limit-reached" 2>/dev/null || echo "0")
        fail_principal=$(cat "$CODEX_HOME/.fixture-fail-principal" 2>/dev/null || echo "0")
        scenario=$(cat "$CODEX_HOME/.fixture-scenario" 2>/dev/null || echo normal)
        workspace=$(cat "$CODEX_HOME/.fixture-workspace-id" 2>/dev/null || echo "team-$account")
        while IFS= read -r request; do
            completes=false
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"thread/start"'*)
                    result=$(printf '{"thread":{"id":"fixture-s-%s"}}' "$account") ;;
                *'"method":"thread/resume"'*)
                    session=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"threadId":"([[:alnum:]-]+)".*/\1/p')
                    result=$(printf '{"thread":{"id":"%s"}}' "$session") ;;
                *'"method":"account/read"'*)
                    if [ "$fail_principal" = "1" ]; then
                        result='{}'
                    else
                        subject="fixture-principal-$account"
                        result=$(printf '{"account":{"type":"chatgpt"},"userId":"%s"}' "$subject")
                    fi ;;
                *'"method":"account/rateLimits/read"'*)
                    printf 'read\n' >> "$CODEX_HOME/.fixture-reads"
                    if [ -f "$CODEX_HOME/.hold-usage-read" ]; then
                        touch "$CODEX_HOME/.usage-read-started"
                        while [ -f "$CODEX_HOME/.hold-usage-read" ]; do sleep 0.02; done
                    fi
                    if [ -f "$CODEX_HOME/.fixture-windows" ]; then
                        result=$(cat "$CODEX_HOME/.fixture-windows")
                    elif [ "$scenario" = "revoked" ]; then
                        id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
                        printf '{"id":%s,"error":{"code":-32000,"message":"Your refresh token was revoked. Please log out and sign in again."}}\n' "$id"
                        continue
                    elif [ "$scenario" = "unknown" ]; then
                        result=$(printf '{"ordinaryUsageAllowed":null,"rateLimits":{"primary":{"usedPercent":%s}}}' "$percent")
                    elif [ "$limit_flag" = "1" ]; then
                        result=$(printf '{"ordinaryUsageAllowed":false,"rateLimits":{"planType":"team","rateLimitReachedType":"workspace_member_credits_depleted","primary":{"usedPercent":%s,"windowDurationMins":300,"resetsAt":1800003600}}}' "$percent")
                    else
                        result=$(printf '{"accountId":"%s","ordinaryUsageAllowed":true,"rateLimits":{"planType":"team","primary":{"usedPercent":%s,"windowDurationMins":300,"resetsAt":1800003600}}}' "$workspace" "$percent")
                    fi ;;
                *'"method":"turn/start"'*)
                    printf 'sent\n' >> "$CODEX_HOME/.fixture-sends"
                    scenario=$(cat "$CODEX_HOME/.fixture-scenario" 2>/dev/null || echo normal)
                    turn="$account"
                    if [ "$scenario" = "reuse-item" ]; then turn="$account-next"; fi
                    result=$(printf '{"turn":{"id":"fixture-turn-%s"}}' "$turn")
                    completes=true ;;
                *) exit 5 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 6
            if [ "$completes" = true ] && [ "$scenario" = "nested-reject" ]; then
                printf '{"id":%s,"error":{"code":-32000,"message":"Request failed","data":{"message":"Your workspace is out of credits."}}}\n' "$request_id"
                continue
            fi
            if [ "$completes" = true ] && [ "$scenario" = "reject" ]; then
                printf '{"id":%s,"error":{"code":-32000,"message":"Your workspace is out of credits. Ask your workspace owner to refill."}}\n' "$request_id"
                continue
            fi
            if [ "$completes" = true ]; then
                printf '{"method":"turn/started","params":{"threadId":"fixture-s-%s","turn":{"id":"fixture-turn-%s"}}}\n' "$account" "$turn"
            fi
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
            if [ "$completes" = true ] && [ "$scenario" = "structured" ]; then
                printf '{"method":"turn/completed","params":{"threadId":"fixture-s-%s","turn":{"id":"fixture-turn-%s","status":"failed","error":{"message":"Allowance unavailable","codexErrorInfo":"usageLimitExceeded"}}}}\n' "$account" "$turn"
                continue
            fi
            if [ "$completes" = true ]; then
                printf '{"method":"item/completed","params":{"threadId":"fixture-s-%s","item":{"id":"reply-%s","type":"agentMessage","text":"Reply from account %s"}}}\n' "$account" "$account" "$account"
                printf '{"method":"turn/completed","params":{"threadId":"fixture-s-%s","turn":{"id":"fixture-turn-%s","status":"completed"}}}\n' "$account" "$turn"
            fi
        done
        """#
    }
}
