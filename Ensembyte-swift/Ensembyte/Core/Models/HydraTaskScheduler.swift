/**
 * [INPUT]: Uses resolved ProviderKind, ordered task specifications, caller-supplied dates, and external resource usage.
 * [OUTPUT]: Provides graph validation, resource reservations, and restoration of settled checkpoint state.
 * [POS]: Keeps Hydra admission and dependency state in Core. The caller owns provider execution and reports its outcomes.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation

struct HydraTaskScheduler: Sendable {
    struct TaskSpec: Codable, Equatable, Sendable {
        let id: String
        let dependencies: [String]
        let provider: ProviderKind
        let cpuUnits: Int
        let memoryUnits: Int
        let retryLimit: Int

        init(id: String, dependencies: [String] = [], provider: ProviderKind,
             cpuUnits: Int, memoryUnits: Int, retryLimit: Int = 0) {
            self.id = id
            self.dependencies = dependencies
            self.provider = provider
            self.cpuUnits = cpuUnits
            self.memoryUnits = memoryUnits
            self.retryLimit = retryLimit
        }
    }

    struct Limits: Codable, Equatable, Sendable {
        let heads: Int
        let cpuUnits: Int
        let memoryUnits: Int
        let providerHeads: [ProviderKind: Int]

        init(heads: Int, cpuUnits: Int, memoryUnits: Int, providerHeads: [ProviderKind: Int] = [:]) {
            self.heads = heads
            self.cpuUnits = cpuUnits
            self.memoryUnits = memoryUnits
            self.providerHeads = providerHeads
        }
    }

    struct Usage: Equatable, Sendable {
        var heads = 0
        var cpuUnits = 0
        var memoryUnits = 0
        var providerHeads: [ProviderKind: Int] = [:]

        fileprivate var isNonnegative: Bool {
            heads >= 0 && cpuUnits >= 0 && memoryUnits >= 0 && providerHeads.values.allSatisfy { $0 >= 0 }
        }

        fileprivate mutating func reserve(_ task: TaskSpec) {
            heads += 1
            cpuUnits += task.cpuUnits
            memoryUnits += task.memoryUnits
            providerHeads[task.provider, default: 0] += 1
        }
    }

    struct AttemptID: Hashable, Sendable {
        let taskID: String
        let operationID = UUID()

        fileprivate init(taskID: String) {
            self.taskID = taskID
        }
    }

    struct Reservation: Equatable, Sendable {
        let task: TaskSpec
        let attemptID: AttemptID
    }

    struct Measurements: Codable, Equatable, Sendable {
        let elapsed: TimeInterval?
        let tokens: Int?
        let costUSD: Decimal?

        init(elapsed: TimeInterval? = nil, tokens: Int? = nil, costUSD: Decimal? = nil) {
            self.elapsed = elapsed
            self.tokens = tokens
            self.costUSD = costUSD
        }
    }

    enum State: Equatable, Sendable {
        case waiting(retryAt: Date?)
        case reserved(AttemptID)
        case running(AttemptID)
        case succeeded(measurements: Measurements?)
        case failed(reason: String, measurements: Measurements?)
        case blocked(prerequisite: String)
        case cancelled

        fileprivate var activeAttempt: AttemptID? {
            switch self {
            case .reserved(let attempt), .running(let attempt):
                return attempt
            default:
                return nil
            }
        }

        fileprivate var isPending: Bool {
            switch self {
            case .waiting, .reserved, .running:
                return true
            case .succeeded, .failed, .blocked, .cancelled:
                return false
            }
        }
    }

    enum Outcome: Sendable {
        case succeeded(measurements: Measurements? = nil)
        case failed(reason: String, measurements: Measurements? = nil)
        case failedBeforeProviderWork(reason: String, retryAt: Date)
    }

    enum ValidationError: Error, Equatable {
        case invalidLimits
        case invalidTaskID(String)
        case duplicateTaskID(String)
        case invalidTaskResources(String)
        case invalidRetryLimit(String)
        case unknownDependency(taskID: String, dependencyID: String)
        case duplicateDependency(taskID: String, dependencyID: String)
        case selfDependency(String)
        case dependencyCycle
    }

    private struct Entry: Sendable {
        let spec: TaskSpec
        var state = State.waiting(retryAt: nil)
        var retriesRemaining: Int

        init(spec: TaskSpec) {
            self.spec = spec
            retriesRemaining = spec.retryLimit
        }
    }

    private let limits: Limits
    private let indices: [String: Int]
    private let dependents: [[Int]]
    private var entries: [Entry]

    init(tasks: [TaskSpec], limits: Limits) throws {
        guard limits.heads >= 0, limits.cpuUnits >= 0, limits.memoryUnits >= 0,
              limits.providerHeads.values.allSatisfy({ $0 >= 0 }) else {
            throw ValidationError.invalidLimits
        }

        var indices: [String: Int] = [:]
        for (index, task) in tasks.enumerated() {
            guard !task.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError.invalidTaskID(task.id)
            }
            guard indices.updateValue(index, forKey: task.id) == nil else {
                throw ValidationError.duplicateTaskID(task.id)
            }
            guard task.cpuUnits > 0, task.memoryUnits > 0 else {
                throw ValidationError.invalidTaskResources(task.id)
            }
            guard task.retryLimit >= 0 else {
                throw ValidationError.invalidRetryLimit(task.id)
            }
        }

        var dependents = Array(repeating: [Int](), count: tasks.count)
        var prerequisiteCounts = tasks.map { $0.dependencies.count }
        for (index, task) in tasks.enumerated() {
            var seen: Set<String> = []
            for dependency in task.dependencies {
                guard dependency != task.id else {
                    throw ValidationError.selfDependency(task.id)
                }
                guard let prerequisite = indices[dependency] else {
                    throw ValidationError.unknownDependency(taskID: task.id, dependencyID: dependency)
                }
                guard seen.insert(dependency).inserted else {
                    throw ValidationError.duplicateDependency(taskID: task.id, dependencyID: dependency)
                }
                dependents[prerequisite].append(index)
            }
        }

        var ready = tasks.indices.filter { prerequisiteCounts[$0] == 0 }
        var visited = 0
        while visited < ready.count {
            for dependent in dependents[ready[visited]] {
                prerequisiteCounts[dependent] -= 1
                if prerequisiteCounts[dependent] == 0 {
                    ready.append(dependent)
                }
            }
            visited += 1
        }
        guard visited == tasks.count else {
            throw ValidationError.dependencyCycle
        }

        self.limits = limits
        self.indices = indices
        self.dependents = dependents
        entries = tasks.map(Entry.init(spec:))
    }

    func state(of taskID: String) -> State? {
        indices[taskID].map { entries[$0].state }
    }

    mutating func restoreCompletedTask(_ taskID: String, measurements: Measurements?) {
        guard let index = indices[taskID], case .waiting = entries[index].state else { return }
        entries[index].state = .succeeded(measurements: measurements)
    }

    mutating func restoreUnavailableTask(_ taskID: String, reason: String) {
        guard let index = indices[taskID], case .waiting = entries[index].state else { return }
        fail(index, reason: reason, measurements: nil)
    }

    mutating func restoreRetryCount(_ taskID: String, retriesRemaining: Int) {
        guard let index = indices[taskID], case .waiting = entries[index].state else { return }
        entries[index].retriesRemaining = max(0, min(retriesRemaining, entries[index].spec.retryLimit))
    }

    var hasPendingTasks: Bool {
        entries.contains { $0.state.isPending }
    }

    var reservedUsage: Usage {
        var usage = Usage()
        for entry in entries where entry.state.activeAttempt != nil {
            usage.reserve(entry.spec)
        }
        return usage
    }

    /// Due retries wait for a capacity change when they cannot be reserved.
    func nextRetryDate(after now: Date) -> Date? {
        entries.lazy.compactMap { entry -> Date? in
            guard case .waiting(let date?) = entry.state, date > now else { return nil }
            return date
        }.min()
    }

    /// Supply a fresh snapshot of usage outside this scheduler on each call.
    mutating func reserveReady(at now: Date, externalUsage: Usage = .init()) -> [Reservation] {
        guard externalUsage.isNonnegative else { return [] }
        let availableHeads = max(0, limits.heads - externalUsage.heads)
        let availableCPU = max(0, limits.cpuUnits - externalUsage.cpuUnits)
        let availableMemory = max(0, limits.memoryUnits - externalUsage.memoryUnits)
        var usage = reservedUsage
        var reservations: [Reservation] = []

        for index in entries.indices {
            guard usage.heads < availableHeads else { break }
            let entry = entries[index]
            let task = entry.spec
            guard case .waiting(let retryAt) = entry.state,
                  retryAt.map({ $0 <= now }) ?? true,
                  task.cpuUnits <= availableCPU - usage.cpuUnits,
                  task.memoryUnits <= availableMemory - usage.memoryUnits,
                  dependenciesSucceeded(for: task) else { continue }
            if let providerLimit = limits.providerHeads[task.provider] {
                let providerAvailable = max(0, providerLimit - externalUsage.providerHeads[task.provider, default: 0])
                guard usage.providerHeads[task.provider, default: 0] < providerAvailable else { continue }
            }

            let attempt = AttemptID(taskID: task.id)
            entries[index].state = .reserved(attempt)
            usage.reserve(task)
            reservations.append(Reservation(task: task, attemptID: attempt))
        }

        return reservations
    }

    /// Mark the current reservation running when provider work is about to begin.
    @discardableResult
    mutating func markStarted(_ attempt: AttemptID) -> Bool {
        guard let index = indices[attempt.taskID], entries[index].state == .reserved(attempt) else {
            return false
        }
        entries[index].state = .running(attempt)
        return true
    }

    @discardableResult
    mutating func releaseReservation(_ attempt: AttemptID) -> Bool {
        guard let index = indices[attempt.taskID], entries[index].state == .reserved(attempt) else { return false }
        entries[index].state = .waiting(retryAt: nil)
        return true
    }

    /// Returns whether the outcome was accepted for the current attempt.
    @discardableResult
    mutating func complete(_ attempt: AttemptID, with outcome: Outcome) -> Bool {
        guard let index = indices[attempt.taskID] else { return false }
        let state = entries[index].state
        guard state.activeAttempt == attempt else { return false }

        switch outcome {
        case .succeeded(let measurements):
            guard case .running = state else { return false }
            entries[index].state = .succeeded(measurements: measurements)

        case .failed(let reason, let measurements):
            fail(index, reason: reason, measurements: measurements)

        case .failedBeforeProviderWork(let reason, let retryAt):
            if case .reserved = state, entries[index].retriesRemaining > 0,
               retryAt.timeIntervalSinceReferenceDate.isFinite {
                entries[index].retriesRemaining -= 1
                entries[index].state = .waiting(retryAt: retryAt)
            } else {
                fail(index, reason: reason, measurements: nil)
            }
        }
        return true
    }

    /// Releases the reservation. Include work still stopping in subsequent external usage snapshots.
    @discardableResult
    mutating func cancel(taskID: String) -> Bool {
        guard let index = indices[taskID], entries[index].state.isPending else { return false }
        entries[index].state = .cancelled
        blockDescendants(of: index)
        return true
    }

    private func dependenciesSucceeded(for task: TaskSpec) -> Bool {
        task.dependencies.allSatisfy {
            if case .succeeded? = state(of: $0) { return true }
            return false
        }
    }

    private mutating func fail(_ index: Int, reason: String, measurements: Measurements?) {
        entries[index].state = .failed(reason: reason, measurements: measurements)
        blockDescendants(of: index)
    }

    private mutating func blockDescendants(of index: Int) {
        let prerequisite = entries[index].spec.id
        var pending = dependents[index]
        while let dependent = pending.popLast() {
            guard case .waiting = entries[dependent].state else { continue }
            entries[dependent].state = .blocked(prerequisite: prerequisite)
            pending.append(contentsOf: dependents[dependent])
        }
    }
}
