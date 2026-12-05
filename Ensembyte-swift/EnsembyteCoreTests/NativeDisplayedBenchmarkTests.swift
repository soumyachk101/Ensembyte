/**
 * [INPUT]: Uses temporary homes, the Debug fixture child, and deterministic compositor events.
 * [OUTPUT]: Checks launch admission, transcript release, and displayed sample correlation.
 * [POS]: Keeps offline contract tests separate from opt-in WindowServer measurements.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import Foundation
import XCTest
@testable import Ensembyte

final class NativeDisplayedBenchmarkTests: XCTestCase {
    func testScrollCaptureCadenceUsesOnlyDistinctFramesInsideTheWorkload() throws {
        var probe = InteractivePerformanceFixture.ScrollFrameProbe(startedAt: 1, sampleLimit: 3)
        probe.record(0.75)
        probe.record(1.5)
        probe.record(1.25)
        probe.record(1.25)
        probe.stop(at: 2)
        probe.record(2.25)
        probe.record(1.75)
        probe.record(1.875)
        let value = try XCTUnwrap(probe.receipt)
        XCTAssertEqual(value.workloadSeconds, 1)
        XCTAssertEqual(value.recordedVisibleCompleteFrames, 3)
        XCTAssertEqual(value.dropped, 1)
        XCTAssertEqual(value.intervalsSeconds, [0.25, 0.25])
    }
    func testLaunchProfileRequiresOptInAndAMarkedDisposableHome() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let request = InteractiveBenchmarkProfile.Request(messageCount: 1_000)
        let admitted = try environment(for: request, workspace: workspace)

        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: workspace.environment, cwd: workspace.directory.path))
        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: admitted, cwd: "/"))
        XCTAssertEqual(InteractiveBenchmarkProfile.resolve(environment: admitted, cwd: workspace.directory.path)?.request, request)

        var altered = admitted
        altered["CFFIXED_USER_HOME"] = "/"
        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: altered, cwd: workspace.directory.path))
        altered = admitted
        altered["ENSEMBYTE_UNIT_TEST_HOST"] = "0"
        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: altered, cwd: workspace.directory.path))

        let marker = workspace.directory.appending(path: ".fixture-workspace")
        try Data("invalid".utf8).write(to: marker)
        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: admitted, cwd: workspace.directory.path))
        try FileManager.default.removeItem(at: marker)
        XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: admitted, cwd: workspace.directory.path))
    }

    func testOnlySupportedSyntheticWorkloadSizesAreAccepted() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        for count in [1_000, 10_000] {
            let request = InteractiveBenchmarkProfile.Request(messageCount: count)
            let profile = try XCTUnwrap(InteractiveBenchmarkProfile.resolve(
                environment: environment(for: request, workspace: workspace), cwd: workspace.directory.path
            ))
            let items = InteractivePerformanceFixture.messages(count: profile.request.messageCount, thread: 1)
            XCTAssertEqual(items.count, count)
            XCTAssertEqual(Set(items.map(\.id)).count, count)
            XCTAssertEqual(items.first?.id, "fixture-1-0")
            XCTAssertEqual(items.last?.id, "fixture-1-\(count - 1)")
        }
        for count in [-1, 0, 999, 1_001, 10_001] {
            let request = InteractiveBenchmarkProfile.Request(messageCount: count)
            XCTAssertNil(InteractiveBenchmarkProfile.resolve(
                environment: try environment(for: request, workspace: workspace), cwd: workspace.directory.path
            ))
        }
    }

    func testSyntheticScrollLoadAdmitsOnlyTheSupportedWorkerCounts() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        for workers in [0, 1, 4, 8] {
            let request = InteractiveBenchmarkProfile.Request(messageCount: 1_000, streamWorkers: workers)
            let environment = try environment(for: request, workspace: workspace)
            XCTAssertEqual(InteractiveBenchmarkProfile.resolve(
                environment: environment, cwd: workspace.directory.path
            )?.request.streamWorkers, workers)
        }
        for workers in [-1, 2, 9, Int.max] {
            let request = InteractiveBenchmarkProfile.Request(messageCount: 1_000, streamWorkers: workers)
            let environment = try environment(for: request, workspace: workspace)
            XCTAssertNil(InteractiveBenchmarkProfile.resolve(environment: environment, cwd: workspace.directory.path))
        }
    }

    @MainActor
    func testPreparationCommitsLibraryAndSyntheticTranscriptsInDisposableProfile() throws {
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let request = InteractiveBenchmarkProfile.Request(messageCount: 1_000)
        let profile = try XCTUnwrap(InteractiveBenchmarkProfile.resolve(
            environment: environment(for: request, workspace: workspace), cwd: workspace.directory.path
        ))
        try InteractivePerformanceFixture.prepare(profile)
        guard case .loaded(let library) = LibraryStore(root: profile.storageRoot).load() else {
            return XCTFail("The harness did not commit its fixture library.")
        }
        XCTAssertEqual(library.threads.count, 2)
        for thread in library.threads {
            let path = profile.storageRoot.appending(path: "threads").appending(path: "\(thread.id.uuidString).json")
            let document = try JSONDecoder.storage.decode(ThreadDocument.self, from: Data(contentsOf: path))
            XCTAssertEqual(document.threadID, thread.id)
            XCTAssertEqual(document.items.count, request.messageCount)
        }
    }

    func testCorrelationRequiresExpectedWindowTokenAndTimestamp() {
        var receipt = DisplayedBenchmarkCorrelation(window: 13)
        let switchID = receipt.begin(.threadSwitch, at: 10)
        receipt.candidate(switchID, at: 11)

        XCTAssertFalse(receipt.observe(window: 14, token: switchID, at: 12))
        XCTAssertFalse(receipt.observe(window: 13, token: switchID + 1, at: 12))
        XCTAssertFalse(receipt.observe(window: 13, token: switchID, at: 10.5))
        XCTAssertFalse(receipt.observe(window: 13, token: switchID, at: .nan))
        XCTAssertTrue(receipt.observe(window: 13, token: switchID, at: 12))
        XCTAssertFalse(receipt.observe(window: 13, token: switchID, at: 13))
        XCTAssertEqual(receipt.finished(reason: "capture-ended").first?.elapsed, 2)
    }

    func testMissingFramesAndStaleTokensDoNotProduceLatencySamples() {
        var receipt = DisplayedBenchmarkCorrelation(window: 13)
        let stale = receipt.begin(.scroll, at: 10)
        receipt.candidate(stale, at: 11)
        receipt.miss(stale, reason: "superseded")
        let missing = receipt.begin(.scroll, at: 12)
        receipt.candidate(missing, at: 13)
        let noGeometry = receipt.begin(.scroll, at: 14)
        XCTAssertFalse(receipt.observe(window: 13, token: stale, at: 15))
        XCTAssertFalse(receipt.observe(window: 13, token: noGeometry, at: 15))
        let samples = receipt.finished(reason: "capture-ended")
        XCTAssertEqual(samples.map(\.missingReason), ["superseded", "capture-ended", "no-timeline-update"])
        XCTAssertTrue(samples.allSatisfy { $0.elapsed == nil })
    }

    func testScrollGeometrySeparatesLayoutChangesFromStableOffsetMovement() {
        var receipt = DisplayedBenchmarkCorrelation(window: 41)
        let switchInput = receipt.begin(.threadSwitch, at: 10)
        XCTAssertFalse(receipt.scrollMoved(switchInput, points: 14, layoutChanged: false))
        let scroll = receipt.begin(.scroll, at: 11)
        XCTAssertFalse(receipt.scrollMoved(scroll, points: 31, layoutChanged: true))
        XCTAssertFalse(receipt.scrollMoved(scroll, points: 0.5, layoutChanged: false))
        XCTAssertFalse(receipt.scrollMoved(scroll, points: .infinity, layoutChanged: false))
        XCTAssertTrue(receipt.scrollMoved(scroll, points: -15, layoutChanged: false))
        receipt.candidate(scroll, at: 12)
        XCTAssertTrue(receipt.observe(window: 41, token: scroll, at: 13))
        XCTAssertFalse(receipt.scrollMoved(scroll, points: 27, layoutChanged: false))
        let geometry = receipt.finished(reason: "done").last?.scrollGeometry
        XCTAssertEqual(geometry?.layoutChanges, 1)
        XCTAssertEqual(geometry?.stableDisplacementPoints, 15)
    }

    func testNewPresentationRejectsAnOlderTokenEvenAtALaterDisplayTime() {
        var receipt = DisplayedBenchmarkCorrelation(window: 13)
        let first = receipt.begin(.scroll, at: 10)
        receipt.candidate(first, at: 11)
        let second = receipt.begin(.scroll, at: 12)
        receipt.candidate(second, at: 13)
        XCTAssertTrue(receipt.observe(window: 13, token: second, at: 14))
        XCTAssertFalse(receipt.observe(window: 13, token: first, at: 15))
        XCTAssertNil(receipt.finished(reason: "coalesced").first?.elapsed)
    }

    @MainActor
    func testTranscriptRetentionReceiptPreservesSelectedAndStoredHistory() async throws {
        try XCTSkipUnless(EnsembyteApp.isUnitTestHost, "Use the isolated Debug XCTest host.")
        let environment = ProcessInfo.processInfo.environment
        let home = URL(fileURLWithPath: try XCTUnwrap(environment["HOME"])).resolvingSymlinksInPath()
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
        guard environment["CFFIXED_USER_HOME"] == environment["HOME"], !CaptureRun.isEnabled,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let model = AppModel()
        let project = model.addProject(at: workspace.directory)
        let threads = (0..<2).map { _ in
            ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        }
        defer {
            model.selectedThreadID = nil
            for thread in threads {
                model.existingRuntime(for: thread.id)?.cancelPersistence()
                try? FileManager.default.removeItem(at: Storage.threadURL(thread.id))
            }
        }
        for (index, thread) in threads.enumerated() {
            model.insertThread(thread)
            var document = ThreadDocument(threadID: thread.id)
            document.items = InteractivePerformanceFixture.messages(count: 100, thread: index)
            try JSONEncoder.storage.encode(document).write(to: Storage.threadURL(thread.id), options: .withoutOverwriting)
            await model.runtime(for: thread.id).ensureLoaded()
        }
        let selected = threads[0].id
        let inactive = threads[1].id
        model.selectedThreadID = selected

        let sample = try await InteractivePerformanceFixture.measureTranscriptMemoryRetention(model: model, settle: .zero)
        let decoded = try JSONDecoder().decode(InteractivePerformanceFixture.TranscriptMemoryRetention.self,
                                               from: JSONEncoder().encode(sample))
        XCTAssertEqual(decoded.selectedMessages, 100)
        XCTAssertEqual(decoded.inactiveMessagesBeforeRelease, 100)
        XCTAssertTrue(decoded.didReleaseInactiveRuntime)
        XCTAssertNotNil(decoded.inactiveRuntimeStillAlive)
        XCTAssertGreaterThan(decoded.residentBytesBeforeRelease, 0)
        XCTAssertGreaterThan(try XCTUnwrap(decoded.residentBytesAfterRelease), 0)
        XCTAssertNil(model.existingRuntime(for: inactive))
        XCTAssertEqual(model.selectedThreadID, selected)
        await model.runtime(for: inactive).ensureLoaded()
        XCTAssertEqual(model.existingRuntime(for: inactive)?.entries.count, 100)
    }

    private struct RecordedRun: Encodable {
        let spawnedAt: TimeInterval
        let readinessSeconds: TimeInterval
        let firstObservedFrameFromSpawnSeconds: TimeInterval?
        let receipt: InteractivePerformanceFixture.Receipt
    }

    @MainActor
    func testDisplayedStartupAndInteractionChild() async throws {
        let parentEnvironment = ProcessInfo.processInfo.environment
        guard parentEnvironment["ENSEMBYTE_UNIT_TEST_HOST"] == "1",
              parentEnvironment["ENSEMBYTE_DISPLAYED_BENCHMARK"] == "1" else {
            throw XCTSkip("Set ENSEMBYTE_DISPLAYED_BENCHMARK=1 in the isolated XCTest environment.")
        }
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let launches = try XCTUnwrap(Int(parentEnvironment["ENSEMBYTE_DISPLAYED_BENCHMARK_RUNS"] ?? "5"))
        guard (1...20).contains(launches) else {
            return XCTFail("A displayed benchmark requires one to twenty launches per workload.")
        }
        let workers = parentEnvironment["ENSEMBYTE_DISPLAYED_BENCHMARK_LOAD"] == "1" ? [1, 4, 8] : [0]
        for (count, workerCount) in [1_000, 10_000].flatMap({ count in workers.map { (count, $0) } }) {
            for _ in 0..<launches {
                let workspace = try TemporaryTestWorkspace()
                defer { workspace.cleanUp() }
                let request = InteractiveBenchmarkProfile.Request(messageCount: count, streamWorkers: workerCount)
                let environment = try environment(for: request, workspace: workspace)
                let profile = try XCTUnwrap(InteractiveBenchmarkProfile.resolve(environment: environment, cwd: workspace.directory.path))
                try InteractivePerformanceFixture.prepare(profile)
                let started = InteractivePerformanceFixture.now
                let child = try await Shell.run(executable, [], in: workspace.directory,
                    environment: environment, timeout: 45, outputLimit: 192 * 1024)
                XCTAssertTrue(child.succeeded, child.failureMessage)
                let sample = try JSONDecoder().decode(InteractivePerformanceFixture.Receipt.self, from: child.stdout)
                XCTAssertEqual(sample.request, request)
                XCTAssertEqual(sample.streamDeltasDuringScroll.count, workerCount)
                XCTAssertTrue(sample.streamDeltasDuringScroll.allSatisfy { $0 > 0 })
                XCTAssertNotEqual(sample.processID, ProcessInfo.processInfo.processIdentifier)
                XCTAssertGreaterThan(sample.readyAt, started)
                XCTAssertTrue(sample.idleCPUPercent.isFinite)
                XCTAssertGreaterThanOrEqual(sample.idleCPUPercent, 0)
                XCTAssertGreaterThan(sample.idleResidentBytes, 0)
                XCTAssertGreaterThanOrEqual(sample.deliveredFrames, sample.completeFrames)
                XCTAssertGreaterThanOrEqual(sample.completeFrames, sample.timestampedFrames)
                XCTAssertGreaterThanOrEqual(sample.timestampedFrames, sample.visibleFrames)
                let observed = InteractivePerformanceFixture.now
                XCTAssertLessThanOrEqual(sample.readyAt, observed)
                XCTAssertEqual(sample.samples.filter { $0.kind == .firstFrame }.count, 1)
                XCTAssertEqual(sample.samples.filter { $0.kind == .threadSwitch }.count, 12)
                XCTAssertEqual(sample.samples.filter { $0.kind == .scroll }.count, 60)
                let retention = try XCTUnwrap(sample.transcriptMemoryRetention)
                XCTAssertEqual(retention.selectedMessages, count + workerCount)
                XCTAssertGreaterThan(retention.residentBytesBeforeRelease, 0)
                if sample.samples.contains(where: { $0.kind == .threadSwitch && $0.presentedAt != nil }) {
                    XCTAssertEqual(retention.inactiveMessagesBeforeRelease, count)
                    XCTAssertTrue(retention.didReleaseInactiveRuntime)
                }
                if retention.didReleaseInactiveRuntime {
                    XCTAssertGreaterThan(try XCTUnwrap(retention.residentBytesAfterRelease), 0)
                    XCTAssertNotNil(retention.inactiveRuntimeStillAlive)
                } else {
                    XCTAssertNil(retention.residentBytesAfterRelease)
                    XCTAssertNil(retention.inactiveRuntimeStillAlive)
                }
                for observation in sample.samples {
                    XCTAssertTrue((observation.elapsed == nil) != (observation.missingReason == nil))
                    XCTAssertGreaterThan(observation.startedAt, started)
                    if let presented = observation.presentedAt {
                        XCTAssertGreaterThanOrEqual(presented, observation.startedAt)
                        XCTAssertLessThanOrEqual(presented, observed)
                    }
                }
                let firstFrame = sample.samples.first(where: { $0.kind == .firstFrame })?.presentedAt
                let recorded = RecordedRun(spawnedAt: started, readinessSeconds: sample.readyAt - started,
                    firstObservedFrameFromSpawnSeconds: firstFrame.map { $0 - started }, receipt: sample)
                let attachment = XCTAttachment(data: try JSONEncoder().encode(recorded), uniformTypeIdentifier: "public.json")
                attachment.name = "displayed-window-\(count)-p\(workerCount)-\(request.launchID)"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    private func environment(
        for request: InteractiveBenchmarkProfile.Request, workspace: TemporaryTestWorkspace
    ) throws -> [String: String] {
        var environment = workspace.environment
        environment["CFFIXED_USER_HOME"] = workspace.directory.path
        environment["ENSEMBYTE_UNIT_TEST_HOST"] = "1"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CEILING_DIRECTORIES"] = workspace.directory.path
        environment[InteractiveBenchmarkProfile.environmentKey] = String(
            decoding: try JSONEncoder().encode(request), as: UTF8.self
        )
        return environment
    }
}
#endif
