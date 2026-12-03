/**
 * [INPUT]: Uses the isolated app host, ThreadTimeline, LibraryStore, and fake providers.
 * [OUTPUT]: Records sample distributions and verifies the observed native operations.
 * [POS]: Measures named runtime boundaries without starting account-backed services.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import SwiftUI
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

    @MainActor
    func testProductionTranscriptOffscreenRender() async throws {
        try requireBenchmark()
        let model = AppModel()
        let project = UUID()
        let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let liveResize = WindowLiveResize(window: window)
        defer { window.close() }

        let empty = ChatThread(projectID: project, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
        model.insertThread(empty)
        let emptyRuntime = model.runtime(for: empty.id)
        await emptyRuntime.ensureLoaded()
        let blank = try XCTUnwrap(drawTranscript(emptyRuntime, model: model, window: window, liveResize: liveResize, frame: frame)
            .representation(using: .png, properties: [:]))

        for count in [1_000, 10_000] {
            let thread = ChatThread(projectID: project, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            let path = Storage.threadURL(thread.id)
            model.insertThread(thread)
            var document = ThreadDocument(threadID: thread.id)
            document.items = (0..<count).map {
                TimelineItem(id: "render-\($0)", turnID: nil, content: .assistant(AssistantMessage(
                    text: "### Inventory \($0)\n\nStock and **reorder threshold**."
                )))
            }
            try JSONEncoder.storage.encode(document).write(to: path, options: .withoutOverwriting)
            let runtime = model.runtime(for: thread.id)
            defer {
                model.selectedThreadID = nil
                runtime.cancelPersistence()
                try? FileManager.default.removeItem(at: path)
            }
            await runtime.ensureLoaded()
            XCTAssertEqual(runtime.entries.count, count)

            var samples: [Double] = []
            for _ in 0..<20 {
                model.selectedThreadID = empty.id
                let start = ProcessInfo.processInfo.systemUptime
                model.selectedThreadID = thread.id
                let image = try drawTranscript(runtime, model: model, window: window, liveResize: liveResize, frame: frame)
                samples.append(ProcessInfo.processInfo.systemUptime - start)

                let drawn = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                XCTAssertNotEqual(drawn, blank, "The loaded production timeline must draw transcript content.")
            }
            try attach("transcript-offscreen-render-\(count)", unit: "seconds", samples: samples)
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

    @MainActor
    private func drawTranscript(
        _ runtime: ThreadRuntime, model: AppModel, window: NSWindow, liveResize: WindowLiveResize, frame: NSRect
    ) throws -> NSBitmapImageRep {
        let timeline = ThreadTimeline(
            runtime: runtime, scrollChrome: ChromeScrollModel(), scrollState: TimelineScrollState(),
            projectName: nil, workingDirectory: nil, supportsRewind: false, columnHeight: frame.height,
            showsMinimap: false, showsNewThreadPrompt: false
        )
        .environment(model)
        .environment(liveResize)
        .frame(width: frame.width, height: frame.height)
        .background(.white)
        let host = NSHostingView(rootView: timeline)
        window.contentView = host
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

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

    private func requireBenchmark() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(
            EnsembyteApp.isUnitTestHost && environment["ENSEMBYTE_NATIVE_BENCHMARK"] == "1",
            "Use scripts/test_swift.sh --native-benchmark to collect native runtime timings."
        )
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
