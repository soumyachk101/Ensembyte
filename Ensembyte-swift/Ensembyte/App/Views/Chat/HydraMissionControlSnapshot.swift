/**
 * [INPUT]: Reads Hydra checkpoints from the runtime, journal, and AppModel orphan recovery.
 * [OUTPUT]: Derives DAG row states and summary counts, indexes dependency links, scopes task selection, validates worktree reveal paths, and supports paged keyboard traversal.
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

    struct TaskSummary: Equatable {
        let total: Int
        let completed: Int
        let active: Int
        let blocked: Int
        let failed: Int
        let interrupted: Int
        let recoveryRequired: Int
        let pending: Int

        init(tasks: [TaskRow]) {
            total = tasks.count
            var completed = 0
            var active = 0
            var blocked = 0
            var failed = 0
            var interrupted = 0
            var recoveryRequired = 0
            var pending = 0
            for row in tasks {
                switch row.status {
                case .pending: pending += 1
                case .active: active += 1
                case .blocked: blocked += 1
                case .finished(.succeeded): completed += 1
                case .finished(.failed), .finished(.failedBeforeProvider): failed += 1
                case .finished(.interrupted): interrupted += 1
                case .recoveryRequired: recoveryRequired += 1
                }
            }
            self.completed = completed
            self.active = active
            self.blocked = blocked
            self.failed = failed
            self.interrupted = interrupted
            self.recoveryRequired = recoveryRequired
            self.pending = pending
        }

        var summaryLine: String {
            guard total > 0 else { return "No tasks" }
            let parts = [
                completed > 0 ? "\(completed) completed" : nil,
                active > 0 ? "\(active) active" : nil,
                blocked > 0 ? "\(blocked) blocked" : nil,
                failed > 0 ? "\(failed) failed" : nil,
                recoveryRequired > 0 ? "\(recoveryRequired) needs review" : nil,
                interrupted > 0 ? "\(interrupted) interrupted" : nil,
                pending > 0 ? "\(pending) pending" : nil,
            ].compactMap { $0 }
            let noun = total == 1 ? "task" : "tasks"
            return "\(parts.joined(separator: " · ")) of \(total) \(noun)"
        }
    }

    static let pageSize = 20
    let checkpoint: HydraGoalCheckpoint
    let tasks: [TaskRow]
    let summary: TaskSummary
    let dependencies: DependencyIndex
    let canPause: Bool
    let canResume: Bool
    let canCancel: Bool
    let canRetry: Bool

    init(checkpoint: HydraGoalCheckpoint) {
        self.checkpoint = checkpoint
        dependencies = DependencyIndex(tasks: checkpoint.tasks)
        let rows: [TaskRow] = checkpoint.tasks.map { task in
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
        tasks = rows
        summary = TaskSummary(tasks: rows)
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

    static func pageCount(for count: Int) -> Int {
        guard count > 0 else { return 1 }
        return ((count - 1) / pageSize) + 1
    }

    static func page(_ ids: [UUID], index: Int) -> ArraySlice<UUID> {
        guard !ids.isEmpty, index >= 0, index < pageCount(for: ids.count) else { return [] }
        let start = index * pageSize
        return ids[start..<min(start + pageSize, ids.count)]
    }

    static func adjacentTaskID(from focusedID: String?, in tasks: [TaskRow], step: Int) -> String? {
        guard !tasks.isEmpty, step != 0 else { return nil }
        guard let focusedID, let index = tasks.firstIndex(where: { $0.id == focusedID }) else {
            return step > 0 ? tasks.first?.id : tasks.last?.id
        }
        let target = min(tasks.count - 1, max(0, index + step))
        return tasks[target].id
    }

    static func validatedWorktreeURL(_ path: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        let access = WorkspaceFileAccess(root: path)
        guard let authorized = try? access.authorize(".", operation: .list) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: authorized.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return authorized
    }
}
