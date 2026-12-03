/**
 * [INPUT]: Uses HydraTaskScheduler reservations and completed head records.
 * [OUTPUT]: Associates each live head with its own attempt and classifies its outcome.
 * [POS]: Bridges the scheduler in Core and the runtime's provider and worktree lifecycle.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation

struct HydraRuntimeGraph {
    var scheduler: HydraTaskScheduler
    private var attempts: [UUID: HydraTaskScheduler.AttemptID] = [:]

    init(tasks: [HydraTaskScheduler.TaskSpec], limits: HydraTaskScheduler.Limits) throws {
        scheduler = try HydraTaskScheduler(tasks: tasks, limits: limits)
    }

    var activeHeadIDs: Dictionary<UUID, HydraTaskScheduler.AttemptID>.Keys { attempts.keys }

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
            if let landing, landing.error == nil, landing.patchPath == nil, landing.conflicts.isEmpty,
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
