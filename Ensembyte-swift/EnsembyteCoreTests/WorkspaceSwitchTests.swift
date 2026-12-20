/**
 * [INPUT]: AutoSwitchAccountTests-এর আলাদা Codex হোম, CLI আর সংরক্ষিত চ্যাট।
 * [OUTPUT]: ম্যানুয়াল সুইচ, অটো সুইচ ও পুনরুদ্ধারে খালি ওয়ার্কস্পেসে পাঠানো ঠেকায়।
 * [POS]: সময়ভিত্তিক ব্যবহার আর সরাসরি ওয়ার্কস্পেস প্রত্যাখ্যানের পার্থক্য পরীক্ষা করে।
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

@MainActor
final class WorkspaceSwitchTests: XCTestCase {
    private typealias Fixture = AutoSwitchAccountTests.MultiAccountFixture
    private let refusal = "Your workspace is out of credits. Ask your workspace owner to refill in order to continue."

    private func stop(_ fixture: Fixture, error: String? = nil) async throws -> ThreadRuntime {
        fixture.app.settings.autoSwitchAccountOnLimit = false
        fixture.app.settings.autoContinueAfterLimit = false
        let runtime = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await runtime.codexSessionForVoice()
        fixture.persistSession(session, runtime: runtime)
        runtime.rehearseTurn("Review the migration")
        runtime.rehearse(.turnCompleted(status: .failed, error: error ?? refusal))
        let idle = await fixture.eventually { !runtime.isRunning && runtime.lastTurnHitLimit }
        XCTAssertTrue(idle)
        return runtime
    }

    private func shareWorkspace(_ fixture: Fixture) throws {
        let home = URL(fileURLWithPath: try XCTUnwrap(fixture.accounts[1].home))
        try Data("team-a\n".utf8).write(to: home.appending(path: ".fixture-workspace-id"))
    }

    func testManualSendRechecksCachedBlockedTarget() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0)])
        defer { fixture.cleanUp() }
        let source = try await stop(fixture)
        try fixture.setLimitReached(accountIndex: 1, limitReached: true)
        await fixture.app.providers.refreshAccount(fixture.accounts[1])
        XCTAssertTrue(fixture.app.providers.accountState(fixture.accounts[1].id).isExhausted)
        fixture.app.providers.useAccount(fixture.accounts[1], scopedThreadID: source.threadID)
        let submitted = ComposerDraft(text: "continue")
        source.draft = submitted
        source.send()
        XCTAssertTrue(source.isContinuingStoppedThread)
        let finished = await fixture.eventually { !source.isContinuingStoppedThread }
        XCTAssertTrue(finished)
        XCTAssertEqual(source.draft, submitted)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    func testManualSendRechecksSameDepletedWorkspace() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0)])
        defer { fixture.cleanUp() }
        try shareWorkspace(fixture)
        await fixture.app.providers.refreshAccounts(.codex)
        let source = try await stop(fixture)
        fixture.app.providers.useAccount(fixture.accounts[1], scopedThreadID: source.threadID)
        let submitted = ComposerDraft(text: "continue")
        source.draft = submitted
        source.send()
        XCTAssertTrue(source.isContinuingStoppedThread)
        let finished = await fixture.eventually { !source.isContinuingStoppedThread }
        XCTAssertTrue(finished)
        XCTAssertEqual(source.draft, submitted)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    func testManualSwitchRechecksWorkspaceBeforeSendingAndOnlyUsesDistinctTarget() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0), ("c", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        await app.providers.refreshAccounts(.codex)
        let source = try await stop(fixture)
        try shareWorkspace(fixture)
        let submitted = ComposerDraft(text: "continue")
        source.draft = submitted
        let blocked = await app.autoContinue.continueStoppedThread(source.threadID, on: fixture.accounts[1].id, submitting: submitted)
        XCTAssertNil(blocked)
        XCTAssertEqual(app.threads.count, 1)
        XCTAssertNil(source.continuationCheckpoint?.approvedHandoff)
        XCTAssertEqual(source.draft, submitted)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        let result = await app.autoContinue.continueStoppedThread(source.threadID, on: fixture.accounts[2].id, submitting: submitted)
        let destination = app.runtime(for: try XCTUnwrap(result))
        let done = await fixture.eventually { !destination.isRunning && destination.turns.last?.status == .completed }
        XCTAssertTrue(done)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)
    }

    func testManualSwitchRejectsNewlyBlockedDestinationEvenWithCachedFullAllowance() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        await app.providers.refreshAccounts(.codex)
        let source = try await stop(fixture)
        try fixture.setLimitReached(accountIndex: 1, limitReached: true)
        let result = await app.autoContinue.continueStoppedThread(source.threadID, on: fixture.accounts[1].id)
        XCTAssertNil(result)
        XCTAssertNil(source.continuationCheckpoint?.approvedHandoff)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
    }

    func testManualSwitchDoesNotTrustAnInFlightReadFromBeforeTheClick() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        let source = try await stop(fixture)
        let target = fixture.accounts[1]
        let home = URL(fileURLWithPath: try XCTUnwrap(target.home))
        let gate = home.appending(path: ".hold-usage-read")
        let started = home.appending(path: ".usage-read-started")
        try Data().write(to: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let prior = Task { await app.providers.refreshAccount(target) }
        let reading = await fixture.eventually { FileManager.default.fileExists(atPath: started.path) }
        XCTAssertTrue(reading)
        try fixture.setLimitReached(accountIndex: 1, limitReached: true)
        let handoff = Task { await app.autoContinue.continueStoppedThread(source.threadID, on: target.id) }
        let busy = await fixture.eventually { app.autoContinue.isHandoffInFlight(for: source.threadID) }
        XCTAssertTrue(busy)
        try FileManager.default.removeItem(at: gate)
        await prior.value
        let result = await handoff.value
        XCTAssertNil(result)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        XCTAssertTrue(app.providers.accountState(target.id).isLimitReached)
    }

    func testUsageWindowLimitDoesNotDisqualifyOtherMembersOfSameWorkspace() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 100), ("b", 0)])
        defer { fixture.cleanUp() }
        try shareWorkspace(fixture)
        let app = fixture.app
        await app.providers.refreshAccounts(.codex)
        let source = try await stop(fixture, error: "Usage limit reached")
        let result = await app.autoContinue.continueStoppedThread(source.threadID, on: fixture.accounts[1].id)
        let destination = app.runtime(for: try XCTUnwrap(result))
        let done = await fixture.eventually { !destination.isRunning && destination.turns.last?.status == .completed }
        XCTAssertTrue(done)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 1)
    }

    func testAutomaticSwitchWaitsForPreRefusalReadThenSelectsDifferentWorkspace() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0), ("c", 12)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        app.settings.autoSwitchAccountOnLimit = true
        app.settings.autoContinueAfterLimit = false
        let source = try await fixture.makeRuntime(account: fixture.accounts[0])
        let session = try await source.codexSessionForVoice()
        fixture.persistSession(session, runtime: source)
        let target = fixture.accounts[1]
        let home = URL(fileURLWithPath: try XCTUnwrap(target.home))
        let gate = home.appending(path: ".hold-usage-read")
        let started = home.appending(path: ".usage-read-started")
        try Data().write(to: gate)
        defer { try? FileManager.default.removeItem(at: gate) }
        let prior = Task { await app.providers.refreshAccount(target) }
        let reading = await fixture.eventually { FileManager.default.fileExists(atPath: started.path) }
        XCTAssertTrue(reading)
        try shareWorkspace(fixture)
        source.rehearseTurn("Review the migration")
        source.rehearse(.turnCompleted(status: .failed, error: refusal))
        let checking = await fixture.eventually { app.autoContinue.autoSwitchRefreshCounts[.codex] == 1 }
        XCTAssertTrue(checking)
        try FileManager.default.removeItem(at: gate)
        await prior.value
        let done = await fixture.eventually { !source.isRunning && source.turns.last?.status == .completed }
        XCTAssertTrue(done)
        XCTAssertEqual(source.thread?.providerAccountID, fixture.accounts[2].id)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 2), 1)
    }

    func testReconcileKeepsSameWorkspaceDraftUnsentAfterFreshLogin() async throws {
        for sameThread in [false, true] {
            let fixture = try Fixture(accountSpecs: [("a", 0), ("b", 0)])
            defer { fixture.cleanUp() }
            try shareWorkspace(fixture)
            let app = fixture.app
            let source = try await stop(fixture)
            let owner = try XCTUnwrap(source.continuationOwner)
            var checkpoint = ContinuationCheckpoint(
                id: UUID(), sourceTurnID: try XCTUnwrap(source.turns.last?.id), provider: .codex,
                accountID: owner.accountID, providerSessionID: owner.providerSessionID, waitDeadline: nil,
                expiresAt: nil, principal: owner.principal
            )
            let intent = try XCTUnwrap(ContinuationHandoffIntent(
                sourceThreadID: source.threadID, sourceCheckpointID: checkpoint.id,
                destinationThreadID: sameThread ? source.threadID : UUID(), destinationAccountID: fixture.accounts[1].id,
                destinationProvider: .codex, draftText: "Resume migration", autoStart: true,
                visitedAccountIDs: [fixture.accounts[0].id]
            ))
            XCTAssertNotNil(checkpoint.approveHandoff(intent, expectedOwner: owner))
            let saved = await source.writeContinuation(checkpoint, replacing: source.continuationCheckpoint)
            XCTAssertTrue(saved)
            app.settings.autoSwitchAccountOnLimit = true
            await app.autoContinue.reconcile([source.threadID])
            await app.autoContinue.reconcile([source.threadID], afterWake: true)
            let destination = app.runtime(for: intent.destinationThreadID)
            XCTAssertTrue(destination.hasHandoffDraft)
            XCTAssertEqual(destination.draft.text, intent.draftText)
            XCTAssertEqual(destination.turns.count, sameThread ? 1 : 0)
            XCTAssertEqual(try fixture.sentTurns(accountIndex: 1), 0)
        }
    }

    func testRestoredWorkspaceRefusalDoesNotRetryAtUsageWindowDeadline() async throws {
        let fixture = try Fixture(accountSpecs: [("a", 0)])
        defer { fixture.cleanUp() }
        let app = fixture.app
        let source = try await stop(fixture)
        let owner = try XCTUnwrap(source.continuationOwner)
        XCTAssertNotNil(owner.principal)
        let checkpoint = ContinuationCheckpoint(
            id: UUID(), sourceTurnID: try XCTUnwrap(source.turns.last?.id), provider: .codex,
            accountID: owner.accountID, providerSessionID: owner.providerSessionID, waitDeadline: .now,
            expiresAt: Date.now.addingTimeInterval(600), principal: owner.principal
        )
        let saved = await source.writeContinuation(checkpoint, replacing: source.continuationCheckpoint)
        XCTAssertTrue(saved)
        app.settings.autoContinueAfterLimit = true
        await app.autoContinue.reconcile([source.threadID], afterWake: true)
        let settled = await fixture.eventually { !app.autoContinue.hasPendingWork(for: source.threadID) && !source.isRunning }
        XCTAssertTrue(settled)
        XCTAssertEqual(source.turns.count, 1)
        XCTAssertEqual(try fixture.sentTurns(accountIndex: 0), 0)
        XCTAssertNil(app.autoContinue.resumesAt[source.threadID])
    }
}
