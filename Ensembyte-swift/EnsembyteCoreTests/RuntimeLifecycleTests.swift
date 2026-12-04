/**
 * [INPUT]: Uses the turn terminal gate and the session generation coordinator with synthetic events.
 * [OUTPUT]: Exercises ownership, interrupted turn reads, saved approvals, and delivery from retired sessions.
 * [POS]: Tests app runtime state without instantiating AppModel or a provider subprocess.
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
