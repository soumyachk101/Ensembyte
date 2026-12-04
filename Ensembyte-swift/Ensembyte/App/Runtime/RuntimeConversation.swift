/**
 * [INPUT]: Uses provider approval and question events, stream fragments and saved row positions.
 * [OUTPUT]: Tracks live approval ownership, requests, continuation delivery, stream batches and transcript ordering.
 * [POS]: Keeps conversation state transitions independent of ThreadRuntime's view and provider side effects.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

struct RuntimeRequests {
    struct ApprovalOwner: Equatable {
        let generation: Int
        let turnID: UUID
    }

    private(set) var approvals: [ApprovalRequest] = []
    private(set) var questions: [QuestionRequest] = []
    private var approvalOwners: [String: ApprovalOwner] = [:]

    mutating func publish(_ request: ApprovalRequest, owner: ApprovalOwner? = nil) {
        approvals.removeAll { $0.id == request.id }
        approvals.append(request)
        approvalOwners[request.id] = owner
    }

    mutating func publish(_ request: QuestionRequest) {
        questions.removeAll { $0.id == request.id }
        questions.append(request)
    }

    mutating func consume(_ request: ApprovalRequest, option: ApprovalRequest.Option, owner: ApprovalOwner? = nil) -> Bool {
        guard approvalOwners[request.id] == owner, let index = approvals.firstIndex(where: {
            $0.id == request.id && $0.kind == request.kind && $0.title == request.title
                && $0.detail == request.detail && $0.reason == request.reason
                && $0.toolItemID == request.toolItemID && $0.options == request.options
        }), approvals[index].options.contains(option) else { return false }
        approvals.remove(at: index)
        approvalOwners[request.id] = nil
        return true
    }

    mutating func consume(_ request: QuestionRequest) -> Bool {
        guard let index = questions.firstIndex(where: { $0.id == request.id && $0.questions == request.questions }) else { return false }
        questions.remove(at: index)
        return true
    }

    mutating func remove(_ id: String) {
        approvals.removeAll { $0.id == id }
        approvalOwners[id] = nil
        questions.removeAll { $0.id == id }
    }

    mutating func clear() {
        approvals.removeAll()
        approvalOwners.removeAll()
        questions.removeAll()
    }
}

struct RuntimeContinuationDelivery {
    private(set) var isPending = true

    mutating func didSend(epoch: Int, currentEpoch: Int) {
        if epoch == currentEpoch { isPending = false }
    }

    mutating func reset() { isPending = true }
}

struct RuntimeStreamBuffer {
    enum Kind {
        case message
        case reasoning
        case toolOutput
        case plan
    }

    struct Delta {
        let kind: Kind
        var text: String
    }

    private var deltas: [String: Delta] = [:]
    private var proseBytes: [String: Int] = [:]
    private(set) var peakProseBytes = 0

    mutating func append(id: String, kind: Kind, text: String, existingBytes: @autoclosure () -> Int) {
        let fragment = kind == .toolOutput ? text : TextCleanup.withoutEmDashes(text)
        deltas[id, default: Delta(kind: kind, text: "")].text += fragment
        guard kind != .toolOutput else { return }
        let total = (proseBytes[id] ?? existingBytes()) + fragment.utf8.count
        proseBytes[id] = total
        peakProseBytes = max(peakProseBytes, total)
    }

    mutating func forgetRow(_ id: String) { proseBytes[id] = nil }

    mutating func drain() -> [String: Delta] {
        defer {
            deltas.removeAll()
            peakProseBytes = 0
        }
        return deltas
    }
}

enum RuntimeTranscriptPositions {
    static func filling(_ rowIDs: [String], existing: [String: Double]) -> [String: Double] {
        var positions = existing
        var nextPositions = [Double?](repeating: nil, count: rowIDs.count)
        var nextKnown: Double?
        for index in rowIDs.indices.reversed() {
            if let position = existing[rowIDs[index]] { nextKnown = position }
            nextPositions[index] = nextKnown
        }
        var previous = 0.0
        for (offset, id) in rowIDs.enumerated() {
            let position = existing[id] ?? (nextPositions[offset].map { previous + ($0 - previous) / 2 } ?? previous + 1)
            positions[id] = position
            previous = position
        }
        return positions
    }
}
