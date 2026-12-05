/**
 * [INPUT]: Uses validated Hydra task specifications, resource limits, and trusted lifecycle events.
 * [OUTPUT]: Provides versioned goal checkpoints, exact verification evidence, blocked prerequisites, and restart decisions that retain ambiguous operations.
 * [POS]: Defines durable state for the lead. Services store it and App owns external effects.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation

struct HydraGoalCheckpoint: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    enum InvalidCheckpoint: Error {
        case invalidGoal
        case invalidTask
        case invalidEvidence
        case unsupportedSchema(Int)
    }

    enum StopReason: String, Codable, Sendable {
        case budget, watchdog, providerLimit, cancelled, crash
    }

    enum LandingEvidence: Codable, Equatable, Sendable {
        case verifiedNoChanges
        case applied(tree: String)
    }

    enum TaskResult: Codable, Equatable, Sendable {
        case succeeded(LandingEvidence)
        case failedBeforeProvider
        case failed
        case interrupted(StopReason)
    }

    enum TaskState: Codable, Equatable, Sendable {
        case pending
        case active
        case finished(TaskResult)
        case recoveryRequired(Operation.Kind)
    }

    struct VerificationEvidence: Codable, Equatable, Sendable {
        let candidateCommit: String
        let command: String
        let exitCode: Int
        let recordedAt: Date
        let projectID: UUID?
        let targetCommit: String?
        let remote: String?
        let targetBranch: String?

        var passed: Bool { exitCode == 0 }

        init(candidateCommit: String, command: String, exitCode: Int, recordedAt: Date,
             candidate: HydraCandidateVerification.Candidate? = nil) throws {
            guard candidate.map({ $0.commit == candidateCommit }) ?? true else { throw InvalidCheckpoint.invalidEvidence }
            self.candidateCommit = candidateCommit
            self.command = command
            self.exitCode = exitCode
            self.recordedAt = recordedAt
            projectID = candidate?.projectID
            targetCommit = candidate?.targetCommit
            remote = candidate?.remote
            targetBranch = candidate?.targetBranch
            guard isValid else { throw InvalidCheckpoint.invalidEvidence }
        }

        fileprivate var isValid: Bool {
            HydraGoalCheckpoint.isObjectID(candidateCommit)
                && HydraGoalCheckpoint.isBoundedText(command, limit: 1_024)
                && HydraGoalCheckpoint.isFinite(recordedAt)
                && (
                    projectID == nil && targetCommit == nil && remote == nil && targetBranch == nil
                    || exactCandidate != nil
                )
        }

        private var exactCandidate: HydraCandidateVerification.Candidate? {
            guard let projectID, let targetCommit, let remote, let targetBranch else { return nil }
            return try? .init(projectID: projectID, commit: candidateCommit, targetCommit: targetCommit,
                              remote: remote, targetBranch: targetBranch)
        }
    }

    struct AttemptBinding: Codable, Equatable, Sendable {
        var headID: UUID? = nil
        var providerAccountID: UUID? = nil
        var providerSessionID: String? = nil
        var projectID: UUID? = nil
        var worktreePath: String? = nil
        var baseCommit: String? = nil
        var resultTree: String? = nil
        var landingDestination: String? = nil
        var landingReference: String? = nil
        var landingIdentity: String? = nil
        var landingHead: String? = nil

        fileprivate var isValid: Bool {
            (providerSessionID.map { HydraGoalCheckpoint.isBoundedText($0, limit: 512) } ?? true)
                && (worktreePath.map { $0.hasPrefix("/") && HydraGoalCheckpoint.isBoundedText($0, limit: 4_096) } ?? true)
                && (baseCommit.map(HydraGoalCheckpoint.isObjectID) ?? true)
                && (resultTree.map(HydraGoalCheckpoint.isObjectID) ?? true)
                && (landingDestination.map { $0.hasPrefix("/") && HydraGoalCheckpoint.isBoundedText($0, limit: 4_096) } ?? true)
                && (landingReference.map { HydraGoalCheckpoint.isBoundedText($0, limit: 1_024) } ?? true)
                && (landingIdentity.map { HydraGoalCheckpoint.isBoundedText($0, limit: 128) } ?? true)
                && (landingHead.map(HydraGoalCheckpoint.isObjectID) ?? true)
        }

        fileprivate mutating func fill(from update: Self) -> Bool {
            if let value = update.headID {
                guard headID == nil || headID == value else { return false }
                headID = value
            }
            if let value = update.providerAccountID {
                guard providerAccountID == nil || providerAccountID == value else { return false }
                providerAccountID = value
            }
            if let value = update.providerSessionID {
                guard providerSessionID == nil || providerSessionID == value else { return false }
                providerSessionID = value
            }
            if let value = update.projectID {
                guard projectID == nil || projectID == value else { return false }
                projectID = value
            }
            if let value = update.worktreePath {
                guard worktreePath == nil || worktreePath == value else { return false }
                worktreePath = value
            }
            if let value = update.baseCommit {
                guard baseCommit == nil || baseCommit == value else { return false }
                baseCommit = value
            }
            if let value = update.resultTree {
                guard resultTree == nil || resultTree == value else { return false }
                resultTree = value
            }
            if let value = update.landingDestination {
                guard landingDestination == nil || landingDestination == value else { return false }
                landingDestination = value
            }
            if let value = update.landingReference {
                guard landingReference == nil || landingReference == value else { return false }
                landingReference = value
            }
            if let value = update.landingIdentity {
                guard landingIdentity == nil || landingIdentity == value else { return false }
                landingIdentity = value
            }
            if let value = update.landingHead {
                guard landingHead == nil || landingHead == value else { return false }
                landingHead = value
            }
            return true
        }
    }

    struct Operation: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case dispatch, provider, landing, publication

            fileprivate var nextTaskOperation: Self? {
                switch self {
                case .dispatch: .provider
                case .provider: .landing
                case .landing, .publication: nil
                }
            }
        }

        let id: UUID
        let kind: Kind
        let startedAt: Date
        fileprivate(set) var finishedAt: Date?
    }

    struct Attempt: Codable, Equatable, Sendable {
        let id: UUID
        fileprivate(set) var operations: [Operation]
        fileprivate(set) var binding = AttemptBinding()
        fileprivate(set) var measurements: HydraTaskScheduler.Measurements?
        fileprivate(set) var result: TaskResult?
        fileprivate(set) var interruption: StopReason?

        var currentOperation: Operation? { operations.last }
    }

    struct Task: Codable, Equatable, Sendable {
        let delegation: HydraDelegation
        let specification: HydraTaskScheduler.TaskSpec
        fileprivate(set) var state: TaskState = .pending
        fileprivate(set) var attempts: [Attempt] = []

        var id: String { specification.id }

        init(delegation: HydraDelegation, provider: ProviderKind) throws {
            guard let id = delegation.id else { throw InvalidCheckpoint.invalidTask }
            self.delegation = delegation
            specification = .init(id: id, dependencies: delegation.dependsOn, provider: provider,
                                  cpuUnits: delegation.cpuUnits, memoryUnits: delegation.memoryUnits, retryLimit: delegation.maxRetries)
        }

        var canRetry: Bool {
            state == .finished(.failedBeforeProvider) && attempts.count <= specification.retryLimit
        }

        /// Leaving a task interrupted keeps its checkout under review if Git may have written to it.
        var retainsLandingFence: Bool {
            state == .finished(.interrupted(.crash)) && attempts.last?.currentOperation?.kind == .landing
        }
    }

    struct Publication: Codable, Equatable, Sendable {
        enum Outcome: Codable, Equatable, Sendable {
            case inProgress
            case recoveryRequired
            case finished(mergeCommit: String?)
            case abandoned
            case closedWithoutMerge
        }

        let projectID: UUID
        let candidateCommit: String
        let remote: String?
        let sourceBranch: String?
        let targetBranch: String?
        fileprivate(set) var requestURL: URL?
        fileprivate(set) var remoteWriteAuthorized: Bool?
        fileprivate(set) var operation: Operation
        fileprivate(set) var outcome: Outcome
    }

    let schemaVersion: Int
    let id: UUID
    let leadThreadID: UUID
    let sourceTurnID: UUID
    let objective: String
    let limits: HydraTaskScheduler.Limits
    let createdAt: Date
    private(set) var revision = 0
    private(set) var tasks: [Task]
    private(set) var isPaused = false
    private(set) var isCancelled = false
    private(set) var publications: [Publication] = []
    private(set) var verification: [VerificationEvidence] = []

    init(id: UUID, leadThreadID: UUID, sourceTurnID: UUID, objective: String, tasks: [Task],
         limits: HydraTaskScheduler.Limits, createdAt: Date) throws {
        schemaVersion = Self.currentSchemaVersion
        self.id = id
        self.leadThreadID = leadThreadID
        self.sourceTurnID = sourceTurnID
        self.objective = objective
        self.tasks = tasks
        self.limits = limits
        self.createdAt = createdAt
        try validate()
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == Self.currentSchemaVersion else { throw InvalidCheckpoint.unsupportedSchema(schemaVersion) }
        id = try container.decode(UUID.self, forKey: .id)
        leadThreadID = try container.decode(UUID.self, forKey: .leadThreadID)
        sourceTurnID = try container.decode(UUID.self, forKey: .sourceTurnID)
        objective = try container.decode(String.self, forKey: .objective)
        limits = try container.decode(HydraTaskScheduler.Limits.self, forKey: .limits)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        revision = try container.decode(Int.self, forKey: .revision)
        tasks = try container.decode([Task].self, forKey: .tasks)
        isPaused = try container.decode(Bool.self, forKey: .isPaused)
        isCancelled = try container.decode(Bool.self, forKey: .isCancelled)
        publications = try container.decode([Publication].self, forKey: .publications)
        verification = try container.decode([VerificationEvidence].self, forKey: .verification)
        try validate()
    }

    var requiresRecovery: Bool {
        tasks.contains {
            if case .recoveryRequired = $0.state { return true }
            return $0.retainsLandingFence
        } || publications.contains {
            switch $0.outcome {
            case .recoveryRequired, .abandoned, .closedWithoutMerge: true
            case .inProgress, .finished: false
            }
        }
    }

    var isComplete: Bool {
        !isCancelled && allTasksSucceeded && publications.allSatisfy {
            guard case .finished(let commit) = $0.outcome else { return false }
            return commit.map(Self.isObjectID) ?? true
        }
    }

    var isTerminal: Bool {
        !requiresRecovery && tasks.allSatisfy { task in
            switch task.state {
            case .finished: !task.canRetry || isCancelled
            case .pending: blockingPrerequisite(of: task.id) != nil
            case .active, .recoveryRequired: false
            }
        } && publications.allSatisfy {
            switch $0.outcome {
            case .finished: true
            case .inProgress, .recoveryRequired, .abandoned, .closedWithoutMerge: false
            }
        }
    }

    var eligibleTaskIDs: [String] {
        guard !isPaused, !isCancelled, !requiresRecovery else { return [] }
        return tasks.filter { $0.state == .pending && prerequisitesSucceeded($0) }.map(\.id)
    }

    func makeScheduler() throws -> HydraTaskScheduler {
        var scheduler = try HydraTaskScheduler(tasks: tasks.map(\.specification), limits: limits)
        for task in tasks where hasSucceeded(task) {
            scheduler.restoreCompletedTask(task.id, measurements: task.attempts.last?.measurements)
        }
        for task in tasks {
            switch task.state {
            case .pending:
                scheduler.restoreRetryCount(task.id, retriesRemaining: task.specification.retryLimit - task.attempts.count)
            case .finished(.succeeded):
                break
            default:
                scheduler.restoreUnavailableTask(task.id, reason: "The prior task did not complete successfully.")
            }
        }
        return scheduler
    }

    @discardableResult
    mutating func beginTask(_ taskID: String, attemptID: UUID, operationID: UUID,
                            binding: AttemptBinding = .init(), at date: Date) -> Bool {
        guard canRecord(at: date), eligibleTaskIDs.contains(taskID), let index = taskIndex(taskID),
              tasks[index].attempts.count <= tasks[index].specification.retryLimit,
              binding.isValid,
              !tasks.flatMap(\.attempts).contains(where: { $0.id == attemptID }),
              !containsOperation(operationID) else { return false }
        let operation = Operation(id: operationID, kind: .dispatch, startedAt: date)
        tasks[index].attempts.append(Attempt(id: attemptID, operations: [operation], binding: binding))
        tasks[index].state = .active
        revision += 1
        return true
    }

    @discardableResult
    mutating func updateAttempt(_ taskID: String, attemptID: UUID, binding: AttemptBinding) -> Bool {
        guard revision < Int.max, binding.isValid, let owned = activeAttempt(taskID, attemptID) else { return false }
        var next = tasks[owned.task].attempts[owned.attempt].binding
        guard next.fill(from: binding) else { return false }
        if next == tasks[owned.task].attempts[owned.attempt].binding { return true }
        tasks[owned.task].attempts[owned.attempt].binding = next
        revision += 1
        return true
    }

    @discardableResult
    mutating func advanceTask(_ taskID: String, attemptID: UUID, to kind: Operation.Kind, operationID: UUID, at date: Date) -> Bool {
        guard !isCancelled, canRecord(at: date), !containsOperation(operationID),
              let owned = activeAttempt(taskID, attemptID),
              let operation = tasks[owned.task].attempts[owned.attempt].currentOperation,
              operation.kind.nextTaskOperation == kind, date >= operation.startedAt else { return false }
        let operations = tasks[owned.task].attempts[owned.attempt].operations.count
        tasks[owned.task].attempts[owned.attempt].operations[operations - 1].finishedAt = date
        tasks[owned.task].attempts[owned.attempt].operations.append(.init(id: operationID, kind: kind, startedAt: date))
        revision += 1
        return true
    }

    @discardableResult
    mutating func finishTask(_ taskID: String, attemptID: UUID, result: TaskResult,
                             measurements: HydraTaskScheduler.Measurements? = nil, at date: Date) -> Bool {
        guard canRecord(at: date), Self.validMeasurements(measurements), let owned = activeAttempt(taskID, attemptID),
              let operation = tasks[owned.task].attempts[owned.attempt].currentOperation,
              date >= operation.startedAt,
              Self.isValidResult(result, for: operation.kind) else { return false }
        let count = tasks[owned.task].attempts[owned.attempt].operations.count
        tasks[owned.task].attempts[owned.attempt].operations[count - 1].finishedAt = date
        tasks[owned.task].attempts[owned.attempt].result = result
        tasks[owned.task].attempts[owned.attempt].measurements = measurements
        if case .interrupted(let reason) = result {
            tasks[owned.task].attempts[owned.attempt].interruption = reason
        }
        tasks[owned.task].state = .finished(result)
        revision += 1
        return true
    }

    @discardableResult
    mutating func reconcileAfterRestart(at date: Date) -> Bool {
        guard canRecord(at: date), !isTerminal || isComplete else { return false }
        var changed = !isPaused
        isPaused = true
        for index in tasks.indices where tasks[index].state == .active {
            guard let attemptIndex = tasks[index].attempts.indices.last,
                  let operation = tasks[index].attempts[attemptIndex].currentOperation else { continue }
            tasks[index].attempts[attemptIndex].interruption = .crash
            tasks[index].state = .recoveryRequired(operation.kind)
            changed = true
        }
        for index in publications.indices where publications[index].outcome == .inProgress {
            // A saved request leaves the effect ambiguous even if the launch flag disagrees.
            if publications[index].remoteWriteAuthorized == false && publications[index].requestURL == nil {
                publications[index].operation.finishedAt = max(date, publications[index].operation.startedAt)
                publications[index].outcome = .finished(mergeCommit: nil)
            } else {
                publications[index].outcome = .recoveryRequired
            }
            changed = true
        }
        if changed { revision += 1 }
        return changed
    }

    @discardableResult
    mutating func markLandingUncertain(_ taskID: String, attemptID: UUID) -> Bool {
        guard revision < Int.max, let owned = activeAttempt(taskID, attemptID),
              tasks[owned.task].attempts[owned.attempt].currentOperation?.kind == .landing else { return false }
        isPaused = true
        tasks[owned.task].state = .recoveryRequired(.landing)
        revision += 1
        return true
    }

    /// Acknowledge an unknown task without asserting an outcome for its side effects.
    @discardableResult
    mutating func abandonInterruptedTask(_ taskID: String, attemptID: UUID, at date: Date) -> Bool {
        guard canRecord(at: date), let index = taskIndex(taskID), case .recoveryRequired = tasks[index].state,
              let attemptIndex = tasks[index].attempts.indices.last,
              tasks[index].attempts[attemptIndex].id == attemptID,
              let operation = tasks[index].attempts[attemptIndex].currentOperation else { return false }
        let result = TaskResult.interrupted(.crash)
        let count = tasks[index].attempts[attemptIndex].operations.count
        tasks[index].attempts[attemptIndex].operations[count - 1].finishedAt = max(date, operation.startedAt)
        tasks[index].attempts[attemptIndex].result = result
        tasks[index].state = .finished(result)
        revision += 1
        return true
    }

    /// Record independent observation of the exact merge, or abandon publication without replay.
    @discardableResult
    mutating func resolvePublicationRecovery(operationID: UUID, observedMergeCommit: String?, at date: Date) -> Bool {
        guard canRecord(at: date), observedMergeCommit.map(Self.isObjectID) ?? true,
              let index = publications.firstIndex(where: { $0.operation.id == operationID }) else { return false }
        let previous = publications[index].outcome
        guard previous == .recoveryRequired || previous == .abandoned && observedMergeCommit != nil else { return false }
        publications[index].operation.finishedAt = max(date, publications[index].operation.startedAt)
        if let observedMergeCommit {
            publications[index].outcome = .finished(mergeCommit: observedMergeCommit)
        } else {
            publications[index].outcome = .abandoned
        }
        revision += 1
        return true
    }

    @discardableResult
    mutating func resolvePublicationWithoutMerge(operationID: UUID, at date: Date) -> Bool {
        guard canRecord(at: date), let index = publications.firstIndex(where: { $0.operation.id == operationID }),
              publications[index].outcome == .recoveryRequired || publications[index].outcome == .abandoned else { return false }
        publications[index].operation.finishedAt = max(date, publications[index].operation.startedAt)
        publications[index].outcome = .closedWithoutMerge
        revision += 1
        return true
    }

    @discardableResult
    mutating func pause() -> Bool {
        guard revision < Int.max, !isPaused, !isTerminal else { return false }
        isPaused = true
        revision += 1
        return true
    }

    @discardableResult
    mutating func resume() -> Bool {
        guard revision < Int.max, !isCancelled, isPaused, !requiresRecovery, !isTerminal || isComplete else { return false }
        isPaused = false
        revision += 1
        return true
    }

    @discardableResult
    mutating func cancel(at date: Date) -> Bool {
        guard canRecord(at: date), !isCancelled, !isTerminal else { return false }
        isCancelled = true
        isPaused = true
        for index in tasks.indices where tasks[index].state == .pending {
            tasks[index].state = .finished(.interrupted(.cancelled))
        }
        revision += 1
        return true
    }

    @discardableResult
    mutating func retryTask(_ taskID: String) -> Bool {
        guard revision < Int.max, !isCancelled, !requiresRecovery,
              let index = taskIndex(taskID), tasks[index].canRetry else { return false }
        tasks[index].state = .pending
        revision += 1
        return true
    }

    @discardableResult
    mutating func beginPublication(operationID: UUID, projectID: UUID, candidateCommit: String,
                                   remote: String? = nil, sourceBranch: String? = nil, targetBranch: String? = nil,
                                   remoteWriteAuthorized: Bool? = nil,
                                   at date: Date) -> Bool {
        guard canRecord(at: date), allTasksSucceeded, !isPaused, !isCancelled, !requiresRecovery,
              publications.count < 32, Self.isObjectID(candidateCommit), !containsOperation(operationID),
              !publications.contains(where: { $0.projectID == projectID && $0.outcome != .finished(mergeCommit: nil) }),
              Self.isValidPublicationTarget(remote: remote, sourceBranch: sourceBranch, targetBranch: targetBranch)
        else { return false }
        publications.append(.init(
            projectID: projectID, candidateCommit: candidateCommit, remote: remote,
            sourceBranch: sourceBranch, targetBranch: targetBranch, remoteWriteAuthorized: remoteWriteAuthorized,
            operation: .init(id: operationID, kind: .publication, startedAt: date), outcome: .inProgress
        ))
        revision += 1
        return true
    }

    @discardableResult
    mutating func recordPublicationMayLaunch(operationID: UUID) -> Bool {
        guard revision < Int.max, !isPaused, !isCancelled, !requiresRecovery,
              let index = publications.firstIndex(where: { $0.operation.id == operationID }),
              publications[index].outcome == .inProgress else { return false }
        if publications[index].remoteWriteAuthorized == true { return true }
        publications[index].remoteWriteAuthorized = true
        revision += 1
        return true
    }

    @discardableResult
    mutating func recordPublicationRequest(operationID: UUID, requestURL: URL) -> Bool {
        guard revision < Int.max,
              let index = publications.firstIndex(where: { $0.operation.id == operationID }),
              publications[index].outcome == .inProgress,
              Self.isValidPublicationRequest(requestURL, remote: publications[index].remote) else { return false }
        if let previous = publications[index].requestURL { return previous == requestURL }
        publications[index].requestURL = requestURL
        revision += 1
        return true
    }

    @discardableResult
    mutating func finishPublication(operationID: UUID, mergeCommit: String?, at date: Date) -> Bool {
        guard canRecord(at: date), mergeCommit.map(Self.isObjectID) ?? true,
              let index = publications.firstIndex(where: { $0.operation.id == operationID }),
              publications[index].outcome == .inProgress, date >= publications[index].operation.startedAt else { return false }
        publications[index].operation.finishedAt = date
        publications[index].outcome = .finished(mergeCommit: mergeCommit)
        revision += 1
        return true
    }

    @discardableResult
    mutating func markPublicationUncertain(operationID: UUID) -> Bool {
        guard revision < Int.max, let index = publications.firstIndex(where: { $0.operation.id == operationID }),
              publications[index].outcome == .inProgress else { return false }
        isPaused = true
        publications[index].outcome = .recoveryRequired
        revision += 1
        return true
    }

    @discardableResult
    mutating func recordVerification(_ evidence: VerificationEvidence) -> Bool {
        guard revision < Int.max, evidence.isValid, verification.count < 128, !verification.contains(evidence) else { return false }
        verification.append(evidence)
        revision += 1
        return true
    }

    private var allTasksSucceeded: Bool { tasks.allSatisfy(hasSucceeded) }

    private func hasSucceeded(_ task: Task) -> Bool {
        if case .finished(.succeeded) = task.state { return true }
        return false
    }

    private func prerequisitesSucceeded(_ task: Task) -> Bool {
        task.specification.dependencies.allSatisfy { id in
            taskIndex(id).map { hasSucceeded(tasks[$0]) } ?? false
        }
    }

    func blockingPrerequisite(of taskID: String) -> String? {
        guard let index = taskIndex(taskID) else { return nil }
        var pending = tasks[index].specification.dependencies
        var visited: Set<String> = []
        while let id = pending.popLast() {
            guard visited.insert(id).inserted else { continue }
            guard let prerequisite = taskIndex(id) else { return id }
            let task = tasks[prerequisite]
            if case .finished = task.state {
                if !hasSucceeded(task) && !task.canRetry { return id }
            } else {
                pending.append(contentsOf: task.specification.dependencies)
            }
        }
        return nil
    }

    private func taskIndex(_ id: String) -> Int? {
        tasks.firstIndex { $0.id == id }
    }

    private func activeAttempt(_ taskID: String, _ attemptID: UUID) -> (task: Int, attempt: Int)? {
        guard let index = taskIndex(taskID), tasks[index].state == .active,
              let attempt = tasks[index].attempts.indices.last, tasks[index].attempts[attempt].id == attemptID else { return nil }
        return (index, attempt)
    }

    private func containsOperation(_ id: UUID) -> Bool {
        tasks.contains { $0.attempts.contains { $0.operations.contains { $0.id == id } } }
            || publications.contains { $0.operation.id == id }
    }

    private func canRecord(at date: Date) -> Bool {
        revision < Int.max && Self.isFinite(date) && date >= createdAt
    }

    private func validate() throws {
        guard revision >= 0, Self.isFinite(createdAt), Self.isBoundedText(objective, limit: 64_000),
              (1...32).contains(tasks.count), publications.count <= 32, verification.count <= 128,
              verification.allSatisfy(\.isValid), !isCancelled || isPaused else { throw InvalidCheckpoint.invalidGoal }
        _ = try HydraTaskScheduler(tasks: tasks.map(\.specification), limits: limits)
        var attempts: Set<UUID> = []
        var operations: Set<UUID> = []
        for task in tasks {
            guard let decoded = try? Task(delegation: task.delegation, provider: task.specification.provider),
                  decoded.specification == task.specification, (0...2).contains(task.specification.retryLimit),
                  task.specification.cpuUnits <= limits.cpuUnits, task.specification.memoryUnits <= limits.memoryUnits,
                  task.attempts.count <= task.specification.retryLimit + 1,
                  Self.isBoundedText(task.delegation.prompt, limit: 64_000),
                  Self.isBoundedText(task.delegation.task, limit: 2_048) else { throw InvalidCheckpoint.invalidTask }
            for attempt in task.attempts {
                guard attempts.insert(attempt.id).inserted, attempt.binding.isValid,
                      Self.validMeasurements(attempt.measurements),
                      let last = attempt.currentOperation,
                      attempt.operations.first?.kind == .dispatch,
                      attempt.operations.dropLast().allSatisfy({ $0.finishedAt != nil }),
                      zip(attempt.operations, attempt.operations.dropFirst()).allSatisfy({
                          $0.0.kind.nextTaskOperation == $0.1.kind && $0.0.finishedAt == $0.1.startedAt
                      }),
                      attempt.operations.allSatisfy({ isValidOperation($0) && operations.insert($0.id).inserted }),
                      (last.finishedAt == nil) == (attempt.result == nil),
                      attempt.result.map({ Self.isValidResult($0, for: last.kind) }) ?? true else { throw InvalidCheckpoint.invalidTask }
            }
            guard task.attempts.dropLast().allSatisfy({ $0.result == .failedBeforeProvider }) else { throw InvalidCheckpoint.invalidTask }
            let last = task.attempts.last
            switch task.state {
            case .pending:
                guard last == nil || last?.result == .failedBeforeProvider else { throw InvalidCheckpoint.invalidTask }
            case .active:
                guard let last, last.result == nil, last.interruption == nil else { throw InvalidCheckpoint.invalidTask }
            case .finished(let result):
                if result == .interrupted(.cancelled), isCancelled,
                   last == nil || last?.result == .failedBeforeProvider { break }
                guard last?.result == result else { throw InvalidCheckpoint.invalidTask }
            case .recoveryRequired(let kind):
                guard isPaused, last?.currentOperation?.kind == kind,
                      last?.interruption == .crash || kind == .landing && last?.interruption == nil,
                      last?.result == nil else { throw InvalidCheckpoint.invalidTask }
            }
        }
        for publication in publications {
            let operation = publication.operation
            guard operation.kind == .publication, isValidOperation(operation),
                  Self.isObjectID(publication.candidateCommit), operations.insert(operation.id).inserted,
                  Self.isValidPublicationTarget(remote: publication.remote, sourceBranch: publication.sourceBranch, targetBranch: publication.targetBranch),
                  publication.requestURL.map({ Self.isValidPublicationRequest($0, remote: publication.remote) }) ?? true
            else { throw InvalidCheckpoint.invalidGoal }
            switch publication.outcome {
            case .inProgress: guard operation.finishedAt == nil else { throw InvalidCheckpoint.invalidGoal }
            case .recoveryRequired: guard isPaused, operation.finishedAt == nil else { throw InvalidCheckpoint.invalidGoal }
            case .finished(let commit):
                guard operation.finishedAt != nil, commit.map(Self.isObjectID) ?? true else { throw InvalidCheckpoint.invalidGoal }
            case .abandoned, .closedWithoutMerge:
                guard isPaused, operation.finishedAt != nil else { throw InvalidCheckpoint.invalidGoal }
            }
        }
    }

    private func isValidOperation(_ operation: Operation) -> Bool {
        Self.isFinite(operation.startedAt) && operation.startedAt >= createdAt
            && (operation.finishedAt.map { Self.isFinite($0) && $0 >= operation.startedAt } ?? true)
    }

    private static func isValidResult(_ result: TaskResult, for kind: Operation.Kind) -> Bool {
        switch result {
        case .succeeded(let evidence):
            guard kind == .landing else { return false }
            if case .applied(let tree) = evidence { return isObjectID(tree) }
            return true
        case .failedBeforeProvider: return kind == .dispatch
        case .failed, .interrupted: return kind != .publication
        }
    }

    private static func validMeasurements(_ measurements: HydraTaskScheduler.Measurements?) -> Bool {
        (measurements?.elapsed.map { $0.isFinite && $0 >= 0 } ?? true)
            && (measurements?.tokens.map { $0 >= 0 } ?? true)
            && (measurements?.costUSD.map { !$0.isNaN && $0 >= 0 } ?? true)
    }

    private static func isFinite(_ date: Date) -> Bool {
        date.timeIntervalSinceReferenceDate.isFinite
    }

    private static func isValidPublicationTarget(remote: String?, sourceBranch: String?, targetBranch: String?) -> Bool {
        if remote == nil, sourceBranch == nil, targetBranch == nil { return true }
        guard let remote, let sourceBranch, let targetBranch, sourceBranch != targetBranch,
              isBoundedText(remote, limit: 2_048), let origin = URLComponents(string: remote),
              isCredentialFreeHTTPS(origin), origin.path.split(separator: "/").count >= 2 else { return false }
        return [sourceBranch, targetBranch].allSatisfy { branch in
            isBoundedText(branch, limit: 256) && !branch.hasPrefix("-") && !branch.contains(where: \.isWhitespace)
        }
    }

    private static func isValidPublicationRequest(_ url: URL, remote: String?) -> Bool {
        guard let remote, let origin = URLComponents(string: remote),
              let request = URLComponents(url: url, resolvingAgainstBaseURL: false),
              isCredentialFreeHTTPS(request), request.host?.lowercased() == origin.host?.lowercased(),
              request.port == origin.port else { return false }
        var root = origin.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if root.hasSuffix(".git") { root.removeLast(4) }
        let path = request.path
        return path.hasPrefix("/" + root + "/pull/") || path.hasPrefix("/" + root + "/-/merge_requests/")
    }

    private static func isCredentialFreeHTTPS(_ url: URLComponents) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.isEmpty == false
            && url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
    }

    private static func isBoundedText(_ text: String, limit: Int) -> Bool {
        text.utf8.count <= limit && !text.contains("\0") && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isObjectID(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64) && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
