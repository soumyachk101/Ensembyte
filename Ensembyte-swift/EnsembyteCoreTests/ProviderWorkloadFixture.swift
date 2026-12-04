/**
 * [INPUT]: Uses a temporary workspace, the Codex adapter, and Darwin counters for its direct children.
 * [OUTPUT]: Supplies identified mock workers and samples their batch, resource, and cancellation measurements.
 * [POS]: Owns the synthetic app-server protocol and fixture process lifetime for native workload tests.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Darwin
import Foundation
@testable import Ensembyte

@MainActor
struct ProviderWorkloadFixture {
    enum Failure: LocalizedError, Equatable {
        case invalidWorkload(workers: Int, messages: Int)
        case invalidWorkerIdentity(worker: Int)
        case duplicateWorkerProcesses
        case missingBatchCompletion
        case unexpectedPhase(worker: Int, expected: String)
        case invalidMessages(worker: Int)
        case invalidCounters(pid: pid_t)
        case workerExitedBeforeCancellation(pid: pid_t)
        case workerStillRunning(pid: pid_t)

        var errorDescription: String? {
            switch self {
            case .invalidWorkload(let workers, let messages): "Cannot split \(messages) messages across \(workers) workers."
            case .invalidWorkerIdentity(let worker): "Mock provider \(worker) did not confirm its process and thread identity."
            case .duplicateWorkerProcesses: "Mock providers must have distinct child processes."
            case .missingBatchCompletion: "The mock provider batch had no completion timestamp."
            case .unexpectedPhase(let worker, let expected): "Mock provider \(worker) did not confirm phase \(expected)."
            case .invalidMessages(let worker): "Mock provider \(worker) did not deliver its exact ordered messages and completion."
            case .invalidCounters(let pid): "Resource counters are unavailable or invalid for mock provider PID \(pid)."
            case .workerExitedBeforeCancellation(let pid): "Mock provider PID \(pid) exited before cancellation."
            case .workerStillRunning(let pid): "Mock provider PID \(pid) did not exit after cancellation."
            }
        }
    }

    struct ProcessIdentity: Hashable, Sendable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        static func owned(pid: pid_t) -> Self? {
            guard pid > 0, pid != getpid() else { return nil }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
            return owned(pid: pid, info: info)
        }

        fileprivate static func owned(pid: pid_t, info: proc_bsdinfo) -> Self? {
            guard info.pbi_pid == UInt32(pid), info.pbi_ppid == UInt32(getpid()) else { return nil }
            return Self(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        }
    }

    struct Counters {
        let cpuNanoseconds: Double
        let residentBytes: UInt64
    }

    struct Sample {
        let batchSeconds: Double
        let cpuSeconds: Double
        let residentBytes: UInt64
        let cancelToExitSeconds: Double
    }

    @MainActor
    final class Worker {
        let index: Int
        private let messageCount: Int
        private let session: CodexSession
        private var identity: ProcessIdentity?
        private var activeTurn: String?
        private var invalidMessages = false
        private(set) var receivedMessages = 0
        private var finishedAt: TimeInterval?

        private var threadID: String { "mock-worker-\(index)" }
        private var batchTurnID: String { "\(threadID)-batch" }
        private var cancelTurnID: String { "\(threadID)-cancel" }

        fileprivate init(index: Int, messageCount: Int, configuration: SessionConfiguration) {
            self.index = index
            self.messageCount = messageCount
            session = CodexSession(configuration: configuration)
            session.onEvent = { [weak self] event in self?.receive(event) }
        }

        fileprivate func start() async throws -> ProcessIdentity {
            let startedThread = try await session.start()
            guard startedThread == threadID else { throw Failure.invalidWorkerIdentity(worker: index) }
            let owned = try await confirmState("ready", timeout: 5)
            identity = owned
            return owned
        }

        func stream(timeout: Int = 15) async throws -> TimeInterval {
            try await send("stream synthetic inventory")
            // The fixture answers only after it has written its preceding notifications.
            _ = try await confirmState("finished", timeout: timeout)
            guard let finishedAt, !invalidMessages, receivedMessages == messageCount else {
                throw Failure.invalidMessages(worker: index)
            }
            return finishedAt
        }

        func armForCancellation() async throws {
            guard finishedAt != nil, !invalidMessages, receivedMessages == messageCount else {
                throw Failure.unexpectedPhase(worker: index, expected: "finished")
            }
            try await send("hold synthetic turn for cancellation")
            _ = try await confirmState("armed", timeout: 5)
            guard activeTurn == cancelTurnID else {
                throw Failure.unexpectedPhase(worker: index, expected: "armed")
            }
        }

        func stop() { session.stop() }

        func stopAndWait() async { await session.stopAndWait(timeout: 3) }

        private func send(_ text: String) async throws {
            try await session.send(TurnInput(text: text, images: [], model: nil, effort: nil,
                                             runtimeMode: .supervised, interactionMode: .build, command: nil))
        }

        private func confirmState(_ phase: String, timeout: Int) async throws -> ProcessIdentity {
            let result = try await session.voiceRequest("fixture/state", seconds: timeout)
            guard result["threadId"]?.string == threadID,
                  let rawPID = result["pid"]?.int, let pid = pid_t(exactly: rawPID),
                  let owned = ProcessIdentity.owned(pid: pid), identity == nil || identity == owned else {
                throw Failure.invalidWorkerIdentity(worker: index)
            }
            guard result["phase"]?.string == phase else {
                throw Failure.unexpectedPhase(worker: index, expected: phase)
            }
            return owned
        }

        private func receive(_ event: ProviderEvent) {
            switch event {
            case .turnStarted(let turnID):
                activeTurn = turnID
            case .messageCompleted(let id, let text):
                guard activeTurn == batchTurnID, receivedMessages < messageCount,
                      id == "\(threadID)-message-\(receivedMessages)", text == "Synthetic inventory row." else {
                    invalidMessages = true
                    return
                }
                receivedMessages += 1
            case .turnCompleted(let status, let error, let completion):
                guard activeTurn == batchTurnID, completion == .provider(batchTurnID),
                      status == .completed, error == nil, receivedMessages == messageCount, finishedAt == nil else {
                    invalidMessages = true
                    return
                }
                finishedAt = ProcessInfo.processInfo.systemUptime
                activeTurn = nil
            default:
                break
            }
        }
    }

    private let workspace: TemporaryTestWorkspace
    private let executable: URL
    private let stallAfterTurnStart: Bool

    init(stallAfterTurnStart: Bool = false) throws {
        let workspace = try TemporaryTestWorkspace()
        do {
            self.executable = try workspace.writeCLI(Self.mockServer)
        } catch {
            workspace.cleanUp()
            throw error
        }
        self.workspace = workspace
        self.stallAfterTurnStart = stallAfterTurnStart
    }

    func cleanUp() { workspace.cleanUp() }

    static func partitions(workers: Int, messages: Int) throws -> [Int] {
        guard workers > 0, messages >= workers else { throw Failure.invalidWorkload(workers: workers, messages: messages) }
        let (perWorker, remainder) = messages.quotientAndRemainder(dividingBy: workers)
        return (0..<workers).map { $0 < remainder ? perWorker + 1 : perWorker }
    }

    func makeWorkers(count: Int, messages: Int) throws -> [Worker] {
        try Self.partitions(workers: count, messages: messages).enumerated().map { index, messageCount in
            var environment = workspace.environment
            environment["FIXTURE_WORKER_INDEX"] = String(index)
            environment["FIXTURE_MESSAGE_COUNT"] = String(messageCount)
            environment["FIXTURE_STALL_AFTER_START"] = stallAfterTurnStart ? "1" : "0"
            return Worker(index: index, messageCount: messageCount, configuration: SessionConfiguration(
                provider: .codex, executable: executable, workingDirectory: workspace.directory,
                environment: environment, resumeID: nil, resumeAt: nil, model: nil, effort: nil,
                runtimeMode: .supervised, interactionMode: .build, apiKey: nil, hydra: nil, antiSlopEnabled: false
            ))
        }
    }

    func start(_ workers: [Worker]) async throws -> [ProcessIdentity] {
        let identities = try await concurrently(workers) { try await $0.start() }
        guard Set(identities.map(\.pid)).count == workers.count else { throw Failure.duplicateWorkerProcesses }
        return identities
    }

    func run(_ workers: [Worker], identities: [ProcessIdentity]) async throws -> Sample {
        let before = try Self.snapshot(identities)
        let batchStart = ProcessInfo.processInfo.systemUptime
        let finishes = try await concurrently(workers) { try await $0.stream() }
        guard let batchEnd = finishes.max() else { throw Failure.missingBatchCompletion }
        let after = try Self.snapshot(identities)
        let resources = try Self.resourceTotals(for: identities, before: before, after: after)

        _ = try await concurrently(workers) { try await $0.armForCancellation() }
        for identity in identities where ProcessIdentity.owned(pid: identity.pid) != identity {
            throw Failure.workerExitedBeforeCancellation(pid: identity.pid)
        }
        let cancelStart = ProcessInfo.processInfo.systemUptime
        await stop(workers)
        for identity in identities where ProcessIdentity.owned(pid: identity.pid) == identity {
            throw Failure.workerStillRunning(pid: identity.pid)
        }
        return Sample(batchSeconds: batchEnd - batchStart, cpuSeconds: resources.cpuSeconds, residentBytes: resources.residentBytes,
                      cancelToExitSeconds: ProcessInfo.processInfo.systemUptime - cancelStart)
    }

    func stop(_ workers: [Worker]) async {
        await withTaskGroup(of: Void.self) { group in
            for worker in workers { group.addTask { await worker.stopAndWait() } }
        }
    }

    private func concurrently<Value: Sendable>(
        _ workers: [Worker], operation: @escaping @MainActor @Sendable (Worker) async throws -> Value
    ) async throws -> [Value] {
        try await withThrowingTaskGroup(of: Value.self) { group in
            for worker in workers { group.addTask { try await operation(worker) } }
            var results: [Value] = []
            for try await result in group { results.append(result) }
            return results
        }
    }

    private static func snapshot(_ identities: [ProcessIdentity]) throws -> [ProcessIdentity: Counters] {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom > 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let nanosecondsPerTick = Double(timebase.numer) / Double(timebase.denom)
        var readings: [ProcessIdentity: Counters] = [:]
        for identity in identities {
            var info = proc_taskallinfo()
            let size = Int32(MemoryLayout<proc_taskallinfo>.size)
            guard proc_pidinfo(identity.pid, PROC_PIDTASKALLINFO, 0, &info, size) == size,
                  ProcessIdentity.owned(pid: identity.pid, info: info.pbsd) == identity else {
                throw Failure.invalidCounters(pid: identity.pid)
            }
            let ticks = Double(info.ptinfo.pti_total_user) + Double(info.ptinfo.pti_total_system)
            readings[identity] = Counters(cpuNanoseconds: ticks * nanosecondsPerTick, residentBytes: info.ptinfo.pti_resident_size)
        }
        return readings
    }

    static func resourceTotals(for identities: [ProcessIdentity], before: [ProcessIdentity: Counters],
                               after: [ProcessIdentity: Counters]) throws -> (cpuSeconds: Double, residentBytes: UInt64) {
        var cpuNanoseconds = 0.0
        var residentBytes: UInt64 = 0
        for identity in identities {
            guard let start = before[identity], let end = after[identity], end.residentBytes > 0,
                  start.cpuNanoseconds.isFinite, start.cpuNanoseconds >= 0,
                  end.cpuNanoseconds.isFinite, end.cpuNanoseconds >= start.cpuNanoseconds else {
                throw Failure.invalidCounters(pid: identity.pid)
            }
            cpuNanoseconds += end.cpuNanoseconds - start.cpuNanoseconds
            residentBytes += end.residentBytes
        }
        return (cpuNanoseconds / 1_000_000_000, residentBytes)
    }

    private static let mockServer = #"""
        #!/bin/sh
        [ "$1" = app-server ] || exit 2
        thread_id="mock-worker-$FIXTURE_WORKER_INDEX"
        phase=initializing
        while IFS= read -r request; do
            case "$request" in *'"method":"initialized"'*) continue ;; esac
            id=${request#*'"id":'}
            id=${id%%[!0-9]*}
            [ -n "$id" ] || exit 3
            case "$request" in
                *'"method":"initialize"'*)
                    printf '{"id":%s,"result":{}}\n' "$id"
                    ;;
                *'"method":"thread/start"'*)
                    phase=ready
                    printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\n' "$id" "$thread_id"
                    ;;
                *'"method":"turn/start"'*'hold synthetic turn for cancellation'*|*'hold synthetic turn for cancellation'*'"method":"turn/start"'*)
                    [ "$phase" = finished ] || exit 4
                    phase=armed
                    printf '{"id":%s,"result":{"turn":{"id":"%s-cancel"}}}\n' "$id" "$thread_id"
                    ;;
                *'"method":"turn/start"'*'stream synthetic inventory'*|*'stream synthetic inventory'*'"method":"turn/start"'*)
                    [ "$phase" = ready ] || exit 5
                    printf '{"id":%s,"result":{"turn":{"id":"%s-batch"}}}\n' "$id" "$thread_id"
                    if [ "$FIXTURE_STALL_AFTER_START" = 1 ]; then
                        phase=stalled
                        continue
                    fi
                    printf '{"method":"turn/started","params":{"threadId":"%s","turn":{"id":"%s-batch"}}}\n' "$thread_id" "$thread_id"
                    i=0
                    while [ "$i" -lt "$FIXTURE_MESSAGE_COUNT" ]; do
                        printf '{"method":"item/completed","params":{"threadId":"%s","item":{"id":"%s-message-%s","type":"agentMessage","text":"Synthetic inventory row."}}}\n' "$thread_id" "$thread_id" "$i"
                        i=$((i + 1))
                    done
                    printf '{"method":"turn/completed","params":{"threadId":"%s","turn":{"id":"%s-batch","status":"completed"}}}\n' "$thread_id" "$thread_id"
                    phase=finished
                    ;;
                *'"method":"fixture/state"'*)
                    [ "$phase" != stalled ] || continue
                    printf '{"id":%s,"result":{"pid":%s,"threadId":"%s","phase":"%s"}}\n' "$id" "$$" "$thread_id" "$phase"
                    ;;
                *) exit 6 ;;
            esac
        done
        """#
}
