/**
 * [INPUT]: Uses ThreadRuntime, AutoContinue, RuntimeSessionCoordinator, and local provider fixtures.
 * [OUTPUT]: Exercises account selection, session reuse, waiting and failed retries, queued handoffs and retired startup completion.
 * [POS]: Covers the account and session boundaries between app runtime and provider startup.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Observation
import XCTest

@testable import Ensembyte

final class AccountSessionOwnershipTests: XCTestCase {
    @MainActor
    func testKnownFailedRetryReleasesOnlyItsClaimAndKeepsNextLimitEligible() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        runtime.rehearseTurn("Original request")
        await fixture.finishTurn(runtime)
        let now = Date.now
        var checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: now, expiresAt: now.addingTimeInterval(600), principal: owner.principal)
        runtime.rehearseTurn(AutoContinue.continueMessage)
        let retryID = try XCTUnwrap(runtime.turns.last?.id)
        XCTAssertTrue(checkpoint.claim(continuationTurnID: retryID, at: now, expectedOwner: owner))
        let claimed = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(claimed)
        await fixture.finishTurn(runtime)
        let durable = await Storage.readContinuation(runtime.threadID)
        XCTAssertEqual(durable?.state, .cancelled)
        await fixture.app.autoContinue.reconcile([runtime.threadID])
        XCTAssertEqual(try fixture.sentTurns(forOriginal: true), 0)
        runtime.rehearseTurn("Independent request")
        fixture.app.autoContinue.noteLimit(runtime.threadID, resetsAt: now.addingTimeInterval(300))
        XCTAssertTrue(fixture.app.autoContinue.shouldInterceptFailedTurnForLimit(runtime.threadID))
        runtime.rehearse(.turnCompleted(status: .completed, error: nil, identity: nil))
        let finished = await fixture.eventually { !runtime.isRunning }
        XCTAssertTrue(finished)
    }

    @MainActor
    func testSendNowLeavesBothQueuedPromptsWhileRecoveredAccountDraftNeedsReview() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Source")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        var checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: nil, expiresAt: nil, principal: owner.principal)
        let intent = try XCTUnwrap(ContinuationHandoffIntent(sourceThreadID: runtime.threadID,
            sourceCheckpointID: checkpoint.id, destinationThreadID: runtime.threadID,
            destinationAccountID: fixture.replacementAccount.id, destinationProvider: owner.provider,
            draftText: "Review this prompt", autoStart: true))
        XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
        let saved = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)
        XCTAssertTrue(runtime.bindAutomaticHandoff(intent))
        runtime.enqueueFollowUp(text: "First item", attachments: [])
        runtime.enqueueFollowUp(text: "Second item", attachments: [])
        let queued = runtime.followUps
        XCTAssertEqual(queued.count, 2)
        runtime.sendFollowUpNow(try XCTUnwrap(queued.first?.id))
        await Task.yield()
        XCTAssertEqual(runtime.followUps, queued)
        XCTAssertEqual(runtime.draft.text, intent.draftText)
        XCTAssertEqual(try fixture.sentTurns(forOriginal: false), 0)
    }

    @MainActor
    func testRunningSessionKeepsItsOwnerAfterAccountSelectionChanges() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }

        let runtime = try await fixture.makeRuntime()
        let original = try await runtime.codexSessionForVoice()
        fixture.persistSession(original, runtime: runtime)
        let originalOwner = try await fixture.owner(of: original)
        XCTAssertEqual(originalOwner, "fixture-a-31")
        XCTAssertTrue(original.isRunning)
        runtime.rehearseTurn("Fixture prompt")

        fixture.selectReplacementAccount()
        XCTAssertEqual(fixture.accountStore.activeAccount(for: .codex)?.id, fixture.replacementAccount.id)

        let reused = try await runtime.codexSessionForVoice()
        let owner = try await fixture.owner(of: reused)
        XCTAssertTrue(reused === original)
        XCTAssertEqual(owner, originalOwner)
        XCTAssertEqual(fixture.app.thread(runtime.threadID)?.provider, .codex)
        XCTAssertEqual(reused.voiceThreadID, "fixture-s-47")
        XCTAssertEqual(fixture.app.thread(runtime.threadID)?.providerSessionID, "fixture-s-47")
    }

    @MainActor
    func testWaitingSessionKeepsItsOwnerWhenProviderMustBeReopened() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }

        let runtime = try await fixture.makeRuntime()
        let original = try await runtime.codexSessionForVoice()
        fixture.persistSession(original, runtime: runtime)
        let originalOwner = try await fixture.owner(of: original)
        XCTAssertEqual(originalOwner, "fixture-a-31")
        runtime.rehearseTurn("Fixture prompt")

        let clock = TestClock()
        // Keep the reset ahead of the scheduler's wall clock until it accepts an injected clock.
        clock.advance(by: max(0, Date.now.timeIntervalSince(clock.now)))
        let reset = clock.now.addingTimeInterval(600)
        original.onEvent?(.usageLimit(resetsAt: reset))
        runtime.rehearse(.turnCompleted(status: .failed, error: nil, identity: nil))
        let scheduled = await fixture.eventually { fixture.app.autoContinue.resumesAt[runtime.threadID] != nil }
        XCTAssertTrue(scheduled)
        let resumeAt = try XCTUnwrap(fixture.app.autoContinue.resumesAt[runtime.threadID])
        XCTAssertEqual(resumeAt.timeIntervalSince(reset), AutoContinue.margin, accuracy: 1)
        let durable = await Storage.readContinuation(runtime.threadID)
        XCTAssertEqual(durable?.waitDeadline, resumeAt)
        XCTAssertEqual(durable?.accountID, fixture.app.thread(runtime.threadID)?.providerAccountID)
        XCTAssertEqual(durable?.state, .waiting)

        fixture.selectReplacementAccount()
        XCTAssertEqual(fixture.accountStore.activeAccount(for: .codex)?.id, fixture.replacementAccount.id)
        await original.stopAndWait(timeout: 2)

        let reopened = try await runtime.codexSessionForVoice()
        let owner = try await fixture.owner(of: reopened)
        XCTAssertEqual(owner, originalOwner)
        XCTAssertEqual(fixture.app.thread(runtime.threadID)?.provider, .codex)
        XCTAssertEqual(reopened.voiceThreadID, "fixture-s-47")
        XCTAssertEqual(fixture.app.autoContinue.resumesAt[runtime.threadID], resumeAt)
        let cancelled = await fixture.app.autoContinue.cancelWait(runtime.threadID)
        XCTAssertTrue(cancelled)
        let restored = await Storage.readContinuation(runtime.threadID)
        XCTAssertEqual(restored?.state, .cancelled)
    }

    @MainActor
    func testRetiredStartupCompletionCannotUpdateReplacementSession() async throws {
        let coordinator = RuntimeSessionCoordinator()
        let original = StartupProvider(identity: "fixture-s-31", pauses: true)
        coordinator.session = original
        var completedTurns: [ProviderTurnCompletion] = []
        let deliverCompletion: @MainActor (ProviderEvent) -> Void = { event in
            guard case .turnCompleted(_, _, let identity?) = event else { return }
            completedTurns.append(identity)
        }
        let obsoleteDelivery = coordinator.observe(deliverCompletion)
        let startup = Task { try await coordinator.start(original) }
        await original.waitForStart()
        defer { original.finishStart() }

        coordinator.release(stop: true)
        let replacement = StartupProvider(identity: "fixture-s-82")
        coordinator.session = replacement
        let currentDelivery = coordinator.observe(deliverCompletion)
        let replacementID = try await coordinator.start(replacement)
        original.finishStart()

        do {
            _ = try await startup.value
            XCTFail("A retired provider cannot publish its session ID.")
        } catch is CancellationError {}
        XCTAssertTrue(coordinator.session === replacement)
        XCTAssertEqual(replacementID, "fixture-s-82")
        XCTAssertTrue(replacement.isRunning)
        XCTAssertFalse(coordinator.isStarting)

        obsoleteDelivery(.turnCompleted(status: .failed, error: nil, identity: .provider("fixture-t-31")))
        currentDelivery(.turnCompleted(status: .completed, error: nil, identity: .provider("fixture-t-82")))
        XCTAssertEqual(completedTurns, [.provider("fixture-t-82")])
    }

    @MainActor
    func testHandoffRequiresApprovalAndCreatesOneUnsentDraft() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Unshared source transcript fixture")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        let checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: nil, expiresAt: nil, principal: owner.principal)
        let saved = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)

        let preview = await fixture.app.autoContinue.previewHandoff(runtime.threadID, checkpointID: checkpoint.id)
        let handoff = try XCTUnwrap(preview)
        XCTAssertEqual(runtime.continuationCheckpoint?.state, .waiting)
        let first = await fixture.app.autoContinue.approveHandoff(handoff, to: fixture.replacementAccount.id,
            objective: "Finish the fixture", remaining: "Review the pending change")
        let created = try XCTUnwrap(first, DiskWriter.shared.lastWriteError(of: Storage.threadURL(runtime.threadID)) ?? "Source checkpoint or destination did not commit.")
        XCTAssertNil(fixture.app.thread(created)?.providerSessionID)
        XCTAssertEqual(fixture.app.thread(created)?.providerAccountID, fixture.replacementAccount.id)
        let draft = fixture.app.runtime(for: created).draft.text
        XCTAssertTrue(draft.contains("Finish the fixture"))
        XCTAssertFalse(draft.contains("Unshared source transcript fixture"))
        XCTAssertTrue(fixture.app.runtime(for: created).turns.isEmpty)
        let repeated = await fixture.app.autoContinue.approveHandoff(handoff, to: fixture.replacementAccount.id,
            objective: "Finish the fixture", remaining: "Review the pending change")
        XCTAssertEqual(repeated, created)
    }

    @MainActor
    func testRestoredClaimEntersRecoveryWithoutSchedulingAnotherSend() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Source turn")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        let clock = TestClock()
        var checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: clock.now, expiresAt: nil, principal: owner.principal)
        XCTAssertTrue(checkpoint.claim(continuationTurnID: UUID(), at: clock.now, expectedOwner: owner))
        let saved = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)

        let scheduler = AutoContinue(app: fixture.app, now: { clock.now }, sleep: { _ in
            XCTFail("A restored claim cannot start a new timer.")
        })
        let recovered = expectation(description: "Pending send requires review")
        withObservationTracking {
            _ = scheduler.outcomes[runtime.threadID]
        } onChange: {
            recovered.fulfill()
        }
        await scheduler.reconcile([runtime.threadID])
        let result = await XCTWaiter.fulfillment(of: [recovered], timeout: 5)
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(scheduler.outcomes[runtime.threadID], .recoveryRequired)
        XCTAssertEqual(runtime.turns.count, 1)
    }

    @MainActor
    func testDueCheckpointSendsOnceToTheOriginalAccountAcrossReconciliation() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Source turn")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        let clock = TestClock()
        let checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: clock.now.addingTimeInterval(60), expiresAt: clock.now.addingTimeInterval(600),
            principal: owner.principal)
        let saved = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(saved)
        await session.stopAndWait(timeout: 2)

        let scheduler = AutoContinue(app: fixture.app, now: { clock.now }, sleep: { _ in
            fixture.selectReplacementAccount()
            clock.advance(by: 60)
        })
        await scheduler.reconcile([runtime.threadID])
        await scheduler.reconcile([runtime.threadID], afterWake: true)
        let completed = await fixture.eventually {
            runtime.continuationCheckpoint?.state == .completed && !runtime.isRunning
        }
        XCTAssertTrue(completed, DiskWriter.shared.lastWriteError(of: Storage.threadURL(runtime.threadID))
            ?? "Turn finished as \(runtime.turns.last?.status.rawValue ?? "missing"); expected a completed checkpoint.")
        await scheduler.reconcile([runtime.threadID], afterWake: true)
        XCTAssertEqual(try fixture.sentTurns(forOriginal: true), 1)
        XCTAssertEqual(try fixture.sentTurns(forOriginal: false), 0)
        XCTAssertEqual(runtime.turns.count, 2)
        let durable = await Storage.readContinuation(runtime.threadID)
        XCTAssertEqual(durable?.state, .completed)
    }

    @MainActor
    func testReplacingTheLoginInTheSameAccountSlotBlocksAutomaticSend() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Source turn")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        XCTAssertNotNil(owner.principal)
        let clock = TestClock()
        let checkpoint = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: clock.now, expiresAt: clock.now.addingTimeInterval(600), principal: owner.principal)
        let seeded = await runtime.writeContinuation(checkpoint, replacing: nil)
        XCTAssertTrue(seeded)
        try fixture.replaceOriginalPrincipal()
        let scheduler = AutoContinue(app: fixture.app, now: { clock.now })
        await scheduler.reconcile([runtime.threadID])
        let blocked = await fixture.eventually { scheduler.outcomes[runtime.threadID] == .recoveryRequired }
        XCTAssertTrue(blocked)
        XCTAssertEqual(try fixture.sentTurns(forOriginal: true), 0)
        XCTAssertEqual(runtime.continuationCheckpoint?.state, .waiting)
    }

    @MainActor
    func testRestartRecoversTheApprovedHandoffAndPreservesAnExplicitDiscard() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let runtime = try await fixture.makeRuntime()
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Private source transcript")
        await fixture.finishTurn(runtime)
        let owner = try XCTUnwrap(runtime.continuationOwner)
        let pending = ContinuationCheckpoint(id: UUID(), sourceTurnID: try XCTUnwrap(runtime.turns.last?.id),
            provider: owner.provider, accountID: owner.accountID, providerSessionID: owner.providerSessionID,
            waitDeadline: nil, expiresAt: nil, principal: owner.principal)
        let seeded = await runtime.writeContinuation(pending, replacing: nil)
        XCTAssertTrue(seeded)
        let preview = LimitHandoff(sourceThreadID: runtime.threadID, checkpointID: pending.id,
            provider: owner.provider, sourceAccountID: owner.accountID, completedTools: 1, gitState: "Git status is unavailable.")
        let intent = try XCTUnwrap(preview.intent(to: fixture.replacementAccount.id, destinationThreadID: UUID(),
            objective: "Finish the fixture", remaining: "Review pending work", sourceProviderSessionID: owner.providerSessionID))
        var approved = pending
        XCTAssertEqual(approved.approveHandoff(intent, expectedOwner: owner), intent)
        let sourceCommitted = await runtime.writeContinuation(approved, replacing: pending)
        XCTAssertTrue(sourceCommitted)
        XCTAssertNil(fixture.app.thread(intent.destinationThreadID))

        let restored = AutoContinue(app: fixture.app)
        await restored.reconcile([runtime.threadID])
        let destination = fixture.app.runtime(for: intent.destinationThreadID)
        await destination.ensureLoaded()
        XCTAssertEqual(destination.draft.text, intent.draftText)
        XCTAssertTrue(destination.turns.isEmpty)
        let source = await Storage.readContinuation(runtime.threadID)
        XCTAssertNil(source?.pendingHandoff)
        XCTAssertEqual(source?.approvedHandoff, intent)
        await destination.discardHandoffDraft()
        await restored.reconcile([runtime.threadID], afterWake: true)
        let document = await Storage.readDocument(intent.destinationThreadID)
        XCTAssertNil(document?.document.handoffDraft)
        XCTAssertTrue(destination.draft.isEmpty)
    }

    @MainActor
    func testExplicitRecoveryReadsExactCodexTurnWithoutStartingOrSending() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let sentinel = try TemporaryTestWorkspace()
        defer { sentinel.cleanUp() }
        let child = StdioProcess(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [],
                                 directory: sentinel.directory, environment: sentinel.environment)
        try child.start()
        defer { child.terminate() }
        let live = try XCTUnwrap(child.fingerprint)
        let (matching, _) = try await fixture.makeInterruptedRuntime(process: live)
        let matched = await matching.recoverInterruptedProviderTurn()
        XCTAssertFalse(matched)
        XCTAssertEqual(matching.turns.last?.status, .interrupted)
        XCTAssertTrue(try fixture.recoveryCalls().isEmpty)
        XCTAssertTrue(child.isRunning)

        let stale = StdioProcess.Fingerprint(pid: live.pid, seconds: live.seconds, microseconds: live.microseconds + 1)
        let (runtime, turnID) = try await fixture.makeInterruptedRuntime(process: stale)
        runtime.draft.text = "keep this draft"
        XCTAssertEqual(runtime.turns.last?.status, .interrupted)
        XCTAssertTrue(runtime.canRecoverProviderTurn)
        let initialCalls = try fixture.recoveryCalls()
        XCTAssertTrue(initialCalls.isEmpty)
        let recovered = await runtime.recoverInterruptedProviderTurn()
        XCTAssertTrue(recovered)
        XCTAssertEqual(runtime.turns.last?.status, .completed)
        XCTAssertEqual(runtime.draft.text, "keep this draft")
        XCTAssertEqual(runtime.followUps.map(\.text), ["keep this queued"])
        XCTAssertEqual(runtime.recoveredProviderApprovals(for: turnID).map(\.title), ["Review fixture"])
        XCTAssertTrue(runtime.approvals.isEmpty)
        let repeated = await runtime.recoverInterruptedProviderTurn()
        XCTAssertFalse(repeated)
        XCTAssertEqual(try fixture.recoveryCalls(), ["read"])
        XCTAssertEqual(try fixture.sentTurns(forOriginal: true), 0)
        XCTAssertTrue(child.isRunning)
    }

    @MainActor
    func testInterruptedRecoveryRejectsLegacyUnavailableAndChangedOwners() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }
        let (legacy, _) = try await fixture.makeInterruptedRuntime(legacy: true)
        XCTAssertFalse(legacy.canRecoverProviderTurn)
        let legacyRecovered = await legacy.recoverInterruptedProviderTurn()
        XCTAssertFalse(legacyRecovered)

        let (changedSession, _) = try await fixture.makeInterruptedRuntime()
        fixture.app.updateThread(changedSession.threadID) { $0.providerSessionID = "replacement-session" }
        let sessionRecovered = await changedSession.recoverInterruptedProviderTurn()
        XCTAssertFalse(sessionRecovered)

        let (changedAccount, _) = try await fixture.makeInterruptedRuntime()
        fixture.app.updateThread(changedAccount.threadID) { $0.providerAccountID = fixture.replacementAccount.id }
        let accountRecovered = await changedAccount.recoverInterruptedProviderTurn()
        XCTAssertFalse(accountRecovered)

        let (unauthorized, _) = try await fixture.makeInterruptedRuntime()
        try fixture.replaceOriginalPrincipal()
        let principalRecovered = await unauthorized.recoverInterruptedProviderTurn()
        XCTAssertFalse(principalRecovered)
        XCTAssertEqual(try fixture.recoveryCalls(), [])

        let (unavailable, _) = try await fixture.makeInterruptedRuntime()
        fixture.makeCodexUnavailable()
        let providerRecovered = await unavailable.recoverInterruptedProviderTurn()
        XCTAssertFalse(providerRecovered)
        for runtime in [legacy, changedSession, changedAccount, unauthorized, unavailable] {
            XCTAssertEqual(runtime.turns.last?.status, .interrupted)
            XCTAssertTrue(runtime.approvals.isEmpty)
        }
        XCTAssertEqual(try fixture.recoveryCalls(), [])
        XCTAssertEqual(try fixture.sentTurns(forOriginal: true), 0)
        XCTAssertEqual(try fixture.sentTurns(forOriginal: false), 0)
    }

    @MainActor
    func testNewSessionStartsOnNewlySelectedAccount() async throws {
        let fixture = try AccountFixture()
        defer { fixture.cleanUp() }

        let originalRuntime = try await fixture.makeRuntime()
        let original = try await originalRuntime.codexSessionForVoice()
        let originalOwner = try await fixture.owner(of: original)
        XCTAssertEqual(originalOwner, "fixture-a-31")

        fixture.selectReplacementAccount()
        let newRuntime = try await fixture.makeRuntime()
        let newSession = try await newRuntime.codexSessionForVoice()
        let owner = try await fixture.owner(of: newSession)

        XCTAssertEqual(owner, "fixture-a-82")
        XCTAssertEqual(fixture.app.thread(newRuntime.threadID)?.provider, .codex)
        XCTAssertEqual(newSession.voiceThreadID, "fixture-s-82")
        XCTAssertNotEqual(newSession.voiceThreadID, original.voiceThreadID)
        XCTAssertTrue(original.isRunning)
    }

    @MainActor
    private final class AccountFixture {
        private let workspace: TemporaryTestWorkspace
        let app: AppModel
        let accountStore: ProviderAccountStore
        let replacementAccount: ProviderAccount
        private let originalAccount: ProviderAccount
        private let previousAccountID: UUID?
        private let previousBinaryPath: String
        private let previousAutoContinue: Bool
        private let previousNotifications: Bool
        private let previousProjectID: UUID?
        private let project: Project

        init() throws {
            let files = FileManager.default
            let environment = ProcessInfo.processInfo.environment
            guard EnsembyteApp.isUnitTestHost, let home = environment["CFFIXED_USER_HOME"],
                  environment["HOME"] == home,
                  files.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
                    == URL(fileURLWithPath: home).resolvingSymlinksInPath().path else {
                throw XCTSkip("Account tests require the isolated Swift test home.")
            }

            let workspace = try TemporaryTestWorkspace()
            if !files.fileExists(atPath: Storage.libraryURL.path) {
                try LibraryStore(root: Storage.root).save(Library())
            }
            let app = AppModel()
            let accounts = app.providers.accounts
            let previousAccountID = accounts.activeAccount(for: .codex)?.id
            var added: [ProviderAccount] = []
            let executable: URL
            do {
                executable = try workspace.writeCLI(Self.cli)
                let emptyHome = workspace.directory.appending(path: "empty-account-home").path
                for id in ["31", "82"] {
                    let account = try XCTUnwrap(accounts.addAccount(.codex, environment: ["CODEX_HOME": emptyHome]))
                    added.append(account)
                    let home = try XCTUnwrap(account.home)
                    let marker = URL(fileURLWithPath: home).appending(path: ".fixture-owner")
                    try Data("\(id)\n".utf8).write(to: marker)
                }
            } catch {
                for account in added { accounts.remove(account.id) }
                workspace.cleanUp()
                throw error
            }

            self.workspace = workspace
            self.app = app
            accountStore = accounts
            self.previousAccountID = previousAccountID
            originalAccount = added[0]
            replacementAccount = added[1]
            previousBinaryPath = app.settings.binaryPath(for: .codex)
            previousAutoContinue = app.settings.autoContinueAfterLimit
            previousNotifications = app.settings.notifyWhenFinished
            previousProjectID = app.settings.lastProjectID
            project = app.addProject(at: workspace.directory)
            app.settings.setBinaryPath(executable.path, for: .codex)
            app.settings.autoContinueAfterLimit = true
            app.settings.notifyWhenFinished = false
            accounts.select(originalAccount.id)
        }

        func makeRuntime() async throws -> ThreadRuntime {
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            app.updateThread(thread.id) {
                $0.provider = .codex
                $0.model = "fixture-model"
                $0.hydraEnabled = false
            }
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            return runtime
        }

        func makeInterruptedRuntime(legacy: Bool = false, process: StdioProcess.Fingerprint? = nil) async throws -> (ThreadRuntime, UUID) {
            let thread = try XCTUnwrap(app.newThread(in: project, workspace: .local))
            let principal = try XCTUnwrap(ProviderAccountPrincipal(provider: .codex, subject: "fixture-principal-31"))
            var turn = TurnRecord(index: 0)
            turn.providerTurnID = "fixture-interrupted-turn"
            app.updateThread(thread.id) {
                $0.provider = .codex
                $0.model = "fixture-model"
                $0.hydraEnabled = false
            }
            app.updateThread(thread.id) {
                $0.providerAccountID = originalAccount.id
                $0.providerAccountPrincipal = principal
                $0.providerSessionID = "fixture-s-47"
                $0.lastStatus = .running
            }
            if !legacy {
                let directory = URL(fileURLWithPath: project.path).resolvingSymlinksInPath().path
                app.updateThread(thread.id) { thread in
                    let session = ProviderInterruption.Session(thread: thread, directory: directory)
                    thread.providerInterruptions = [turn.id: ProviderInterruption(
                        session: session, process: process, approvals: [.init(id: "saved-request", title: "Review fixture")]
                    )]
                }
            }
            var document = ThreadDocument(threadID: thread.id)
            document.turns = [turn]
            document.items = [TimelineItem(turnID: turn.id, content: .user(UserMessage(text: "saved prompt", attachments: [])))]
            document.followUps = [FollowUpPrompt(text: "keep this queued", attachments: [])]
            DiskWriter.shared.writeSynchronously(document, to: Storage.threadURL(thread.id))
            let runtime = app.runtime(for: thread.id)
            await runtime.ensureLoaded()
            return (runtime, turn.id)
        }

        func recoveryCalls() throws -> [String] {
            let home = try XCTUnwrap(originalAccount.home)
            let path = URL(fileURLWithPath: home).appending(path: ".fixture-recovery")
            guard FileManager.default.fileExists(atPath: path.path) else { return [] }
            return try String(contentsOf: path, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
        }

        func makeCodexUnavailable() {
            app.settings.setBinaryPath(workspace.directory.appending(path: "unavailable-codex").path, for: .codex)
        }

        func persistSession(_ session: CodexSession, runtime: ThreadRuntime) {
            app.updateThread(runtime.threadID) { $0.providerSessionID = session.voiceThreadID }
        }

        func finishTurn(_ runtime: ThreadRuntime) async {
            runtime.rehearse(.turnCompleted(status: .failed, error: nil, identity: nil))
            let finished = await eventually { !runtime.isRunning }
            XCTAssertTrue(finished)
        }

        func eventually(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        func sentTurns(forOriginal: Bool) throws -> Int {
            let home = try XCTUnwrap((forOriginal ? originalAccount : replacementAccount).home)
            let path = URL(fileURLWithPath: home).appending(path: ".fixture-sends")
            guard FileManager.default.fileExists(atPath: path.path) else { return 0 }
            return try String(contentsOf: path, encoding: .utf8).split(whereSeparator: \.isNewline).count
        }

        func replaceOriginalPrincipal() throws {
            let home = try XCTUnwrap(originalAccount.home)
            let marker = URL(fileURLWithPath: home).appending(path: ".fixture-principal")
            try Data("fixture-replaced-principal\n".utf8).write(to: marker)
        }

        func owner(of session: CodexSession) async throws -> String {
            let response = try await session.voiceRequest("fixture/owner", seconds: 5)
            return try XCTUnwrap(response["owner"]?.string)
        }

        func selectReplacementAccount() {
            // Select through the store so the test changes the launch default without starting probes.
            accountStore.select(replacementAccount.id)
        }

        func cleanUp() {
            app.removeProject(project)
            if let previousAccountID { accountStore.select(previousAccountID) }
            accountStore.remove(originalAccount.id)
            accountStore.remove(replacementAccount.id)
            app.settings.setBinaryPath(previousBinaryPath, for: .codex)
            app.settings.autoContinueAfterLimit = previousAutoContinue
            app.settings.notifyWhenFinished = previousNotifications
            app.settings.lastProjectID = previousProjectID
            workspace.cleanUp()
        }

        private static let cli = #"""
        #!/bin/sh
        if [ "$1" = login ] && [ "$2" = status ]; then printf 'Logged in\n'; exit 0; fi
        [ "$1" = app-server ] || exit 2
        IFS= read -r account < "${CODEX_HOME:?}/.fixture-owner" || exit 3
        while IFS= read -r request; do
            completes=false
            case "$request" in
                *'"method":"initialize"'*) result='{}' ;;
                *'"method":"initialized"'*) continue ;;
                *'"method":"thread/start"'*)
                    printf 'start\n' >> "$CODEX_HOME/.fixture-recovery"
                    case "$account" in 31) result='{"thread":{"id":"fixture-s-47"}}' ;;
                    *) result=$(printf '{"thread":{"id":"fixture-s-%s"}}' "$account") ;; esac ;;
                *'"method":"thread/resume"'*)
                    printf 'resume\n' >> "$CODEX_HOME/.fixture-recovery"
                    session=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"threadId":"([[:alnum:]-]+)".*/\1/p')
                    [ -n "$session" ] || exit 4
                    result=$(printf '{"thread":{"id":"%s"}}' "$session") ;;
                *'"method":"thread/read"'*)
                    printf 'read\n' >> "$CODEX_HOME/.fixture-recovery"
                    result=$(printf '{"thread":{"id":"fixture-s-47","cwd":"%s","turns":[{"id":"fixture-interrupted-turn","status":"completed","items":[{"type":"agentMessage","text":"Recovered fixture result"}]}]}}' "$PWD") ;;
                *'"id":"saved-request"'*)
                    printf 'approval\n' >> "$CODEX_HOME/.fixture-recovery"
                    continue ;;
                *'"method":"fixture/owner"'*)
                    result=$(printf '{"owner":"fixture-a-%s"}' "$account") ;;
                *'"method":"account/read"'*)
                    subject=$(cat "$CODEX_HOME/.fixture-principal" 2>/dev/null) || subject="fixture-principal-$account"
                    result=$(printf '{"account":{"type":"chatgpt"},"userId":"%s"}' "$subject") ;;
                *'"method":"turn/start"'*)
                    printf 'sent\n' >> "$CODEX_HOME/.fixture-sends"
                    result='{"turn":{"id":"fixture-continued-turn"}}'
                    completes=true ;;
                *) exit 5 ;;
            esac
            request_id=$(printf '%s\n' "$request" | /usr/bin/sed -nE 's/.*"id":([[:digit:]]+)[,}].*/\1/p')
            [ -n "$request_id" ] || exit 6
            if [ "$completes" = true ]; then
                printf '%s\n' '{"method":"turn/started","params":{"threadId":"fixture-s-47","turn":{"id":"fixture-continued-turn"}}}'
            fi
            printf '{"id":%s,"result":%s}\n' "$request_id" "$result"
            if [ "$completes" = true ]; then
                printf '%s\n' '{"method":"turn/completed","params":{"threadId":"fixture-s-47","turn":{"id":"fixture-continued-turn","status":"completed"}}}'
            fi
        done
        """#
    }

    @MainActor
    private final class StartupProvider: ProviderSession {
        var onEvent: ((ProviderEvent) -> Void)?
        private(set) var isRunning = false
        private let identity: String
        private let pauses: Bool
        private var startup: CheckedContinuation<Void, Never>?
        private var startupObserver: CheckedContinuation<Void, Never>?

        init(identity: String, pauses: Bool = false) {
            self.identity = identity
            self.pauses = pauses
        }

        func start() async throws -> String {
            isRunning = true
            if pauses {
                await withCheckedContinuation {
                    startup = $0
                    startupObserver?.resume()
                    startupObserver = nil
                }
            }
            return identity
        }

        func waitForStart() async {
            if startup != nil { return }
            await withCheckedContinuation { startupObserver = $0 }
        }

        func finishStart() {
            startup?.resume()
            startup = nil
        }

        func stop() { isRunning = false }
        func send(_ input: TurnInput) async throws {}
        func interrupt() async {}
        func resolveApproval(_ requestID: String, optionID: String) {}
        func answerQuestion(_ requestID: String, answers: [String: [String]]) {}
        func compact() async throws {}
    }
}
