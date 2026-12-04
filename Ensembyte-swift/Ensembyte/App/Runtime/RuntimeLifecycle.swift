/**
 * [INPUT]: Uses provider events and the persisted status of a turn.
 * [OUTPUT]: Issues session generations, guards interrupted turn reads, and serializes terminal claims.
 * [POS]: Isolates the state transitions shared by ThreadRuntime's provider and lifecycle paths.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

@MainActor
final class RuntimeSessionCoordinator {
    private(set) var epoch = 0
    var session: (any ProviderSession)?
    private var replacements: [any ProviderSession] = []
    private var starting: UUID?

    var isStarting: Bool { starting != nil }

    func invalidate() {
        epoch &+= 1
    }

    func start(_ candidate: any ProviderSession) async throws -> String {
        let launch = UUID()
        starting = launch
        let generation = epoch
        defer { if starting == launch { starting = nil } }
        let identity = try await candidate.start()
        guard session === candidate, epoch == generation, !Task.isCancelled else {
            throw CancellationError()
        }
        return identity
    }

    func readInterruptedTurn(using candidate: any ProviderSession, generation: Int, turnID: String) async throws -> ProviderTurnObservation? {
        func validate() throws {
            guard session === candidate, candidate.isRunning, epoch == generation, !Task.isCancelled else {
                throw CancellationError()
            }
        }
        try validate()
        let result = try await candidate.readInterruptedTurn(turnID)
        try validate()
        return result
    }

    func release(stop: Bool) {
        invalidate()
        starting = nil
        guard let previous = session else { return }
        session = nil
        if stop {
            replacements.append(previous)
            previous.stop()
        }
        Task { [weak self] in
            guard self?.session !== previous else { return }
            previous.onEvent = nil
        }
    }

    func waitForReplacedSessions() async throws {
        let generation = epoch
        let previous = replacements
        for candidate in previous {
            await candidate.stopAndWait(timeout: 2)
            guard epoch == generation, !Task.isCancelled else { throw CancellationError() }
        }
        replacements.removeAll { item in previous.contains { $0 === item } }
    }

    func observe(_ delivery: @escaping @MainActor (ProviderEvent) -> Void) -> (ProviderEvent) -> Void {
        invalidate()
        let observedEpoch = epoch
        return { [weak self] event in
            guard self?.epoch == observedEpoch else { return }
            delivery(event)
        }
    }
}

nonisolated struct RuntimeTerminalGate {
    static func matchesCompletion(_ identity: ProviderTurnCompletion?, active: UUID?,
                                  providerTurnID: String?, isRunning: Bool) -> Bool {
        guard let active, isRunning else { return false }
        switch identity {
        case .client(let turnID): return active == turnID
        case .provider(let turnID): return providerTurnID == turnID
        case nil: return true
        }
    }

    private(set) var turnID: UUID?
    private var deliveredTurnID: UUID?

    func isPreparingTerminalWork(for current: UUID?) -> Bool {
        guard let current else { return turnID != nil }
        return turnID == current || deliveredTurnID == current
    }

    mutating func reserveDelivery(_ id: UUID) -> Bool {
        guard turnID == nil, deliveredTurnID != id else { return false }
        deliveredTurnID = id
        return true
    }

    mutating func claim(_ id: UUID, active: UUID?, storedStatus: TurnStatus) -> Bool {
        guard turnID == nil, storedStatus == .running, active == nil || active == id else { return false }
        turnID = id
        return true
    }

    mutating func release(_ id: UUID) {
        guard turnID == id else { return }
        turnID = nil
    }

    mutating func reset() {
        turnID = nil
        deliveredTurnID = nil
    }
}
