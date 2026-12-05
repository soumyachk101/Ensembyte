/**
 * [INPUT]: Uses Darwin child processes, StdioFramer, and provider JSON values.
 * [OUTPUT]: Provides bounded transport, framed protocol errors, launch-bound ownership records, fingerprinted process-tree shutdown, and read-only fingerprint comparison.
 * [POS]: Owns subprocess transport and shared process-tree cleanup for Core and Services.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation
import Darwin
import Synchronization

/// A child process that exchanges JSON messages over stdio, one per line or
/// behind a `Content-Length` header.
///
/// Reading, parsing and writing happen on private queues. Parsed messages are
/// delivered through `messages`, which finishes once stdout closes or the
/// process exits.
final class StdioProcess: @unchecked Sendable {
    typealias Framing = StdioFramer.Framing

    /// Launch-bound process ownership record kept strongly in the shared registry until
    /// shutdown cleanup finishes, even if the root exits early or the Swift wrapper deallocates.
    ///
    /// macOS `Foundation.Process` (`posix_spawn`) exposes neither kernel process descriptors
    /// (`pidfd`) nor `PR_SET_CHILD_SUBREAPER`:
    /// 1. There is an irreducible window between `Process.run()` and capturing `proc_bsdinfo`.
    ///    If the root exits before capture, `identity(_:)` returns `nil` and no PID is tracked.
    /// 2. If an unsnapshotted intermediate process forks and exits before tree enumeration,
    ///    macOS reparents its orphan to PID 1 (`launchd`). By design we never scan PID 1 or
    ///    signal `-pgid` so unrelated processes are never terminated.
    final class OwnershipRecord: @unchecked Sendable {
        let id = UUID()

        private struct RecordState {
            var launchIdentity: ProcessIdentity?
            var terminationTargets: [ProcessIdentity] = []
            var rootExited = false
            var gracefulRequested = false
            var gracefulPeriod: TimeInterval = 3
            var immediateRequested = false
            var cleanupCompleted = false
            var delayedKillWorkItem: DispatchWorkItem?
            var onCloseStdin: (@Sendable () -> Void)?
        }

        private let state: Mutex<RecordState>

        fileprivate init(onCloseStdin: (@Sendable () -> Void)? = nil) {
            state = Mutex(RecordState(onCloseStdin: onCloseStdin))
        }

        func abandonBeforeLaunch() {
            let item = state.withLock { state -> DispatchWorkItem? in
                state.cleanupCompleted = true
                state.onCloseStdin = nil
                let item = state.delayedKillWorkItem
                state.delayedKillWorkItem = nil
                return item
            }
            item?.cancel()
            StdioProcess.running.withLock { $0.removeValue(forKey: id) }
        }

        func bindLaunchIdentity(_ identity: ProcessIdentity?) {
            enum PendingAction { case none, remove, graceful(ProcessIdentity, TimeInterval), immediate(ProcessIdentity) }
            let result = state.withLock { state -> (action: PendingAction, closeStdin: (@Sendable () -> Void)?) in
                state.launchIdentity = identity
                guard !state.cleanupCompleted else { return (.none, nil) }
                if state.immediateRequested {
                    let close = state.onCloseStdin
                    state.onCloseStdin = nil
                    if let identity { return (.immediate(identity), close) }
                    state.cleanupCompleted = true
                    return (.remove, close)
                }
                if state.gracefulRequested {
                    let close = state.onCloseStdin
                    state.onCloseStdin = nil
                    if let identity { return (.graceful(identity, state.gracefulPeriod), close) }
                    state.cleanupCompleted = true
                    return (.remove, close)
                }
                if state.rootExited {
                    state.cleanupCompleted = true
                    state.onCloseStdin = nil
                    return (.remove, nil)
                }
                return (.none, nil)
            }
            result.closeStdin?()
            switch result.action {
            case .none:
                break
            case .remove:
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            case .graceful(let root, let gracePeriod):
                applyGraceful(root: root, gracePeriod: gracePeriod)
            case .immediate(let root):
                applyImmediate(extraRoots: [root])
            }
        }

        func markRootExited() {
            let shouldRemove = state.withLock { state -> Bool in
                state.rootExited = true
                guard !state.gracefulRequested, !state.immediateRequested,
                      state.terminationTargets.isEmpty, !state.cleanupCompleted else {
                    return false
                }
                state.cleanupCompleted = true
                state.onCloseStdin = nil
                return true
            }
            if shouldRemove {
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            }
        }

        func terminateGracefully(gracePeriod: TimeInterval = 3) {
            let outcome = state.withLock { state -> (removeNow: Bool, closeStdin: (@Sendable () -> Void)?) in
                guard !state.cleanupCompleted, !state.immediateRequested, !state.gracefulRequested else {
                    return (false, nil)
                }
                state.gracefulRequested = true
                state.gracefulPeriod = gracePeriod
                let close = state.onCloseStdin
                state.onCloseStdin = nil
                guard let root = state.launchIdentity else {
                    // Launch binding may still be completing if terminate raced immediately with Process.run();
                    // bindLaunchIdentity will execute the graceful shutdown if needed.
                    return (false, close)
                }
                let tree = StdioProcess.processTree(rootIdentity: root).nodes
                state.terminationTargets = tree
                StdioProcess.signal(tree, SIGTERM)
                if tree.isEmpty {
                    state.cleanupCompleted = true
                    return (true, close)
                }
                let workItem = DispatchWorkItem { [weak self] in
                    self?.terminateImmediately()
                }
                state.delayedKillWorkItem = workItem
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0, gracePeriod),
                    execute: workItem
                )
                return (false, close)
            }
            outcome.closeStdin?()
            if outcome.removeNow {
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            }
        }

        private func applyGraceful(root: ProcessIdentity, gracePeriod: TimeInterval) {
            let removeNow = state.withLock { state -> Bool in
                guard !state.cleanupCompleted, !state.immediateRequested else { return false }
                let tree = StdioProcess.processTree(rootIdentity: root).nodes
                state.terminationTargets = tree
                StdioProcess.signal(tree, SIGTERM)
                if tree.isEmpty {
                    state.cleanupCompleted = true
                    return true
                }
                let workItem = DispatchWorkItem { [weak self] in
                    self?.terminateImmediately()
                }
                state.delayedKillWorkItem = workItem
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0, gracePeriod),
                    execute: workItem
                )
                return false
            }
            if removeNow {
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            }
        }

        func terminateImmediately() {
            let outcome = state.withLock { state -> (shouldRemove: Bool, closeStdin: (@Sendable () -> Void)?) in
                guard !state.cleanupCompleted else { return (false, nil) }
                state.immediateRequested = true
                state.delayedKillWorkItem?.cancel()
                state.delayedKillWorkItem = nil
                let close = state.onCloseStdin
                state.onCloseStdin = nil
                // Re-walk every live root/target before SIGKILL so descendants spawned or
                // reparented to surviving targets during the grace period are also reaped.
                let roots = ([state.launchIdentity].compactMap { $0 } + state.terminationTargets.reversed())
                if !roots.isEmpty {
                    let expanded = StdioProcess.processTree(from: roots).nodes
                    StdioProcess.signal(expanded, SIGKILL)
                }
                state.terminationTargets.removeAll()
                state.cleanupCompleted = true
                return (true, close)
            }
            outcome.closeStdin?()
            if outcome.shouldRemove {
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            }
        }

        private func applyImmediate(extraRoots: [ProcessIdentity]) {
            let shouldRemove = state.withLock { state -> Bool in
                guard !state.cleanupCompleted else { return false }
                state.delayedKillWorkItem?.cancel()
                state.delayedKillWorkItem = nil
                let roots = extraRoots + state.terminationTargets.reversed()
                if !roots.isEmpty {
                    let expanded = StdioProcess.processTree(from: roots).nodes
                    StdioProcess.signal(expanded, SIGKILL)
                }
                state.terminationTargets.removeAll()
                state.cleanupCompleted = true
                return true
            }
            if shouldRemove {
                StdioProcess.running.withLock { $0.removeValue(forKey: id) }
            }
        }
    }

    private static let running = Mutex<[UUID: OwnershipRecord]>([:])

    final class OutputBudget: Sendable {
        private struct Usage {
            var bytes = 0
            var messages = 0
        }

        private let maximumBytes: Int
        private let maximumMessages: Int
        private let usage = Mutex(Usage())

        init(bytes: Int, messages: Int) {
            maximumBytes = bytes
            maximumMessages = messages
        }

        var bufferedBytes: Int { usage.withLock { $0.bytes } }
        var bufferedMessages: Int { usage.withLock { $0.messages } }

        fileprivate func retainFramingBytes(_ bytes: Int) -> Bool {
            usage.withLock {
                guard bytes <= maximumBytes - $0.bytes else { return false }
                $0.bytes += bytes
                return true
            }
        }

        fileprivate func releaseFramingBytes(_ bytes: Int) {
            usage.withLock { $0.bytes -= bytes }
        }

        func acquire(_ bytes: Int) -> Bool {
            usage.withLock {
                guard bytes <= maximumBytes - $0.bytes, $0.messages < maximumMessages else { return false }
                $0.bytes += bytes
                $0.messages += 1
                return true
            }
        }

        func release(_ bytes: Int) {
            usage.withLock {
                $0.bytes -= bytes
                $0.messages -= 1
            }
        }
    }

    private static let sharedOutput = OutputBudget(bytes: 512 * 1024 * 1024, messages: 65_536)

    struct MessageStream: AsyncSequence, Sendable {
        typealias Element = JSONValue

        fileprivate final class Entry: Sendable {
            let value: JSONValue
            private let bytes: Int
            private let local: OutputBudget
            private let aggregate: OutputBudget

            init(value: JSONValue, bytes: Int, local: OutputBudget, aggregate: OutputBudget) {
                self.value = value
                self.bytes = bytes
                self.local = local
                self.aggregate = aggregate
            }

            deinit {
                local.release(bytes)
                aggregate.release(bytes)
            }
        }

        struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate var base: AsyncStream<Entry>.Iterator

            mutating func next(isolation actor: isolated (any Actor)?) async -> JSONValue? {
                await base.next(isolation: actor)?.value
            }

            mutating func next() async -> JSONValue? { await next(isolation: #isolation) }
        }

        fileprivate let stream: AsyncStream<Entry>

        func makeAsyncIterator() -> AsyncIterator {
            AsyncIterator(base: stream.makeAsyncIterator())
        }
    }

    let messages: MessageStream

    private let framing: Framing
    private let continuation: AsyncStream<MessageStream.Entry>.Continuation
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let writeQueue = DispatchQueue(label: "ensembyte.stdio.write")

    private struct State {
        var framer: StdioFramer
        var errorBuffer = Data()
        var failureReason: String?
        var outputFinished = false
        var framingFinished = false
        var framingBytes = 0
        var terminating = false
        var queuedBytes = 0
        var timedWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var exitStatus: Int32?
        var exitWaiters: [CheckedContinuation<Int32, Never>] = []
    }

    private let state: Mutex<State>
    private let ownership: OwnershipRecord
    private let localOutput = OutputBudget(bytes: 256 * 1024 * 1024, messages: 16_384)
    private let aggregateOutput: OutputBudget

    init(executable: URL, arguments: [String], directory: URL, environment: [String: String],
         framing: Framing = .lines, aggregateOutput: OutputBudget? = nil) {
        let stream = AsyncStream.makeStream(of: MessageStream.Entry.self)
        state = Mutex(State(framer: StdioFramer(framing: framing)))
        let stdinPipe = stdin
        let writeQ = writeQueue
        ownership = OwnershipRecord(onCloseStdin: {
            writeQ.async { try? stdinPipe.fileHandleForWriting.close() }
        })
        self.aggregateOutput = aggregateOutput ?? Self.sharedOutput
        messages = MessageStream(stream: stream.stream)
        continuation = stream.continuation
        self.framing = framing
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
    }

    deinit {
        let reserved = state.withLock { state in
            let bytes = state.framingBytes
            state.framingBytes = 0
            return bytes
        }
        aggregateOutput.releaseFramingBytes(reserved)
    }

    var isRunning: Bool { process.isRunning }
    var processIdentifier: Int32 { process.processIdentifier }

    /// The last few kilobytes written to stderr, used when a provider fails.
    var errorTail: String {
        state.withLock { String(decoding: $0.errorBuffer.suffix(4_000), as: UTF8.self) }
    }

    var failureReason: String? { state.withLock { $0.failureReason } }

    func start() throws {
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            if data.isEmpty {
                handle.readabilityHandler = nil
                self.finishOutput()
            } else {
                self.consume(data)
            }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self.appendError(data)
        }
        process.terminationHandler = { [weak self, ownership] process in
            ownership.markRootExited()
            self?.didExit(process.terminationStatus)
        }
        Self.running.withLock { $0[ownership.id] = ownership }
        do {
            try process.run()
        } catch {
            ownership.abandonBeforeLaunch()
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            continuation.finish()
            throw error
        }
        ownership.bindLaunchIdentity(Self.identity(process.processIdentifier))
    }

    func send(_ message: JSONValue, completion: ((Bool) -> Void)? = nil) {
        let body = message.data()
        switch framing {
        case .lines:
            write(body + Data([0x0A]), completion: completion)
        case .contentLength:
            write(Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body, completion: completion)
        }
    }

    /// Writes raw bytes to the process's stdin: a prompt piped to a one-shot CLI.
    func write(_ data: Data, completion: ((Bool) -> Void)? = nil) {
        let accepted = state.withLock { state in
            guard !state.terminating, !state.outputFinished,
                  state.queuedBytes <= 32 * 1024 * 1024 - data.count else { return false }
            state.queuedBytes += data.count
            return true
        }
        guard accepted else {
            fail("The agent input queue exceeded 32 MB or the connection closed.")
            completion?(false)
            return
        }
        writeQueue.async { [self] in
            defer { state.withLock { $0.queuedBytes -= data.count } }
            guard !state.withLock({ $0.terminating }) else { completion?(false); return }
            do {
                try stdin.fileHandleForWriting.write(contentsOf: data)
                completion?(true)
            } catch {
                fail("Writing to the agent failed: \(error.localizedDescription)")
                completion?(false)
            }
        }
    }

    /// Closes stdin, for a process that reads its input to the end before it starts.
    func closeInput() {
        let handle = stdin.fileHandleForWriting
        writeQueue.async { try? handle.close() }
    }

    nonisolated struct Fingerprint: Codable, Hashable, Sendable {
        let pid: pid_t
        let seconds: UInt64
        let microseconds: UInt64
    }

    enum FingerprintStatus: Equatable {
        case notRecorded, unavailable, different, matches
    }

    var fingerprint: Fingerprint? {
        guard process.isRunning else { return nil }
        return Self.identity(process.processIdentifier)?.fingerprint
    }

    static func inspect(_ saved: Fingerprint?) -> FingerprintStatus {
        inspect(saved) { identity($0)?.fingerprint }
    }

    static func inspect(_ saved: Fingerprint?, lookup: (pid_t) -> Fingerprint?) -> FingerprintStatus {
        guard let saved else { return .notRecorded }
        guard saved.pid > 0, let current = lookup(saved.pid) else { return .unavailable }
        return saved == current ? .matches : .different
    }

    struct ProcessIdentity: Sendable, Hashable {
        let fingerprint: Fingerprint
        let parent: pid_t
    }

    static func identity(_ pid: pid_t) -> ProcessIdentity? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == Int32(size) else { return nil }
        let fingerprint = Fingerprint(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
        return ProcessIdentity(fingerprint: fingerprint, parent: pid_t(info.pbi_ppid))
    }

    static func processTree(
        rootIdentity: ProcessIdentity,
        maxChildBuffer: Int = 16_384,
        maxNodes: Int = 4_096,
        lookup: (pid_t) -> ProcessIdentity? = { StdioProcess.identity($0) },
        listChildren: (pid_t, UnsafeMutablePointer<pid_t>?, Int32) -> Int32 = { proc_listchildpids($0, $1, $2) }
    ) -> (nodes: [ProcessIdentity], truncated: Bool) {
        processTree(from: [rootIdentity], maxChildBuffer: maxChildBuffer, maxNodes: maxNodes, lookup: lookup, listChildren: listChildren)
    }

    static func processTree(
        from roots: [ProcessIdentity],
        maxChildBuffer: Int = 16_384,
        maxNodes: Int = 4_096,
        lookup: (pid_t) -> ProcessIdentity? = { StdioProcess.identity($0) },
        listChildren: (pid_t, UnsafeMutablePointer<pid_t>?, Int32) -> Int32 = { proc_listchildpids($0, $1, $2) }
    ) -> (nodes: [ProcessIdentity], truncated: Bool) {
        var collected: [ProcessIdentity] = []
        var visited = Set<pid_t>()
        var truncated = false
        let effectiveMaxBuffer = max(1, maxChildBuffer)
        let effectiveMaxNodes = max(1, maxNodes)

        func collect(_ expected: ProcessIdentity) {
            guard collected.count < effectiveMaxNodes else {
                truncated = true
                return
            }
            let pid = expected.fingerprint.pid
            guard visited.insert(pid).inserted else { return }
            guard let initial = lookup(pid), initial.fingerprint == expected.fingerprint else { return }

            var capacity = min(32, effectiveMaxBuffer)
            while true {
                var children = [pid_t](repeating: 0, count: capacity)
                let found = children.withUnsafeMutableBufferPointer { buffer in
                    listChildren(pid, buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
                }
                // Re-verify parent identity after proc_listchildpids so a recycled PID's
                // new children cannot be swept into our tree.
                guard let after = lookup(pid), after.fingerprint == expected.fingerprint else { return }
                let count = Int(found)
                if count <= 0 {
                    collected.append(expected)
                    return
                }
                if count >= capacity && capacity < effectiveMaxBuffer {
                    capacity = min(capacity * 2, effectiveMaxBuffer)
                    continue
                }
                collected.append(expected)
                if count > capacity || (count >= capacity && capacity >= effectiveMaxBuffer) {
                    truncated = true
                }
                let usable = min(count, children.count)
                for child in children.prefix(usable) where child > 0 {
                    guard collected.count < effectiveMaxNodes else {
                        truncated = true
                        return
                    }
                    guard let childIdentity = lookup(child), childIdentity.parent == pid else { continue }
                    collect(childIdentity)
                }
                return
            }
        }

        for root in roots {
            collect(root)
        }
        return (collected.reversed(), truncated)
    }

    static func signal(_ tree: [ProcessIdentity], _ signal: Int32) {
        for member in tree {
            let fingerprint = member.fingerprint
            guard identity(fingerprint.pid)?.fingerprint == fingerprint else { continue }
            kill(fingerprint.pid, signal)
        }
    }

    /// Prepares an ownership record before `Process.run()` so fast exits cannot race with
    /// registration. Call `bindLaunchIdentity` on launch success or `abandonBeforeLaunch` on failure.
    static func prepareLaunchedProcess() -> OwnershipRecord {
        let record = OwnershipRecord()
        running.withLock { $0[record.id] = record }
        return record
    }

    static var trackedOwnershipCount: Int {
        running.withLock { $0.count }
    }

    func terminate() {
        state.withLock { $0.terminating = true }
        ownership.terminateGracefully(gracePeriod: 3)
    }

    /// Immediately SIGKILLs the launch-bound tree and any live descendants without waiting
    /// for a SIGTERM grace window or firing SIGTERM handlers first.
    func terminateImmediately() {
        state.withLock { $0.terminating = true }
        ownership.terminateImmediately()
    }

    /// Reaps all tracked processes and pending descendant cleanups immediately on app quit.
    static func terminateRunningImmediately() {
        let records = running.withLock { Array($0.values) }
        for record in records { record.terminateImmediately() }
    }

    func terminateAndWait(timeout: TimeInterval) async {
        terminate()
        let gracefulWait = min(0.25, max(0, timeout) / 2)
        await waitUntilExit(timeout: gracefulWait)
        ownership.terminateImmediately()
        await waitUntilExit(timeout: max(0, timeout - gracefulWait))
    }

    func waitUntilExit(timeout: TimeInterval) async {
        guard timeout > 0 else { return }
        let id = UUID()
        await withCheckedContinuation { continuation in
            let exited = state.withLock { state in
                guard state.exitStatus == nil else { return true }
                state.timedWaiters[id] = continuation
                return false
            }
            if exited { continuation.resume(); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + max(0, timeout)) { [self] in
                state.withLock { $0.timedWaiters.removeValue(forKey: id) }?.resume()
            }
        }
    }

    private func fail(_ reason: String) {
        let first = state.withLock { state in
            guard state.failureReason == nil else { return false }
            state.failureReason = reason
            return true
        }
        guard first else { return }
        NSLog("StdioProcess: %@", reason)
        terminate()
        stdout.fileHandleForReading.readabilityHandler = nil
        finishOutput()
    }

    func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            let exited = state.withLock { state -> Int32? in
                if let exitStatus = state.exitStatus { return exitStatus }
                state.exitWaiters.append(continuation)
                return nil
            }
            if let exited { continuation.resume(returning: exited) }
        }
    }

    private enum IngressError: LocalizedError {
        case sharedLimit

        var errorDescription: String? { "The agent output backlog exceeded the shared limit." }
    }

    private func consume(_ data: Data) {
        do {
            let messages = try state.withLock { state -> [Data] in
                guard !state.framingFinished else { return [] }
                guard aggregateOutput.retainFramingBytes(data.count) else { throw IngressError.sharedLimit }
                state.framingBytes += data.count
                defer {
                    aggregateOutput.releaseFramingBytes(state.framingBytes - state.framer.bufferedBytes)
                    state.framingBytes = state.framer.bufferedBytes
                }
                return try state.framer.append(data)
            }
            for message in messages { deliver(message) }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func deliver(_ line: Data) {
        var line = line
        while let last = line.last, last == 0x0D || last == 0x20 { line.removeLast() }
        guard !state.withLock({ $0.outputFinished }) else { return }
        let size = line.count
        guard localOutput.acquire(size) else {
            fail("The agent output backlog exceeded the process limit.")
            return
        }
        guard aggregateOutput.acquire(size) else {
            localOutput.release(size)
            fail("The agent output backlog exceeded the shared limit.")
            return
        }
        guard let message = JSONValue.parse(line) else {
            localOutput.release(size)
            aggregateOutput.release(size)
            // Line-mode peers sometimes print a banner before their JSON events.
            if framing == .contentLength { fail("The agent sent malformed JSON.") }
            return
        }
        continuation.yield(MessageStream.Entry(
            value: message, bytes: size, local: localOutput, aggregate: aggregateOutput
        ))
    }

    private func finishOutput() {
        let result = state.withLock { state -> (Data?, Bool)? in
            guard !state.framingFinished else { return nil }
            state.framingFinished = true
            let incomplete = state.framer.hasIncompleteContentLength
            let remainder = state.framer.finish()
            aggregateOutput.releaseFramingBytes(state.framingBytes)
            state.framingBytes = 0
            return (remainder, incomplete)
        }
        guard let (remainder, incomplete) = result else { return }
        if incomplete { fail("The agent closed an incomplete message.") }
        if failureReason == nil, let remainder { deliver(remainder) }
        state.withLock { $0.outputFinished = true }
        continuation.finish()
    }

    private func appendError(_ data: Data) {
        state.withLock { state in
            let capacity = 16_000
            if data.count >= capacity {
                state.errorBuffer = Data(data.suffix(capacity))
            } else {
                let overflow = state.errorBuffer.count + data.count - capacity
                if overflow > 0 { state.errorBuffer.removeFirst(overflow) }
                state.errorBuffer.append(data)
            }
        }
    }

    private func didExit(_ status: Int32) {
        let waiters = state.withLock { state in
            state.exitStatus = status
            let waiters = state.exitWaiters
            state.exitWaiters.removeAll()
            return waiters
        }
        for waiter in waiters { waiter.resume(returning: status) }
        let timed = state.withLock { state in
            let waiting = Array(state.timedWaiters.values)
            state.timedWaiters.removeAll()
            return waiting
        }
        for waiter in timed { waiter.resume() }

        // A grandchild can inherit stdout and keep it open after the provider exits.
        let output = stdout.fileHandleForReading
        let diagnostics = stderr.fileHandleForReading
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
            output.readabilityHandler = nil
            diagnostics.readabilityHandler = nil
            self?.finishOutput()
        }
    }
}
