/**
 * [INPUT]: Uses ToneSynth, SoundCueKind, CaptureRun, and AppKit NSSound.
 * [OUTPUT]: Defines distinct musical Chime recipes per lifecycle cue and SoundCuePlayer coalesced playback/preview coordinator.
 * [POS]: Central sound-cue registry and playback coordinator under UI/Sound without App layer coupling.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */
import AppKit
import Foundation

extension Chime {
    /// Low muffled tritone fall for failed turns: distinctly heavy and unmistakable from limit or approval cues.
    static let error = Chime(
        notes: [
            ToneSynth.Note(frequency: 293.66, onset: 0, level: 0.92),    // D4
            ToneSynth.Note(frequency: 207.65, onset: 0.13, level: 1.0),  // Ab3
        ],
        partials: [
            ToneSynth.Partial(multiple: 1, level: 1, decay: 0.11),
            ToneSynth.Partial(multiple: 2, level: 0.12, decay: 0.04),
            ToneSynth.Partial(multiple: 3, level: 0.05, decay: 0.02),
        ],
        duration: 0.50,
        volume: 0.34
    )

    /// Expectant three-note upward contour for tool approval, questions, or proposed plans awaiting input.
    static let approval = Chime(
        notes: [
            ToneSynth.Note(frequency: 659.26, onset: 0, level: 0.72),    // E5
            ToneSynth.Note(frequency: 880.00, onset: 0.085, level: 0.86),// A5
            ToneSynth.Note(frequency: 987.77, onset: 0.175, level: 1.0), // B5 (open suspended feel)
        ],
        partials: [
            ToneSynth.Partial(multiple: 1, level: 1, decay: 0.13),
            ToneSynth.Partial(multiple: 2, level: 0.24, decay: 0.055),
            ToneSynth.Partial(multiple: 3, level: 0.09, decay: 0.03),
        ],
        duration: 0.58,
        volume: 0.36
    )

    /// Crisp three-pulse ceiling warning when quota or workspace credits are exhausted.
    static let usageLimit = Chime(
        notes: [
            ToneSynth.Note(frequency: 659.26, onset: 0, level: 0.90),     // E5
            ToneSynth.Note(frequency: 659.26, onset: 0.095, level: 0.95), // E5 (ceiling double-tap)
            ToneSynth.Note(frequency: 523.25, onset: 0.20, level: 1.0),   // C5 (step back)
        ],
        partials: [
            ToneSynth.Partial(multiple: 1, level: 1, decay: 0.075),
            ToneSynth.Partial(multiple: 2, level: 0.16, decay: 0.028),
            ToneSynth.Partial(multiple: 3, level: 0.06, decay: 0.015),
        ],
        duration: 0.52,
        volume: 0.33
    )

    /// Brisk airy upward triad hop marking seamless failover onto an alternate healthy account.
    static let accountSwitched = Chime(
        notes: [
            ToneSynth.Note(frequency: 523.25, onset: 0, level: 0.68),    // C5
            ToneSynth.Note(frequency: 659.26, onset: 0.06, level: 0.84), // E5
            ToneSynth.Note(frequency: 783.99, onset: 0.12, level: 1.0),  // G5
        ],
        partials: [
            ToneSynth.Partial(multiple: 1, level: 1, decay: 0.12),
            ToneSynth.Partial(multiple: 2, level: 0.22, decay: 0.05),
            ToneSynth.Partial(multiple: 4, level: 0.07, decay: 0.03),
        ],
        duration: 0.52,
        volume: 0.32
    )

    /// Warm ensemble shimmer for Hydra merges, pull requests, or settlement notes.
    static let hydraUpdate = Chime(
        notes: [
            ToneSynth.Note(frequency: 587.33, onset: 0, level: 0.65),    // D5
            ToneSynth.Note(frequency: 739.99, onset: 0.055, level: 0.8), // F#5
            ToneSynth.Note(frequency: 880.00, onset: 0.11, level: 0.9),  // A5
            ToneSynth.Note(frequency: 1174.66, onset: 0.17, level: 1.0), // D6
        ],
        partials: [
            ToneSynth.Partial(multiple: 1, level: 1, decay: 0.15),
            ToneSynth.Partial(multiple: 2, level: 0.20, decay: 0.06),
            ToneSynth.Partial(multiple: 4, level: 0.06, decay: 0.035),
        ],
        duration: 0.65,
        volume: 0.33
    )

    static func chime(for cue: SoundCueKind) -> Chime {
        switch cue {
        case .completed: .finish
        case .error: .error
        case .approval: .approval
        case .usageLimit: .usageLimit
        case .accountSwitched: .accountSwitched
        case .hydraUpdate: .hydraUpdate
        case .settle: .settle
        }
    }
}

/// Coalesces rapid repeated cues within a short cooldown, silences speaker playback in
/// capture/test hosts, and exposes preview playback for Settings.
@MainActor
enum SoundCuePlayer {
    static let defaultCooldown: Duration = .milliseconds(700)
    static var clockNow: () -> ContinuousClock.Instant = { .now }
    static var onPlay: ((SoundCueKind) -> Void)?
    static var isAudioMuted: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil
    }()

    private static var lastPlayed: [SoundCueKind: ContinuousClock.Instant] = [:]

    static func resetCooldownsForTesting() {
        lastPlayed.removeAll()
    }

    @discardableResult
    static func play(_ cue: SoundCueKind, bypassCooldown: Bool = false) -> Bool {
        guard !CaptureRun.isEnabled else { return false }
        let now = clockNow()
        if !bypassCooldown, let previous = lastPlayed[cue], (now - previous) < defaultCooldown {
            return false
        }
        lastPlayed[cue] = now
        onPlay?(cue)
        if !isAudioMuted {
            var recipe = Chime.chime(for: cue)
            if bypassCooldown { recipe.restartsOnReplay = true }
            recipe.play()
        }
        return true
    }
}
