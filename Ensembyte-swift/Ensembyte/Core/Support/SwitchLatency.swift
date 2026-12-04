/**
 * [INPUT]: Uses run-loop events, monotonic benchmark timestamps, and signpost logging.
 * [OUTPUT]: Records development switch diagnostics and correlates Debug compositor samples and separates layout changes from stable scroll displacement.
 * [POS]: Keeps selection work and observed frame timing distinct.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
#if DEBUG
import Darwin
#endif
import os

/// Logs how long the main thread stays busy after a thread is selected, in the dev app:
/// the span from the selection to the run loop's next sleep (what the click waits on), then
/// the busy total over the following second. Read with
/// `log stream --predicate 'subsystem == "org.ensembyte.desktop" && category == "switch"'`.
/// Each switch is also a point of interest, so an Instruments trace can be cut at it.
@MainActor
enum SwitchLatency {
    private static let log = Logger(subsystem: "org.ensembyte.desktop", category: "switch")
    private static let pointsOfInterest = OSLog(subsystem: "org.ensembyte.desktop", category: .pointsOfInterest)
    private static var switchStart: CFAbsoluteTime = 0
    private static var busySince: CFAbsoluteTime = 0
    private static var firstSpan: Double?
    private static var busyTotal: Double = 0
    private static var label = ""
    private static var observer: CFRunLoopObserver?

    static func start() {
        guard AppInfo.isDevelopment, observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = CFAbsoluteTimeGetCurrent()
            if activity == .afterWaiting {
                busySince = now
                return
            }
            guard switchStart > 0 else { return }
            let span = (now - max(busySince, switchStart)) * 1000
            if firstSpan == nil { firstSpan = span }
            busyTotal += span
            if now - switchStart >= 1 {
                log.notice("switch to \(label, privacy: .public): blocked \(Int(firstSpan ?? 0)) ms, busy \(Int(busyTotal)) ms in 1 s")
                switchStart = 0
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    /// A line beside the switch timings, in the dev app only.
    static func note(_ message: String) {
        guard observer != nil else { return }
        log.notice("\(message, privacy: .public)")
    }

    /// The selection just changed: the next spans are its cost.
    static func noteSwitch(to title: String) {
        guard observer != nil else { return }
        if switchStart > 0 { log.notice("switch to \(label, privacy: .public): blocked \(Int(firstSpan ?? 0)) ms, busy \(Int(busyTotal)) ms before the next switch") }
        os_signpost(.event, log: pointsOfInterest, name: "switch", "%{public}s", title)
        switchStart = CFAbsoluteTimeGetCurrent()
        busySince = switchStart
        firstSpan = nil
        busyTotal = 0
        label = String(title.prefix(24))
    }
}

#if DEBUG
struct InteractiveBenchmarkProfile: Sendable {
    static let environmentKey = "ENSEMBYTE_INTERACTIVE_BENCHMARK_CHILD"
    static let current = resolve(environment: ProcessInfo.processInfo.environment, cwd: FileManager.default.currentDirectoryPath)

    struct Request: Codable, Equatable, Sendable {
        var launchID = UUID()
        let messageCount: Int
        var streamWorkers: Int? = nil
    }

    let request: Request
    let home: URL

    var workspace: URL { home.appending(path: "displayed-\(request.launchID)", directoryHint: .isDirectory) }
    var storageRoot: URL { workspace.appending(path: "storage", directoryHint: .isDirectory) }
    var defaultsSuite: String { "org.ensembyte.desktop.displayed-\(request.launchID)" }

    static func resolve(environment: [String: String], cwd: String) -> Self? {
        guard environment["ENSEMBYTE_UNIT_TEST_HOST"] == "1",
              let raw = environment[environmentKey],
              let request = try? JSONDecoder().decode(Request.self, from: Data(raw.utf8)),
              request.messageCount == 1_000 || request.messageCount == 10_000,
              [0, 1, 4, 8].contains(request.streamWorkers ?? 0),
              let path = environment["HOME"], path.hasPrefix("/"), environment["CFFIXED_USER_HOME"] == path
        else { return nil }

        let supplied = URL(fileURLWithPath: path, isDirectory: true)
        let home = supplied.resolvingSymlinksInPath()
        let marker = home.appending(path: ".fixture-workspace")
        var metadata = stat()
        guard UUID(uuidString: home.lastPathComponent) != nil,
              temporaryRoots.contains(home.deletingLastPathComponent().path),
              home.path == URL(fileURLWithPath: cwd, isDirectory: true).resolvingSymlinksInPath().path,
              lstat(supplied.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), metadata.st_mode & 0o777 == 0o700,
              lstat(marker.path, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), metadata.st_size == 0 else { return nil }
        return Self(request: request, home: home)
    }

    private static var temporaryRoots: Set<String> {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let size = buffer.withUnsafeMutableBufferPointer { confstr(_CS_DARWIN_USER_TEMP_DIR, $0.baseAddress, $0.count) }
        let systemTemporary = size > 0 && size <= buffer.count ? buffer.withUnsafeBufferPointer {
            $0.baseAddress.flatMap { String(validatingCString: $0) }
        } : nil
        return Set([systemTemporary, "/private/tmp"].compactMap { $0 }.map {
            URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().path
        })
    }
}

struct DisplayedBenchmarkCorrelation {
    enum Kind: String, Codable {
        case firstFrame, threadSwitch, scroll
    }

    struct ScrollGeometry: Codable {
        fileprivate(set) var layoutChanges = 0
        fileprivate(set) var stableDisplacementPoints: Double = 0
    }

    struct Sample: Codable {
        let kind: Kind
        let token: Int
        let startedAt: TimeInterval
        fileprivate(set) var candidateAt: TimeInterval?
        fileprivate(set) var presentedAt: TimeInterval?
        fileprivate(set) var missingReason: String?
        fileprivate(set) var scrollGeometry: ScrollGeometry?

        var elapsed: TimeInterval? { presentedAt.map { $0 - startedAt } }
    }

    let window: Int
    private var samples: [Sample] = []
    private var lastPresentation: TimeInterval = 0
    private var lastPresentedToken = 0

    init(window: Int) { self.window = window }

    mutating func begin(_ kind: Kind, at time: TimeInterval) -> Int {
        let token = samples.count + 1
        samples.append(Sample(kind: kind, token: token, startedAt: time))
        return token
    }

    mutating func scrollMoved(_ token: Int, points: Double, layoutChanged: Bool) -> Bool {
        guard let index = pendingIndex(token), samples[index].kind == .scroll, points.isFinite else { return false }
        if layoutChanged {
            var geometry = samples[index].scrollGeometry ?? ScrollGeometry()
            geometry.layoutChanges += 1
            samples[index].scrollGeometry = geometry
            return false
        }
        guard abs(points) > 1 else { return false }
        var geometry = samples[index].scrollGeometry ?? ScrollGeometry()
        geometry.stableDisplacementPoints += abs(points)
        samples[index].scrollGeometry = geometry
        return true
    }

    mutating func candidate(_ token: Int, at time: TimeInterval) {
        guard let index = pendingIndex(token), samples[index].candidateAt == nil,
              time.isFinite, time >= samples[index].startedAt else { return }
        samples[index].candidateAt = time
    }

    mutating func observe(window: Int, token: Int, at time: TimeInterval) -> Bool {
        guard self.window == window, token > lastPresentedToken, let index = pendingIndex(token),
              let candidate = samples[index].candidateAt, time.isFinite,
              time >= candidate, time > lastPresentation else { return false }
        samples[index].presentedAt = time
        lastPresentation = time
        lastPresentedToken = token
        return true
    }

    mutating func miss(_ token: Int, reason: String) {
        guard let index = pendingIndex(token) else { return }
        samples[index].missingReason = reason
    }

    func isPresented(_ token: Int) -> Bool {
        token > 0 && token <= samples.count && samples[token - 1].presentedAt != nil
    }

    func finished(reason: String) -> [Sample] {
        samples.map { sample in
            var sample = sample
            if sample.presentedAt == nil, sample.missingReason == nil {
                sample.missingReason = sample.candidateAt == nil ? "no-timeline-update" : reason
            }
            return sample
        }
    }

    private func pendingIndex(_ token: Int) -> Int? {
        guard token > 0, token <= samples.count else { return nil }
        let index = token - 1
        guard samples[index].presentedAt == nil, samples[index].missingReason == nil else { return nil }
        return index
    }
}

@MainActor
enum DisplayedBenchmarkSignposts {
    private static let log = OSLog(subsystem: "org.ensembyte.desktop", category: .pointsOfInterest)

    static func mark(_ name: StaticString, launch: UUID, window: Int, token: Int, at time: TimeInterval) {
        os_signpost(.event, log: log, name: name, "launch=%{public}@ window=%d token=%d hostSeconds=%f",
                    launch.uuidString as NSString, Int32(window), Int32(token), time)
    }
}
#endif
