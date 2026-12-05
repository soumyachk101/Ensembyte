/**
 * [INPUT]: Uses the turn terminal gate, session generation coordinator, ThreadRuntime, and scroll activity with synthetic events.
 * [OUTPUT]: Exercises ownership, interrupted turn reads, saved approvals, delivery from retired sessions, scroll-wake flush waits, and teardown buffer preservation.
 * [POS]: Tests app runtime lifecycle and stream pacing contracts without spawning a provider subprocess.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest

@testable import Ensembyte

final class RuntimeLifecycleTests: XCTestCase {
    func testTerminalClaimRequiresCurrentOrExplicitlyInterruptedRunningTurn() {
        let current = UUID()
        let old = UUID()
        var gate = RuntimeTerminalGate()
        XCTAssertFalse(gate.claim(old, active: current, storedStatus: .running))
        XCTAssertFalse(gate.claim(old, active: nil, storedStatus: .completed))
        XCTAssertTrue(gate.claim(current, active: current, storedStatus: .running))
        XCTAssertFalse(gate.claim(current, active: current, storedStatus: .running))
        gate.release(current)
        XCTAssertFalse(gate.claim(current, active: nil, storedStatus: .interrupted))
    }

    func testTerminalGateRejectsCompletedTurnAfterClaimRelease() {
        let turn = UUID()
        var gate = RuntimeTerminalGate()
        XCTAssertTrue(gate.claim(turn, active: nil, storedStatus: .running))
        gate.release(turn)
        XCTAssertFalse(gate.claim(turn, active: nil, storedStatus: .completed))
    }

    @MainActor
    func testRetiringSessionStopsForwardingOldEventsBeforeNextSession() {
        let generation = RuntimeSessionCoordinator()
        var deliveries = 0
        let obsolete = generation.observe { _ in deliveries += 1 }
        obsolete(.turnStarted(providerTurnID: nil))
        generation.invalidate()
        obsolete(.turnStarted(providerTurnID: nil))
        let active = generation.observe { _ in deliveries += 1 }
        obsolete(.turnStarted(providerTurnID: nil))
        active(.turnStarted(providerTurnID: nil))

        XCTAssertEqual(deliveries, 2)
    }

    @MainActor
    func testRetiringAStartingProviderRejectsItsLateSessionIdentity() async throws {
        let coordinator = RuntimeSessionCoordinator()
        let provider = PausedProvider()
        coordinator.session = provider
        let startup = Task { try await coordinator.start(provider) }
        while provider.pending == nil { await Task.yield() }
        XCTAssertTrue(coordinator.isStarting)
        coordinator.release(stop: true)
        provider.completeStart()
        do {
            _ = try await startup.value
            XCTFail("Retired providers cannot publish a resumed identity.")
        } catch is CancellationError {}
        XCTAssertNil(coordinator.session)
        XCTAssertFalse(coordinator.isStarting)
        XCTAssertEqual(provider.stopCount, 1)
        try await coordinator.waitForReplacedSessions()
        XCTAssertEqual(provider.waitCount, 1)
    }

    func testLegacyThreadDecodesWithoutRecoveryEvidence() throws {
        let threadID = UUID()
        let projectID = UUID()
        let data = Data("""
        {"id":"\(threadID)","projectID":"\(projectID)","providerSessionID":"legacy-session"}
        """.utf8)
        let thread = try JSONDecoder.storage.decode(ChatThread.self, from: data)
        XCTAssertEqual(thread.providerSessionID, "legacy-session")
        XCTAssertNil(thread.providerInterruptions)
    }

    @MainActor
    func testRecoveredTurnReadCannotPublishAfterItsGenerationIsRetired() async throws {
        let coordinator = RuntimeSessionCoordinator()
        let provider = PausedProvider()
        provider.isRunning = true
        coordinator.session = provider
        let generation = coordinator.epoch
        let read = Task {
            try await coordinator.readInterruptedTurn(using: provider, generation: generation, turnID: "saved-turn")
        }
        while provider.pendingRead == nil { await Task.yield() }
        coordinator.invalidate()
        provider.pendingRead?.resume(returning: ProviderTurnObservation(status: .completed, lastAgentMessage: "late"))
        do {
            _ = try await read.value
            XCTFail("The retired generation returned a completion.")
        } catch is CancellationError {}
        XCTAssertNil(provider.pending)
        XCTAssertEqual(provider.sendCount, 0)
        XCTAssertEqual(provider.resolutionCount, 0)
        XCTAssertEqual(provider.stopCount, 0)
    }

    func testSavedApprovalCanBeInspectedButOnlyFreshMatchingRequestCanBeConsumed() {
        let option = ApprovalRequest.Option(id: "allow", title: "Allow", role: .approve)
        let request = ApprovalRequest(id: "1", kind: .tool, title: "Fixture",
                                      detail: nil, reason: nil, options: [option], toolItemID: nil)
        let turn = UUID()
        let saved = SavedProviderApproval(id: request.id, title: request.title)
        var pending = RuntimeRequests()
        XCTAssertFalse(pending.consume(request, option: option, owner: .init(generation: 1, turnID: turn)))
        pending.publish(request, owner: .init(generation: 1, turnID: turn))
        XCTAssertFalse(pending.consume(request, option: option, owner: .init(generation: 2, turnID: turn)))
        XCTAssertFalse(pending.consume(request, option: option, owner: .init(generation: 1, turnID: UUID())))
        XCTAssertTrue(pending.consume(request, option: option, owner: .init(generation: 1, turnID: turn)))
        XCTAssertEqual(saved.title, "Fixture")
    }

    func testApprovalIsConsumedOnceAndRequiresAnOfferedOption() {
        let allowed = ApprovalRequest.Option(id: "allow", title: "Allow", role: .approve)
        let unrelated = ApprovalRequest.Option(id: "other", title: "Other", role: .approve)
        let request = ApprovalRequest(id: "1", kind: .tool, title: "Fixture",
                                      detail: nil, reason: nil, options: [allowed], toolItemID: nil)
        var pending = RuntimeRequests()
        pending.publish(request)
        XCTAssertFalse(pending.consume(request, option: unrelated))
        XCTAssertEqual(pending.approvals.count, 1)
        XCTAssertTrue(pending.consume(request, option: allowed))
        XCTAssertFalse(pending.consume(request, option: allowed))
    }

    func testReplacedRequestAndClearedQuestionCannotBeAnswered() {
        let option = ApprovalRequest.Option(id: "allow", title: "Allow", role: .approve)
        let previous = ApprovalRequest(id: "1", kind: .tool, title: "Previous",
                                       detail: nil, reason: nil, options: [option], toolItemID: nil)
        var replacement = previous
        replacement.title = "Replacement"
        let question = QuestionRequest(id: "2", questions: [])
        var pending = RuntimeRequests()
        pending.publish(previous)
        pending.publish(replacement)
        pending.publish(question)
        XCTAssertFalse(pending.consume(previous, option: option))
        XCTAssertTrue(pending.consume(replacement, option: option))
        pending.clear()
        XCTAssertFalse(pending.consume(question))
    }

    func testContinuationRecordsDeliveryOnlyInItsSessionGeneration() {
        var delivery = RuntimeContinuationDelivery()
        XCTAssertTrue(delivery.isPending)
        delivery.didSend(epoch: 2, currentEpoch: 3)
        XCTAssertTrue(delivery.isPending)
        delivery.didSend(epoch: 3, currentEpoch: 3)
        XCTAssertFalse(delivery.isPending)
        delivery.reset()
        XCTAssertTrue(delivery.isPending)
    }

    func testStreamBatchesPreserveCoalescingAndToolText() {
        var stream = RuntimeStreamBuffer()
        stream.append(id: "reply", kind: .message, text: "first", existingBytes: 5)
        stream.append(id: "reply", kind: .message, text: " next", existingBytes: 5)
        stream.append(id: "tool", kind: .toolOutput, text: "a—b", existingBytes: 0)
        XCTAssertEqual(stream.peakProseBytes, 15)
        let deltas = stream.drain()
        XCTAssertEqual(deltas["reply"]?.text, "first next")
        XCTAssertEqual(deltas["tool"]?.text, "a—b")
        XCTAssertTrue(stream.drain().isEmpty)
        XCTAssertEqual(stream.peakProseBytes, 0)
        stream.forgetRow("reply")
        stream.append(id: "reply", kind: .message, text: "new", existingBytes: 0)
        XCTAssertEqual(stream.peakProseBytes, 3)
    }

    func testStreamPacingPreservesByteBoundariesAndScrollingBudget() {
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 0, scrolling: false), 16)
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 8_191, scrolling: false), 16)
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 8_192, scrolling: false), 45)
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 65_535, scrolling: false), 45)
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 65_536, scrolling: false), 90)
        XCTAssertEqual(RuntimeStreamPacing.flushDelay(proseBytes: 65_536, scrolling: true), 160)
    }

    func testScrollWakeWaitsOutTheIntervalThenFlushes() {
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .milliseconds(16), proseBytes: 0, scrolling: true),
            .milliseconds(144)
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .milliseconds(16), proseBytes: 65_536, scrolling: true),
            .milliseconds(144)
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .milliseconds(159), proseBytes: 0, scrolling: true),
            .milliseconds(1)
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .milliseconds(160), proseBytes: 0, scrolling: true),
            .zero
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .seconds(1), proseBytes: 0, scrolling: true),
            .zero
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .zero, proseBytes: 0, scrolling: false),
            .zero
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(elapsed: .milliseconds(16), proseBytes: 0, scrolling: false),
            .zero
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(
                elapsed: .milliseconds(16), proseBytes: 0, scrolling: true, headDelayMilliseconds: 200
            ),
            .milliseconds(184)
        )
        XCTAssertEqual(
            RuntimeStreamPacing.remainingScrollWait(
                elapsed: .milliseconds(16), proseBytes: 0, scrolling: true, headDelayMilliseconds: -40
            ),
            .milliseconds(144)
        )
    }

    @MainActor
    func testHeadStreamLoadExpiresQuietHeadsAtTheSameTwoSecondBoundary() {
        let first = NSObject()
        let second = NSObject()
        let firstID = ObjectIdentifier(first)
        let secondID = ObjectIdentifier(second)
        let start = ContinuousClock.now
        let load = RuntimeHeadStreamLoad()
        XCTAssertEqual(load.flushDelay(at: start), 45)
        load.noteStreaming(firstID, at: start)
        load.noteStreaming(firstID, at: start.advanced(by: .milliseconds(100)))
        XCTAssertEqual(load.flushDelay(at: start.advanced(by: .milliseconds(100))), 70)
        load.noteStreaming(secondID, at: start.advanced(by: .seconds(1)))
        XCTAssertEqual(load.flushDelay(at: start.advanced(by: .milliseconds(2_099))), 140)
        XCTAssertEqual(load.flushDelay(at: start.advanced(by: .milliseconds(2_100))), 70)
        XCTAssertEqual(load.flushDelay(at: start.advanced(by: .seconds(3))), 45)
    }

    func testRecoveredApprovalProjectionUsesTurnEvidenceAndIgnoresActiveAndMissingTurns() {
        let active = TurnRecord(index: 0)
        let legacy = TurnRecord(index: 1)
        var committed = TurnRecord(index: 2)
        committed.providerInterruption = .init(approvals: [.init(id: "saved", title: "Tool approval")])
        let retired = UUID()
        let perThread: [UUID: ProviderInterruption] = [
            active.id: .init(approvals: [.init(id: "active", title: "Command approval")]),
            legacy.id: .init(approvals: [.init(id: "legacy", title: "Plan approval")]),
            committed.id: .init(approvals: [.init(id: "superseded", title: "Command approval")]),
            retired: .init(approvals: [.init(id: "missing", title: "Command approval")]),
        ]
        let result = RuntimeSavedProviderRequests.recoveredApprovals(
            turns: [active, legacy, committed], excluding: active.id, legacy: perThread
        )
        XCTAssertEqual(Set(result.map(\.id)), ["legacy", "saved"])
        committed.providerInterruption = .init()
        XCTAssertEqual(RuntimeSavedProviderRequests.recoveredApprovals(
            turns: [committed], excluding: nil, legacy: perThread
        ), [])
    }

    func testSavedApprovalEvidenceReplacesAnIDWithoutRetainingRequestText() {
        let request = ApprovalRequest(id: "request", kind: .tool, title: "Synthetic private title",
                                      detail: "Synthetic private detail", reason: "Synthetic private reason",
                                      options: [], toolItemID: nil)
        let previous = ProviderInterruption(approvals: [.init(id: "request", title: "Obsolete title"),
                                                       .init(id: "other", title: "Plan approval")])
        let recorded = RuntimeSavedProviderRequests.recording(request, in: previous)
        XCTAssertEqual(recorded.approvals, [.init(id: "other", title: "Plan approval"),
                                           .init(id: "request", title: "Tool approval")])
        XCTAssertNil(RuntimeSavedProviderRequests.removing("missing", from: recorded))
        XCTAssertEqual(RuntimeSavedProviderRequests.removing("request", from: recorded)?.approvals,
                       [.init(id: "other", title: "Plan approval")])
    }

    func testTranscriptPositionsKeepStoredRowsAndInterpolateNewRows() {
        let existing: [String: Double] = ["before": 6, "after": 12]
        let positions = RuntimeTranscriptPositions.filling(["first", "before", "new", "after", "last"], existing: existing)
        XCTAssertEqual(positions, ["first": 3, "before": 6, "new": 9, "after": 12, "last": 13])
    }

    func testCompletionCannotFinalizeTheNextTurnOrAStartingTurn() {
        let earlier = UUID()
        let active = UUID()
        XCTAssertFalse(RuntimeTerminalGate.matchesCompletion(
            .client(earlier), active: active, providerTurnID: "provider-current", isRunning: true
        ))
        XCTAssertFalse(RuntimeTerminalGate.matchesCompletion(
            .provider("provider-previous"), active: active, providerTurnID: "provider-current", isRunning: true
        ))
        XCTAssertFalse(RuntimeTerminalGate.matchesCompletion(nil, active: active, providerTurnID: nil, isRunning: false))
        XCTAssertTrue(RuntimeTerminalGate.matchesCompletion(
            .provider("provider-current"), active: active, providerTurnID: "provider-current", isRunning: true
        ))
        XCTAssertTrue(RuntimeTerminalGate.matchesCompletion(.client(active), active: active, providerTurnID: nil, isRunning: true))
    }

    func testAcceptedTerminalEventRemainsReservedBeforeTheFinalizerRuns() {
        let turn = UUID()
        let next = UUID()
        var gate = RuntimeTerminalGate()
        XCTAssertTrue(gate.reserveDelivery(turn))
        XCTAssertTrue(gate.isPreparingTerminalWork(for: turn))
        XCTAssertFalse(gate.reserveDelivery(turn))
        XCTAssertTrue(gate.claim(turn, active: turn, storedStatus: .running))
        XCTAssertTrue(gate.isPreparingTerminalWork(for: nil))
        gate.release(turn)
        XCTAssertFalse(gate.isPreparingTerminalWork(for: nil))
        XCTAssertFalse(gate.isPreparingTerminalWork(for: next))
        XCTAssertTrue(gate.reserveDelivery(next))
    }

    func testTwoThousandTurnCompletionsCannotClaimAnotherTurn() async {
        let mismatches = await withTaskGroup(of: Int.self, returning: Int.self) { group in
            for _ in 0..<2_000 {
                group.addTask {
                    let old = UUID()
                    let active = UUID()
                    var gate = RuntimeTerminalGate()
                    guard !RuntimeTerminalGate.matchesCompletion(.client(old), active: active, providerTurnID: nil, isRunning: true),
                          RuntimeTerminalGate.matchesCompletion(.client(active), active: active, providerTurnID: nil, isRunning: true),
                          gate.reserveDelivery(active), !gate.reserveDelivery(active),
                          gate.claim(active, active: active, storedStatus: .running),
                          !gate.claim(active, active: active, storedStatus: .running) else { return 1 }
                    return 0
                }
            }
            var total = 0
            for await mismatch in group { total += mismatch }
            return total
        }
        XCTAssertEqual(mismatches, 0)
    }

    @MainActor
    func testBufferedStreamDeltasArePreservedAcrossCancellationAndTeardown() async throws {
        let model = AppModel()
        let thread = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        let runtime = model.runtime(for: thread.id)
        await runtime.ensureLoaded()
        let timelineID = UUID()
        let reporter = ActiveScrollReporter()
        ScrollActivity.shared.setScrolling(true, timeline: timelineID, reporter: reporter)
        defer {
            ScrollActivity.shared.setScrolling(false, timeline: timelineID)
            runtime.cancelPersistence()
            runtime.stopSession()
            Storage.deleteDocument(thread.id)
        }

        runtime.rehearseTurn("Prompt")
        runtime.rehearse(.messageDelta(id: "reply-1", text: "Hello"))
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Hello")
        runtime.saveNow()
        for _ in 0..<100 where runtime.unsavedSnapshot() != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(runtime.unsavedSnapshot())

        // Second delta lands within the 160ms scroll pacing window so it stays buffered in streamBuffer.
        runtime.rehearse(.messageDelta(id: "reply-1", text: " middle"))
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Hello")
        XCTAssertFalse(runtime.holdsOnlyPersistedState)

        // Direct saveNow() must flush buffered stream text even if saveRevision matched lastSavedRevision.
        runtime.saveNow()
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Hello middle")
        for _ in 0..<100 where runtime.unsavedSnapshot() != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(runtime.unsavedSnapshot())

        // Third delta stays buffered until teardown cancellation.
        runtime.rehearse(.messageDelta(id: "reply-1", text: " world"))
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Hello middle")

        // Simulate AppModel.saveBeforeQuit() teardown while flushTask is still pending.
        runtime.cancelPersistence()
        runtime.stopSession()
        let snapshot = try XCTUnwrap(
            runtime.unsavedSnapshot(),
            "Teardown must preserve buffered stream text even when an earlier flush was already saved."
        )
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Hello middle world")
        let savedItem = snapshot.head.items.first { $0.id == "reply-1" }
        guard case .assistant(let savedMessage)? = savedItem?.content else {
            return XCTFail("Expected saved assistant item for reply-1")
        }
        XCTAssertEqual(savedMessage.text, "Hello middle world")
    }

    @MainActor
    func testRetiredSessionCannotMutateTranscriptRowsAndPreservesAcceptedBuffer() async throws {
        let model = AppModel()
        let thread = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        let runtime = model.runtime(for: thread.id)
        await runtime.ensureLoaded()
        defer {
            runtime.cancelPersistence()
            runtime.stopSession()
            Storage.deleteDocument(thread.id)
        }

        let retired = PausedProvider()
        retired.isRunning = true
        runtime.observe(retired)
        runtime.rehearseTurn("Prompt")
        retired.onEvent?(.messageDelta(id: "reply-1", text: "Accepted"))
        retired.onEvent?(.messageDelta(id: "reply-1", text: " tail"))
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Accepted")

        runtime.stopSession()
        retired.onEvent?(.messageDelta(id: "reply-1", text: " ROGUE"))
        retired.onEvent?(.messageDelta(id: "reply-2", text: "STALE ROW"))
        retired.onEvent?(.turnCompleted(status: .failed, error: "stale error", identity: nil))
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "Accepted tail")
        XCTAssertNil(runtime.entries.first { $0.id == "reply-2" })
        XCTAssertFalse(runtime.entries.contains {
            if case .notice(let notice) = $0.item.content { return notice.message.contains("stale error") }
            return false
        })
    }

    @MainActor
    func testDelayedScrollAwareFlushingDoesNotStarveActiveStream() async throws {
        let model = AppModel()
        let thread = ChatThread(projectID: UUID(), provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(thread)
        let runtime = model.runtime(for: thread.id)
        await runtime.ensureLoaded()
        let timelineID = UUID()
        let reporter = ActiveScrollReporter()
        ScrollActivity.shared.setScrolling(true, timeline: timelineID, reporter: reporter)
        defer {
            ScrollActivity.shared.setScrolling(false, timeline: timelineID)
            runtime.cancelPersistence()
            runtime.stopSession()
            Storage.deleteDocument(thread.id)
        }

        runtime.rehearseTurn("Prompt")
        runtime.rehearse(.messageDelta(id: "reply-1", text: "First"))
        XCTAssertEqual(assistantText(in: runtime, id: "reply-1"), "First")

        runtime.rehearse(.messageDelta(id: "reply-1", text: " delayed"))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(
            assistantText(in: runtime, id: "reply-1"), "First",
            "Scroll-aware pacing should keep the delta buffered past the 16ms idle interval while scrolling."
        )

        for _ in 0..<20 where assistantText(in: runtime, id: "reply-1") != "First delayed" {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(
            assistantText(in: runtime, id: "reply-1"), "First delayed",
            "Delayed scroll-aware flushing must still drain buffered text without starving the stream."
        )
    }

    @MainActor
    private func assistantText(in runtime: ThreadRuntime, id: String) -> String? {
        guard let entry = runtime.entries.first(where: { $0.id == id }),
              case .assistant(let message) = entry.item.content else { return nil }
        return message.text
    }

    @MainActor
    private final class ActiveScrollReporter: ScrollActivityReporter {
        var isScrollingNow = true
    }

    @MainActor
    private final class PausedProvider: ProviderSession {
        var onEvent: ((ProviderEvent) -> Void)?
        var isRunning = false
        private(set) var pending: CheckedContinuation<String, Never>?
        private(set) var stopCount = 0
        private(set) var waitCount = 0

        func start() async throws -> String { await withCheckedContinuation { pending = $0 } }
        var pendingRead: CheckedContinuation<ProviderTurnObservation?, Never>?
        private(set) var sendCount = 0
        private(set) var resolutionCount = 0

        func readInterruptedTurn(_ turnID: String) async throws -> ProviderTurnObservation? {
            await withCheckedContinuation { pendingRead = $0 }
        }

        func send(_ input: TurnInput) async throws { sendCount += 1 }
        func interrupt() async {}
        func resolveApproval(_ requestID: String, optionID: String) { resolutionCount += 1 }
        func answerQuestion(_ requestID: String, answers: [String: [String]]) {}
        func compact() async throws {}
        func stop() { stopCount += 1 }
        func stopAndWait(timeout: TimeInterval) async { waitCount += 1 }

        func completeStart() {
            pending?.resume(returning: "fixture-late-session")
            pending = nil
        }
    }
}
