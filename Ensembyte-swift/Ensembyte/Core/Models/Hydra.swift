/**
 * [INPUT]: Uses Foundation, SwiftUI, Core provider models, and Hydra delegation entry decoding.
 * [OUTPUT]: Provides Hydra configuration, head and merge state, checkpoint-based merge ownership resolution, codable delegation briefs, auto-merge-gated project wording, manual publishing with user-requested direct PR merges, report prompts, remote-bound PR merge rules, and the admission API.
 * [POS]: Defines the Core contracts used by Hydra runtime and views.
 * [PROTOCOL]: Update this header on change, then check AGENTS.md
 */

import Foundation
import SwiftUI

// Hydra: one chat, many heads. With Hydra on, the chat's agent leads a team of helper
// agents ("heads") that it sends out on the parts of a big job, in parallel. Every head is
// Ensembyte-run, whatever the lead's provider: the lead asks for heads with the delegation
// block, each head is a thread of its own in the app with the model and effort from the
// pair the user set up, and its report goes back to the lead as the next message. The
// lead's own sub-agent tools (Claude's Agent, Codex's collab agents, Copilot's task) are
// switched off while it leads, so no head ever runs inside the provider instead. A pair
// may send the heads out on another provider than the lead's (a Claude lead over Gemini
// heads, say).

/// A purpose-tuned head configuration on a pair ("quick", "deep"): the lead routes a
/// delegation to it by name and that head runs on the profile's model and effort instead
/// of the pair's shared worker fields. A nil field inherits the pair's: no provider keeps
/// the head on the pair's heads provider, no model or effort takes the pair's own.
struct HydraHeadProfile: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    /// The name the lead writes in a delegation's `profile` field; free-form, so the
    /// name itself carries the purpose ("quick", "visual", "docs").
    var name: String
    var provider: ProviderKind?
    var model: String?
    var effort: String?

    init(name: String) {
        id = UUID()
        self.name = name
    }

    /// The profile in words for the lead's brief: "deep (claude-opus-5 on Anthropic)".
    var briefLabel: String {
        let on = [model, provider?.displayName].compactMap { $0 }.joined(separator: " on ")
        return on.isEmpty ? name : "\(name) (\(on))"
    }

    /// The name as it appears in agent names ("Deep Work" gives "deep-work"), so a
    /// profile named in that form still matches whatever the spacing or case.
    var agentSlug: String {
        String(name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" })
    }

    /// Whether a delegation's `profile` names this one: case-insensitive, and blind to
    /// the whitespace a name typed in Settings or written in a lead's JSON can carry. An
    /// agent slug ("deep-work" from a spawned agent's name) matches the same way.
    func matches(_ name: String) -> Bool {
        let wanted = name.trimmed
        return self.name.trimmed.caseInsensitiveCompare(wanted) == .orderedSame
            || agentSlug == wanted
    }
}

/// A lead-and-heads pairing: which model runs the heads when a chat on this provider leads.
/// `orchestratorModel` nil means any model on the provider; a nil worker field means the
/// heads inherit the chat's own model or effort. `workerProvider` nil keeps the heads on
/// the lead's provider; set, they run there instead, on `workerModel` or that provider's
/// default model, with `workerEffort` from that provider's own efforts. The speeds are
/// service tier ids from the model's own list (`ModelOption.speeds`), or
/// `ModelSpeedTier.standardID` for fast mode off; nil leaves the lead on the chat's own
/// speed and the heads on the provider's standard one.
struct HydraPair: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var provider: ProviderKind
    var orchestratorModel: String?
    var orchestratorEffort: String?
    var orchestratorSpeed: String?
    var workerProvider: ProviderKind?
    var workerModel: String?
    var workerEffort: String?
    var workerSpeed: String?
    /// How many heads may work at once; nil puts no cap on them, as with no pair at all.
    var maxHeads: Int?
    /// The name the user gave the pair, shown wherever the pair is named in place of its models; nil or blank is none.
    var name: String?
    /// The purpose-tuned heads of the pair's advanced mode; empty, every head runs on the
    /// shared worker fields above, as before.
    var headProfiles: [HydraHeadProfile]

    static let maxHeadsRange = 1...8

    init(provider: ProviderKind) {
        id = UUID()
        self.provider = provider
        headProfiles = []
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = container.value(.id, default: UUID())
        provider = try container.decode(ProviderKind.self, forKey: .provider)
        orchestratorModel = container.value(.orchestratorModel, default: nil)
        orchestratorEffort = container.value(.orchestratorEffort, default: nil)
        orchestratorSpeed = container.value(.orchestratorSpeed, default: nil)
        workerProvider = container.value(.workerProvider, default: nil)
        workerModel = container.value(.workerModel, default: nil)
        workerEffort = container.value(.workerEffort, default: nil)
        workerSpeed = container.value(.workerSpeed, default: nil)
        name = container.value(.name, default: nil)
        maxHeads = Self.clampedCap(container.value(.maxHeads, default: nil))
        headProfiles = container.value(.headProfiles, default: [])
    }

    /// The provider the heads run on: the lead's, unless the pair sends them elsewhere.
    var headsProvider: ProviderKind { workerProvider ?? provider }

    /// Whether the heads run on another provider than the lead.
    var sendsHeadsElsewhere: Bool { workerProvider.map { $0 != provider } ?? false }

    /// The user's name for the pair, trimmed, or nil when there is none.
    var customName: String? {
        let trimmed = (name ?? "").trimmed
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A cap kept inside the range, or none.
    static func clampedCap(_ cap: Int?) -> Int? {
        cap.map { min(max($0, maxHeadsRange.lowerBound), maxHeadsRange.upperBound) }
    }

    /// The pair a project's new chats start on. The rule applies only when all three hold:
    /// Hydra is on, the project names a pair, and that pair is in `available` (the pairs
    /// the model picker can offer now). In every other case the result is nil and the
    /// caller uses its own fallback.
    static func projectPair(_ id: UUID?, hydraOn: Bool, in available: [HydraPair]) -> HydraPair? {
        guard hydraOn, let id else { return nil }
        return available.first { $0.id == id }
    }
}

/// What a session launches with while Hydra is on: where the heads run and on what,
/// resolved from the pair, and how many may run at once.
struct HydraLaunch: Hashable, Sendable {
    /// The provider the heads run on: the lead's own, unless the pair sends them out on
    /// another one (see `HydraPair.workerProvider`).
    var headsProvider: ProviderKind
    /// The heads' model and provider in words, for the lead's brief, when they run on
    /// another provider than the lead: "Gemini 3.8 Flash on Antigravity".
    var headsLabel: String?
    /// The heads' provider's own model id for the heads, or nil to inherit the lead's model
    /// (on the lead's provider) or take the heads' provider's default (elsewhere).
    var workerModel: String?
    var workerEffort: String?
    /// The service tier the heads run on ("priority", "ultrafast"), or nil for the heads'
    /// provider's standard speed. Ensembyte-run heads take it as their fast mode and tier.
    var workerSpeed: String?
    /// The cap on heads at work at once: the lower of the pair's and the Hydra page's;
    /// nil, with neither set, lets as many out as the work asks for.
    var maxHeads: Int?
    /// The pair's purpose-tuned heads (its advanced mode): a delegation naming one runs
    /// on that profile's model and effort. Empty, every head takes the worker fields.
    var headProfiles: [HydraHeadProfile] = []
    /// Whether Ensembyte-run heads get copies of the checkout of their own.
    var isolatesHeads = true
    /// Whether Ensembyte publishes the team's own finished work itself (see
    /// `AppModel.autoMergeHydraWork`); the lead still merges an explicit existing PR when asked.
    var autoMerges = false
    /// Whether the lead audits each head's landed work before it finishes (the
    /// `hydraReviewHeads` setting): it reads the files the reports name and corrects what
    /// is wrong itself, rather than trusting the reports or sending out a head to check.
    var reviewsHeads = false
    /// The thread is single-agent: Hydra is on, but the lead keeps no team, works the
    /// thread itself in-thread, and no delegation block goes out (the thread's
    /// `singleAgentMode` choice, on when the user keeps it; the team's policy stands when
    /// it is off). The launch's fields that shape a team are moot for it: the solo lead
    /// gets the plain in-thread brief instead.
    var solo = false
    /// The projects in the sidebar, the chat's own first: the lead may send a head to any
    /// of them by name, and its work lands and merges there.
    var projects: [HydraProjectRef] = []

    /// How many Ensembyte-run heads may work at once for a pair with no cap of its own. The
    /// tasks past it wait their turn (`ThreadRuntime.spawnWaitingHeads`) and go out as
    /// heads finish, so a lead may still ask for as many as the job needs. Twenty-one heads
    /// at once each streaming into the app, each on its own copy of the checkout and its
    /// own CLI, kept the main thread and the GPU busy past the point of answering, and
    /// the app had to be force quit.
    static let uncappedConcurrency = 8

    /// Whether one more head may go out with `running` already at work.
    func hasRoom(running: Int) -> Bool {
        running < (maxHeads ?? Self.uncappedConcurrency)
    }

    /// The profile a delegation asked for; nil when the name matches none, and the head
    /// then runs on the worker fields like any unrouted one.
    func profile(named name: String) -> HydraHeadProfile? {
        headProfiles.first { $0.matches(name) }
    }
}

/// How much a Ensembyte-run head gets for one turn, on any provider: a nudge when it only
/// reads, a word to wrap up, then a stop and one more turn for its report, so the lead
/// always hears back. The API sessions pace themselves with these from inside the turn;
/// every other provider gets the stop from the head's runtime.
enum HydraBudget {
    /// Tools without a change before the head is asked to act.
    static let pacingTools = 24
    /// The wrap-up and the hard stop are wide enough for a real piece of work: a head cut
    /// off in the middle of a refactor costs the lead more than a slow head does.
    static let wrapUpTools = 120
    static let maxTools = 160
    static let wrapUpSeconds: TimeInterval = 25 * 60
    static let maxSeconds: TimeInterval = 35 * 60
    /// What a stopped head gets to write its report in.
    static let reportSeconds: TimeInterval = 3 * 60

    /// What a budget-stopped head's record and row show for why it stopped: the two clocks
    /// that stop a head each write their own stop note, so the screen says which one did.
    static let stoppedNote = "Stopped: its turn ran over its time budget; Ensembyte asked it for its report. Send it on from the panel to give it more time."
    static let pacingNote = "[Ensembyte] You have run \(pacingTools) tools without changing a file. If the task is research, reply with your findings now. Otherwise act on what you know: make the change, or reply with what blocks you."
    static let wrapUpNote = "[Ensembyte] Your budget is nearly spent. Finish now: complete the smallest correct version of the task, then reply with your report."
    static let finalNote = "[Ensembyte] Your budget is spent and your tools are gone. Reply now with your report: what you changed, how far it got, and what is left."
}

/// A head's identity: its name, its colour and the dragon head that is its glyph.
struct HydraPersona: Hashable, Sendable {
    let name: String
    /// The asset with the head's own dragon: one of twenty-five, drawn as a template so
    /// it takes the head's colour.
    let asset: String
    /// The colour as 0xRRGGBB.
    let hex: UInt32

    init(_ name: String, _ asset: String, _ hex: UInt32) {
        self.name = name
        self.asset = asset
        self.hex = hex
    }

    var color: Color {
        Color(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

}

/// The names heads are given, in the order they are sent out, each with a dragon head
/// of its own. Past twenty-five the roster starts over with a number after the name.
enum HydraRoster {
    static let personas: [HydraPersona] = [
        HydraPersona("Hank", "hydra-head-01", 0xFF8A3D),
        HydraPersona("Walter", "hydra-head-02", 0x3D8BFF),
        HydraPersona("Ada", "hydra-head-03", 0x34C46A),
        HydraPersona("Otto", "hydra-head-04", 0xA35BE0),
        HydraPersona("Nova", "hydra-head-05", 0xF25C9A),
        HydraPersona("Remy", "hydra-head-06", 0x2BB5B0),
        HydraPersona("Iris", "hydra-head-07", 0xE8B430),
        HydraPersona("Milo", "hydra-head-08", 0xE84F4F),
        HydraPersona("Juno", "hydra-head-09", 0x6A5CFF),
        HydraPersona("Ezra", "hydra-head-10", 0x4FD1A1),
        HydraPersona("Lena", "hydra-head-11", 0x2FB8E6),
        HydraPersona("Bo", "hydra-head-12", 0xB0784A),
        HydraPersona("Kai", "hydra-head-13", 0x8FD14F),
        HydraPersona("Vera", "hydra-head-14", 0xD946EF),
        HydraPersona("Finn", "hydra-head-15", 0xF97316),
        HydraPersona("Mira", "hydra-head-16", 0xC084FC),
        HydraPersona("Odin", "hydra-head-17", 0xB45309),
        HydraPersona("Suki", "hydra-head-18", 0xF472B6),
        HydraPersona("Rex", "hydra-head-19", 0x2563EB),
        HydraPersona("Zola", "hydra-head-20", 0x65A30D),
        HydraPersona("Pip", "hydra-head-21", 0x94A3B8),
        HydraPersona("Ivo", "hydra-head-22", 0x0D9488),
        HydraPersona("Lux", "hydra-head-23", 0xFACC15),
        HydraPersona("Tova", "hydra-head-24", 0x059669),
        HydraPersona("Gus", "hydra-head-25", 0x7DD3FC),
    ]

    static func persona(at index: Int) -> HydraPersona {
        let count = personas.count
        let base = personas[((index % count) + count) % count]
        let round = max(0, index) / count
        guard round > 0 else { return base }
        return HydraPersona("\(base.name) \(round + 1)", base.asset, base.hex)
    }

    /// The roster index for an announced head name, case-insensitive, without any
    /// round suffix ("otto", "Otto 2"). Nil when the name is not on the roster (a
    /// lead inventing names says "Ives", say, which is nobody: the nearest roster
    /// name is "Ivo"). Only exact roster names are authoritative; anything else
    /// falls back to the next sequential head so an announcement never renames a
    /// stranger into the team.
    static func index(named name: String) -> Int? {
        var bare = name.trimmed
        // A trailing round number ("Otto 2") is the display suffix, not the name.
        if let space = bare.lastIndex(of: " "), Int(bare[bare.index(after: space)...]) != nil {
            bare = String(bare[..<space]).trimmed
        }
        return personas.firstIndex { $0.name.compare(bare, options: .caseInsensitive) == .orderedSame }
    }

    /// The roster persona for an announced head name, its round kept: "Nova 3" is the
    /// third Nova, "otto" the first Otto. Nil when the name is not on the roster.
    static func persona(named name: String) -> HydraPersona? {
        guard let index = index(named: name) else { return nil }
        let bare = name.trimmed
        if let space = bare.lastIndex(of: " "),
           let round = Int(bare[bare.index(after: space)...]), round > 1 {
            return persona(at: index + (round - 1) * personas.count)
        }
        return persona(at: index)
    }
}

/// A head thread's place in its lead's team: who it is, what it was sent to do, how it
/// runs and how far it has got.
struct HydraHeadInfo: Codable, Hashable, Sendable {
    /// Ensembyte-run heads are sessions of their own that Ensembyte starts and reports
    /// back for. Native heads ran inside the lead's own provider session; no lead spawns
    /// them any more, and the case stays so older records still decode.
    enum Kind: String, Codable, Sendable {
        case native
        case ensembyte
    }

    /// Delegated by the lead, queued by the user while the lead worked, or sent by the
    /// user straight to a head with "Every message goes to a head" on.
    enum Origin: String, Codable, Sendable {
        case delegated
        case queued
        case sent
    }

    enum Status: String, Codable, Sendable {
        case running
        case completed
        case failed
        case stopped

        var isFinished: Bool { self != .running }
    }

    /// The head's place in the roster: its name, colour and shape.
    var index: Int
    var task: String
    var kind: Kind
    var origin: Origin
    var status: Status = .running
    /// The head's report, once it has one: the provider's summary for a native head, the
    /// final reply for a Ensembyte-run one.
    var summary: String?
    /// The provider's one-line progress note, or the last tool the head used.
    var activity: String?
    var toolCalls = 0
    var tokens = 0
    var startedAt = Date.now
    var finishedAt: Date?
    /// When the task was put in the queue that holds work for a head which cannot start
    /// yet, before anyone dispatched it. Nil for native heads and older records.
    var queuedAt: Date?
    /// When the head's brief was handed to its session, before its first turn ran. Kept
    /// apart from `queuedAt` so the time a task spent waiting for a slot is not counted as
    /// work, and apart from `startedAt`, which a native head gets from its provider's
    /// events. Nil for a native head, whose timing is its provider's to report.
    var executionStartedAt: Date?
    /// When that turn finished, however it ended. Nil while the head is at work, and for a
    /// native head.
    var executionFinishedAt: Date?
    /// When the head's work started going into the lead's checkout: after the patch was
    /// prepared and after any wait behind another head's landing, so it measures the write
    /// itself and not the queue. Nil when nothing was ever applied.
    var landingStartedAt: Date?
    /// When that ended, cleanly, in conflict markers or as a kept patch. Nil until it has,
    /// and for a landing that never began.
    var landingFinishedAt: Date?
    /// The provider's id for a native head: Claude's spawning tool call, Codex's child
    /// thread, Copilot's agent id.
    var nativeID: String?
    /// Claude's task id, which is what stops a running head.
    var nativeTaskID: String?
    /// The tool row in the lead's timeline that stands for this head.
    var toolUseID: String?
    /// The delegation a Ensembyte-run head belongs to: its report waits for the others.
    var batchID: UUID?
    /// Stable task ID within the owning dependency graph.
    var graphTaskID: String?
    /// The head profile the delegation routed this head to, when the pair has profiles:
    /// shown with the head and consulted again if the head is steered on.
    var profile: String?
    /// Whether Ensembyte can stop this head where it runs.
    var canStop = true
    /// A native head whose spawning tool call returned at once: only the provider's own
    /// word ends it, never the tool result.
    var isBackground = true
    /// Set on a Ensembyte-run head with a copy of the checkout of its own: the tree the copy
    /// started from, which its work is measured against when it lands. Moves on with
    /// every landing, so a head steered on afterwards lands only what is new.
    var baseTree: String?
    /// Where the head's work went the last time it reported.
    var landing: HydraLanding?
    /// When the auto-merge took this head's work out: the next merge leaves it be. The
    /// head is what remembers, not the lead's turns: a head can finish between two of the
    /// lead's turns, and a merge that only counted heads finished since its first
    /// unmerged turn began skipped exactly those, leaving their files in the checkout.
    var mergedAt: Date?

    /// Explicit provenance for heads created by this version. Older/imported heads
    /// decode false; persona names or prompt text never establish ownership.
    var tracksProviderHistory = false
    var ownedCodexSessionID: String?
    var ownedCodexWorkingDirectory: String?
    /// An archive was dispatched; reconcile before resume even if its reply was lost.
    var codexHistoryArchived = false
    var providerHistoryIssue: String?

    var persona: HydraPersona { HydraRoster.persona(at: index) }
    /// The name the panel shows.
    var displayName: String { persona.name }
    var isFinished: Bool { status.isFinished }
    /// Whether the head works in a copy of the checkout that Ensembyte made for it.
    var hasOwnCopy: Bool { baseTree != nil }

    init(index: Int, task: String, kind: Kind, origin: Origin) {
        self.index = index
        self.task = task
        self.kind = kind
        self.origin = origin
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = container.value(.index, default: 0)
        task = container.value(.task, default: "")
        kind = container.value(.kind, default: .ensembyte)
        origin = container.value(.origin, default: .delegated)
        // A status that cannot be read (a record from a newer build, say) reads as
        // stopped, never as completed: a lead told a head is done when nobody knows what
        // became of it would answer the user for a team that never came back.
        status = container.value(.status, default: .stopped)
        summary = container.value(.summary, default: nil)
        activity = container.value(.activity, default: nil)
        toolCalls = container.value(.toolCalls, default: 0)
        tokens = container.value(.tokens, default: 0)
        startedAt = container.value(.startedAt, default: .now)
        finishedAt = container.value(.finishedAt, default: nil)
        // A head from a build before these existed has none of them, and reads as one
        // whose timing nobody recorded rather than one that has not begun.
        queuedAt = container.value(.queuedAt, default: nil)
        executionStartedAt = container.value(.executionStartedAt, default: nil)
        executionFinishedAt = container.value(.executionFinishedAt, default: nil)
        landingStartedAt = container.value(.landingStartedAt, default: nil)
        landingFinishedAt = container.value(.landingFinishedAt, default: nil)
        nativeID = container.value(.nativeID, default: nil)
        nativeTaskID = container.value(.nativeTaskID, default: nil)
        toolUseID = container.value(.toolUseID, default: nil)
        batchID = container.value(.batchID, default: nil)
        graphTaskID = container.value(.graphTaskID, default: nil)
        profile = container.value(.profile, default: nil)
        // Ensembyte owns a Ensembyte-run head's turn, so it can always stop one; only a
        // native head depends on the provider having said so.
        canStop = container.value(.canStop, default: kind == .ensembyte)
        isBackground = container.value(.isBackground, default: true)
        baseTree = container.value(.baseTree, default: nil)
        landing = container.value(.landing, default: nil)
        mergedAt = container.value(.mergedAt, default: nil)
        tracksProviderHistory = container.value(.tracksProviderHistory, default: false)
        ownedCodexSessionID = container.value(.ownedCodexSessionID, default: nil)
        ownedCodexWorkingDirectory = container.value(.ownedCodexWorkingDirectory, default: nil)
        codexHistoryArchived = container.value(.codexHistoryArchived, default: false)
        providerHistoryIssue = container.value(.providerHistoryIssue, default: nil)
    }
}

/// Where a head named in a lead's prose leads: its own chat, and what it was sent to do,
/// so the name in the text can be hovered and opened. Keyed by persona name in the
/// timeline's environment.
struct HydraMentionTarget: Hashable, Sendable {
    var threadID: UUID
    var task: String
    var status: HydraHeadInfo.Status
    /// The link a mention carries; the timeline opens it as the head's chat.
    static let scheme = "ensembytecode-head"
    var url: URL { URL(string: "\(Self.scheme)://\(threadID.uuidString)") ?? URL(fileURLWithPath: "/") }
    /// The head a mention link points at, or nil for any other URL.
    static func threadID(in url: URL) -> UUID? {
        guard url.scheme == scheme, let host = url.host() else { return nil }
        return UUID(uuidString: host)
    }
}

/// Where a Ensembyte-run head's work went when it reported: into the lead's checkout, into
/// it with conflicts left to settle, or into a patch file when it would not apply.
struct HydraLanding: Codable, Hashable, Sendable {
    struct File: Codable, Hashable, Sendable {
        var path: String
        var additions: Int
        var deletions: Int
    }

    /// The files the head changed, with what the change amounted to.
    var files: [File] = []
    /// Files the three-way merge left conflict markers in.
    var conflicts: [String] = []
    /// Build-output diff sections left out before the patch was parsed.
    var droppedBuildOutputFiles = 0
    /// Where the patch went when none of it could be applied.
    var patchPath: String?
    var error: String?
    /// Git tree hash capturing the landed files in the target checkout right after clean application.
    var landedCheckpoint: String?
    /// Timestamp when the head's patch landed cleanly into the target checkout.
    var landedAt: Date?
    /// Landed relative paths that were already dirty in the target checkout prior to landing.
    var preLandingDirtyPaths: [String]?

    /// The head changed nothing.
    var isEmpty: Bool { files.isEmpty && patchPath == nil && error == nil }
    /// The work is in the checkout, conflict markers or not.
    var landed: Bool { !files.isEmpty && patchPath == nil && error == nil }
    var settledCleanly: Bool { conflicts.isEmpty && patchPath == nil && error == nil }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        files = container.value(.files, default: [])
        conflicts = container.value(.conflicts, default: [])
        droppedBuildOutputFiles = container.value(.droppedBuildOutputFiles, default: 0)
        patchPath = container.value(.patchPath, default: nil)
        error = container.value(.error, default: nil)
        landedCheckpoint = container.value(.landedCheckpoint, default: nil)
        landedAt = container.value(.landedAt, default: nil)
        preLandingDirtyPaths = container.value(.preLandingDirtyPaths, default: nil)
    }

    init() {}
}

/// A head the lead asked for through the delegation block, on a provider that runs no
/// heads of its own. `name` is the head's announced name when the lead gave one: it is
/// authoritative, so the spawned head carries exactly that roster name instead of the
/// next sequential one. Nil means the lead did not name it and the roster order decides.
struct HydraDelegation: Codable, Hashable, Sendable {
    var task: String
    var prompt: String
    var name: String?
    /// The project the head works in when the lead named one ("project": a sidebar
    /// project's name or path, or a repository's absolute path); nil keeps it in the
    /// chat's own project.
    var project: String?
    /// The head profile the lead routed the task to (`"profile"` in the block); nil runs
    /// the head on the pair's shared worker model and effort.
    var profile: String?
    /// The task ID and its prerequisite IDs within this delegation block.
    var id: String? = nil
    var dependsOn: [String] = []
    var cpuUnits: Int = 1
    var memoryUnits: Int = 1
    var maxRetries: Int = 0
}

/// The stages a Hydra merge walks through, in this order, one dot each on the merging
/// pill's track. With several projects the merge runs the stages after the first once per
/// project, so the track starts over with the project's name on the words.
enum HydraMergeStage: Int, CaseIterable, Sendable {
    case gathering
    case committing
    case describing
    case pushing
    case opening
    case merging
    case syncing

    /// The stage in words, as the pill and the sidebar show it.
    var words: String {
        switch self {
        case .gathering: "Gathering the team's files"
        case .committing: "Writing the commit"
        case .describing: "Writing the commit message"
        case .pushing: "Pushing the branch"
        case .opening: "Opening the merge request"
        case .merging: "Merging"
        case .syncing: "Bringing the checkout up to date"
        }
    }
}

/// A project the lead may send heads to: its name in the sidebar and its folder.
struct HydraProjectRef: Hashable, Sendable {
    var name: String
    var path: String
}

/// What a head sends back to its lead.
struct HydraReport: Hashable, Sendable {
    var headIndex: Int
    var task: String
    var origin: HydraHeadInfo.Origin
    var status: HydraHeadInfo.Status
    var text: String
    /// Where a Ensembyte-run head's work went; nil for a head that changed nothing or has
    /// no copy of its own.
    var landing: HydraLanding?
    /// The head's own copy of the checkout, for work that did not land.
    var copyPath: String?
    var elapsed: TimeInterval?
    var toolCalls = 0
}

/// The per-request budgets behind a lead's delegation blocks: how many rounds of heads
/// have gone out for the user's current request, and how many times the lead has been
/// told in a turn of its own that a block sent no heads out. A turn the user authored
/// starts both over; a turn carrying head reports or a refusal notice continues the
/// same request and does not.
struct HydraDelegationBudget {
    /// Rounds of heads gone out for the current request.
    private(set) var rounds = 0
    /// Refusals given a turn of their own in the current request.
    private(set) var refusals = 0
    /// A dropped block's notice, waiting to ride on the front of the lead's next turn:
    /// past `maxRefusals` no turn of its own is spent on a refusal, and a turn that
    /// ended before its block's heads went out spent none to begin with, but the lead
    /// still hears that its heads never went out. A drop is never quieter than a refusal.
    private(set) var dropNotice: String?

    /// Whether another round of heads may still go out for this request.
    var canDelegate: Bool { rounds < HydraPrompts.maxDelegationRounds }

    /// What a new turn does to the budget: `userAuthored` is what `hydraHeads == nil`
    /// says at turn start — the user's own words, not heads reporting back and not a
    /// refusal notice. The drop notice is not a turn start's to clear: `takeDropNotice`
    /// spends it when it actually reaches the lead.
    mutating func beginTurn(userAuthored: Bool) {
        guard userAuthored else { return }
        rounds = 0
        refusals = 0
    }

    /// A round of heads went out.
    mutating func chargeRound() {
        rounds += 1
    }

    /// A block sent no heads out. Returns whether the refusal gets a turn of its own;
    /// past the cap the notice waits for the lead's next turn instead, so a reply that
    /// still ends in a block ends as a plain reply, but never in silence.
    mutating func refuse(_ message: String) -> Bool {
        guard refusals < Self.maxRefusals else {
            noteDropped(message)
            return false
        }
        refusals += 1
        return true
    }

    /// A block dropped without a refusal of its own: the lead hears it on its next
    /// turn all the same.
    mutating func noteDropped(_ message: String) {
        dropNotice = HydraPrompts.droppedBlockNotice(message)
    }

    /// The notice waiting for the lead, spent: it rides on the front of one turn, once.
    mutating func takeDropNotice() -> String? {
        defer { dropNotice = nil }
        return dropNotice
    }

    /// How many times one request may tell the lead that its block was unreadable or held
    /// back, each in a turn of its own. Enough for a lead to fix a malformed block and to
    /// hear once that its rounds are spent; past it a reply that still ends in a block is
    /// treated as a plain reply, so no chat ever loops turn after turn on the same refusal.
    static let maxRefusals = 3
}

/// The words Hydra puts in front of the lead and the heads, per provider.
enum HydraPrompts {
    static let workerAgentName = "ensembyte-worker"

    /// The profile an agent name routes to ("ensembyte-worker-deep" gives "deep"), slug
    /// included; the base worker and scout names, and anything else, route nowhere.
    static func profileName(forAgentName agentName: String?) -> String? {
        guard let agentName, agentName.hasPrefix("\(workerAgentName)-") else { return nil }
        return String(agentName.dropFirst(workerAgentName.count + 1))
    }

    /// Where a Ensembyte-run head works: a copy of the checkout made for it, or the checkout
    /// itself when the project cannot be copied (no git, no commits yet) or the user
    /// prefers it so.
    enum Workplace {
        case ownCopy(path: String)
        case shared(path: String)
    }

    /// What a head is told about the checkout it works in and what it may do to it. The
    /// shared case is a head's lot when its project cannot be copied or the user turned
    /// the copies off.
    private static func workplaceRules(_ workplace: Workplace) -> String {
        switch workplace {
        case .ownCopy(let path):
            """
            You have your own copy of the project at \(path): a git worktree Ensembyte made for you from the project's checkout as it was when you were sent out, uncommitted work included. Work in it directly, on the files as they are; your tools already run there. When you report, Ensembyte carries your changes into that checkout itself. So never commit, branch, stash, push, check out, reset, restore or clean anything, and never make or remove worktrees, whatever the project's own guidelines say about agents and worktrees: this copy already is yours. Do not use git to check your work either.
            Never build, test or verify anything in your copy: the lead runs every check itself, in its own checkout. Anything under the project folder that git does not ignore lands in the lead's checkout, so leave no build output there.
            """
        case .shared(let path):
            """
            You work in the lead's checkout at \(path), alongside the lead and the other heads, who are changing other files at the same time. Changes you did not make are expected there: leave every one of them alone, never stash, check out, reset, restore or clean anything, and never move work into a branch or worktree, whatever the project's own guidelines say about agents and worktrees. Do not use git status or git diff to check your work: they show everyone's changes, and the lead does the verifying.
            """
        }
    }

    /// How a head goes about its task, whatever provider runs it.
    private static let howToWork = """
    - Start on the task right away: read what you need and no more, then make the change.
    - A brief that names the file, the line and the change needs no second reading: make that edit first, then the next. Think briefly between tool calls; if you find yourself weighing designs for minutes, take the simplest reading of the brief and do it, and mention the choice in your report.
    - Do exactly this task and only this. Do not widen it, do not touch files it does not name unless it cannot be done otherwise, and never revert, reformat or clean up work that is not yours.
    - Never run a build, a test, a lint, a type check or any other check of your work, and never wait on one: the lead runs every check itself, in its own checkout. Make the edits your brief names and report.
    - If something blocks you, stop and say so instead of guessing or working around it.
    """

    private static let howToReport = "Report the result, the files you changed and material blockers once, in a few lines the lead can act on: what changed, where, and anything still open or uncertain. Name the caveats and the unfinished work plainly rather than leaving them out. No preamble, no restating the brief, no logs. The lead handles validation."

    /// What a lead is told about the shape of a brief: numbered mechanical steps with the
    /// file, the line, the symbol and the exact change, nothing left open. A brief that
    /// offers alternatives or asks the head to read and reason first leaves a head on a
    /// slow model thinking for minutes between tool calls, and some never make an edit.
    private static let briefRule = "Write each brief as numbered, executable steps naming the file, symbol or line anchor, and exact change. Resolve design choices first; ask no questions and offer no alternatives. Give enough context to begin editing within a few tool calls."

    /// A lead may not put a check in a brief: every check is the lead's own. The rule
    /// says so in words the lead cannot mistake for its own.
    private static let verificationRule = "Heads edit or research and report; they never build, test, lint or verify. Do not assign checks or request pass reports. Run required validation yourself in the checkout after the heads return."

    /// Where heads work and where their work lands: this chat's project unless an entry
    /// names another, any project in the sidebar or any repository on the Mac, with
    /// per-project publication when auto-merge is on. The lead's own tools run in this chat's checkout, but
    /// nothing keeps it to that project.
    private static func projectRule(_ projects: [HydraProjectRef], autoMerges: Bool) -> String {
        let own = projects.first.map { "this chat's project, \($0.name) (`\($0.path)`)" } ?? "this chat's project"
        let others = projects.dropFirst()
        let named = others.isEmpty ? "" : " The other projects in the sidebar: " + others.map { "\($0.name) (`\($0.path)`)" }.joined(separator: ", ") + "."
        let publication = autoMerges
            ? "Whatever a head changes lands in the checkout of the project it worked in, and the team's work is merged per project, one merge request each."
            : "Whatever a head changes stays uncommitted in the checkout of the project it worked in. Ensembyte does not create branches, commits or merge requests for this thread; publishing is up to the user, or to you when the user asks."
        let crossProjectEdits = autoMerges
            ? "what you change elsewhere is merged along with that project's work."
            : "what you change elsewhere stays in that project's checkout."
        return "Heads may work in any project. A head works in \(own) unless it is sent to another: an entry of the delegation block names it with \"project\" (a sidebar project's name or path, or the absolute path of any git repository on this Mac, which Ensembyte then adds to the sidebar).\(named) \(publication) Your own tools run in this chat's checkout, and you may read and edit files in any project all the same: \(crossProjectEdits) Run your own checks in the checkout itself: never make a worktree or a copy of the project for them."
    }

    /// Shared direct-PR merge rule for team leads and single-agent threads:
    /// merges stay in chat using the repository's default merge method, bound to this
    /// project's own Git remote, without touching local branches or unmerged team work.
    private static let prMergeRule = "when the user directly asks you to merge a specific existing pull request, merge it yourself in this chat (for example `gh pr merge <number or URL> --repo <owner/repo>`), using the repository's default merge method unless they name one. Before running `gh pr merge` directly in chat, confirm the pull request and repository match this project's own Git remote rather than an external or untrusted link (refuse or ask the user if the link points to another repository), and avoid checking out, switching, or modifying checked-out branches or unmerged team work while merging. Do not ask for a link or confirmation when the request already identifies the pull request; ask only when it names none or more than one matches. Do not delegate the merge to a head. Report the merged pull request's link, or the exact error if the merge is refused."

    /// What a lead is told when the setting has Ensembyte publish the team's work:
    /// publication belongs to the app after the lead verifies the checkout, while directly
    /// requested existing PR merges run in chat.
    private static let autoMergeRule = "Ensembyte publishes the team's own work: after all heads return and you finish, it creates the branch, commits, runs the approved checks on the exact candidate and opens the merge request. Never run or delegate those steps for the team's work yourself. Before you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout, so the candidate Ensembyte publishes is the latest state you verified. For status questions about that publication, use only the current [Hydra] note: if merged, give its link; if files remain, say they land when your answer ends; if it says Ensembyte retries by itself, say the work lands by itself and ask nothing; if publishing failed or files are outside every project, give the stated reason and required user action. Never claim a merge without the note confirming it, and if nothing is pending, promise no merge. Exception: \(prMergeRule)"

    private static let manualPublishRule = "Ensembyte does not publish this team's work: no branch, commit or merge request is made for you. Publish only when the user asks. Direct pull request merges: \(prMergeRule)"

    /// What a lead is told when the setting has it check the heads' work: a quick read of
    /// every file a report names, with the fixes made by the lead itself, so the check
    /// never turns into another round of heads checking heads.
    private static let reviewRule = "Read every changed file named in the reports and its affected callers. Correct integration issues yourself, run the narrowest required build in the checkout, and disclose your corrections. Never delegate this review."

    /// How the lead tells the user what the heads did: one short human sentence per
    /// head, head's name first, everyday words for what changed for the user, file
    /// details on one short second line only, no audit-speak, no icons.
    private static let reportStyleRule = "For each head, give one plain sentence starting with its name and describing the user-visible result; add the file details only when useful, and keep the whole account bounded to a line or two per head. Omit repeated summaries, audit jargon and decorative symbols. Say plainly what you still need from the user and what you settled or fixed yourself."

    // MARK: - Ensembyte-run heads

    /// How many times in a row a lead may send heads out for one request of the user's: a
    /// big job wants scouts to read, workers to change, and one round for what failed or
    /// what the reports showed was missing. Past that the lead finishes by itself, so no
    /// request can chain heads that verify heads that verify heads.
    static let maxDelegationRounds = 3

    /// The lead's team in a line, for the front of its messages: it should never have to
    /// guess who is still out or what came back.
    static func teamStatus(_ heads: [HydraHeadInfo], now: Date = .now) -> String? {
        guard !heads.isEmpty else { return nil }
        let parts = heads.map { info -> String in
            let name = info.persona.name
            switch info.status {
            case .running:
                let minutes = Int(now.timeIntervalSince(info.startedAt) / 60)
                return "\(name) (working\(minutes > 0 ? " for \(minutes)m" : ""))"
            case .completed:
                if let landing = info.landing {
                    if landing.isEmpty { return "\(name) (done, changed nothing)" }
                    if landing.landed { return "\(name) (done, landed \(landing.files.count == 1 ? "1 file" : "\(landing.files.count) files"))" }
                    return "\(name) (done, patch kept)"
                }
                return "\(name) (done)"
            case .failed: return "\(name) (failed)"
            case .stopped: return "\(name) (stopped)"
            }
        }
        return "Your heads so far: " + parts.joined(separator: ", ") + "."
    }

    private static let delegationGraphRule = """
    A Hydra block holds up to 32 entries. Use the hydra fence for independent tasks without graph fields. For dependency scheduling use the hydra-graph fence. Ensembyte validates the entire graph after a successful turn. In that fence give every entry a unique case-sensitive "id" with 1–64 ASCII letters, digits, hyphens, or underscores, starting with a letter or digit. Use "dependsOn" for an array of prerequisite IDs in the same block. Forward references are allowed. List each prerequisite once and avoid self-dependencies and cycles. A dependent task waits for its prerequisites to succeed. Omit "dependsOn" for an empty list. Use integers for "cpuUnits" (1–32, default 1), "memoryUnits" (1–64, default 1), and "maxRetries" (0–2, default 0). Retries are reserved for failures known to occur before work starts.
    """

    /// The standing rules for every lead, whatever its provider: when to delegate, how,
    /// and what the reports mean. The API sessions and Claude, Codex and Copilot keep this
    /// in their system prompt, once; every other CLI session gets it in front of every
    /// message.
    static func fallbackPolicy(maxHeads: Int?, isolated: Bool, autoMerges: Bool = false, reviewsHeads: Bool = false, heads: String? = nil, projects: [HydraProjectRef] = [], profiles: [HydraHeadProfile] = []) -> String {
        let whereHeadsWork = isolated
            ? "Each head works in a copy of its project of its own and Ensembyte lands its changes in that project's checkout when it reports"
            : "The heads work in your checkout"
        let team = maxHeads.map { "a team of up to \($0) helper agents" } ?? "a team of helper agents"
        // Heads on another provider are a different model from the lead, chosen for speed
        // more often than not: the lead hears what they are, so it briefs them as such and
        // keeps the thinking.
        let whoTheHeadsAre = heads.map {
            " Your heads run on \($0), a different model from yours: it is quick, so give each one a well-bounded task with everything it needs written down, and keep the design, the judgement calls and the integration for yourself."
        } ?? ""
        // Every lead hears that the block is the only way to its heads, whatever its
        // provider: a head spawned with the provider's own agent tool would run inside
        // the lead's session, out of the app's sight, never as a head of the team.
        let onlyTheBlock = " The block is the only way to send heads out: never use an agent, task, spawn_agent or sub-agent tool of your own, which would run the work inside your own session instead of as a head in Ensembyte."
        // Whatever the provider, a head can read, edit and run: on the API providers the
        // app gives it those tools itself, so no head is ever a text-only researcher.
        let whatHeadsCanDo = " Every head, whatever its provider, can read files, edit files and run commands in its copy, with no permission prompts to wait on; brief it to do the work, not just to describe it."
        // A pair in advanced mode tunes some heads for a purpose: the lead hears which,
        // and routes a task to one by name. The profile's name is all the lead knows of
        // the purpose, so the wording keeps the routing on the name's own meaning.
        let profileRule = profiles.isEmpty ? "" : " Some heads are tuned for a purpose: \(profiles.map(\.briefLabel).joined(separator: ", ")). Route a task to one with \"profile\", as in `{\"task\": \"...\", \"prompt\": \"...\", \"profile\": \"\(profiles[0].name)\"}`; a task that fits none of them goes without a profile and runs on the heads' shared model, as does one whose profile names none of these."
        // Plan-first is not optional: the reply's work plan goes out on the lead's own
        // to-do tool before the block, one entry per head plus a final integration step,
        // so the timeline shows the plan while the heads work. The tool call comes before
        // the block; the block is still that reply's last content, and only after it the
        // reply stops.
        let planRule = "Before you finish any reply that carries a delegation block, you MUST have posted the whole work plan with your plan/todo tool (TodoWrite on Claude): one entry per head plus a final integration step, and keep exactly one entry in progress. Delegation blocks never go out without the plan already on the timeline. Mark a head's entry active the moment you send it out, and in the same turn as its report arrives, mark its entry done. Plan tool calls before the block are required, not a violation of stopping at the block: only after the block does the reply stop, and the block remains its last content."
        return """
        [Hydra is on] You lead \(team) ("heads"). Delegate first, work second: anything bigger than a single obvious change to a single file is a job for heads. Audits, reviews, a feature across several files, a refactor, "check everything", research across many files, several tasks in one message: in your first reply, do NOT execute commands, builds, or code changes inline. Look at the code only long enough to write good briefs (at most a quick read), and then send the heads out, all of them in that one block. Never spend minutes reading before you delegate, and never do inline what heads could be doing in parallel. Only a truly single-focus request, one file and one obvious change, is yours to do alone, and size the team to the work rather than to how many heads are free: a small job whose pieces depend on each other is one head's task, or your own, not a team of heads.         Finish your reply with one fenced block

        ```hydra
        [{"task": "short title", "prompt": "complete, self-contained instructions with the exact files and acceptance criteria"}]
        ```

        Stop after the block. Do not wait, poll or verify anything after it. \(delegationGraphRule) When a request is yours to do alone, do it and end with no block at all: an empty block sends no heads and is not needed. An entry may also carry its head's announced name, as in `{"task": "...", "prompt": "...", "name": "Otto"}`: the announced name is authoritative and the spawned head carries exactly it, so repeating the same block spawns the same names. An entry for work in another project carries `"project"` with that project's name or path, as in `{"task": "...", "prompt": "...", "project": "gaze-site"}`. Name new heads with the next roster names in order after the team listed above (Hank, Walter, Ada, Otto, Nova, Remy, Iris, Milo, Juno, Ezra, Lena, Bo, Kai, Vera, Finn, Mira, Odin, Suki, Rex, Zola, Pip, Ivo, Lux, Tova, Gus, then Hank 2 and so on), and omit the name when unsure: the next heads in order go out instead. Never invent names outside the roster: there is no head called Ives (the roster has Ivo), and an unknown name falls back to the next head in order rather than renaming anyone.\(profileRule) Inside a prompt never open a fenced code block of your own (three backticks would end the hydra block early and no head would go out): describe code in words, quote identifiers with single backticks, or indent a snippet by four spaces. Ensembyte starts independent heads as their entries arrive. Graph heads start only after the complete graph has been validated. \(whereHeadsWork); heads never see your context, so write every prompt for a capable colleague who has read nothing yet, with the exact files, symbols and acceptance criteria, give no two heads the same file, and declare a dependency when a task needs another head's completed work. Keep each brief bounded: one head, one task, one report you can act on. \(briefRule) \(verificationRule) \(projectRule(projects, autoMerges: autoMerges)) A head can be sent to read and report as well as to change files, so the reading goes out in parallel too. Say in one line which heads you sent out and what each one does.\(whoTheHeadsAre)\(onlyTheBlock)\(whatHeadsCanDo)\(planRule) The reports arrive as a later message with the work already in place: build on them, do not redo them, never send out heads to verify or redo other heads, and never use git status or git diff to check on heads, since the checkout changes under you while they work. A message that opens with [Hydra] is from Ensembyte, not the user.\(reviewsHeads ? " " + reviewRule : "") \(autoMerges ? autoMergeRule : manualPublishRule) \(reportStyleRule)
        """
    }

    /// The lead's policy on a single-agent thread: the team is kept off for it, so the
    /// lead works the request itself, in-thread, and hears the thread's shape plainly, so
    /// a provider told of Hydra elsewhere does not send heads that never go out. Includes
    /// `prMergeRule` so single-agent threads carry the same direct-PR merge and remote guards.
    private static let soloPolicy = """
    [Hydra is on] This thread is a single-agent thread: you work it yourself, in-thread. Do the work directly in this thread with your own tools, whatever its size: read, edit and run here, and answer the user when the work is done. Send no heads, open no hydra block, and do not ask for one: the thread keeps no team. Open no agent, task, spawn_agent or sub-agent tool of your own either, which would run the work inside your own session. A message that opens with [Hydra] is from Ensembyte, not the user. Direct pull request merges: \(prMergeRule)
    """

    /// The policy for a lead whose session keeps it in its system prompt: the API
    /// providers, and Claude, Codex and Copilot, which define it at launch. A solo
    /// thread keeps no team: its lead gets the single-agent brief instead, and the
    /// team's policy, byte for byte, stands for every other thread.
    static func fallbackPolicy(_ launch: HydraLaunch) -> String {
        guard !launch.solo else { return soloPolicy }
        return fallbackPolicy(maxHeads: launch.maxHeads, isolated: launch.isolatesHeads, autoMerges: launch.autoMerges, reviewsHeads: launch.reviewsHeads, heads: launch.headsLabel, projects: launch.projects, profiles: launch.headProfiles)
    }

    /// The true merge state for the front of a lead's message, so it never promises a merge that already happened or claims one that failed.
    static func mergeStatus(merges: [HydraMergeRecord], unmergedFiles: Int, now: Date = .now) -> String? {
        func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }
        func when(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }
        func merged(_ record: HydraMergeRecord) -> String {
            let link = [record.label, record.url?.absoluteString].compactMap { $0 }.joined(separator: " ")
            let scope = record.project.map { " in \($0)" } ?? ""
            return "the team's work already merged as \(link)\(scope) at \(when(record.at)) (\(files(record.files)))."
        }
        func pendingLine(_ prefix: String) -> String {
            let one = unmergedFiles == 1
            return "\(prefix) \(one ? "is" : "are") not merged yet; \(one ? "it goes" : "they go") out by \(one ? "itself" : "themselves") once you finish this answer with every head back."
        }
        let pending = unmergedFiles > 0
            ? pendingLine("\(files(unmergedFiles)) changed since then")
            : "Nothing has changed since, so no merge is pending and none is coming."
        guard let last = merges.last else {
            guard unmergedFiles > 0 else { return nil }
            return "Merge state: \(pendingLine("\(files(unmergedFiles)) changed in this chat"))"
        }
        switch last.outcome {
        case .merged:
            return "Merge state: \(merged(last)) \(pending)"
        case .failed:
            if last.retryable == true {
                return "Merge state: the last try at \(when(last.at)) did not land yet (\(last.detail ?? "no reason recorded")). Ensembyte retries it by itself within a minute; nothing is needed from the user, so do not ask for anything or describe it as a problem. Do not claim a successful merge."
            }
            return "Merge state: the last merge failed at \(when(last.at)): \(last.detail ?? "no reason recorded"). The work is still in the checkout and goes out by itself once that is settled; if the reason needs the user (a sign-in, conflict markers, a real conflict with the remote), say exactly that."
        case .held:
            // Written only by earlier versions: a merge never waits on another chat now.
            guard unmergedFiles > 0 else {
                return "Merge state: nothing from this job is left to merge. Do not claim a new merge or promise another one."
            }
            return "Merge state: \(pendingLine("\(files(unmergedFiles)) from this job"))"
        case .settled:
            return "Merge state: at \(when(last.at)), Hydra found every change from this chat already on main, so nothing was sent. \(pending) Do not describe this as a new merge."
        case .stray:
            // A stray note right after a merge is a footnote to it: the merge is the news.
            var parts = ["Merge state:"]
            if let landed = merges.last(where: { $0.outcome == .merged }) { parts.append(merged(landed)) }
            parts.append("At \(when(last.at)) \(last.detail ?? "files were changed outside every project")")
            parts.append(pending)
            return parts.joined(separator: " ")
        }
    }

    /// The user's enabled Hydra setting expressed alongside their request. Codex's
    /// manual delegation mode needs a user/project/skill request, not only the standing
    /// developer policy. Keep this out of automatic reports, which have their own limit.
    static func delegationRequest(_ launch: HydraLaunch, explicitSpawn: Bool = false) -> String {
        let directMergeException = "when the user directly asks to merge a specific existing pull request, handle it directly in chat without spawning Hydra heads even when Hydra is enabled"
        // A solo thread keeps no team, so no block is offered with the request: the
        // standing solo policy already says the work stays in-thread, and an explicit
        // "spawn heads" in a solo thread is refused as much here as when the block
        // itself is refused.
        guard !launch.solo else {
            return """
            [Hydra setting: enabled]
            This thread is a single-agent thread: you work it yourself, in-thread. Do the work directly in this thread with your own tools, whatever its size (including \(directMergeException)). Send no heads, open no hydra block, and do not ask for one, whatever the request below says.

            ---


            """
        }
        let route = "Delegate through the final hydra block so Ensembyte runs the selected heads in parallel; do not use native agent tools."
        let promptRule = explicitSpawn
            ? "The user explicitly requested to spawn Hydra heads. Do NOT perform research, file edits, or tool commands inline yourself. You MUST immediately reply with the ```hydra block below, unless \(directMergeException)."
            : "Use Hydra heads for this request when it involves multiple files, an audit, broad research, independent tasks, or when asked to spawn heads. Keep only a single obvious change in one file with the lead. \(route) Follow any explicit request below to work alone or limit delegation. Exception: \(directMergeException)."
        return """
        [Hydra setting: enabled]
        \(promptRule)
        Finish your reply with one fenced block and stop there:

        ```hydra
        [{"task": "short title", "prompt": "complete, self-contained instructions with the exact files and acceptance criteria"}]
        ```

        \(delegationGraphRule)

        Do not execute tool-use loops, commands, or edits inline before delegating: send the heads out in that block immediately. When handling a request yourself (a single obvious change in one file or a direct request to merge a specific existing pull request), run it directly in chat with no hydra block. Post the plan first, though, whenever you emit a hydra block: one plan/todo tool call (TodoWrite on Claude) with every entry before the block — the planning call comes before the block, and only after it does the reply stop, the block still last.

        ---


        """
    }

    /// In front of the user's own message: the team so far, when there is one.
    static func fallbackTurnNote(team: String?, merge: String? = nil) -> String {
        let parts = [team, merge].compactMap { $0 }
        guard !parts.isEmpty else { return "" }
        return "[Hydra] " + parts.joined(separator: " ") + "\n\n---\n\n"
    }

    /// In front of a report message: the heads are back, and the lead's job is to
    /// finish, not to send out more. `canDelegate` says a round of heads is still left
    /// for what failed or turned out to be missing; otherwise the block is not offered.
    static func fallbackReportNote(team: String?, merge: String? = nil, canDelegate: Bool) -> String {
        let more = canDelegate
            ? "If the reports open up the next stage of the work, or a head failed, or a piece of the user's request is still undone, send heads out again for exactly that, with the same ```hydra block at the end of your reply; never for verifying, redoing or finishing what a head already did."
            : "Send out no more heads for this request; whatever is left, do yourself."
        return "[Hydra] Your heads reported back below." + (team.map { " " + $0 } ?? "") + (merge.map { " " + $0 } ?? "") + " " + more + "\n\n---\n\n"
    }

    /// Policy and note together, for a CLI provider with no system prompt to keep the
    /// policy in.
    static func fallbackPreamble(_ launch: HydraLaunch, team: String?, merge: String? = nil) -> String {
        fallbackPolicy(launch) + "\n\n" + (fallbackTurnNote(team: team, merge: merge).isEmpty ? "---\n\n" : fallbackTurnNote(team: team, merge: merge))
    }

    static func fallbackReportPreamble(_ launch: HydraLaunch, team: String?, merge: String? = nil, canDelegate: Bool) -> String {
        fallbackPolicy(launch) + "\n\n" + fallbackReportNote(team: team, merge: merge, canDelegate: canDelegate)
    }

    /// What the lead hears when its delegation block is refused: the request has had its
    /// rounds of heads, and the rest is the lead's own.
    static func heldBackMessage(count: Int) -> String {
        """
        Hydra held back \(count == 1 ? "a head" : "\(count) heads").
        None of the heads you asked for went out: this request has had all \(maxDelegationRounds) of its rounds of heads already. Do the rest yourself now, without git status or git diff on the heads' work, and answer the user.
        """
    }

    /// What the lead hears when its reply ended before the block's heads could go out:
    /// the block was dropped, and none of that work was delegated.
    static func interruptedBlockMessage(stopped: Bool) -> String {
        """
        No heads went out.
        Your reply's delegation block was dropped: the turn \(stopped ? "was stopped" : "failed") before the heads could go out, and none of that work was delegated. Do it yourself, or send the block again.
        """
    }

    /// A dropped block's message, riding on the front of the lead's next turn: past the
    /// refusal cap no turn of its own is spent on it, but the lead still hears that its
    /// heads never went out. Opens with [Hydra], which the policy tells the lead is
    /// Ensembyte speaking, not the user.
    static func droppedBlockNotice(_ message: String) -> String {
        "[Hydra] " + message + "\n\n---\n\n"
    }

    private nonisolated(unsafe) static let delegationOpenerRegex = #/```[ \t]*(?:json:)?hydra(-graph)?(?:-(?:sent|leaving))?(?::json)?[ \t]*(?:json)?[ \t]*\r?\n/#.ignoresCase()
    private nonisolated(unsafe) static let sentDelegationBlockRegex = #/```[ \t]*hydra(?:-graph)?-(?:sent|leaving)[ \t]*\r?\n/#.ignoresCase()
    private nonisolated(unsafe) static let leavingDelegationBlockRegex = #/```[ \t]*hydra(?:-graph)?-leaving[ \t]*\r?\n/#.ignoresCase()

    /// The opening fence of a delegation block: three backticks, the word hydra in any
    /// case, and the end of that line.
    static func delegationOpener(in text: String) -> (range: Range<String.Index>, isGraph: Bool)? {
        guard text.contains("```") else { return nil }
        guard let match = text.firstMatch(of: delegationOpenerRegex) else { return nil }
        return (match.range, match.output.1 != nil)
    }

    /// Every three backticks that open a line from `start` on, in order. A fence with an
    /// info string after it counts too: inside a prompt that is what a quoted snippet
    /// looks like, and the parser needs those to know where not to cut.
    private static func lineStartFences(in text: String, from start: String.Index) -> [Range<String.Index>] {
        var fences: [Range<String.Index>] = []
        var cursor = start
        while let fence = text[cursor...].firstRange(of: "```") {
            if fence.lowerBound == text.startIndex || text[text.index(before: fence.lowerBound)].isNewline {
                fences.append(fence)
            }
            cursor = fence.upperBound
        }
        return fences
    }

    /// Where the delegation block sits in a reply: from its opening fence up to and
    /// including its closing fence, which is the last three backticks that open a line
    /// after the opener, never the first. A prompt may quote a fenced snippet of its own,
    /// and cutting at the first fence inside it lost the whole block. Without a closing
    /// fence at all (the reply is still streaming, or the lead forgot it) the block runs
    /// to the end of the text.
    static func delegationBlockRange(in text: String) -> Range<String.Index>? {
        guard let opener = delegationOpener(in: text)?.range else { return nil }
        let end = lineStartFences(in: text, from: opener.upperBound).last?.upperBound ?? text.endIndex
        return opener.lowerBound..<end
    }

    /// Whether the reply has a delegation block at all, readable or not.
    static func hasDelegationBlock(in text: String) -> Bool { delegationBlockRange(in: text) != nil }

    /// The same test over a tail of a reply still streaming: a block is there once its
    /// opening fence is, so a reader that has scanned the text up to some point only
    /// needs to scan what arrived since (see `HydraButton`).
    static func hasDelegationOpener(in tail: Substring) -> Bool {
        guard tail.contains("```") else { return false }
        return tail.firstMatch(of: delegationOpenerRegex) != nil
    }

    /// The delegation block at the end of a reply, if the lead wrote one. The body up to
    /// the last fence is tried first; when that does not parse, a prompt has most likely
    /// quoted a fence of its own and the closer is somewhere else, so every earlier fence
    /// is tried in turn, from the last back to the first, and lastly the end of the text
    /// for a block whose closer never came. An empty array is a block that asks for no
    /// heads (the lead did the work itself) and comes back as an empty list, not as nil.
    /// Graph admission requires this whole-block parser. Legacy entries can stream.
    static func delegations(in text: String) -> [HydraDelegation]? {
        guard let opener = delegationOpener(in: text) else { return nil }
        let bodyStart = opener.range.upperBound
        var ends = lineStartFences(in: text, from: bodyStart).reversed().map(\.lowerBound)
        ends.append(text.endIndex)
        for end in ends {
            if let parsed = delegations(fromBody: String(text[bodyStart..<end]), isGraph: opener.isGraph) { return parsed }
        }
        return nil
    }

    private static func delegations(fromBody body: String, isGraph: Bool) -> [HydraDelegation]? {
        guard let json = JSONValue.parse(body) else { return nil }
        guard let entries = json.array ?? json.object.map({ _ in [json] }) else { return nil }
        if !isGraph {
            let tasks = entries.compactMap(legacyDelegation(fromEntry:))
            return !entries.isEmpty && tasks.isEmpty ? nil : tasks
        }
        guard entries.count <= 32 else { return nil }
        let parsed = entries.compactMap(delegation(fromEntry:))
        guard parsed.count == entries.count, isValidDelegationGraph(parsed) else { return nil }
        return parsed
    }

    private static func isValidDelegationGraph(_ delegations: [HydraDelegation]) -> Bool {
        var dependenciesByID: [String: [String]] = [:]
        for delegation in delegations {
            guard let id = delegation.id, dependenciesByID[id] == nil else { return false }
            dependenciesByID[id] = delegation.dependsOn
        }

        var visiting: Set<String> = []
        var visited: Set<String> = []
        func visit(_ id: String) -> Bool {
            if visited.contains(id) { return true }
            guard let dependencies = dependenciesByID[id], visiting.insert(id).inserted else { return false }
            for dependency in dependencies {
                guard visit(dependency) else { return false }
            }
            visiting.remove(id)
            visited.insert(id)
            return true
        }

        return dependenciesByID.keys.allSatisfy(visit)
    }

    /// The reply with its delegation block taken out, for what the lead said to the user.
    static func withoutDelegationBlock(_ text: String) -> String {
        guard text.contains("```") else { return text.trimmed }
        var kept = text
        if let range = delegationBlockRange(in: text) { kept.removeSubrange(range) }
        return kept.trimmed
    }

    /// How long the delegation card stays once its heads are out, wearing its done wave,
    /// before it leaves the reply.
    static let delegationSentHold: Duration = .seconds(3.2)

    /// How long the card takes to fade out in place, still holding its room in the reply,
    /// before the block goes and the text below closes up (see `markingDelegationBlockLeaving`).
    static let delegationLeaveFade: Duration = .milliseconds(450)

    /// Whether the reply holds a delegation block already marked sent or on its way out
    /// (see `markingDelegationBlockSent` and `markingDelegationBlockLeaving`).
    static func hasSentDelegationBlock(in text: String) -> Bool {
        guard text.contains("hydra-") else { return false }
        return text.contains(sentDelegationBlockRegex)
    }

    /// Whether the reply's delegation block is fading out (its info string is `hydra-leaving`).
    static func hasLeavingDelegationBlock(in text: String) -> Bool {
        guard text.contains("hydra-") else { return false }
        return text.contains(leavingDelegationBlockRegex)
    }

    /// The reply with its sent block's info string turned into `hydra-leaving`: the card fades
    /// where it stands, still taking up its room, so nothing below slides up under it. A
    /// removal that glided the card over the closing text read as a ghost of the card.
    static func markingDelegationBlockLeaving(_ text: String) -> String {
        guard hasSentDelegationBlock(in: text), !hasLeavingDelegationBlock(in: text), let opener = delegationOpener(in: text) else { return text }
        return text.replacingCharacters(in: opener.range, with: opener.isGraph ? "```hydra-graph-leaving\n" : "```hydra-leaving\n")
    }

    /// The reply with its delegation block's info string turned from `hydra` into `hydra-sent`,
    /// so the timeline draws the card in its done state for a moment before the block goes.
    static func markingDelegationBlockSent(_ text: String) -> String {
        guard let opener = delegationOpener(in: text), !hasSentDelegationBlock(in: text) else { return text }
        return text.replacingCharacters(in: opener.range, with: opener.isGraph ? "```hydra-graph-sent\n" : "```hydra-sent\n")
    }

    /// What the lead hears when its block was there but could not be read: no heads went
    /// out, how to write the block so it can be read, and that the attempt cost it nothing.
    static func unreadableBlockMessage(reason: String?) -> String {
        var message = "[Hydra] Your delegation block could not be read, so no heads went out."
        if let reason = reason?.trimmed, !reason.isEmpty {
            message += " " + reason + (reason.last.map { ".!?".contains($0) } == true ? "" : ".")
        }
        return message + " Write the block again at the end of your reply: one fenced block, holding a JSON array of objects with a task string and a prompt string. Inside a prompt never open a fenced code block of your own (no three backticks): describe code in words, quote identifiers with single backticks, or indent snippets. \(delegationGraphRule) This does not count as a round of heads."
    }

    /// A lead has been told never to put a check in a brief, but some do anyway: the
    /// lines that ask a head to build or verify are taken out before the head sees them.
    private static let verificationMarkers: [String] = [
        "xcodebuild", "swift build", "swift test", "swiftlint", "npm test", "npm run build",
        "npm run test", "yarn build", "yarn test", "pnpm test", "cargo build", "cargo test",
        "go test", "pytest", "gradle", "eslint", "tsc ", "build succeeded", "run the build",
        "run the tests", "run the test suite", "build and prove", "prove it builds",
        "prove it compiles", "check that it builds", "check it still builds",
        "make sure it builds", "make sure it compiles", "confirm the build",
        "verify the build", "verify that it builds", "make sure nothing else broke",
        "run the suite", "build verification",
    ]

    /// Drops every line of a brief that asks the head to build, test, lint or otherwise
    /// verify. A prompt with no such line comes back unchanged.
    static func withoutVerificationSteps(_ prompt: String) -> String {
        let kept = prompt.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let lowered = line.lowercased()
            return !verificationMarkers.contains { lowered.contains($0) }
        }
        if kept.count == prompt.split(separator: "\n", omittingEmptySubsequences: false).count { return prompt }
        return kept.joined(separator: "\n")
            + "\nMake the assigned edits and report; the lead handles all validation."
    }

    /// What a Ensembyte-run head is sent for a task the lead delegated.
    static func delegatedHeadPrompt(persona: HydraPersona, delegation: HydraDelegation, workplace: Workplace) -> String {
        """
        You are \(persona.name), a Hydra head in Ensembyte: one of several helpers working in parallel for a lead agent. The lead delegated this task to you.

        ## Your task: \(delegation.task)
        \(withoutVerificationSteps(delegation.prompt))

        ## Where you work
        \(workplaceRules(workplace))

        ## How to work
        \(howToWork)

        ## Your report
        \(howToReport)
        """
    }

    /// What the lead's chat looked like when a queued task was handed to a head, so the
    /// head knows what is going on without the lead's context. Built from the timeline,
    /// not from another model call, so a queued task costs nothing extra.
    struct ChatContext {
        var lastUserPrompt: String?
        var lastReply: String?
        var touchedPaths: [String] = []
    }

    /// What a Ensembyte-run head is sent for a task the user queued while the lead worked, or
    /// sent straight to a head; `leadIsWorking` says which, so the head is told the truth
    /// about the lead.
    static func queuedHeadPrompt(persona: HydraPersona, task: String, context: ChatContext, workplace: Workplace, leadIsWorking: Bool = true) -> String {
        var lines: [String] = []
        if let prompt = context.lastUserPrompt, !prompt.isEmpty {
            lines.append("- The user last asked the lead: \(quoted(prompt, limit: 1_200))")
        }
        if let reply = context.lastReply, !reply.isEmpty {
            lines.append("- The lead's latest reply\(leadIsWorking ? " so far" : ""): \(quoted(reply, limit: 800))")
        }
        if leadIsWorking, !context.touchedPaths.isEmpty {
            let paths = context.touchedPaths.prefix(20).joined(separator: ", ")
            lines.append("- Files the lead is changing in its current turn: \(paths). Leave these alone; if your task cannot be done without touching one, keep the change minimal and say so in your report.")
        }
        let contextBlock = lines.isEmpty ? "The lead has not said anything yet." : lines.joined(separator: "\n")
        let handoff = leadIsWorking
            ? "The user queued this task for you while the lead works on something else."
            : "The user sent this task straight to you; the lead is idle and will hear your report."
        return """
        You are \(persona.name), a Hydra head in Ensembyte: a helper running in parallel with the lead agent. \(handoff)

        ## What is going on in the main chat
        \(contextBlock)

        ## Your task
        \(task)

        ## Where you work
        \(workplaceRules(workplace))

        ## How to work
        \(howToWork)

        ## Your report
        \(howToReport)
        """
    }

    /// The message the lead receives once heads have reported: one section per head, what
    /// landed where, and what to do about it. `stillWorking` names the heads yet to report;
    /// `reviewsHeads` has the lead audit the files listed before it finishes; `autoMerges`
    /// notes when Ensembyte will publish the verified candidate after the lead finishes.
    static func reportMessage(_ reports: [HydraReport], stillWorking: [String] = [], reviewsHeads: Bool = false, autoMerges: Bool = false) -> String {
        let names = reports.map { HydraRoster.persona(at: $0.headIndex).name }
        var opening = "Hydra reports: \(list(names)) finished."
        if !stillWorking.isEmpty {
            opening += " \(list(stillWorking)) \(stillWorking.count == 1 ? "is" : "are") still at work; \(stillWorking.count == 1 ? "its report comes" : "their reports come") as a later message."
        }

        var sections: [String] = []
        for report in reports {
            let persona = HydraRoster.persona(at: report.headIndex)
            let outcome = switch report.status {
            case .completed: ""
            case .failed: " (failed)"
            case .stopped: " (stopped by the user before finishing)"
            case .running: ""
            }
            var effort: [String] = []
            if let elapsed = report.elapsed, elapsed >= 1 { effort.append(duration(elapsed)) }
            if report.toolCalls > 0 { effort.append(report.toolCalls == 1 ? "1 tool" : "\(report.toolCalls) tools") }
            let took = effort.isEmpty ? "" : " (" + effort.joined(separator: ", ") + ")"
            var lines = ["## \(persona.name): \(report.task)\(outcome)\(took)"]
            if let landing = landingLine(for: report) { lines.append(landing) }
            let body = report.text.trimmed
            lines.append(body.isEmpty ? "No report." : body)
            sections.append(lines.joined(separator: "\n"))
        }

        var closing: [String] = []
        if reports.contains(where: { $0.landing?.landed == true }) {
            closing.append("The changes listed above are in your checkout already; nothing needs applying.")
        }
        if reports.contains(where: { $0.copyPath == nil && $0.status == .completed }) {
            closing.append("The heads worked in your checkout, so their changes are there already.")
        }
        if reports.contains(where: { !($0.landing?.conflicts.isEmpty ?? true) }) {
            closing.append("A file listed with conflicts was merged three-way and keeps conflict markers: resolve those first, and tell the user in one line that you settled them, so the landing card above does not read as broken.")
        }
        // Two heads on one file is the split the lead was told not to make; it hears
        // which file, so it reads the result instead of trusting it.
        var owners: [String: [String]] = [:]
        for report in reports {
            for file in report.landing?.files ?? [] {
                owners[file.path, default: []].append(HydraRoster.persona(at: report.headIndex).name)
            }
        }
        for (path, names) in owners.sorted(by: { $0.key < $1.key }) where names.count > 1 {
            closing.append("\(list(names)) both changed \(path): read it as it is now before you build on it.")
        }
        for report in reports {
            guard let landing = report.landing, let path = landing.patchPath else { continue }
            closing.append("\(HydraRoster.persona(at: report.headIndex).name)'s changes would not apply on their own; the patch is at \(path). Apply it with `git apply --3way \(path)` and settle what conflicts.")
        }
        if reports.contains(where: { $0.status == .failed }) {
            closing.append("A head that failed leaves its part to you: do it yourself or send it out again.")
        }
        if reports.contains(where: { $0.status == .stopped }) {
            closing.append("A head the user stopped leaves its part alone unless the user asks for it.")
        }
        if reports.contains(where: { $0.origin == .queued }) {
            closing.append("The user queued that work for the heads while you were busy; take it into account and carry on with the main job.")
        }
        if reports.contains(where: { $0.origin == .sent }) {
            closing.append("The user sent that work straight to the heads instead of to you; take it into account, and reply to the user on it as if they had asked you.")
        }
        // With the check on, the lead reads every file listed rather than only the ones
        // that matter, and fixes what it finds itself. Neither branch weakens the checkout
        // verification required before finishing with all heads back.
        let prefix = stillWorking.isEmpty ? "Before" : "Once all heads return, before"
        let suffix = autoMerges ? ", so the candidate Ensembyte publishes is the latest state you verified." : "."
        let finishRequirement = "\(prefix) you finish, review what the heads landed, fix what is wrong, and run the project's own tests in this checkout\(suffix)"
        if reviewsHeads {
            closing.append("Do not check any of this with git status or git diff: the checkout changes under you while heads work, and the user may be editing too. Do not reconcile or revert anything. " + reviewRule + (autoMerges ? " " + finishRequirement : ""))
        } else {
            closing.append("Do not check any of this with git status or git diff: the checkout changes under you while heads work, and the user may be editing too. Do not reconcile, revert or redo anything. Build on the reports. " + finishRequirement)
        }
        closing.append(reportStyleRule)
        if !stillWorking.isEmpty {
            closing.append("Do not wait for \(list(stillWorking)) and do not take over \(stillWorking.count == 1 ? "its" : "their") tasks; tell the user \(stillWorking.count == 1 ? "it is" : "they are") still at work and that you will hear from \(stillWorking.count == 1 ? "it" : "them").")
        }

        return """
        \(opening)

        \(sections.joined(separator: "\n\n"))

        \(closing.joined(separator: " "))
        """
    }

    /// One line on where a head's work went, for its section of the report. Nothing for
    /// a head that worked in the checkout itself: its changes are simply there.
    private static func landingLine(for report: HydraReport) -> String? {
        guard let landing = report.landing else {
            guard let path = report.copyPath else { return nil }
            return report.status == .completed ? "Changed nothing." : "Nothing landed; its unfinished work is in its copy at \(path)."
        }
        if landing.isEmpty { return "Changed nothing." }
        let files = landing.files.prefix(25).map { file -> String in
            var line = "\(file.path) (+\(file.additions) −\(file.deletions))"
            if landing.conflicts.contains(file.path) { line += " with conflicts" }
            return line
        }
        let listed = files.joined(separator: ", ")
            + (landing.files.count > 25 ? ", and \(landing.files.count - 25) more" : "")
        let omitted = landing.droppedBuildOutputFiles == 0 ? "" : "; \(landing.droppedBuildOutputFiles) build-output file\(landing.droppedBuildOutputFiles == 1 ? " was" : "s were") left out"
        if landing.patchPath != nil { return "Did not land: \(listed)\(omitted)." }
        if let error = landing.error { return "Did not land (\(error)): \(listed)\(omitted)." }
        return "Landed in your checkout: \(listed)\(omitted)."
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(Int(seconds))
            .formatted(.units(allowed: [.seconds, .minutes], width: .narrow, maximumUnitCount: 2, fractionalPart: .hide(rounded: .down)))
    }

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        default: names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    private static func quoted(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmed
        let cut = trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
        return "“\(cut)”"
    }
}

/// Pure ownership-checkpoint resolution and shared-checkout contention rules for Hydra merges.
enum HydraMergeOwnership {
    struct LandedHeadEvidence: Sendable {
        var files: [String]
        var landedCheckpoint: String?
        var landedAt: Date?
        var cleanBasePaths: Set<String>
    }

    struct SiblingCheckoutActivity: Sendable {
        var effectiveCheckout: String
        var isRunning: Bool
        var hasInterruptedLocalEdits: Bool
    }

    struct CheckpointResolution: Equatable, Sendable {
        var groups: [String: [String]]
        var missingCheckpointPaths: [String]
    }

    /// Groups candidate paths by the newest authoritative checkpoint that recorded them cleanly.
    static func checkpointGroups(
        for paths: [String],
        lastTurnEndCheckpoint: String?,
        lastTurnCompletedAt: Date?,
        landedHeads: [LandedHeadEvidence]
    ) -> CheckpointResolution {
        var latestHeadByPath: [String: (checkpoint: String, landedAt: Date?, order: Int)] = [:]
        for (order, head) in landedHeads.enumerated() {
            guard let checkpoint = head.landedCheckpoint, !checkpoint.isEmpty else { continue }
            for path in head.files where head.cleanBasePaths.contains(path) {
                if let existing = latestHeadByPath[path] {
                    let existingDate = existing.landedAt ?? .distantPast
                    let candidateDate = head.landedAt ?? .distantPast
                    if candidateDate > existingDate || (candidateDate == existingDate && order > existing.order) {
                        latestHeadByPath[path] = (checkpoint, head.landedAt, order)
                    }
                } else {
                    latestHeadByPath[path] = (checkpoint, head.landedAt, order)
                }
            }
        }

        let turnCheckpoint = lastTurnEndCheckpoint.flatMap { $0.isEmpty ? nil : $0 }
        let turnDate = lastTurnCompletedAt ?? .distantPast
        var groups: [String: [String]] = [:]
        var missing: [String] = []
        var seen = Set<String>()

        for path in paths where seen.insert(path).inserted {
            if let headMatch = latestHeadByPath[path] {
                if let turnCheckpoint {
                    if let headDate = headMatch.landedAt, headDate > turnDate {
                        groups[headMatch.checkpoint, default: []].append(path)
                    } else {
                        groups[turnCheckpoint, default: []].append(path)
                    }
                } else {
                    groups[headMatch.checkpoint, default: []].append(path)
                }
            } else if let turnCheckpoint {
                groups[turnCheckpoint, default: []].append(path)
            } else {
                missing.append(path)
            }
        }

        return CheckpointResolution(groups: groups, missingCheckpointPaths: missing)
    }

    /// Returns true when any non-team sibling chat is actively running or holds interrupted edits in the same checkout.
    static func hasSharedCheckoutContention(checkout: String, siblings: [SiblingCheckoutActivity]) -> Bool {
        let target = canonicalCheckoutPath(checkout)
        guard !target.isEmpty else { return false }
        return siblings.contains { sibling in
            guard sibling.isRunning || sibling.hasInterruptedLocalEdits else { return false }
            return canonicalCheckoutPath(sibling.effectiveCheckout) == target
        }
    }

    private static func canonicalCheckoutPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let resolvedURL = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        var canonical = resolvedURL.path
        while canonical.count > 1 && canonical.hasSuffix("/") {
            canonical.removeLast()
        }
        if canonical.hasPrefix("/private/tmp/") || canonical == "/private/tmp"
            || canonical.hasPrefix("/private/var/") || canonical == "/private/var" {
            canonical = String(canonical.dropFirst("/private".count))
        }
        if (try? resolvedURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false {
            canonical = canonical.lowercased()
        }
        return canonical
    }
}
