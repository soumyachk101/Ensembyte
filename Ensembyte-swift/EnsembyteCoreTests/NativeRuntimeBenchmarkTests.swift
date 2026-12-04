/**
 * [INPUT]: Uses the isolated app host, persistence restart child, production timeline grouping and assistant rows, LibraryStore, and fake providers.
 * [OUTPUT]: Records sample distributions and verifies the observed native operations.
 * [POS]: Measures named runtime boundaries without starting account-backed services.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Darwin
import SwiftUI
import Synchronization
import XCTest
@testable import Ensembyte

final class NativeRuntimeBenchmarkTests: XCTestCase {
    private struct HostSample: Decodable {
        let readyUptime: Double
        let idleCPUPercent: Double
        let idleResidentBytes: UInt64
    }

    private struct Result: Encodable {
        var schemaVersion = 1
        let measurement: String
        let unit: String
        let samples: [Double]
        let median: Double
        let p95: Double
    }

    @MainActor
    func testIsolatedHostStartupAndIdle() async throws {
        try requireBenchmark()
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        var startup: [Double] = []
        var idleCPU: [Double] = []
        var resident: [Double] = []
        for _ in 0..<20 {
            var environment = workspace.environment
            environment["CFFIXED_USER_HOME"] = workspace.directory.path
            environment["ENSEMBYTE_UNIT_TEST_HOST"] = "1"
            environment["ENSEMBYTE_NATIVE_BENCHMARK_CHILD"] = "1"
            let start = ProcessInfo.processInfo.systemUptime
            let result = try await Shell.run(executable, [], in: workspace.directory, environment: environment,
                                             timeout: 15, outputLimit: 4 * 1024)
            XCTAssertTrue(result.succeeded)
            let sample = try JSONDecoder().decode(HostSample.self, from: result.stdout)
            XCTAssertGreaterThan(sample.readyUptime, start)
            XCTAssertGreaterThanOrEqual(sample.idleCPUPercent, 0)
            XCTAssertGreaterThan(sample.idleResidentBytes, 0)
            startup.append(sample.readyUptime - start)
            idleCPU.append(sample.idleCPUPercent)
            resident.append(Double(sample.idleResidentBytes))
        }
        try attach("isolated-host-startup", unit: "seconds", samples: startup)
        try attach("isolated-host-idle-cpu", unit: "percent-of-one-core", samples: idleCPU)
        try attach("isolated-host-idle-resident", unit: "bytes", samples: resident)
    }

    @MainActor
    func testNativeThreadSelectionAndHistoryLoad() async throws {
        try requireBenchmark()
        let model = AppModel()
        let project = UUID()
        for count in [1_000, 10_000] {
            let rows = (0..<count).map {
                TimelineItem(id: "fixture-\($0)", turnID: nil, content: .assistant(AssistantMessage(
                    text: "**Inventory \($0)**\n\nSynthetic row."
                )))
            }
            let threads = (0..<2).map { _ in
                ChatThread(projectID: project, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            }
            let files = threads.map { Storage.threadURL($0.id) }
            defer {
                model.selectedThreadID = nil
                for thread in threads { model.existingRuntime(for: thread.id)?.cancelPersistence() }
                for file in files { try? FileManager.default.removeItem(at: file) }
            }
            for (thread, file) in zip(threads, files) {
                model.insertThread(thread)
                var document = ThreadDocument(threadID: thread.id)
                document.items = rows
                try JSONEncoder.storage.encode(document).write(to: file, options: .withoutOverwriting)
            }

            var reload: [Double] = []
            var warm: [Double] = []
            for index in 0..<20 {
                let id = threads[index % threads.count].id
                model.selectedThreadID = nil
                if model.existingRuntime(for: id) != nil {
                    XCTAssertTrue(model.releaseIdleRuntime(id))
                }
                let start = ProcessInfo.processInfo.systemUptime
                model.selectedThreadID = id
                let runtime = model.runtime(for: id)
                await runtime.ensureLoaded()
                reload.append(ProcessInfo.processInfo.systemUptime - start)
                XCTAssertEqual(runtime.entries.count, count)
                XCTAssertEqual(model.selectedThread?.id, id)

                model.selectedThreadID = threads[(index + 1) % threads.count].id
                let warmStart = ProcessInfo.processInfo.systemUptime
                model.selectedThreadID = id
                let reused = model.runtime(for: id)
                await reused.ensureLoaded()
                warm.append(ProcessInfo.processInfo.systemUptime - warmStart)
                XCTAssertTrue(runtime === reused)
            }
            try attach("thread-selection-reload-\(count)", unit: "seconds", samples: reload)
            try attach("thread-selection-resident-\(count)", unit: "seconds", samples: warm)
        }
    }

    func testVersionedLibraryInterruptedWriteAndConfirmedRecovery() throws {
        try requireBenchmark()
        var committed = Library()
        let project = Project(name: "Committed project", path: "/synthetic/inventory")
        committed.projects = [project]
        committed.threads = (0..<1_000).map { index in
            var thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.title = "Inventory thread \(index)"
            return thread
        }
        var uncommitted = committed
        uncommitted.projects[0].name = "Uncommitted project"

        var reopenSamples: [Double] = []
        var recoverySamples: [Double] = []
        for _ in 0..<20 {
            let workspace = try TemporaryTestWorkspace()
            defer { workspace.cleanUp() }
            let store = LibraryStore(root: workspace.directory)
            try store.save(committed)
            let interrupted = LibraryStore(root: workspace.directory, atomicWrite: { data, destination in
                if destination.lastPathComponent == "library.json" {
                    // Model interruption after staging part of the replacement, before rename.
                    let staging = destination.deletingLastPathComponent().appendingPathComponent(".library-fixture.tmp")
                    try Data(data.prefix(64)).write(to: staging, options: .withoutOverwriting)
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                try LibraryStore.writeAtomically(data, to: destination)
            })
            XCTAssertThrowsError(try interrupted.save(uncommitted)) {
                XCTAssertEqual(($0 as? CocoaError)?.code, .fileWriteOutOfSpace)
            }
            let reopenStart = ProcessInfo.processInfo.systemUptime
            guard case .loaded(let reopened) = LibraryStore(root: workspace.directory).load() else {
                return XCTFail("An interrupted atomic write must retain the committed library.")
            }
            reopenSamples.append(ProcessInfo.processInfo.systemUptime - reopenStart)
            XCTAssertEqual(reopened.projects.first?.name, project.name)
            XCTAssertEqual(reopened.threads.map(\.id), committed.threads.map(\.id))

            let damaged = Data("truncated library fixture".utf8)
            try damaged.write(to: store.primaryURL, options: .atomic)
            let recoveryStart = ProcessInfo.processInfo.systemUptime
            let recoveryStore = LibraryStore(root: workspace.directory)
            guard case .recoveryRequired(let recovery) = recoveryStore.load() else {
                return XCTFail("A damaged primary must require confirmed recovery.")
            }
            let quarantined = try recoveryStore.restore(recovery)
            guard case .loaded(let restored) = LibraryStore(root: workspace.directory).load() else {
                return XCTFail("A confirmed restore must reopen the committed backup.")
            }
            recoverySamples.append(ProcessInfo.processInfo.systemUptime - recoveryStart)
            XCTAssertEqual(restored.projects.first?.name, project.name)
            XCTAssertEqual(restored.threads.map(\.id), committed.threads.map(\.id))
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(quarantined)), damaged)
        }
        try attach("library-interrupted-write-reopen", unit: "seconds", samples: reopenSamples)
        try attach("library-confirmed-backup-recovery", unit: "seconds", samples: recoverySamples)
    }

    #if DEBUG
    func testPersistenceRestartReopensCommittedSyntheticIdentity() async throws {
        try requireIsolatedHost()
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let identity = PersistenceRestartBenchmark.Identity(messageCount: 1_000)
        let prepared = try await runPersistenceChild(.init(phase: .prepare, identity: identity), in: workspace)
        let reopened = try await runPersistenceChild(.init(phase: .reopen, identity: prepared.receipt.identity),
                                                     in: workspace)
        XCTAssertEqual(prepared.receipt.identity, identity)
        XCTAssertEqual(reopened.receipt.identity, prepared.receipt.identity)
        XCTAssertNotEqual(reopened.receipt.processID, prepared.receipt.processID)
        XCTAssertGreaterThan(reopened.receipt.readyUptime, prepared.receipt.readyUptime)
    }

    func testPersistenceRestartRejectsMissingInvalidAndMismatchedState() async throws {
        try requireIsolatedHost()
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let identity = PersistenceRestartBenchmark.Identity(messageCount: 1_000)
        try await assertPersistenceChildRejected(.init(phase: .reopen, identity: identity), in: workspace)
        let unsupported = PersistenceRestartBenchmark.Identity(messageCount: 1_001)
        try await assertPersistenceChildRejected(.init(phase: .prepare, identity: unsupported), in: workspace)
        _ = try await runPersistenceChild(.init(phase: .prepare, identity: identity), in: workspace)

        var wrongAccount = identity
        wrongAccount.accountID = UUID()
        try await assertPersistenceChildRejected(.init(phase: .reopen, identity: wrongAccount), in: workspace)

        let store = LibraryStore(root: persistenceStore(in: workspace))
        let library = try Data(contentsOf: store.primaryURL)
        try Data("invalid fixture library".utf8).write(to: store.primaryURL, options: .atomic)
        try await assertPersistenceChildRejected(.init(phase: .reopen, identity: identity), in: workspace)
        try library.write(to: store.primaryURL, options: .atomic)

        let threads = store.root.appending(path: "threads")
        let turns = threads.appending(path: "\(identity.threadID.uuidString).turns")
        let turnFile = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: turns, includingPropertiesForKeys: nil
        ).first)
        let committedTurn = try String(contentsOf: turnFile, encoding: .utf8)
        let alteredTurn = committedTurn.replacingOccurrences(of: "Reorder threshold: 30.", with: "Reorder threshold: 31.")
        XCTAssertNotEqual(alteredTurn, committedTurn)
        try Data(alteredTurn.utf8).write(to: turnFile, options: .atomic)
        try await assertPersistenceChildRejected(.init(phase: .reopen, identity: identity), in: workspace)
        try FileManager.default.removeItem(at: turnFile)
        try await assertPersistenceChildRejected(.init(phase: .reopen, identity: identity), in: workspace)
    }

    func testPersistenceRestartRejectsUnmarkedRoot() async throws {
        try requireIsolatedHost()
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        try FileManager.default.removeItem(at: workspace.directory.appending(path: ".fixture-workspace"))
        let identity = PersistenceRestartBenchmark.Identity(messageCount: 1_000)
        try await assertPersistenceChildRejected(.init(phase: .prepare, identity: identity), in: workspace)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistenceStore(in: workspace).path))
    }

    func testPersistenceRestartReadinessRequiresExactReopenReceipt() {
        typealias Benchmark = PersistenceRestartBenchmark
        let identity = Benchmark.Identity(messageCount: 1_000)
        let reopen = Benchmark.Request(phase: .reopen, identity: identity)
        let time = 11.0
        let receipt = Benchmark.Receipt(phase: .reopen, launchID: reopen.launchID, identity: identity,
                                        processID: 200, readyUptime: time)
        XCTAssertEqual(receipt.validatedElapsed(for: reopen, spawnedAt: 10, observedAt: 12), 1)

        let invalid: [Benchmark.Receipt] = [
            .init(phase: .prepare, launchID: reopen.launchID, identity: identity, processID: 200, readyUptime: time),
            .init(phase: .reopen, launchID: UUID(), identity: identity, processID: 200, readyUptime: time),
            .init(phase: .reopen, launchID: reopen.launchID, identity: .init(messageCount: 1_000),
                  processID: 200, readyUptime: time),
            .init(phase: .reopen, launchID: reopen.launchID, identity: identity, processID: 0, readyUptime: time),
        ]
        for sample in invalid {
            XCTAssertNil(sample.validatedElapsed(for: reopen, spawnedAt: 10, observedAt: 12))
        }
        XCTAssertNil(receipt.validatedElapsed(for: reopen, spawnedAt: 11, observedAt: 12))
        XCTAssertNil(receipt.validatedElapsed(for: reopen, spawnedAt: 10, observedAt: 10.5))
    }

    func testPersistenceRestartChildTimeoutReapsStalledFixture() async throws {
        try requireIsolatedHost()
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let executable = try workspace.writeCLI("""
            #!/bin/sh
            trap '' TERM
            printf '%s\\n' "$$"
            exec /bin/sleep 30
            """)
        let result = try await launchPersistenceProcess(executable, in: workspace, environment: workspace.environment,
                                                       timeout: 1)
        XCTAssertFalse(result.output.succeeded)
        let pid = try XCTUnwrap(Int32(result.output.trimmedOutput))
        guard pid > 0 else { return XCTFail("Fixture did not report a valid child PID.") }
        let isAlive = Darwin.kill(pid, 0)
        let signalError = errno
        XCTAssertEqual(isAlive, -1)
        XCTAssertEqual(signalError, ESRCH)
        XCTAssertLessThan(result.observedAt - result.spawnedAt, 8)
    }

    func testMeasurePersistenceRestartToValidatedReadiness() async throws {
        try requireBenchmark()
        for count in [1_000, 10_000] {
            var samples: [Double] = []
            for _ in 0..<20 {
                let workspace = try TemporaryTestWorkspace()
                defer { workspace.cleanUp() }
                let identity = PersistenceRestartBenchmark.Identity(messageCount: count)
                let prepared = try await runPersistenceChild(.init(phase: .prepare, identity: identity), in: workspace)
                let reopened = try await runPersistenceChild(.init(phase: .reopen, identity: prepared.receipt.identity),
                                                             in: workspace)
                guard reopened.receipt.processID != prepared.receipt.processID,
                      reopened.receipt.readyUptime > prepared.receipt.readyUptime else {
                    return XCTFail("The validated receipt must come from a new process lifetime.")
                }
                samples.append(reopened.elapsed)
            }
            try attach("persistence-restart-ready-\(count)", unit: "seconds", samples: samples)
        }
    }

    private func persistenceStore(in workspace: TemporaryTestWorkspace) -> URL {
        workspace.directory.appending(path: "profile")
    }

    private func runPersistenceChild(
        _ request: PersistenceRestartBenchmark.Request,
        in workspace: TemporaryTestWorkspace
    ) async throws -> (receipt: PersistenceRestartBenchmark.Receipt, elapsed: TimeInterval) {
        let launch = try await launchPersistenceChild(request, in: workspace)
        guard launch.output.succeeded else {
            throw ShellError("Persistence benchmark child failed: \(launch.output.failureMessage)")
        }
        let receipt = try JSONDecoder().decode(PersistenceRestartBenchmark.Receipt.self, from: launch.output.stdout)
        let elapsed = try XCTUnwrap(receipt.validatedElapsed(
            for: request, spawnedAt: launch.spawnedAt, observedAt: launch.observedAt
        ), "Expected a fresh readiness receipt for \(request.phase).")
        return (receipt, elapsed)
    }

    private func assertPersistenceChildRejected(
        _ request: PersistenceRestartBenchmark.Request,
        in workspace: TemporaryTestWorkspace
    ) async throws {
        let launch = try await launchPersistenceChild(request, in: workspace)
        XCTAssertEqual(launch.output.status, EXIT_FAILURE, launch.output.failureMessage)
        XCTAssertTrue(launch.output.stdout.isEmpty)
    }

    private func launchPersistenceChild(
        _ request: PersistenceRestartBenchmark.Request,
        in workspace: TemporaryTestWorkspace
    ) async throws -> (output: ShellResult, spawnedAt: TimeInterval, observedAt: TimeInterval) {
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        let home = workspace.directory.resolvingSymlinksInPath().path
        var environment = workspace.environment
        environment["HOME"] = home
        environment["CFFIXED_USER_HOME"] = home
        environment["ENSEMBYTE_UNIT_TEST_HOST"] = "1"
        environment[PersistenceRestartBenchmark.environmentKey] = String(
            decoding: try JSONEncoder().encode(request), as: UTF8.self
        )
        do {
            return try await launchPersistenceProcess(executable, in: workspace, environment: environment,
                                                      timeout: request.phase == .prepare ? 60 : 30)
        } catch {
            throw ShellError("Could not run persistence benchmark child for \(request.phase): \(error)")
        }
    }

    private func launchPersistenceProcess(
        _ executable: URL,
        in workspace: TemporaryTestWorkspace,
        environment: [String: String],
        timeout: TimeInterval
    ) async throws -> (output: ShellResult, spawnedAt: TimeInterval, observedAt: TimeInterval) {
        let start = Mutex<TimeInterval?>(nil)
        let output = try await Shell.run(executable, [], in: workspace.directory, environment: environment,
                                         timeout: timeout, outputLimit: 4 * 1024, beforeLaunch: {
            start.withLock { $0 = ProcessInfo.processInfo.systemUptime }
        })
        let finished = ProcessInfo.processInfo.systemUptime
        return (output, try XCTUnwrap(start.withLock { $0 }), finished)
    }
    #endif

    @MainActor
    func testStreamBufferMarkdownAndMainQueue() async throws {
        try requireBenchmark()
        var buffering: [Double] = []
        var parsing: [Double] = []
        var layout: [Double] = []
        var mainQueue: [Double] = []
        for run in 0..<20 {
            let fragments = (0..<30).map { "### Inventory \(run)-\($0)\n\nStock count and **threshold**.\n\n" }
            let start = ProcessInfo.processInfo.systemUptime
            let responsiveness = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            DispatchQueue.main.async {
                responsiveness.continuation.yield(ProcessInfo.processInfo.systemUptime - start)
                responsiveness.continuation.finish()
            }
            var buffer = RuntimeStreamBuffer()
            for fragment in fragments {
                buffer.append(id: "fixture", kind: .message, text: fragment, existingBytes: 0)
            }
            let delta = try XCTUnwrap(buffer.drain()["fixture"])
            buffering.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertEqual(delta.text, fragments.joined())

            var prefix = ""
            var previous: (text: String, parse: MarkdownParser.Parse)?
            let parseStart = ProcessInfo.processInfo.systemUptime
            for fragment in fragments {
                prefix += fragment
                previous = (prefix, MarkdownParser.parse(prefix, extending: previous))
            }
            parsing.append(ProcessInfo.processInfo.systemUptime - parseStart)
            XCTAssertEqual(previous?.parse.blocks, MarkdownParser.parse(delta.text))

            let layoutStart = ProcessInfo.processInfo.systemUptime
            let host = NSHostingView(rootView: MarkdownView(text: delta.text).frame(width: 540))
            let size = host.fittingSize
            layout.append(ProcessInfo.processInfo.systemUptime - layoutStart)
            XCTAssertGreaterThan(size.height, 0)

            var iterator = responsiveness.stream.makeAsyncIterator()
            let delay = await iterator.next()
            mainQueue.append(try XCTUnwrap(delay))
        }
        try attach("stream-buffer-drain", unit: "seconds", samples: buffering)
        try attach("incremental-markdown-parse", unit: "seconds", samples: parsing)
        try attach("markdown-offscreen-layout", unit: "seconds", samples: layout)
        try attach("main-queue-delay-during-stream-layout", unit: "seconds", samples: mainQueue)
    }

    @MainActor
    func testProductionTimelineGroupingAndAssistantRowRasterization() async throws {
        try requireBenchmark()
        let model = AppModel()
        let runtime = model.runtime(for: UUID())
        await runtime.ensureLoaded()
        let visibleTurnCount = 6
        let blank = try png(try drawAssistantRows([], runtime: runtime))

        for messageCount in [1_000, 10_000] {
            let turnCount = messageCount / 2
            let entries: [TimelineEntry] = (0..<turnCount).flatMap { index in
                let turnID = UUID()
                let date = Date(timeIntervalSinceReferenceDate: Double(index))
                return [
                    TimelineEntry(TimelineItem(id: "question-\(index)", turnID: turnID, date: date,
                                               content: .user(UserMessage(text: "Review the synthetic inventory.")))),
                    TimelineEntry(TimelineItem(id: "answer-\(index)", turnID: turnID, date: date,
                                               content: .assistant(AssistantMessage(
                                                   text: "### Inventory \(index)\n\nStock is **above the reorder threshold**."
                                               ))))
                ]
            }
            let visibleIDs = ((turnCount - visibleTurnCount)..<turnCount).map { "answer-\($0)" }
            var samples: [Double] = []
            for _ in 0..<20 {
                let start = ProcessInfo.processInfo.systemUptime
                let blocks = DisplayBlock.build(
                    entries, meta: TimelineMeta.build(entries), showReasoning: false,
                    isRunning: false, hydraMergeID: nil
                )
                let rows = blocks.suffix(visibleTurnCount).compactMap { block -> TimelineEntry? in
                    guard case .turn(_, _, let entries, _, _) = block else { return nil }
                    return entries.last { $0.kind == .assistant }
                }
                let image = try drawAssistantRows(rows, runtime: runtime)
                samples.append(ProcessInfo.processInfo.systemUptime - start)

                XCTAssertEqual(blocks.count, turnCount)
                XCTAssertEqual(rows.map(\.id), visibleIDs)
                XCTAssertNotEqual(try png(image), blank, "The production assistant rows must draw content.")
            }
            try attach("transcript-group-and-raster-\(messageCount)", unit: "seconds", samples: samples)
        }
    }

    @MainActor
    private func drawAssistantRows(_ rows: [TimelineEntry], runtime: ThreadRuntime) throws -> CGImage {
        let content = VStack(alignment: .leading, spacing: 16) {
            ForEach(rows) { row in
                AssistantMessageRow(entry: row, summary: nil, runtime: runtime)
            }
        }
        .padding(24)
        .frame(width: 800, height: 600, alignment: .topLeading)
        .background(.white)
        .environment(\.colorScheme, .light)
        // ImageRenderer rasterizes SwiftUI content. Use the existing native SwiftUI prose path.
        .environment(\.markdownProseRuns, false)
        .environment(\.markdownBlockSelection, false)
        let renderer = ImageRenderer(content: content)
        renderer.isOpaque = true
        renderer.scale = 1
        return try XCTUnwrap(renderer.cgImage)
    }

    private func png(_ image: CGImage) throws -> Data {
        try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    @MainActor
    func testSyntheticProviderCancelToExit() async throws {
        try requireBenchmark()
        let workspace = try TemporaryTestWorkspace()
        defer { workspace.cleanUp() }
        let executable = try workspace.writeCLI("""
            #!/bin/sh
            printf '{"ready":true}\\n'
            exec /bin/sleep 5
            """)
        var samples: [Double] = []
        for _ in 0..<20 {
            let child = StdioProcess(executable: executable, arguments: [], directory: workspace.directory,
                                     environment: workspace.environment)
            try child.start()
            defer { child.terminate() }
            var iterator = child.messages.makeAsyncIterator()
            let ready = await iterator.next()
            XCTAssertEqual(ready, .object(["ready": .bool(true)]))
            XCTAssertTrue(child.isRunning)
            let start = ProcessInfo.processInfo.systemUptime
            await child.terminateAndWait(timeout: 2)
            samples.append(ProcessInfo.processInfo.systemUptime - start)
            XCTAssertFalse(child.isRunning)
        }
        try attach("synthetic-provider-stop-to-exit", unit: "seconds", samples: samples)
    }

    @MainActor
    func testWarmTimelineGroupingByEntryVersion() throws {
        try requireBenchmark()
        for count in [1_000, 10_000] {
            let entries = (0..<count).map { index in
                TimelineEntry(.init(id: "fixture-\(index)", turnID: nil, content: .assistant(.init(text: "Synthetic reply"))))
            }
            let version = TimelineEntriesVersion(runtimeID: UUID(), revision: 1, summaryRevision: 0)
            let legacy = TimelineBlockCache()
            let versioned = TimelineBlockCache()
            let expected = legacy.blocks(for: entries, showReasoning: false, isRunning: false, hydraMergeID: nil)
            XCTAssertEqual(expected, versioned.blocks(
                for: entries, showReasoning: false, isRunning: false, hydraMergeID: nil, version: version
            ))
            let calls = 200
            var baseline: [Double] = []
            var candidate: [Double] = []
            func time(_ cache: TimelineBlockCache, version: TimelineEntriesVersion?) -> Double {
                let start = ProcessInfo.processInfo.systemUptime
                for _ in 0..<calls {
                    _ = cache.blocks(for: entries, showReasoning: false, isRunning: false, hydraMergeID: nil, version: version)
                }
                return (ProcessInfo.processInfo.systemUptime - start) / Double(calls)
            }
            for index in 0..<20 {
                if index.isMultiple(of: 2) {
                    baseline.append(time(legacy, version: nil))
                    candidate.append(time(versioned, version: version))
                } else {
                    candidate.append(time(versioned, version: version))
                    baseline.append(time(legacy, version: nil))
                }
            }
            try attach("warm-timeline-grouping-scan-\(count)", unit: "seconds", samples: baseline)
            try attach("warm-timeline-grouping-version-\(count)", unit: "seconds", samples: candidate)
            XCTAssertLessThan(candidate.sorted()[18], baseline.sorted()[18] * 0.25)
        }
    }

    private func requireBenchmark() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["ENSEMBYTE_NATIVE_BENCHMARK"] == "1",
            "Use scripts/test_swift.sh --native-benchmark to collect native runtime timings."
        )
        try requireIsolatedHost()
    }

    private func requireIsolatedHost() throws {
        try XCTSkipUnless(EnsembyteApp.isUnitTestHost, "Use the isolated Debug XCTest host.")
        let environment = ProcessInfo.processInfo.environment
        let home = URL(fileURLWithPath: try XCTUnwrap(environment["HOME"])).resolvingSymlinksInPath()
        let support = try XCTUnwrap(FileManager.default.urls(for: .applicationSupportDirectory,
                                                            in: .userDomainMask).first)
        guard environment["CFFIXED_USER_HOME"] == environment["HOME"],
              !CaptureRun.isEnabled,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else {
            XCTFail("Benchmark storage must resolve inside the isolated test home.")
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private func attach(_ name: String, unit: String, samples: [Double]) throws {
        XCTAssertEqual(samples.count, 20)
        XCTAssertTrue(samples.allSatisfy { $0 >= 0 && $0.isFinite })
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
