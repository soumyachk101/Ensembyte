/**
 * [INPUT]: Uses isolated Codex fixtures and Darwin resource counters for owned workers.
 * [OUTPUT]: Verifies workload identity, telemetry, and shutdown, then records opt-in sample distributions.
 * [POS]: Measures synthetic provider batches through the production adapter in the native test host.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import XCTest
@testable import Ensembyte

@MainActor
final class NativeProviderWorkloadBenchmarkTests: XCTestCase {
    private struct Result: Encodable {
        var schemaVersion = 1
        let measurement: String
        let unit: String
        let samples: [Double]
        let median: Double
        let p95: Double
    }

    func testNativeMockProviderWorkload() async throws {
        try requireBenchmark()
        let fixture = try ProviderWorkloadFixture()
        defer { fixture.cleanUp() }

        for workerCount in [1, 4, 8] {
            for messageCount in [1_000, 10_000] {
                var samples: [ProviderWorkloadFixture.Sample] = []
                for _ in 0..<20 {
                    let workers = try fixture.makeWorkers(count: workerCount, messages: messageCount)
                    do {
                        let identities = try await fixture.start(workers)
                        samples.append(try await fixture.run(workers, identities: identities))
                    } catch {
                        await fixture.stop(workers)
                        throw error
                    }
                }
                let suffix = "p\(workerCount)-m\(messageCount)"
                try attach("mock-provider-batch-wall-\(suffix)", unit: "seconds", samples: samples.map(\.batchSeconds))
                try attach("mock-provider-external-cpu-\(suffix)", unit: "seconds", samples: samples.map(\.cpuSeconds))
                try attach("mock-provider-external-resident-\(suffix)", unit: "bytes", samples: samples.map { Double($0.residentBytes) })
                try attach("mock-provider-cancel-to-exit-\(suffix)", unit: "seconds", samples: samples.map(\.cancelToExitSeconds))
            }
        }
    }

    private func requireBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && environment["ENSEMBYTE_NATIVE_BENCHMARK"] == "1",
            "Use scripts/test_swift.sh --native-benchmark to collect native provider workload timings."
        )
        let home = URL(fileURLWithPath: try XCTUnwrap(environment["HOME"])).resolvingSymlinksInPath()
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        guard environment["CFFIXED_USER_HOME"] == environment["HOME"], !CaptureRun.isEnabled,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else {
            XCTFail("Benchmark storage must resolve inside the isolated test home.")
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private func attach(_ name: String, unit: String, samples: [Double]) throws {
        guard samples.count == 20, samples.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            XCTFail("\(name) requires 20 finite, nonnegative samples.")
            throw CocoaError(.coderInvalidValue)
        }
        let ordered = samples.sorted()
        let midpoint = ordered.count / 2
        let result = Result(measurement: name, unit: unit, samples: samples,
                            median: (ordered[midpoint - 1] + ordered[midpoint]) / 2,
                            p95: ordered[Int(ceil(Double(ordered.count) * 0.95)) - 1])
        let attachment = XCTAttachment(data: try JSONEncoder().encode(result), uniformTypeIdentifier: "public.json")
        attachment.name = "\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
final class NativeProviderWorkloadFixtureTests: XCTestCase {
    func testPartitionsKeepExactWorkerAndMessageCounts() throws {
        for workerCount in [1, 4, 8] {
            for messageCount in [1_000, 10_000] {
                let workload = try ProviderWorkloadFixture.partitions(workers: workerCount, messages: messageCount)
                XCTAssertEqual(workload.count, workerCount)
                XCTAssertEqual(workload.reduce(0, +), messageCount)
                XCTAssertLessThanOrEqual(try XCTUnwrap(workload.max()) - XCTUnwrap(workload.min()), 1)
            }
        }
        XCTAssertThrowsError(try ProviderWorkloadFixture.partitions(workers: 0, messages: 5))
        XCTAssertThrowsError(try ProviderWorkloadFixture.partitions(workers: 4, messages: 3))
    }

    func testWorkersStreamIdentifiableMessagesAndConfirmCancellationReadiness() async throws {
        let fixture = try ProviderWorkloadFixture()
        defer { fixture.cleanUp() }
        let workers = try fixture.makeWorkers(count: 4, messages: 13)
        defer { workers.forEach { $0.stop() } }
        let identities = try await fixture.start(workers)
        XCTAssertEqual(workers.map(\.index), Array(0..<4))
        XCTAssertEqual(Set(identities.map(\.pid)).count, 4)
        XCTAssertTrue(identities.allSatisfy { ProviderWorkloadFixture.ProcessIdentity.owned(pid: $0.pid) == $0 })

        do {
            try await workers[0].armForCancellation()
            XCTFail("Cancellation readiness requires a completed workload and an acknowledged active turn.")
        } catch let error as ProviderWorkloadFixture.Failure {
            XCTAssertEqual(error, .unexpectedPhase(worker: 0, expected: "finished"))
        }

        let sample = try await fixture.run(workers, identities: identities)
        XCTAssertEqual(workers.map(\.receivedMessages), [4, 3, 3, 3])
        XCTAssertGreaterThan(sample.residentBytes, 0)
        XCTAssertGreaterThanOrEqual(sample.cpuSeconds, 0)
        XCTAssertGreaterThanOrEqual(sample.cancelToExitSeconds, 0)
        XCTAssertTrue(identities.allSatisfy { ProviderWorkloadFixture.ProcessIdentity.owned(pid: $0.pid) != $0 })
    }

    func testUnresponsiveWorkerTimesOutAndCanBeStopped() async throws {
        let fixture = try ProviderWorkloadFixture(stallAfterTurnStart: true)
        defer { fixture.cleanUp() }
        let workers = try fixture.makeWorkers(count: 1, messages: 1)
        defer { workers.forEach { $0.stop() } }
        let identities = try await fixture.start(workers)

        do {
            _ = try await workers[0].stream(timeout: 1)
            XCTFail("The fixture withholds the completion response.")
        } catch let error as SessionDeadlineError {
            XCTAssertEqual(error.operation, "fixture/state")
        }

        await workers[0].stopAndWait()
        let identity = try XCTUnwrap(identities.first)
        XCTAssertNotEqual(ProviderWorkloadFixture.ProcessIdentity.owned(pid: identity.pid), identity)
    }

    func testResourceTotalsUseOnlyRecordedWorkersAndRejectMissingCounters() throws {
        let first = ProviderWorkloadFixture.ProcessIdentity(pid: 101, startSeconds: 1, startMicroseconds: 0)
        let second = ProviderWorkloadFixture.ProcessIdentity(pid: 102, startSeconds: 1, startMicroseconds: 0)
        let unrelated = ProviderWorkloadFixture.ProcessIdentity(pid: 103, startSeconds: 1, startMicroseconds: 0)
        let before: [ProviderWorkloadFixture.ProcessIdentity: ProviderWorkloadFixture.Counters] = [
            first: .init(cpuNanoseconds: 100_000_000, residentBytes: 1_000),
            second: .init(cpuNanoseconds: 200_000_000, residentBytes: 2_000),
        ]
        var after: [ProviderWorkloadFixture.ProcessIdentity: ProviderWorkloadFixture.Counters] = [
            first: .init(cpuNanoseconds: 300_000_000, residentBytes: 1_100),
            second: .init(cpuNanoseconds: 500_000_000, residentBytes: 2_200),
            unrelated: .init(cpuNanoseconds: 9_000_000_000, residentBytes: 99_999),
        ]
        let resources = try ProviderWorkloadFixture.resourceTotals(for: [first, second], before: before, after: after)
        XCTAssertEqual(resources.cpuSeconds, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(resources.residentBytes, 3_300)

        after[second] = nil
        XCTAssertThrowsError(try ProviderWorkloadFixture.resourceTotals(for: [first, second], before: before, after: after)) {
            XCTAssertEqual($0 as? ProviderWorkloadFixture.Failure, .invalidCounters(pid: second.pid))
        }
        after[second] = .init(cpuNanoseconds: 100_000_000, residentBytes: 2_200)
        XCTAssertThrowsError(try ProviderWorkloadFixture.resourceTotals(for: [first, second], before: before, after: after)) {
            XCTAssertEqual($0 as? ProviderWorkloadFixture.Failure, .invalidCounters(pid: second.pid))
        }
    }
}
