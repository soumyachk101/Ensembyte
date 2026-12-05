/**
 * [INPUT]: Reads Hydra checkpoints from the runtime, journal, and AppModel orphan recovery.
 * [OUTPUT]: Derives DAG row states, indexes dependency links, scopes task selection, and pages the journal picker.
 * [POS]: Adapts stored state for Mission Control without launching or mutating work.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct HydraMissionControlSnapshot {
    struct TaskSelection: Hashable {
        let goalID: UUID
        let taskID: String
    }

    struct DependencyIndex {
        struct Endpoint: Identifiable {
            let id: String
            let title: String?
        }

        private let predecessorsByID: [String: [Endpoint]]
        private let successorsByID: [String: [Endpoint]]

        init(tasks: [HydraGoalCheckpoint.Task]) {
            let titles = Dictionary(uniqueKeysWithValues: tasks.map { ($0.id, $0.delegation.task) })
            var predecessors: [String: [Endpoint]] = [:]
            var successors: [String: [Endpoint]] = [:]
            for task in tasks {
                let successor = Endpoint(id: task.id, title: task.delegation.task)
                predecessors[task.id] = task.specification.dependencies.map { id in
                    successors[id, default: []].append(successor)
                    return Endpoint(id: id, title: titles[id])
                }
            }
            predecessorsByID = predecessors
            successorsByID = successors
        }

        func predecessors(of taskID: String) -> [Endpoint] { predecessorsByID[taskID] ?? [] }

        func successors(of taskID: String) -> [Endpoint] { successorsByID[taskID] ?? [] }

        func contains(_ taskID: String) -> Bool { predecessorsByID[taskID] != nil }
    }

    struct TaskRow: Identifiable {
        enum Status: Equatable {
            case pending
            case active
            case blocked(prerequisite: String)
            case finished(HydraGoalCheckpoint.TaskResult)
            case recoveryRequired(HydraGoalCheckpoint.Operation.Kind)
        }

        var id: String { task.id }
        let task: HydraGoalCheckpoint.Task
        let status: Status
    }

    static let pageSize = 20
    let checkpoint: HydraGoalCheckpoint
    let tasks: [TaskRow]
    let dependencies: DependencyIndex
    let canPause: Bool
    let canResume: Bool
    let canCancel: Bool
    let canRetry: Bool

    init(checkpoint: HydraGoalCheckpoint) {
        self.checkpoint = checkpoint
        dependencies = DependencyIndex(tasks: checkpoint.tasks)
        tasks = checkpoint.tasks.map { task in
            let status: TaskRow.Status
            switch task.state {
            case .pending:
                if let dependency = checkpoint.blockingPrerequisite(of: task.id) {
                    status = .blocked(prerequisite: dependency)
                } else {
                    status = .pending
                }
            case .active: status = .active
            case .finished(let result): status = .finished(result)
            case .recoveryRequired(let effect): status = .recoveryRequired(effect)
            }
            return TaskRow(task: task, status: status)
        }
        let isTerminal = checkpoint.isTerminal
        let requiresRecovery = checkpoint.requiresRecovery
        canPause = !checkpoint.isPaused && !isTerminal
        canResume = checkpoint.isPaused && !checkpoint.isCancelled && !requiresRecovery
            && (!isTerminal || checkpoint.isComplete)
        canCancel = !checkpoint.isCancelled && !isTerminal
        canRetry = !checkpoint.isCancelled && !requiresRecovery
            && !checkpoint.tasks.contains { $0.state == .active }
    }

    func selection(for taskID: String) -> TaskSelection? {
        guard dependencies.contains(taskID) else { return nil }
        return TaskSelection(goalID: checkpoint.id, taskID: taskID)
    }

    func selectedTaskID(_ selection: TaskSelection?) -> String? {
        guard let selection, selection.goalID == checkpoint.id, dependencies.contains(selection.taskID) else { return nil }
        return selection.taskID
    }

    static func canOfferOrphanRecovery(for lead: ChatThread?) -> Bool {
        lead?.isArchived != true && lead?.isHelper != false
    }

    func orphanRecoveryCheckpoint(lead: ChatThread?, current: HydraGoalCheckpoint?) -> HydraGoalCheckpoint? {
        guard Self.canOfferOrphanRecovery(for: lead), let current, current == checkpoint else { return nil }
        return current
    }

    static func prioritizedLeadIDs(_ ids: [UUID], current: UUID?) -> [UUID] {
        guard let current, ids.contains(current) else { return ids }
        return [current] + ids.filter { $0 != current }
    }

    static func page(_ ids: [UUID], index: Int) -> ArraySlice<UUID> {
        guard index >= 0, index <= ids.count / pageSize else { return [] }
        let start = index * pageSize
        return ids[start..<min(start + pageSize, ids.count)]
    }
}
