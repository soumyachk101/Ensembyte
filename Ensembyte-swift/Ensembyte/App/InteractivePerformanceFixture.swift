/**
 * [INPUT]: Uses a marked Debug profile, the production window and timeline, ThreadColumns lifecycle events, and ScreenCaptureKit.
 * [OUTPUT]: Emits startup, displayed input, stream timing, timeline operations, and phase samples for transcript and host retention.
 * [POS]: Drives only synthetic transcripts and local startup services in a disposable child process.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
#if DEBUG
import AppKit
import CoreMedia
import CoreVideo
import Darwin
@preconcurrency import ScreenCaptureKit
import SwiftUI
import Synchronization

@MainActor
final class InteractivePerformanceFixture {
    struct Receipt: Codable {
        var schemaVersion = 1
        let request: InteractiveBenchmarkProfile.Request
        let processID: Int32
        let windowNumber: Int
        let readyAt: TimeInterval
        let captureRequestedAt: TimeInterval?
        let captureStartedAt: TimeInterval?
        let captureFailure: String?
        let deliveredFrames: Int
        let completeFrames: Int
        let timestampedFrames: Int
        let visibleFrames: Int
        let idleCPUPercent: Double
        let idleResidentBytes: UInt64
        let transcriptMemoryRetention: TranscriptMemoryRetention?
        let samples: [DisplayedBenchmarkCorrelation.Sample]
        let scrollFrameIntervals: [TimeInterval]
        let streamDeltasDuringScroll: [Int]
        let scrollStreamActivity: ScrollStreamActivity
        let scrollTimelineOperations: [String: OperationSamples]
        let scrollTimelineOutline: OutlineSamples?
        let scrollCapture: ScrollCapture?
    }

    struct TranscriptMemoryRetention: Codable {
        let selectedMessages: Int
        let inactiveMessagesBeforeRelease: Int
        let didReleaseInactiveRuntime: Bool
        let inactiveRuntimeStillAlive: Bool?
        let registeredRuntimeAfterRelease: Bool?
        let registeredRuntimeIsOriginal: Bool?
        let residentBytesBeforeRelease: UInt64
        let residentBytesAfterRelease: UInt64?
        let inactiveHost: InactiveHostDiagnostics?
        let memoryPhases: [MemoryPhaseSample]?
    }

    enum MemoryPhase: String, Codable {
        case beforeActiveTimelineHydration, afterActiveTimelineHydration, afterSwitching
        case beforeInactiveRuntimeRelease, afterInactiveRuntimeRelease, afterSettle
    }

    struct MemoryPhaseSample: Codable {
        let phase: MemoryPhase
        var sampledAt: TimeInterval?
        var residentBytes: UInt64?
        // Counts the AppModel registry. The weak runtime sample measures survival after removal.
        var liveRuntimeCount: Int?
        var mountedWindowCount: Int?
        var mountedWindowBlockCount: Int?
        var cachedBlockCount: Int?
        var missingReason: String?
        var missingReasons: [String: String] = [:]
    }

    @MainActor
    private final class RuntimeSample {
        weak var runtime: ThreadRuntime?
        let entryCount: Int

        init(_ runtime: ThreadRuntime?) {
            self.runtime = runtime
            entryCount = runtime?.entries.count ?? 0
        }
    }

    struct InactiveHostDiagnostics: Codable {
        let existedAtEviction: Bool
        let observedEvictionRevision: Bool
        let enteredRetirement: Bool?
        let detached: Bool?
        let stillAliveAtSample: Bool?
        let stillAttachedAtSample: Bool?
        let newHostCount: Int
    }

    @MainActor
    final class ThreadHostProbe {
        private final class Host {
            weak var view: NSView?
            weak var pane: NSView?
            var enteredRetirement = false
            var detached = false

            init(_ view: NSView, in pane: NSView) {
                self.view = view
                self.pane = pane
            }
        }

        private struct Observation {
            let thread: UUID
            let host: Host?
            var expectedRevision: UInt64?
            var observedEvictionRevision = false
            var newHostCount = 0
        }

        private var hosts: [UUID: Host] = [:]
        private var observation: Observation?

        func register(_ view: NSView, thread: UUID, in pane: NSView) {
            guard hosts[thread]?.view !== view else { return }
            hosts[thread] = Host(view, in: pane)
            if observation?.thread == thread, observation?.host?.view !== view {
                observation?.newHostCount += 1
            }
        }

        func begin(thread: UUID) {
            let host = hosts[thread]
            observation = Observation(thread: thread, host: host?.view == nil ? nil : host)
        }

        func expect(revision: UInt64) {
            observation?.expectedRevision = revision
        }

        func end() {
            observation = nil
        }

        func observe(revision: UInt64, in pane: NSView) {
            guard let observation, observation.expectedRevision == revision,
                  observation.host == nil || observation.host?.pane === pane else { return }
            self.observation?.observedEvictionRevision = true
        }

        func retire(_ view: NSView, thread: UUID) {
            if let host = hosts[thread], host.view === view { host.enteredRetirement = true }
            if let observation, observation.thread == thread, let host = observation.host, host.view === view {
                host.enteredRetirement = true
            }
        }

        func tracks(_ view: NSView) -> Bool {
            observation?.host?.view === view || hosts.values.contains { $0.view === view }
        }

        func detach(_ view: NSView) {
            guard view.superview == nil else { return }
            hosts.values.first { $0.view === view }?.detached = true
            if let host = observation?.host, host.view === view { host.detached = true }
        }

        var diagnostics: InactiveHostDiagnostics? {
            guard let observation else { return nil }
            let host = observation.host
            let view = host?.view
            return InactiveHostDiagnostics(existedAtEviction: host != nil,
                                           observedEvictionRevision: observation.observedEvictionRevision,
                                           enteredRetirement: host?.enteredRetirement,
                                           detached: host?.detached,
                                           stillAliveAtSample: host.map { _ in view != nil },
                                           stillAttachedAtSample: host.map { _ in view?.superview != nil },
                                           newHostCount: observation.newHostCount)
        }
    }

    struct ScrollStreamActivity: Codable {
        fileprivate(set) var timersArmed = 0
        fileprivate(set) var timerWakesWhileScrolling = 0
        fileprivate(set) var timerWakesBeforeCurrentDeadline = 0
        fileprivate(set) var rowsDrained = 0
    }

    enum TimelineOperation: String, CaseIterable {
        case grouping, mountWindow, loadEarlier
    }

    struct OperationSamples: Codable {
        fileprivate(set) var seconds: [TimeInterval] = []
        fileprivate(set) var dropped = 0
    }

    struct OutlineSamples: Codable {
        fileprivate(set) var evaluations = 0
        fileprivate(set) var builds = 0
    }

    nonisolated struct ScrollCapture: Codable {
        let workloadSeconds: TimeInterval
        let recordedVisibleCompleteFrames: Int
        let intervalsSeconds: [TimeInterval]
        let dropped: Int
    }

    nonisolated struct ScrollFrameProbe {
        let startedAt: TimeInterval
        let sampleLimit: Int
        private var endedAt: TimeInterval?
        private var timestamps: Set<TimeInterval> = []
        private var dropped = 0

        init(startedAt: TimeInterval, sampleLimit: Int = 512) {
            self.startedAt = startedAt
            self.sampleLimit = sampleLimit
        }

        mutating func stop(at time: TimeInterval) {
            endedAt = time
        }

        mutating func record(_ time: TimeInterval) {
            guard time.isFinite, time >= startedAt, time <= (endedAt ?? .infinity),
                  !timestamps.contains(time) else { return }
            if timestamps.count < sampleLimit {
                timestamps.insert(time)
            } else {
                dropped += 1
            }
        }

        var receipt: ScrollCapture? {
            guard let endedAt, endedAt > startedAt else { return nil }
            let times = timestamps.filter { $0 <= endedAt }.sorted()
            let intervals = zip(times.dropFirst(), times).map { $0 - $1 }
            return ScrollCapture(workloadSeconds: endedAt - startedAt,
                                 recordedVisibleCompleteFrames: times.count, intervalsSeconds: intervals, dropped: dropped)
        }
    }

    private enum Failure: Error {
        case unsafeProfile, invalidFixture, localService, transcriptNotReady
    }

    private struct TimelineTarget {
        weak var marker: BenchmarkMarkerView?
        weak var scrollView: NSScrollView?
        var mountedBlockCount = 0
    }

    private struct Input {
        let token: Int
        let kind: DisplayedBenchmarkCorrelation.Kind
        let thread: UUID
    }

    private static let fixedPath = "/usr/bin:/bin:/usr/sbin:/sbin"
    private static let providerScript = """
        #!/bin/sh
        test "$1" = app-server || exit 2
        IFS= read -r request || exit 3
        case "$request" in *'"initialize"'*) ;; *) exit 4 ;; esac
        printf '%s\\n' '{"id":1,"result":{}}'
        IFS= read -r notification || exit 5
        case "$notification" in *'"initialized"'*) ;; *) exit 6 ;; esac
        IFS= read -r request || exit 7
        case "$request" in *'"model/list"'*) ;; *) exit 8 ;; esac
        printf '%s\\n' '{"id":2,"result":{"data":[{"id":"fixture-model","displayName":"Synthetic local model","isDefault":true}]}}'
        # Leave the pipe open until the production client closes the connection.
        IFS= read -r ignored
        """
    private(set) static var active: InteractivePerformanceFixture?
    nonisolated static var now: TimeInterval { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private let profile: InteractiveBenchmarkProfile
    private let model: AppModel
    private let window: NSWindow
    let threadHostProbe = ThreadHostProbe()
    private var correlation: DisplayedBenchmarkCorrelation
    private var timelines: [UUID: TimelineTarget] = [:]
    private var pending: Input?
    private var firstFrame: Int?
    private var captureRequestedAt: TimeInterval?
    private var captureStartedAt: TimeInterval?
    private var captureFailure: String?
    private var stream: SCStream?
    private var captureOutput: BenchmarkCaptureOutput?
    private var localServiceReady = false
    private var visibleFrames = 0
    private var samplingScrollStreamActivity = false
    private var scrollStreamActivity = ScrollStreamActivity()
    private var scrollFrameProbe: ScrollFrameProbe?
    private var scrollTimelineOperations = Dictionary(uniqueKeysWithValues:
        TimelineOperation.allCases.map { ($0.rawValue, OperationSamples()) }
    )
    private var scrollTimelineOutline = OutlineSamples()

    private init(profile: InteractiveBenchmarkProfile, model: AppModel, window: NSWindow) {
        self.profile = profile
        self.model = model
        self.window = window
        correlation = DisplayedBenchmarkCorrelation(window: window.windowNumber)
    }

    nonisolated static func messages(count: Int, thread: Int) -> [TimelineItem] {
        (0..<count).map { index in
            let content: TimelineItem.Content
            if index.isMultiple(of: 2) {
                content = .user(UserMessage(text: "Inspect synthetic inventory \(thread), batch \(index / 2)."))
            } else {
                content = .assistant(AssistantMessage(text: """
                    **Inventory \(thread), batch \(index / 2)**

                    - Prepared the local fixture.
                    - Verified the synthetic item counts.

                    `fixture-status: ready`
                    """))
            }
            return TimelineItem(id: "fixture-\(thread)-\(index)", turnID: nil,
                                date: Date(timeIntervalSince1970: 1_799_000_000 + Double(index)), content: content)
        }
    }

    private static func threadID(for index: Int) -> UUID {
        UUID(uuid: (0x81, 0x16, 0xa1, 0xf6, 0xe4, 0x93, 0x45, 0x4b, 0x8e, 0xef, 0, 0, 0, 0, 0, UInt8(index)))
    }

    private static func projectDirectory(in profile: InteractiveBenchmarkProfile) -> URL {
        profile.workspace.appending(path: "synthetic-project", directoryHint: .isDirectory)
    }

    private static func providerExecutable(in profile: InteractiveBenchmarkProfile) -> URL {
        profile.workspace.appending(path: "synthetic-provider")
    }

    static func prepare(_ profile: InteractiveBenchmarkProfile) throws {
        let manager = FileManager.default
        let projectDirectory = projectDirectory(in: profile)
        try manager.createDirectory(at: profile.workspace, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: projectDirectory, withIntermediateDirectories: false)
        let threads = profile.storageRoot.appending(path: "threads", directoryHint: .isDirectory)

        let project = Project(name: "Synthetic inventory", path: projectDirectory.path)
        var library = Library()
        library.projects = [project]
        for index in 0..<2 {
            var thread = ChatThread(projectID: project.id, provider: .codex, model: nil, effort: nil, runtimeMode: .supervised)
            thread.id = threadID(for: index)
            thread.title = "Synthetic inventory \(index + 1)"
            thread.updatedAt = Date(timeIntervalSince1970: 1_800_000_000 - Double(index))
            thread.lastStatus = .completed
            thread.hydraEnabled = false
            library.threads.append(thread)
        }
        try LibraryStore(root: profile.storageRoot).save(library)
        try manager.createDirectory(at: threads, withIntermediateDirectories: false)
        for (index, thread) in library.threads.enumerated() {
            var document = ThreadDocument(threadID: thread.id)
            document.items = messages(count: profile.request.messageCount, thread: index)
            try JSONEncoder.storage.encode(document).write(
                to: threads.appending(path: "\(thread.id.uuidString).json"), options: .withoutOverwriting
            )
        }
        if (profile.request.streamWorkers ?? 0) > 0 {
            try DisplayedBenchmarkProviderLoad.prepare(in: profile.workspace)
        }
        let executable = providerExecutable(in: profile)
        try Data(Self.providerScript.utf8).write(to: executable, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        try JSONEncoder().encode(profile.request).write(
            to: profile.workspace.appending(path: "request.json"), options: .withoutOverwriting
        )
    }

    static func run() async -> Never {
        do {
            guard let profile = InteractiveBenchmarkProfile.current, CaptureRun.outputDirectory == nil else {
                throw Failure.unsafeProfile
            }
            try validatePreparedProfile(profile)
            guard let defaults = CaptureRun.defaults else { throw Failure.unsafeProfile }
            defaults.set(true, forKey: "hasSeenTour")
            defer { defaults.removePersistentDomain(forName: profile.defaultsSuite) }
            let outcome: Receipt
            do {
                NSApp.setActivationPolicy(.regular)
                let windows = WindowManager.shared
                let window = windows.makeBenchmarkWindow()
                let fixture = InteractivePerformanceFixture(profile: profile, model: windows.model, window: window)
                active = fixture
                outcome = try await fixture.measure(using: windows)
                window.orderOut(nil)
            }
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(outcome))
            defaults.removePersistentDomain(forName: profile.defaultsSuite)
            exit(EXIT_SUCCESS)
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("Displayed benchmark child: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func validatePreparedProfile(_ profile: InteractiveBenchmarkProfile) throws {
        let threads = profile.storageRoot.appending(path: "threads", directoryHint: .isDirectory)
        for directory in [profile.workspace, profile.storageRoot, threads, projectDirectory(in: profile)] {
            var metadata = stat()
            guard lstat(directory.path, &metadata) == 0, metadata.st_uid == getuid(),
                  metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw Failure.unsafeProfile }
        }
        let manifest = profile.workspace.appending(path: "request.json")
        let executable = providerExecutable(in: profile)
        guard let data = try LibraryStore.readRegularFile(manifest),
              try JSONDecoder().decode(InteractiveBenchmarkProfile.Request.self, from: data) == profile.request,
              try LibraryStore.readRegularFile(executable) == Data(providerScript.utf8),
              try (profile.request.streamWorkers ?? 0) == 0 || DisplayedBenchmarkProviderLoad.validate(in: profile.workspace) else {
            throw Failure.invalidFixture
        }
    }

    func startLocalServices() async {
        let environment = [
            "HOME": profile.home.path, "CFFIXED_USER_HOME": profile.home.path, "PATH": Self.fixedPath,
        ]
        do {
            try await model.providers.loadBenchmarkCatalog(executable: Self.providerExecutable(in: profile),
                                                           environment: environment)
            localServiceReady = model.providers.models(for: .codex).map(\.id) == ["fixture-model"]
        } catch {
            localServiceReady = false
        }
    }

    private func measure(using windows: WindowManager) async throws -> Receipt {
        var memoryPhases = [Self.sampleMemoryPhase(.beforeActiveTimelineHydration, model: model, fixture: self)]
        let startup = begin(.firstFrame)
        firstFrame = startup
        correlation.candidate(startup, at: Self.now)
        windows.presentBenchmarkWindow(window)
        async let capture: Void = startCapture()
        model.openThreadOnLaunch()
        await model.bootstrap()

        guard localServiceReady else { throw Failure.localService }
        guard model.isLibraryLoaded, let selected = model.selectedThreadID else { throw Failure.invalidFixture }
        do {
            let runtime = model.runtime(for: selected)
            await runtime.ensureLoaded()
            guard runtime.entries.count == profile.request.messageCount else { throw Failure.transcriptNotReady }
        }
        let readyUptime = ProcessInfo.processInfo.systemUptime
        let readyAt = Self.now
        mark("Benchmark Ready", token: 0, at: readyAt)
        await capture

        // Allow the production timeline's initial history expansion and scroll hold to settle.
        try await Task.sleep(for: .seconds(2))
        memoryPhases.append(Self.sampleMemoryPhase(.afterActiveTimelineHydration, model: model, fixture: self))
        for _ in 0..<12 {
            try await measureSwitch()
        }
        memoryPhases.append(Self.sampleMemoryPhase(.afterSwitching, model: model, fixture: self))
        try await Task.sleep(for: .seconds(2))
        let streamDeltas = try await measureScrollWorkload()
        try await Task.sleep(for: .milliseconds(400))
        supersedePending()
        if let stream { try? await stream.stopCapture() }
        try await Task.sleep(for: .seconds(2))
        let idle = try await AppDelegate.sampleBenchmarkIdle(readyUptime: readyUptime)
        let counters = captureOutput?.counters
        let missingReason = captureFailure ?? (visibleFrames == 0 ? "no-visible-compositor-frame" : "no-correlated-frame")
        let samples = correlation.finished(reason: missingReason)
        let scrollFrames = samples.filter { $0.kind == .scroll }.compactMap(\.presentedAt).sorted()
        let intervals = zip(scrollFrames.dropFirst(), scrollFrames).map { later, earlier in later - earlier }
        let retention = try await Self.measureTranscriptMemoryRetention(model: model, precedingPhases: memoryPhases)
        return Receipt(request: profile.request, processID: getpid(), windowNumber: correlation.window, readyAt: readyAt,
                       captureRequestedAt: captureRequestedAt, captureStartedAt: captureStartedAt,
                       captureFailure: captureFailure, deliveredFrames: counters?.delivered ?? 0,
                       completeFrames: counters?.complete ?? 0, timestampedFrames: counters?.timestamped ?? 0,
                       visibleFrames: visibleFrames, idleCPUPercent: idle.idleCPUPercent,
                       idleResidentBytes: idle.idleResidentBytes, transcriptMemoryRetention: retention, samples: samples,
                       scrollFrameIntervals: intervals, streamDeltasDuringScroll: streamDeltas,
                       scrollStreamActivity: scrollStreamActivity, scrollTimelineOperations: scrollTimelineOperations,
                       scrollTimelineOutline: scrollTimelineOutline,
                       scrollCapture: scrollFrameProbe?.receipt)
    }

    static func measureTranscriptMemoryRetention(
        model: AppModel, settle: Duration = .seconds(2), precedingPhases: [MemoryPhaseSample] = []
    ) async throws -> TranscriptMemoryRetention {
        guard let selected = model.selectedThreadID,
              let inactive = model.sidebarThreads.first(where: { $0.id != selected })?.id else {
            throw Failure.invalidFixture
        }
        let selectedMessages = model.existingRuntime(for: selected)?.entries.count ?? 0
        let runtimeSample = RuntimeSample(model.existingRuntime(for: inactive))
        let residentBytesBeforeRelease = try AppDelegate.benchmarkResidentBytes()
        let fixture = active.flatMap { $0.model === model ? $0 : nil }
        var phases = precedingPhases
        phases.append(sampleMemoryPhase(.beforeInactiveRuntimeRelease, model: model, fixture: fixture,
                                        residentBytes: residentBytesBeforeRelease))
        let hostProbe = fixture?.threadHostProbe
        hostProbe?.begin(thread: inactive)
        hostProbe?.expect(revision: model.runtimeEvictionRevision &+ 1)
        defer { hostProbe?.end() }
        let released = runtimeSample.entryCount > 0 && model.releaseIdleRuntime(inactive)
        let settled: MemoryPhaseSample
        if released {
            phases.append(sampleMemoryPhase(.afterInactiveRuntimeRelease, model: model, fixture: fixture))
            try await Task.sleep(for: settle)
            settled = sampleMemoryPhase(.afterSettle, model: model, fixture: fixture)
        } else {
            let reason: String
            if runtimeSample.runtime == nil {
                reason = "inactive-runtime-unavailable"
            } else if runtimeSample.entryCount == 0 {
                reason = "inactive-runtime-has-no-messages"
            } else {
                reason = "inactive-runtime-release-declined"
            }
            phases.append(MemoryPhaseSample(phase: .afterInactiveRuntimeRelease, missingReason: reason))
            settled = MemoryPhaseSample(phase: .afterSettle, missingReason: reason)
        }
        phases.append(settled)
        let registeredRuntime = model.existingRuntime(for: inactive)
        return TranscriptMemoryRetention(selectedMessages: selectedMessages,
                                         inactiveMessagesBeforeRelease: runtimeSample.entryCount,
                                         didReleaseInactiveRuntime: released,
                                         inactiveRuntimeStillAlive: released ? runtimeSample.runtime != nil : nil,
                                         registeredRuntimeAfterRelease: released ? registeredRuntime != nil : nil,
                                         registeredRuntimeIsOriginal: released && registeredRuntime != nil ? registeredRuntime === runtimeSample.runtime : nil,
                                         residentBytesBeforeRelease: residentBytesBeforeRelease,
                                         residentBytesAfterRelease: settled.residentBytes,
                                         inactiveHost: released ? hostProbe?.diagnostics : nil,
                                         memoryPhases: phases)
    }

    private static func sampleMemoryPhase(
        _ phase: MemoryPhase, model: AppModel, fixture: InteractivePerformanceFixture?, residentBytes: UInt64? = nil
    ) -> MemoryPhaseSample {
        var sample = MemoryPhaseSample(phase: phase, sampledAt: now)
        do {
            sample.residentBytes = try residentBytes ?? AppDelegate.benchmarkResidentBytes()
        } catch {
            sample.missingReasons["residentBytes"] = "resident-memory-query-failed (\(error))"
        }
        sample.liveRuntimeCount = model.liveRuntimes.count
        sample.cachedBlockCount = TimelineBlockCache.benchmarkCachedBlockCount(for: model.threads.map(\.id))

        let unavailable: String
        if let fixture {
            // Include hidden columns still attached to the benchmark window during retirement.
            let mounted = fixture.timelines.filter { $0.value.scrollView?.window === fixture.window }
            if phase == .beforeActiveTimelineHydration || model.selectedThreadID.flatMap({ mounted[$0] }) != nil {
                sample.mountedWindowCount = mounted.count
                sample.mountedWindowBlockCount = mounted.values.reduce(0) { $0 + $1.mountedBlockCount }
                return sample
            }
            unavailable = "active-timeline-window-not-observed"
        } else {
            unavailable = "timeline-probe-unavailable"
        }
        sample.missingReasons["mountedWindowCount"] = unavailable
        sample.missingReasons["mountedWindowBlockCount"] = unavailable
        return sample
    }

    private func measureSwitch() async throws {
        supersedePending()
        let token = begin(.threadSwitch)
        let order = model.sidebarThreads
        guard let index = order.firstIndex(where: { $0.id != model.selectedThreadID }), index < 2,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: Self.now, windowNumber: window.windowNumber, context: nil,
                characters: String(index + 1), charactersIgnoringModifiers: String(index + 1),
                isARepeat: false, keyCode: [18, 19][index]) else {
            correlation.miss(token, reason: "switch-input-unavailable")
            return
        }
        pending = Input(token: token, kind: .threadSwitch, thread: order[index].id)
        NSApp.sendEvent(event)
        let deadline = Self.now + (captureFailure == nil ? 0.45 : 0.12)
        while !correlation.isPresented(token), Self.now < deadline {
            try await Task.sleep(for: .milliseconds(8))
        }
        if pending?.token == token { pending = nil }
        if model.selectedThreadID != order[index].id {
            correlation.miss(token, reason: "switch-input-not-routed")
        } else if !correlation.isPresented(token) {
            correlation.miss(token, reason: captureFailure ?? "switch-presentation-timeout")
        }
    }

    private func measureScrollWorkload() async throws -> [Int] {
        let workerCount = profile.request.streamWorkers ?? 0
        let load: DisplayedBenchmarkProviderLoad?
        if workerCount > 0, let thread = model.selectedThreadID {
            load = DisplayedBenchmarkProviderLoad(profile: profile, runtime: model.runtime(for: thread), count: workerCount)
        } else {
            load = nil
        }
        defer { load?.stop() }
        try await load?.start()
        let before = load?.deltas ?? []
        samplingScrollStreamActivity = true
        scrollFrameProbe = ScrollFrameProbe(startedAt: Self.now)
        defer {
            if samplingScrollStreamActivity { scrollFrameProbe?.stop(at: Self.now) }
            samplingScrollStreamActivity = false
        }
        for _ in 0..<60 {
            measureScroll()
            try await Task.sleep(for: .milliseconds(16))
        }
        scrollFrameProbe?.stop(at: Self.now)
        samplingScrollStreamActivity = false
        let after = load?.deltas ?? []
        let measured = zip(after, before).map { $0.0 - $0.1 }
        load?.stop()
        await load?.waitForExit()
        guard measured.count == workerCount, measured.allSatisfy({ $0 > 0 }) else {
            throw Failure.transcriptNotReady
        }
        return measured
    }

    private func measureScroll() {
        supersedePending()
        let token = begin(.scroll)
        guard let thread = model.selectedThreadID, let scroll = timelines[thread]?.scrollView,
              scroll.window === window,
              let cgEvent = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 36, wheel2: 0, wheel3: 0),
              let event = NSEvent(cgEvent: cgEvent) else {
            correlation.miss(token, reason: "scroll-input-unavailable")
            return
        }
        pending = Input(token: token, kind: .scroll, thread: thread)
        scroll.scrollWheel(with: event)
    }

    private func supersedePending() {
        guard let input = pending else { return }
        correlation.miss(input.token, reason: "no-timeline-update-before-next-input")
        pending = nil
    }

    func threadHostProbe(in candidate: NSWindow?) -> ThreadHostProbe? {
        candidate === window ? threadHostProbe : nil
    }

    func register(marker: BenchmarkMarkerView, thread: UUID) {
        guard marker.window === window else { return }
        timelines[thread, default: TimelineTarget()].marker = marker
        timelineVisible(thread)
    }

    func register(scrollView: NSScrollView, thread: UUID, mountedBlockCount: Int) {
        guard scrollView.window === window else { return }
        timelines[thread, default: TimelineTarget()].scrollView = scrollView
        timelines[thread, default: TimelineTarget()].mountedBlockCount = mountedBlockCount
    }

    func timelineVisible(_ thread: UUID) {
        guard pending?.kind == .threadSwitch else { return }
        markTimelineCandidate(thread)
    }

    func timelineScrolled(_ thread: UUID, points: Double, layoutChanged: Bool) {
        guard let input = pending, input.kind == .scroll, input.thread == thread,
              correlation.scrollMoved(input.token, points: points, layoutChanged: layoutChanged) else { return }
        markTimelineCandidate(thread)
    }

    func streamTimerArmed(thread: UUID) {
        guard samplingScrollStreamActivity, model.selectedThreadID == thread else { return }
        scrollStreamActivity.timersArmed += 1
    }

    func streamTimerWoke(thread: UUID, scrolling: Bool, beforeCurrentDeadline: Bool) {
        guard samplingScrollStreamActivity, model.selectedThreadID == thread, scrolling else { return }
        scrollStreamActivity.timerWakesWhileScrolling += 1
        if beforeCurrentDeadline { scrollStreamActivity.timerWakesBeforeCurrentDeadline += 1 }
    }

    func streamDrained(thread: UUID, rows: Int) {
        guard samplingScrollStreamActivity, model.selectedThreadID == thread else { return }
        scrollStreamActivity.rowsDrained += rows
    }

    func beginTimelineOperation(thread: UUID) -> TimeInterval? {
        guard samplingScrollStreamActivity, model.selectedThreadID == thread else { return nil }
        return Self.now
    }

    func recordTimelineOutline(thread: UUID, reused: Bool) {
        guard samplingScrollStreamActivity, model.selectedThreadID == thread else { return }
        scrollTimelineOutline.evaluations += 1
        if !reused { scrollTimelineOutline.builds += 1 }
    }

    func finishTimelineOperation(_ operation: TimelineOperation, started: TimeInterval?) {
        guard let started else { return }
        let elapsed = Self.now - started
        let key = operation.rawValue
        if scrollTimelineOperations[key, default: OperationSamples()].seconds.count < 512 {
            scrollTimelineOperations[key, default: OperationSamples()].seconds.append(elapsed)
        } else {
            scrollTimelineOperations[key, default: OperationSamples()].dropped += 1
        }
    }

    private func markTimelineCandidate(_ thread: UUID) {
        guard let input = pending, input.thread == thread, model.selectedThreadID == thread,
              (model.existingRuntime(for: thread)?.entries.count ?? 0) >= profile.request.messageCount,
              let marker = timelines[thread]?.marker, marker.window === window,
              !marker.isHiddenOrHasHiddenAncestor else { return }
        let at = Self.now
        correlation.candidate(input.token, at: at)
        mark("Benchmark Timeline Candidate", token: input.token, at: at)
        marker.setToken(input.token)
        pending = nil
    }

    private func begin(_ kind: DisplayedBenchmarkCorrelation.Kind) -> Int {
        let at = Self.now
        let token = correlation.begin(kind, at: at)
        switch kind {
        case .firstFrame: mark("Benchmark Window Order", token: token, at: at)
        case .threadSwitch: mark("Benchmark Switch Input", token: token, at: at)
        case .scroll: mark("Benchmark Scroll Input", token: token, at: at)
        }
        return token
    }

    private func mark(_ name: StaticString, token: Int, at time: TimeInterval) {
        DisplayedBenchmarkSignposts.mark(name, launch: profile.request.launchID, window: correlation.window, token: token, at: time)
    }

    private func startCapture() async {
        guard window.screen != nil, correlation.window > 0 else {
            captureFailure = "no-windowserver-display"
            return
        }
        captureRequestedAt = Self.now
        do {
            let content = try await SCShareableContent.currentProcess
            guard let ownWindow = content.windows.first(where: { Int($0.windowID) == correlation.window }) else {
                captureFailure = "fixture-window-unavailable-for-capture"
                return
            }
            let filter = SCContentFilter(desktopIndependentWindow: ownWindow)
            let config = SCStreamConfiguration()
            let size = window.frame.size
            guard size.width >= 2, size.height >= 2 else {
                captureFailure = "invalid-fixture-window-size"
                return
            }
            config.width = Int(size.width / 2) * 2
            config.height = Int(size.height / 2) * 2
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.ignoreShadowsSingleWindow = true
            config.showsCursor = false
            let output = BenchmarkCaptureOutput { [weak self] frame in
                Task { @MainActor in self?.accept(frame) }
            } onStop: { [weak self] in
                Task { @MainActor in self?.captureFailure = "compositor-stream-stopped" }
            }
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: .init(label: "org.ensembyte.benchmark-capture"))
            captureOutput = output
            self.stream = stream
            try await stream.startCapture()
            captureStartedAt = Self.now
        } catch {
            let failure = error as NSError
            captureFailure = "compositor-capture-unavailable (\(failure.domain) \(failure.code))"
        }
    }

    private func accept(_ frame: BenchmarkCaptureOutput.Frame) {
        guard window.screen != nil, window.isVisible, window.occlusionState.contains(.visible) else { return }
        visibleFrames += 1
        scrollFrameProbe?.record(frame.time)
        if let token = firstFrame,
           correlation.observe(window: correlation.window, token: token, at: frame.time) {
            firstFrame = nil
            mark("Benchmark Compositor Frame", token: token, at: frame.time)
            return
        }
        if let token = frame.token,
           correlation.observe(window: correlation.window, token: token, at: frame.time) {
            mark("Benchmark Compositor Frame", token: token, at: frame.time)
        }
    }
}

struct BenchmarkTimelineMarker: NSViewRepresentable {
    let thread: UUID

    func makeNSView(context: Context) -> BenchmarkMarkerView { BenchmarkMarkerView(thread: thread) }

    func updateNSView(_ marker: BenchmarkMarkerView, context: Context) {
        InteractivePerformanceFixture.active?.register(marker: marker, thread: thread)
    }
}

final class BenchmarkMarkerView: NSView {
    nonisolated static let cell = 6
    nonisolated static let width = cell * 11
    private let thread: UUID
    private var token = 0

    init(thread: UUID) {
        self.thread = thread
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        InteractivePerformanceFixture.active?.register(marker: self, thread: thread)
    }

    func setToken(_ value: Int) {
        token = value
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard token > 0 else { return }
        var colors: [NSColor] = [.magenta, .cyan]
        for bit in 0..<8 {
            let mask = 1 << bit
            colors.append((token & mask) == 0 ? .black : .white)
        }
        colors.append(.red)
        let cell = CGFloat(Self.cell)
        for (index, color) in colors.enumerated() {
            color.setFill()
            NSBezierPath(rect: NSRect(x: CGFloat(index) * cell, y: 0, width: cell, height: cell)).fill()
        }
    }
}

private final class BenchmarkCaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Counters: Sendable {
        var delivered = 0
        var complete = 0
        var timestamped = 0
    }

    struct Frame: Sendable {
        let time: TimeInterval
        let token: Int?
    }

    let emit: @Sendable (Frame) -> Void
    let onStop: @Sendable () -> Void
    private let frameCounts = Mutex(Counters())
    var counters: Counters { frameCounts.withLock { $0 } }

    init(emit: @escaping @Sendable (Frame) -> Void, onStop: @escaping @Sendable () -> Void) {
        self.emit = emit
        self.onStop = onStop
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { onStop() }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        frameCounts.withLock { $0.delivered += 1 }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let frame = attachments.first, let status = frame[.status] as? Int,
              status == SCFrameStatus.complete.rawValue else { return }
        frameCounts.withLock { $0.complete += 1 }
        guard let stamp = frame[.displayTime] as? UInt64, stamp > 0,
              let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        frameCounts.withLock { $0.timestamped += 1 }
        emit(Frame(time: CMClockMakeHostTimeFromSystemUnits(stamp).seconds, token: Self.readToken(image)))
    }

    private static func readToken(_ image: CVPixelBuffer) -> Int? {
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(image)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        let strideBytes = CVPixelBufferGetBytesPerRow(image)
        let cell = BenchmarkMarkerView.cell
        guard width > BenchmarkMarkerView.width else { return nil }

        // The stream is sized in window points. Scan above the viewport midpoint for the marker's prefix.
        for y in stride(from: 0, to: height / 2, by: 3) {
            let row = pixels.advanced(by: y * strideBytes)
            for x in stride(from: 0, to: width - BenchmarkMarkerView.width, by: 3) {
                let first = row.advanced(by: x * 4)
                guard first[0] > 220, first[1] < 35, first[2] > 220 else { continue }
                let second = first.advanced(by: cell * 4)
                let last = first.advanced(by: 10 * cell * 4)
                guard second[0] > 220, second[1] > 220, second[2] < 35,
                      last[0] < 35, last[1] < 35, last[2] > 220 else { continue }
                var token = 0
                for bit in 0..<8 {
                    let color = first.advanced(by: (bit + 2) * cell * 4)
                    if color[0] > 220, color[1] > 220, color[2] > 220 {
                        token |= 1 << bit
                    } else if color[0] >= 35 || color[1] >= 35 || color[2] >= 35 {
                        token = 0
                        break
                    }
                }
                if token > 0 { return token }
            }
        }
        return nil
    }
}
#endif
