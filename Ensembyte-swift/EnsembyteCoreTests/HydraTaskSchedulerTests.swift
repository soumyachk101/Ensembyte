/**
 * [INPUT]: Uses HydraTaskScheduler and ProviderKind from Ensembyte.
 * [OUTPUT]: Provides XCTest fixtures for graph admission, resource limits, and attempt transitions.
 * [POS]: Exercises the scheduler with synthetic provider outcomes and a fixed clock.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import XCTest
@testable import Ensembyte

final class HydraTaskSchedulerTests: XCTestCase {
    private typealias Scheduler = HydraTaskScheduler

    private let now = Date(timeIntervalSinceReferenceDate: 63)

    func testForwardReferencesAndDeclarationOrderAmongReadyTasks() throws {
        var scheduler = try makeScheduler([
            task("first", dependencies: ["prepare"]),
            task("prepare"),
            task("last")
        ], heads: 1)

        let prepare = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(prepare.task.id, "prepare")
        XCTAssertTrue(scheduler.reserveReady(at: now).isEmpty)
        XCTAssertTrue(scheduler.hasPendingTasks)
        succeed(prepare, in: &scheduler)

        let first = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(first.task.id, "first")
        succeed(first, in: &scheduler)

        let last = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(last.task.id, "last")
        succeed(last, in: &scheduler)
        XCTAssertFalse(scheduler.hasPendingTasks)
    }

    func testInvalidGraphIsRejectedBeforeAnyReservation() {
        let invalidGraphs: [([Scheduler.TaskSpec], Scheduler.ValidationError)] = [
            ([task(" ")], .invalidTaskID(" ")),
            ([task("independent"), task("same"), task("same")], .duplicateTaskID("same")),
            ([task("independent"), task("a", dependencies: ["missing"])],
             .unknownDependency(taskID: "a", dependencyID: "missing")),
            ([task("a", dependencies: ["a"])], .selfDependency("a")),
            ([task("a", dependencies: ["b", "b"]), task("b")],
             .duplicateDependency(taskID: "a", dependencyID: "b")),
            ([task("independent"), task("a", dependencies: ["b"]),
              task("b", dependencies: ["c"]), task("c", dependencies: ["a"])], .dependencyCycle),
            ([task("a", cpu: 0)], .invalidTaskResources("a")),
            ([task("a", memory: -1)], .invalidTaskResources("a")),
            ([task("a", retries: -1)], .invalidRetryLimit("a"))
        ]

        for (tasks, error) in invalidGraphs {
            XCTAssertThrowsError(try makeScheduler(tasks)) {
                XCTAssertEqual($0 as? Scheduler.ValidationError, error)
            }
        }
        XCTAssertThrowsError(try Scheduler(
            tasks: [task("a")],
            limits: .init(heads: 1, cpuUnits: 4, memoryUnits: 4, providerHeads: [.codex: -1])
        )) {
            XCTAssertEqual($0 as? Scheduler.ValidationError, .invalidLimits)
        }
    }

    func testFitAndSkipKeepsTemporarilyOversizedTasksWaiting() throws {
        var scheduler = try makeScheduler([
            task("first", cpu: 2, memory: 2),
            task("large", cpu: 3, memory: 3),
            task("small"),
            task("memory-heavy", memory: 2)
        ], heads: 4, cpu: 3, memory: 3)

        let batch = scheduler.reserveReady(at: now)
        XCTAssertEqual(batch.map(\.task.id), ["first", "small"])
        XCTAssertEqual(scheduler.reservedUsage,
                       .init(heads: 2, cpuUnits: 3, memoryUnits: 3, providerHeads: [.codex: 2]))
        XCTAssertEqual(scheduler.state(of: "large"), .waiting(retryAt: nil))

        for reservation in batch {
            succeed(reservation, in: &scheduler)
        }
        let large = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(large.task.id, "large")
        succeed(large, in: &scheduler)
        XCTAssertEqual(scheduler.reserveReady(at: now).map(\.task.id), ["memory-heavy"])
    }

    func testFinalFailureBlocksTransitiveDescendantsAndKeepsIndependentWork() throws {
        var scheduler = try makeScheduler([
            task("grandchild", dependencies: ["child"]),
            task("child", dependencies: ["root", "independent"]),
            task("root"),
            task("independent")
        ])
        let batch = scheduler.reserveReady(at: now)
        XCTAssertEqual(batch.map(\.task.id), ["root", "independent"])
        let root = try XCTUnwrap(batch.first)
        let independent = try XCTUnwrap(batch.last)
        XCTAssertTrue(scheduler.markStarted(root.attemptID))
        XCTAssertTrue(scheduler.markStarted(independent.attemptID))
        let measured = Scheduler.Measurements(elapsed: 2, tokens: 14, costUSD: nil)

        XCTAssertTrue(scheduler.complete(root.attemptID, with: .failed(reason: "provider failed", measurements: measured)))

        XCTAssertEqual(scheduler.state(of: "root"), .failed(reason: "provider failed", measurements: measured))
        XCTAssertEqual(scheduler.state(of: "child"), .blocked(prerequisite: "root"))
        XCTAssertEqual(scheduler.state(of: "grandchild"), .blocked(prerequisite: "root"))
        XCTAssertEqual(scheduler.state(of: "independent"), .running(independent.attemptID))
        XCTAssertEqual(scheduler.reservedUsage.heads, 1)
        XCTAssertTrue(scheduler.complete(independent.attemptID, with: .succeeded()))
        XCTAssertEqual(scheduler.state(of: "independent"), .succeeded(measurements: nil))
        XCTAssertFalse(scheduler.hasPendingTasks)
    }

    func testBoundedPreStartRetriesKeepTaskIDAndIgnoreObsoleteCompletions() throws {
        var scheduler = try makeScheduler([
            task("prepare", retries: 1),
            task("follow-up", dependencies: ["prepare"])
        ])
        let first = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        let retryAt = now.addingTimeInterval(5)

        XCTAssertTrue(scheduler.complete(first.attemptID, with: .failedBeforeProviderWork(reason: "setup", retryAt: retryAt)))
        XCTAssertFalse(scheduler.complete(first.attemptID, with: .failed(reason: "duplicate")))
        XCTAssertEqual(scheduler.state(of: "prepare"), .waiting(retryAt: retryAt))
        XCTAssertEqual(scheduler.state(of: "follow-up"), .waiting(retryAt: nil))
        XCTAssertEqual(scheduler.reservedUsage, .init())
        XCTAssertEqual(scheduler.nextRetryDate(after: now), retryAt)
        XCTAssertTrue(scheduler.reserveReady(at: now.addingTimeInterval(4)).isEmpty)

        let retry = try XCTUnwrap(scheduler.reserveReady(at: retryAt).first)
        XCTAssertEqual(retry.task.id, first.task.id)
        XCTAssertNotEqual(retry.attemptID, first.attemptID)
        XCTAssertFalse(scheduler.markStarted(first.attemptID))
        XCTAssertFalse(scheduler.complete(first.attemptID, with: .succeeded()))
        XCTAssertEqual(scheduler.state(of: "prepare"), .reserved(retry.attemptID))
        XCTAssertTrue(scheduler.complete(retry.attemptID, with: .failedBeforeProviderWork(reason: "setup again", retryAt: retryAt)))
        XCTAssertEqual(scheduler.state(of: "prepare"), .failed(reason: "setup again", measurements: nil))
        XCTAssertEqual(scheduler.state(of: "follow-up"), .blocked(prerequisite: "prepare"))
        XCTAssertNil(scheduler.nextRetryDate(after: now))
        XCTAssertFalse(scheduler.hasPendingTasks)
    }

    func testStartAndCompletionRequireCurrentAttemptAndValidTransition() throws {
        var scheduler = try makeScheduler([task("work", retries: 2)])
        var otherRun = try makeScheduler([task("work", retries: 2)])
        let work = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        let other = try XCTUnwrap(otherRun.reserveReady(at: now).first)

        XCTAssertNotEqual(work.attemptID, other.attemptID)
        XCTAssertFalse(scheduler.markStarted(other.attemptID))
        XCTAssertFalse(scheduler.complete(other.attemptID, with: .failed(reason: "other run")))
        XCTAssertFalse(scheduler.complete(work.attemptID, with: .succeeded()))
        XCTAssertTrue(scheduler.markStarted(work.attemptID))
        XCTAssertFalse(scheduler.markStarted(work.attemptID))
        XCTAssertTrue(scheduler.complete(work.attemptID, with: .failedBeforeProviderWork(reason: "already started", retryAt: now)))
        XCTAssertFalse(scheduler.complete(work.attemptID, with: .failed(reason: "duplicate")))
        XCTAssertEqual(scheduler.state(of: "work"), .failed(reason: "already started", measurements: nil))
        XCTAssertTrue(scheduler.reserveReady(at: now).isEmpty)

        var unclassified = try makeScheduler([task("work", retries: 2)])
        let reserved = try XCTUnwrap(unclassified.reserveReady(at: now).first)
        XCTAssertTrue(unclassified.complete(reserved.attemptID, with: .failed(reason: "unknown execution status")))
        XCTAssertEqual(unclassified.state(of: "work"), .failed(reason: "unknown execution status", measurements: nil))
        XCTAssertFalse(unclassified.hasPendingTasks)
    }

    func testCopiesKeepIndependentStateAndDoNotReuseAttemptIDs() throws {
        var scheduler = try makeScheduler([task("work")])
        var copy = scheduler
        let original = try XCTUnwrap(scheduler.reserveReady(at: now).first)
        XCTAssertEqual(copy.state(of: "work"), .waiting(retryAt: nil))

        let copied = try XCTUnwrap(copy.reserveReady(at: now).first)
        XCTAssertNotEqual(original.attemptID, copied.attemptID)
        XCTAssertFalse(copy.complete(original.attemptID, with: .failed(reason: "wrong copy")))
        succeed(copied, in: &copy)
        XCTAssertEqual(scheduler.state(of: "work"), .reserved(original.attemptID))
    }

    func testCancellationBlocksDescendantsAndInvalidatesActiveAttempt() throws {
        var scheduler = try makeScheduler([
            task("active"),
            task("child", dependencies: ["active"]),
            task("grandchild", dependencies: ["child"]),
            task("independent"),
            task("waiting")
        ], heads: 2)
        let batch = scheduler.reserveReady(at: now)
        let active = try XCTUnwrap(batch.first)
        let independent = try XCTUnwrap(batch.last)
        XCTAssertTrue(scheduler.markStarted(active.attemptID))

        XCTAssertTrue(scheduler.cancel(taskID: "waiting"))
        XCTAssertTrue(scheduler.cancel(taskID: "active"))
        XCTAssertFalse(scheduler.cancel(taskID: "active"))
        XCTAssertFalse(scheduler.cancel(taskID: "unknown"))
        XCTAssertFalse(scheduler.complete(active.attemptID, with: .succeeded()))
        XCTAssertEqual(scheduler.state(of: "active"), .cancelled)
        XCTAssertEqual(scheduler.state(of: "waiting"), .cancelled)
        XCTAssertEqual(scheduler.state(of: "child"), .blocked(prerequisite: "active"))
        XCTAssertEqual(scheduler.state(of: "grandchild"), .blocked(prerequisite: "active"))
        XCTAssertEqual(scheduler.state(of: "independent"), .reserved(independent.attemptID))
        XCTAssertEqual(scheduler.reservedUsage.heads, 1)
        succeed(independent, in: &scheduler)
        XCTAssertFalse(scheduler.hasPendingTasks)
    }

    func testExternalUsageConsumesEachCapWithoutChangingExistingReservations() throws {
        var scheduler = try makeScheduler([
            task("provider-limited"),
            task("cpu-limited", provider: .claude, cpu: 3),
            task("memory-limited", provider: .claude, memory: 3),
            task("fits", provider: .claude),
            task("head-limited", provider: .claude)
        ], heads: 2, cpu: 5, memory: 5, providers: [.codex: 1])
        let external = Scheduler.Usage(heads: 1, cpuUnits: 3, memoryUnits: 3, providerHeads: [.codex: 1])

        let batch = scheduler.reserveReady(at: now, externalUsage: external)
        XCTAssertEqual(batch.map(\.task.id), ["fits"])
        XCTAssertEqual(scheduler.reservedUsage,
                       .init(heads: 1, cpuUnits: 1, memoryUnits: 1, providerHeads: [.claude: 1]))
        let saturated = Scheduler.Usage(heads: Int.max, cpuUnits: Int.max, memoryUnits: Int.max,
                                        providerHeads: [.codex: Int.max])
        XCTAssertTrue(scheduler.reserveReady(at: now, externalUsage: saturated).isEmpty)
        XCTAssertTrue(scheduler.reserveReady(at: now, externalUsage: .init(heads: -1)).isEmpty)
        XCTAssertEqual(scheduler.reservedUsage.heads, 1)
        XCTAssertEqual(scheduler.reserveReady(at: now).map(\.task.id), ["provider-limited"])
    }

    func testNextRetryDateExcludesDueRetriesWaitingForCapacity() throws {
        var scheduler = try makeScheduler([task("a", retries: 1), task("b", retries: 1)])
        let batch = scheduler.reserveReady(at: now)
        let a = try XCTUnwrap(batch.first)
        let b = try XCTUnwrap(batch.last)
        let firstDate = now.addingTimeInterval(1)
        let secondDate = now.addingTimeInterval(2)
        XCTAssertTrue(scheduler.complete(a.attemptID, with: .failedBeforeProviderWork(reason: "setup", retryAt: firstDate)))
        XCTAssertTrue(scheduler.complete(b.attemptID, with: .failedBeforeProviderWork(reason: "setup", retryAt: secondDate)))

        XCTAssertEqual(scheduler.nextRetryDate(after: now), firstDate)
        XCTAssertTrue(scheduler.reserveReady(at: firstDate, externalUsage: .init(heads: 2)).isEmpty)
        XCTAssertEqual(scheduler.state(of: "a"), .waiting(retryAt: firstDate))
        XCTAssertEqual(scheduler.nextRetryDate(after: firstDate), secondDate)
        XCTAssertTrue(scheduler.cancel(taskID: "b"))
        XCTAssertNil(scheduler.nextRetryDate(after: firstDate))
        XCTAssertEqual(scheduler.reserveReady(at: firstDate).map(\.task.id), ["a"])
    }

    func testSyntheticOneHeadScenario() throws {
        try exerciseHeadScenario(heads: 1)
    }

    func testSyntheticFourHeadScenario() throws {
        try exerciseHeadScenario(heads: 4)
    }

    func testSyntheticEightHeadScenario() throws {
        try exerciseHeadScenario(heads: 8)
    }

    private func exerciseHeadScenario(heads: Int) throws {
        let preparation = (0..<64).map { task("prepare-\($0)", provider: $0.isMultiple(of: 2) ? .codex : .claude) }
        let review = (0..<64).map { task("review-\($0)", dependencies: ["prepare-\($0)"]) }
        var scheduler = try makeScheduler(review + preparation, heads: heads, cpu: heads, memory: heads)
        var completed: Set<String> = []
        var maxReservations = 0

        for _ in 0..<(review.count + preparation.count) {
            let finished = scheduler.reserveReady(at: now)
            if finished.isEmpty { break }
            maxReservations = max(maxReservations, finished.count)
            XCTAssertEqual(scheduler.reservedUsage.heads, finished.count)
            XCTAssertEqual(scheduler.reservedUsage.cpuUnits, finished.count)
            XCTAssertEqual(scheduler.reservedUsage.memoryUnits, finished.count)

            for reservation in finished.reversed() {
                XCTAssertTrue(reservation.task.dependencies.allSatisfy { completed.contains($0) })
                succeed(reservation, in: &scheduler)
                XCTAssertTrue(completed.insert(reservation.task.id).inserted)
            }
        }

        XCTAssertEqual(completed, Set((review + preparation).map(\.id)))
        XCTAssertEqual(maxReservations, heads)
        XCTAssertFalse(scheduler.hasPendingTasks)
        XCTAssertEqual(scheduler.reservedUsage, .init())
    }

    private func succeed(_ reservation: Scheduler.Reservation, in scheduler: inout Scheduler,
                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(scheduler.markStarted(reservation.attemptID), file: file, line: line)
        XCTAssertTrue(scheduler.complete(reservation.attemptID, with: .succeeded()), file: file, line: line)
    }

    private func task(_ id: String, dependencies: [String] = [], provider: ProviderKind = .codex,
                      cpu: Int = 1, memory: Int = 1, retries: Int = 0) -> Scheduler.TaskSpec {
        .init(id: id, dependencies: dependencies, provider: provider,
              cpuUnits: cpu, memoryUnits: memory, retryLimit: retries)
    }

    private func makeScheduler(_ tasks: [Scheduler.TaskSpec], heads: Int = 2,
                               cpu: Int = 4, memory: Int = 4,
                               providers: [ProviderKind: Int] = [:]) throws -> Scheduler {
        try Scheduler(tasks: tasks, limits: .init(heads: heads, cpuUnits: cpu,
                                                  memoryUnits: memory, providerHeads: providers))
    }
}
