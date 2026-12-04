/**
 * [INPUT]: Uses prose size, scroll activity, and monotonic timestamps for active head streams.
 * [OUTPUT]: Provides the flush delay for a transcript and the shared delay for active heads.
 * [POS]: Keeps pacing policy separate from ThreadRuntime's delivery, task ownership, and row mutation.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

nonisolated enum RuntimeStreamPacing {
    static func flushDelay(proseBytes: Int, scrolling: Bool) -> Int {
        let paced = switch proseBytes {
        case ..<8_192: 16
        case ..<65_536: 45
        default: 90
        }
        // While the reader scrolls, software layout yields to the scroll.
        return scrolling ? max(paced, 160) : paced
    }
}

@MainActor
final class RuntimeHeadStreamLoad {
    static let shared = RuntimeHeadStreamLoad()

    private static let headFlushBudget = 70
    private static let stale: Duration = .seconds(2)
    private var lastSeen: [ObjectIdentifier: ContinuousClock.Instant] = [:]

    func noteStreaming(_ head: ObjectIdentifier, at now: ContinuousClock.Instant = .now) {
        lastSeen[head] = now
    }

    /// Active heads share a layout budget. A quiet head leaves that budget after two seconds.
    func flushDelay(at now: ContinuousClock.Instant = .now) -> Int {
        lastSeen = lastSeen.filter { now - $0.value < Self.stale }
        return max(45, lastSeen.count * Self.headFlushBudget)
    }
}
