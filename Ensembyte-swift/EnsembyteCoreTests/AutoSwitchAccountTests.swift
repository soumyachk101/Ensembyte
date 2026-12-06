/**
 * [INPUT]: Uses AutoSwitchPolicy, AccountCooldownTracker, AutoSwitchDraftBuilder, AutoContinue, AppModel, ThreadRuntime, and local multi-account Codex fixtures.
 * [OUTPUT]: Verifies fallback selection, cooldowns, hop/ping-pong prevention, secret sanitization, settings persistence, auto-handoff turn execution, and crash recovery.
 * [POS]: Covers unit and integration invariants for automatic account switching on provider usage limits.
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

    // MARK: - Integration Tests (AutoContinue + AppModel + ThreadRuntime + Storage)

    @MainActor
    func testAutoSwitchOnUsageLimitHandsOffAndAutoStartsTurnOnSecondAccount() async throws {
        let fixture = try MultiAccountFixture(accountSpecs: [("31", 100), ("82", 18)])
        defer { fixture.cleanUp() }

        fixture.app.settings.autoSwitchAccountOnLimit = true
        fixture.app.settings.autoContinueAfterLimit = false

        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Refactor the lexer state machine")

        let reset = Date.now.addingTimeInterval(900)
        session.onEvent?(.usageLimit(resetsAt: reset))
        runtime.rehearse(.turnCompleted(status: .failed, error: "You've hit your usage limit", identity: nil))

        let handedOff = await fixture.eventually {
            if case .handedOff? = fixture.app.autoContinue.outcomes[runtime.threadID] { return true }
            return false
        }
        XCTAssertTrue(handedOff)

        guard case .handedOff(let destinationID)? = fixture.app.autoContinue.outcomes[runtime.threadID] else {
            return XCTFail("Expected .handedOff outcome")
        }
        XCTAssertNotEqual(destinationID, runtime.threadID)
        XCTAssertEqual(fixture.app.selectedThreadID, destinationID)
        XCTAssertEqual(fixture.app.thread(destinationID)?.providerAccountID, fixture.accounts[1].id)
        XCTAssertEqual(fixture.app.providers.accounts.activeAccount(for: .codex)?.id, fixture.accounts[1].id)

        let destinationCompleted = await fixture.eventually {
            let dest = fixture.app.runtime(for: destinationID)
            return dest.turns.count == 1 && !dest.isRunning && dest.turns.last?.status == .completed
        }
        XCTAssertTrue(destinationCompleted)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
        XCTAssertFalse(fixture.app.runtime(for: destinationID).hasHandoffDraft)
        XCTAssertEqual(fixture.app.runtime(for: destinationID).handoffVisitedAccountIDs, [fixture.accounts[0].id])

        let persistedDest = await Storage.readDocument(destinationID)
        XCTAssertNil(persistedDest?.document.handoffDraft)
        XCTAssertEqual(persistedDest?.document.handoffVisitedAccountIDs, [fixture.accounts[0].id])

        let sourceCheckpoint = await Storage.readContinuation(runtime.threadID)
        XCTAssertEqual(sourceCheckpoint?.state, .cancelled)
        XCTAssertNil(sourceCheckpoint?.pendingHandoff)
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
                return r.turns.count == 1 && !r.isRunning
            }
            return false
        }
        XCTAssertTrue(firstSwitchDone)
        guard case .handedOff(let thread2ID)? = fixture.app.autoContinue.outcomes[runtime1.threadID] else {
            return XCTFail("Expected first handoff")
        }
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
                return r.turns.count == 1 && !r.isRunning
            }
            return false
        }
        XCTAssertTrue(secondSwitchDone)
        guard case .handedOff(let thread3ID)? = fixture.app.autoContinue.outcomes[thread2ID] else {
            return XCTFail("Expected second handoff to account 2")
        }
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
                return destRuntime.turns.count == 1 && !destRuntime.isRunning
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
                return fixture.app.runtime(for: dest).turns.count == 1 && !fixture.app.runtime(for: dest).isRunning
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
                return dest.turns.count == 1 && !dest.isRunning && dest.turns.last?.status == .completed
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

    // MARK: - Multi-Account Subprocess Fixture

    @MainActor
    private final class MultiAccountFixture {
        private let workspace: TemporaryTestWorkspace
        let app: AppModel
        let accounts: [ProviderAccount]
        let project: Project
        private let previousAccountID: UUID?
        private let previousBinaryPath: String
        private let previousAutoContinue: Bool
        private let previousAutoSwitch: Bool
        private let previousNotifications: Bool
        private let previousProjectID: UUID?

        init(accountSpecs: [(tag: String, usagePercent: Int)]) throws {
            let files = FileManager.default
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Multi-account tests require the isolated Swift test home.")
            }

            let workspace = try TemporaryTestWorkspace()
            if !files.fileExists(atPath: Storage.libraryURL.path) {
                try LibraryStore(root: Storage.root).save(Library())
            }
            let app = AppModel()
            let store = app.providers.accounts
            let previousAccountID = store.activeAccount(for: .codex)?.id
            var added: [ProviderAccount] = []
            let executable: URL
            do {
                executable = try workspace.writeCLI(Self.cli)
                let emptyHome = workspace.directory.appending(path: "empty-account-home").path
                for (tag, usagePercent) in accountSpecs {
                    let account = try XCTUnwrap(store.addAccount(.codex, environment: ["CODEX_HOME": emptyHome]))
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
            previousBinaryPath = app.settings.binaryPath(for: .codex)
            previousAutoContinue = app.settings.autoContinueAfterLimit
            previousAutoSwitch = app.settings.autoSwitchAccountOnLimit
            previousNotifications = app.settings.notifyWhenFinished
            previousProjectID = app.settings.lastProjectID
            project = app.addProject(at: workspace.directory)
            app.settings.setBinaryPath(executable.path, for: .codex)
            app.settings.notifyWhenFinished = false
            store.select(added[0].id)
        }

        func makeRuntime(account: ProviderAccount) async throws -> ThreadRuntime {
            app.providers.accounts.select(account.id)
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            app.updateThread(thread.id) {
                $0.provider = .codex
                $0.model = "fixture-model"
                $0.hydraEnabled = false
                $0.providerAccountID = account.id
            }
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
            app.settings.setBinaryPath(previousBinaryPath, for: .codex)
            app.settings.autoContinueAfterLimit = previousAutoContinue
            app.settings.autoSwitchAccountOnLimit = previousAutoSwitch
            app.settings.notifyWhenFinished = previousNotifications
            app.settings.lastProjectID = previousProjectID
            workspace.cleanUp()
        }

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
                    subject="fixture-principal-$account"
                    result=$(printf '{"account":{"type":"chatgpt"},"userId":"%s"}' "$subject") ;;
                *'"method":"account/rateLimits/read"'*)
                    result=$(printf '{"rateLimits":{"primary":{"usedPercent":%s,"windowDurationMins":300,"resetsAt":1800003600}}}' "$percent") ;;
                *'"method":"turn/start"'*)
                    printf 'sent\n' >> "$CODEX_HOME/.fixture-sends"
                    result=$(printf '{"turn":{"id":"fixture-turn-%s"}}' "$account")
                    completes=true ;;
                *) exit 5 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 6
            if [ "$completes" = true ]; then
                printf '{"method":"turn/started","params":{"threadId":"fixture-s-%s","turn":{"id":"fixture-turn-%s"}}}\n' "$account" "$account"
            fi
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
            if [ "$completes" = true ]; then
                printf '{"method":"turn/completed","params":{"threadId":"fixture-s-%s","turn":{"id":"fixture-turn-%s","status":"completed"}}}\n' "$account" "$account"
            fi
        done
        """#
    }
}
