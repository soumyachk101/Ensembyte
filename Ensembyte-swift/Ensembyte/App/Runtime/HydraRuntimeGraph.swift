/**
 * [INPUT]: Uses HydraTaskScheduler reservations, head records, and the versioned Hydra goal store.
 * [OUTPUT]: Associates each live head with its attempt and serializes goal transitions and inspection under process ownership.
 * [POS]: Bridges the scheduler in Core and the runtime's provider and worktree lifecycle.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import Darwin
import Observation

@MainActor
@Observable
final class HydraRuntimeGoalJournal {
    private(set) var snapshot: HydraGoalCheckpoint?
    private(set) var failure: String?
    private(set) var isLoaded = false

    /// The app consults loaded journals when fencing a project against sibling publication.
    var retainsEffectOwnership: Bool {
        guard let snapshot else { return false }
        return snapshot.requiresRecovery
            || snapshot.tasks.contains { $0.state == .active }
            || snapshot.publications.contains { $0.outcome == .inProgress }
    }

    private let leadThreadID: UUID
    private let store: HydraGoalStore
    @ObservationIgnored private var tail: Task<Bool, Never>?
    @ObservationIgnored private var ownership: HydraGoalProcessOwnership?

    init(leadThreadID: UUID, store: HydraGoalStore = .init()) {
        self.leadThreadID = leadThreadID
        self.store = store
    }

    func load() async -> Bool {
        await serialized { await self.loadIfNeeded() }
    }

    /// A scoped orphan action must compare the presented revision before any reconciliation write.
    func loadForInspection() async -> Bool {
        await serialized { await self.loadIfNeeded(reconcilingRestart: false) }
    }

    func admit(_ goal: HydraGoalCheckpoint) async -> Bool {
        await serialized {
            guard await self.loadIfNeeded(), goal.leadThreadID == self.leadThreadID else { return false }
            if let previous = self.snapshot {
                guard previous.isTerminal, !previous.isPaused || !previous.isComplete else { return false }
            }
            return await self.write(goal, replacing: self.snapshot)
        }
    }

    func update(goalID: UUID, _ change: @escaping @MainActor (inout HydraGoalCheckpoint) -> Bool) async -> Bool {
        await serialized {
            guard await self.loadIfNeeded(), let current = self.snapshot, current.id == goalID else { return false }
            var next = current
            guard change(&next) else { return false }
            if next == current { return true }
            return await self.write(next, replacing: current)
        }
    }

    private func serialized(_ body: @escaping @MainActor () async -> Bool) async -> Bool {
        let previous = tail
        let task = Task {
            _ = await previous?.value
            return await body()
        }
        tail = task
        return await task.value
    }

    private func loadIfNeeded(reconcilingRestart: Bool = true) async -> Bool {
        if ownership != nil, failure != nil { return false }
        guard !isLoaded else { return true }
        do {
            if ownership == nil {
                let url = store.journalURL(leadThreadID: leadThreadID)
                ownership = try await Task.detached { try HydraGoalProcessOwnership.acquire(beside: url) }.value
            }
            failure = nil
            if let saved = try await store.load(leadThreadID: leadThreadID) {
                var next = saved
                if reconcilingRestart, next.reconcileAfterRestart(at: max(.now, saved.createdAt)) {
                    guard await write(next, replacing: saved) else { return false }
                } else {
                    snapshot = saved
                }
            }
            isLoaded = true
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    private func write(_ next: HydraGoalCheckpoint, replacing previous: HydraGoalCheckpoint?) async -> Bool {
        do {
            guard try await store.compareAndWrite(next, replacing: previous) else {
                failure = "The Hydra goal changed on disk. Inspect its saved checkpoint before continuing."
                return false
            }
            snapshot = next
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }
}

private final class HydraGoalProcessOwnership: @unchecked Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { Darwin.close(descriptor) }

    static func acquire(beside journal: URL) throws -> HydraGoalProcessOwnership {
        let directory = journal.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let directoryDescriptor = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryDescriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(directoryDescriptor) }
        let name = "." + journal.deletingPathExtension().lastPathComponent + ".owner.lock"
        let descriptor = name.withCString {
            Darwin.openat(directoryDescriptor, $0, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode_t(0o600))
        }
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var metadata = stat()
        guard Darwin.fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            Darwin.close(descriptor)
            throw POSIXError(.EINVAL)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            throw OwnershipError.alreadyInUse
        }
        return .init(descriptor: descriptor)
    }

    private enum OwnershipError: LocalizedError {
        case alreadyInUse

        var errorDescription: String? {
            "Another Ensembyte process owns this Hydra goal. Close that process before reviewing its checkpoint."
        }
    }
}

struct HydraGraphDispatchOwnership {
    enum Operation: Equatable { case dispatch, rebuild }

    private(set) var operation: Operation?

    mutating func claim(_ operation: Operation) -> Bool {
        guard self.operation == nil else { return false }
        self.operation = operation
        return true
    }

    mutating func release(_ operation: Operation) {
        if self.operation == operation { self.operation = nil }
    }
}

struct HydraGraphFollowUpPolicy {
    private var heldPromptIDs: Set<UUID>?

    mutating func allowAfterExplicitSend(holding existing: [FollowUpPrompt]) {
        if heldPromptIDs == nil { heldPromptIDs = Set(existing.map(\.id)) }
    }

    func nextIndex(in prompts: [FollowUpPrompt]) -> Int? {
        guard let heldPromptIDs else { return nil }
        var start = 0
        while start < prompts.count {
            var end = start + 1
            if let bundle = prompts[start].bundleID {
                while end < prompts.count, prompts[end].bundleID == bundle { end += 1 }
            }
            if prompts[start..<end].allSatisfy({ !heldPromptIDs.contains($0.id) }) { return start }
            start = end
        }
        return nil
    }
}

struct HydraGraphHeadLifecycle {
    private var budgetInterrupted = false
    private(set) var stopReason: HydraGoalCheckpoint.StopReason?
    private(set) var isLanding = false

    var canStop: Bool { !isLanding }
    var isReportingInterruptedWork: Bool { budgetInterrupted }

    mutating func recordBudgetInterruption() {
        budgetInterrupted = true
        if stopReason == nil { stopReason = .budget }
    }

    mutating func recordProviderLimit() {
        if stopReason == nil { stopReason = .providerLimit }
    }

    func workOutcome(reportStatus: TurnStatus) -> TurnStatus {
        stopReason == nil ? reportStatus : .interrupted
    }

    mutating func beginLanding() -> Bool {
        guard canStop else { return false }
        isLanding = true
        return true
    }

    mutating func settle() {
        budgetInterrupted = false
        stopReason = nil
        isLanding = false
    }

    static func allowsAutomaticContinuation(isGraphHead: Bool) -> Bool { !isGraphHead }

    /// Remove an abandoned reservation only when the filesystem confirms it is still empty.
    static func discardEmptyWorktreeReservation(at directory: URL) {
        _ = directory.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.rmdir($0) }
        }
    }
}

struct HydraRuntimeGraph {
    var scheduler: HydraTaskScheduler
    private var attempts: [UUID: HydraTaskScheduler.AttemptID] = [:]

    init(tasks: [HydraTaskScheduler.TaskSpec], limits: HydraTaskScheduler.Limits) throws {
        scheduler = try HydraTaskScheduler(tasks: tasks, limits: limits)
    }

    init(scheduler: HydraTaskScheduler) {
        self.scheduler = scheduler
    }

    var activeHeadIDs: Dictionary<UUID, HydraTaskScheduler.AttemptID>.Keys { attempts.keys }

    func attempt(for head: UUID) -> HydraTaskScheduler.AttemptID? { attempts[head] }

    mutating func attach(_ head: UUID, to attempt: HydraTaskScheduler.AttemptID) {
        attempts[head] = attempt
    }

    mutating func start(_ head: UUID) -> Bool {
        guard let attempt = attempts[head] else { return false }
        return scheduler.markStarted(attempt)
    }

    mutating func finish(
        _ head: UUID,
        status: HydraHeadInfo.Status,
        landing: HydraLanding?,
        measurements: HydraTaskScheduler.Measurements?,
        retryAt: Date?
    ) -> Bool {
        guard status != .running, let attempt = attempts.removeValue(forKey: head) else { return false }
        switch status {
        case .completed:
            if landing?.settledCleanly == true,
               scheduler.complete(attempt, with: .succeeded(measurements: measurements)) {
                return true
            }
            return scheduler.complete(attempt, with: .failed(reason: "The prerequisite did not land cleanly.", measurements: measurements))
        case .failed:
            if let retryAt {
                return scheduler.complete(attempt, with: .failedBeforeProviderWork(reason: "The isolated worktree could not be prepared.", retryAt: retryAt))
            }
            return scheduler.complete(attempt, with: .failed(reason: "The head failed.", measurements: measurements))
        case .stopped:
            return scheduler.cancel(taskID: attempt.taskID)
        case .running:
            return false
        }
    }
}
