/**
 * [INPUT]: Uses Foundation value types.
 * [OUTPUT]: Defines semantic lifecycle sound cue categories (`SoundCueKind`) and Settings presentation copy (`EventSoundSettingsCopy`).
 * [POS]: Pure Core sound cue taxonomy shared across UI sound synthesis, AppSettings, App runtime hooks, and SettingsView.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import Foundation

enum SoundCueKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case completed
    case error
    case approval
    case usageLimit
    case accountSwitched
    case hydraUpdate
    case settle

    var id: String { rawValue }

    /// Cues played automatically when the master "Event sound effects" switch in General settings is on.
    /// Settling keeps its dedicated switch under "Finished threads".
    static let eventCues: [SoundCueKind] = [
        .completed,
        .error,
        .approval,
        .usageLimit,
        .accountSwitched,
        .hydraUpdate,
    ]

    var title: String {
        switch self {
        case .completed: "Turn completed"
        case .error: "Error or failed run"
        case .approval: "Approval or question needed"
        case .usageLimit: "Usage limit reached"
        case .accountSwitched: "Account auto-switched"
        case .hydraUpdate: "Hydra team update"
        case .settle: "Thread settled"
        }
    }

    var detail: String {
        switch self {
        case .completed: "Bright rising fifth when code or a turn finishes"
        case .error: "Low damped drop when a run stops with an error"
        case .approval: "Expectant upward chime when approval, a question, or plan review waits for you"
        case .usageLimit: "Three-pulse ceiling warning when an account hits quota or workspace credits"
        case .accountSwitched: "Quick upward triad hop when automatic failover switches accounts"
        case .hydraUpdate: "Soft cascading chord when Hydra opens a merge request or finishes settling"
        case .settle: "Short wooden landing note when settling a thread"
        }
    }

    var symbol: String {
        switch self {
        case .completed: "checkmark.circle"
        case .error: "exclamationmark.triangle"
        case .approval: "hand.raised"
        case .usageLimit: "gauge.with.dots.needle.100percent"
        case .accountSwitched: "arrow.left.arrow.right"
        case .hydraUpdate: "sparkles"
        case .settle: "archivebox"
        }
    }
}

/// Shared Settings copy so the Conversation sound preference stays a single
/// automatic toggle without per-event customization wording.
struct EventSoundSettingsCopy: Equatable, Sendable {
    let title: String
    let enabledDetail: String
    let mutedDetail: String

    static let `default` = EventSoundSettingsCopy(
        title: "Event sound effects",
        enabledDetail: "Distinct soft chimes play automatically for code completion, errors, approvals, quota limits, account switches, and Hydra updates",
        mutedDetail: "All event sound effects are muted"
    )

    func detail(isEnabled: Bool) -> String {
        isEnabled ? enabledDetail : mutedDetail
    }
}
