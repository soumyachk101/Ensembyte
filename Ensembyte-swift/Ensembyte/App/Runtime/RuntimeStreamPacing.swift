/**
 * [INPUT]: Uses prose size, scroll activity, and monotonic timestamps for active head streams.
 * [OUTPUT]: Provides the flush delay for a transcript, the wait left when a flush wakes during scrolling, and the shared delay for active heads.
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

    /// How long a flush that just woke should wait before applying buffered text.
    /// Idle wakes flush immediately: the task already slept for the idle delay.
    /// A scroll wake waits only until the scroll interval (or a longer head budget)
    /// has elapsed since the last flush, then flushes even if the reader is still scrolling.
    static func remainingScrollWait(
        elapsed: Duration, proseBytes: Int, scrolling: Bool, headDelayMilliseconds: Int = 0
    ) -> Duration {
        guard scrolling else { return .zero }
        let interval = Duration.milliseconds(max(flushDelay(proseBytes: proseBytes, scrolling: true), headDelayMilliseconds, 0))
        guard elapsed < interval else { return .zero }
        return interval - elapsed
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
